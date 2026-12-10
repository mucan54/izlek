// Izlek Dart core: identity, session, on-disk queue and delivery.
//
// Same behaviour as the Web and KMP SDKs (docs/design.md §3.5, §4.6, §5):
//  - A batch header carries exactly one identity (anon_id, user_id,
//    session_id), so any identity or session change closes the open batch.
//  - Every sealed batch is written to disk under its batch_id before it is
//    sent, and deleted only on a 2xx (or a status that says "never retry").
//    A resend, in this process or the next, always carries the same
//    batch_id; only `sent_at` is restamped for server-side clock correction.
//  - No public method throws, and nothing blocks the caller on I/O.
//
// This file depends on dart:io and package:http only, so it runs (and is
// tested) without Flutter. The Flutter glue lives in izlek.dart.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'ids.dart';
import 'props.dart';
import 'wire.dart';

/// SDK name and version, sent in every batch header.
const String sdkName = 'flutter/0.1.0';

/// Client configuration.
class IzlekConfig {
  const IzlekConfig({
    required this.token,
    required this.host,
    this.flushAt = 20,
    this.flushInterval = const Duration(seconds: 30),
    this.maxQueueBytes = 5 * 1024 * 1024,
    this.maxEventAge = const Duration(days: 7),
    this.captureLifecycle = true,
    this.gzip = true,
    this.requestTimeout = const Duration(seconds: 30),
  });

  /// Public write token (`pk_…`).
  final String token;

  /// Ingestion origin, e.g. `https://in.example.com`.
  final String host;

  /// Seal and send the open batch at this many records.
  final int flushAt;

  /// Seal and send the open batch after this long.
  final Duration flushInterval;

  /// Cap for queued batches on disk; the oldest are dropped beyond it and
  /// the count is reported as `dropped_count` in the next batch header.
  final int maxQueueBytes;

  /// Stored batches older than this are discarded unsent.
  final Duration maxEventAge;

  /// `app_installed`, `app_updated`, `app_opened`, `app_backgrounded`.
  final bool captureLifecycle;

  /// gzip request bodies over 1 KB.
  final bool gzip;

  /// Per-request timeout.
  final Duration requestTimeout;
}

/// Snapshot of the client's identity, for display or debugging.
class IzlekIdentity {
  const IzlekIdentity(this.anonId, this.userId, this.sessionId);

  final String anonId;

  /// Empty when anonymous.
  final String userId;

  /// hex32; empty before the first event.
  final String sessionId;
}

class _State {
  String anonId = '';
  String userId = '';
  String sessionId = '';
  int sessionLast = 0;
  Props superProps = <String, Object?>{};
  bool optOut = false;
  int blockedUntil = 0;
  String? appVersion;
  String? appBuild;

  Map<String, Object?> toJson() => <String, Object?>{
        'anon_id': anonId,
        'user_id': userId,
        'session_id': sessionId,
        'session_last': sessionLast,
        'super': _jsonSafe(superProps),
        'opt_out': optOut,
        'blocked_until': blockedUntil,
        'app_version': appVersion,
        'app_build': appBuild,
      };

  static _State fromJson(Map<String, Object?> m) => _State()
    ..anonId = m['anon_id'] as String? ?? ''
    ..userId = m['user_id'] as String? ?? ''
    ..sessionId = m['session_id'] as String? ?? ''
    ..sessionLast = (m['session_last'] as num?)?.toInt() ?? 0
    ..superProps =
        (m['super'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{}
    ..optOut = m['opt_out'] == true
    ..blockedUntil = (m['blocked_until'] as num?)?.toInt() ?? 0
    ..appVersion = m['app_version'] as String?
    ..appBuild = m['app_build'] as String?;

  /// Super props are stored as JSON; values JSON cannot hold become strings.
  static Props _jsonSafe(Props p) => <String, Object?>{
        for (final e in p.entries)
          e.key: switch (e.value) {
            null || bool() || int() || String() => e.value,
            final double d when d.isFinite => d,
            final Object v => v.toString(),
          },
      };
}

class _Batch {
  _Batch(this.id, this.head, this.key);

  final Uint8List id;
  final Uint8List head;
  final String key;
  final BytesBuilder records = BytesBuilder(copy: false);
  int count = 0;
  bool sending = false;

  /// Records as one list, once the batch is sealed.
  Uint8List? sealed;

  int get size => head.length + (sealed?.length ?? records.length);

  String get name => toHex(id);
}

/// The engine behind [Izlek]. Usable on its own from pure Dart (a server,
/// a CLI, tests): give it a writable [directory] and a [context] map.
class IzlekCore {
  IzlekCore({
    required this.config,
    required Directory directory,
    Props context = const <String, Object?>{},
    http.Client? httpClient,
    int Function()? clock,
    Random? random,
    bool foreground = true,
  })  : _dir = directory,
        _context = Map<String, Object?>.of(context),
        _http = httpClient ?? http.Client(),
        _now = clock ?? (() => DateTime.now().millisecondsSinceEpoch),
        _ids = Ids(random),
        _random = random ?? Random(),
        _foreground = foreground,
        _url = Uri.parse('${config.host.replaceAll(RegExp(r'/+$'), '')}/v1/e');

  static const int sessionTimeoutMs = 30 * 60 * 1000;
  static const int _blockMs = 60 * 60 * 1000;
  static const int _maxBackoffMs = 5 * 60 * 1000;
  static const int _sealBytes = 50000;

  final IzlekConfig config;
  final Directory _dir;
  final Props _context;
  final http.Client _http;
  final int Function() _now;
  final Ids _ids;
  final Random _random;
  final Uri _url;

  _State _s = _State();
  bool _ready = false;
  bool _closed = false;
  bool _foreground;
  bool _openedOnce = false;
  final List<void Function()> _pending = <void Function()>[];
  _Batch? _open;
  final List<_Batch> _queue = <_Batch>[];
  int _lost = 0;
  int _fails = 0;
  int _until = 0; // transient backoff / Retry-After; not persisted
  Timer? _flushTimer;
  Timer? _retryTimer;
  Future<void>? _draining;
  Future<void> _io = Future<void>.value();
  Future<void>? _started;

  Directory get _queueDir => Directory('${_dir.path}/q');
  File get _stateFile => File('${_dir.path}/state.json');

  /// Current identity; empty strings until [start] has finished.
  IzlekIdentity get identity =>
      IzlekIdentity(_s.anonId, _s.userId, _s.sessionId);

  /// Whether the user opted out.
  bool get isOptedOut => _s.optOut;

  /// Batches waiting on disk (sealed, not yet acknowledged).
  int get queuedBatches => _queue.length;

  /// Loads state and the stored queue, records lifecycle events and starts
  /// sending. Calls made before it completes are applied once it has.
  Future<void> start() => _started ??= _start().catchError((Object _) {
        // Never leave calls waiting on a start that failed half way.
        _ready = true;
        for (final f in _pending) {
          _guard(f);
        }
        _pending.clear();
      });

  Future<void> _start() async {
    final now = _now();
    var firstRun = false;
    try {
      await _queueDir.create(recursive: true);
      if (await _stateFile.exists()) {
        _s = _State.fromJson(
            (jsonDecode(await _stateFile.readAsString()) as Map)
                .cast<String, Object?>());
      } else {
        firstRun = true;
      }
    } catch (_) {
      // Unreadable state: start over with a fresh identity.
      _s = _State();
    }
    if (_s.anonId.isEmpty) _s.anonId = _ids.uuid7String(now);
    try {
      if (_s.optOut) {
        await _wipeQueue();
      } else {
        await _loadQueue(now);
      }
    } catch (_) {
      // The queue directory cannot be read: keep going, sending from memory.
    }

    final version = _context['app_version']?.toString();
    final build = _context['app_build']?.toString();
    final updated = !firstRun &&
        (_s.appVersion != null || _s.appBuild != null) &&
        (_s.appVersion != version || _s.appBuild != build);
    final previous = (_s.appVersion, _s.appBuild);
    _s.appVersion = version;
    _s.appBuild = build;
    _touchSession(now);
    _saveState();

    _ready = true;
    if (config.captureLifecycle) {
      if (firstRun) {
        _emit(Kind.event, 'app_installed',
            <String, Object?>{'version': version, 'build': build}, now);
      } else if (updated) {
        _emit(
            Kind.event,
            'app_updated',
            <String, Object?>{
              'previous_version': previous.$1,
              'previous_build': previous.$2,
            },
            now);
      }
      if (_foreground) {
        _emit(Kind.event, 'app_opened',
            <String, Object?>{'from_background': false}, now);
      }
    }
    if (_foreground) _openedOnce = true;
    for (final f in _pending) {
      _guard(f);
    }
    _pending.clear();
    unawaited(_drain());
  }

  // --- public API -----------------------------------------------------------

  /// Records an event. [props] are merged over the super props.
  void capture(String event, [Props? props]) {
    final ts = _now();
    _run(() {
      if (event.isEmpty) return;
      _emit(Kind.event, event, <String, Object?>{..._s.superProps, ...?props},
          ts);
    });
  }

  /// Records a `screen` event with `props.screen = name`.
  void screen(String name, [Props? props]) {
    final ts = _now();
    _run(() {
      if (name.isEmpty) return;
      _emit(Kind.event, 'screen',
          <String, Object?>{..._s.superProps, ...?props, 'screen': name}, ts);
    });
  }

  /// Links this install to [userId]. Calling it again with the same id only
  /// sends [personProps] (as `set_person`).
  void identify(String userId, [Props? personProps]) {
    final ts = _now();
    _run(() {
      if (userId.isEmpty || utf8.encode(userId).length > Limits.idBytes) {
        return;
      }
      if (userId != _s.userId) {
        // _emit sees the identity change and closes the anonymous batch first.
        _s.userId = userId;
        _emit(Kind.identify, '',
            <String, Object?>{...?personProps, 'user_id': userId}, ts);
      } else if (personProps != null && personProps.isNotEmpty) {
        _emit(Kind.setPerson, '', personProps, ts);
      }
      _saveState();
    });
  }

  /// Sets person properties of the current user (or anonymous person).
  void setPersonProps(Props props) {
    final ts = _now();
    _run(() => _emit(Kind.setPerson, '', props, ts));
  }

  /// Super props: merged into every event, kept across launches.
  void register(Props props) => _run(() {
        _s.superProps.addAll(props);
        _saveState();
      });

  void unregister(String key) => _run(() {
        _s.superProps.remove(key);
        _saveState();
      });

  /// Log out: a `reset` record under the old identity, then a new
  /// `anon_id`, no `user_id` and a new session.
  void reset() {
    final ts = _now();
    _run(() {
      _emit(Kind.reset, '', const <String, Object?>{}, ts);
      _seal();
      _s
        ..anonId = _ids.uuid7String(ts)
        ..userId = ''
        ..sessionId = ''
        ..sessionLast = 0;
      _saveState();
    });
  }

  /// Stops collection and deletes everything queued; kept across launches.
  void optOut() => _run(() {
        _s.optOut = true;
        _flushTimer?.cancel();
        _open = null;
        _queue.clear();
        _enqueueIo(_wipeQueue);
        _saveState();
      });

  void optIn() => _run(() {
        _s.optOut = false;
        _saveState();
      });

  /// Tells the client the app came to the foreground or went to the
  /// background. Going to the background seals and sends the open batch.
  void setForeground(bool foreground) {
    final ts = _now();
    _run(() {
      if (foreground == _foreground) return;
      _foreground = foreground;
      if (foreground) {
        if (!_s.optOut) _touchSession(ts);
        if (config.captureLifecycle) {
          _emit(Kind.event, 'app_opened',
              <String, Object?>{'from_background': _openedOnce}, ts);
        }
        _openedOnce = true;
        unawaited(_drain());
      } else {
        if (config.captureLifecycle) {
          _emit(Kind.event, 'app_backgrounded', const <String, Object?>{}, ts);
        }
        _seal();
        _saveState();
        unawaited(_drain());
      }
    });
  }

  /// Seals the open batch and sends everything queued. Completes when the
  /// queue is empty or sending is blocked (backoff, Retry-After, 401/403).
  Future<void> flush() async {
    try {
      await start();
      if (_closed) return;
      _seal();
      await _drain();
    } catch (_) {}
  }

  /// Flushes what it can, then stops timers and waits for disk writes.
  /// The client is unusable afterwards.
  Future<void> close() async {
    try {
      await flush();
      _closed = true;
      _flushTimer?.cancel();
      _retryTimer?.cancel();
      await _io;
    } catch (_) {}
  }

  // --- internals ------------------------------------------------------------

  void _guard(void Function() f) {
    try {
      f();
    } catch (_) {}
  }

  void _run(void Function() f) {
    if (_closed) return;
    if (_ready) {
      _guard(f);
    } else {
      _pending.add(f);
      unawaited(start());
    }
  }

  int get _blockedUntil => max(_until, _s.blockedUntil);

  String _identityKey() => '${_s.anonId}|${_s.userId}|${_s.sessionId}';

  void _touchSession(int ts) {
    if (_s.sessionId.isEmpty || ts - _s.sessionLast > sessionTimeoutMs) {
      _s.sessionId = toHex(_ids.uuid7(ts));
    }
    if (ts > _s.sessionLast) _s.sessionLast = ts;
  }

  void _emit(int kind, String name, Props props, int ts) {
    if (_s.optOut || _closed) return;
    final previousSession = _s.sessionId;
    _touchSession(ts);
    if (_s.sessionId != previousSession) _saveState();
    final key = _identityKey();
    if (_open != null && _open!.key != key) _seal();
    final record = encodeRecord(kind, _ids.uuid7(ts), ts, name, toProps(props));
    if (record.length > Limits.recordBytes ||
        utf8.encode(name).length > Limits.nameBytes) {
      _lost++;
      return;
    }
    final b = _open ??= _openBatch(key);
    b.records.add(record);
    b.count++;
    if (b.count >= config.flushAt ||
        b.count >= Limits.recordsPerBatch ||
        b.records.length > _sealBytes) {
      _seal();
      unawaited(_drain());
    }
  }

  _Batch _openBatch(String key) {
    final ctx = <String, Object?>{..._context};
    if (_lost > 0) {
      ctx['dropped_count'] = _lost;
      _lost = 0;
    }
    final head = encodeHeaderTail(
      sdk: sdkName,
      anonId: _s.anonId,
      userId: _s.userId,
      sessionId: fromHex(_s.sessionId),
      context: toProps(ctx),
    );
    _flushTimer?.cancel();
    _flushTimer = Timer(config.flushInterval, () {
      _guard(() {
        _seal();
        unawaited(_drain());
      });
    });
    return _Batch(_ids.uuid7(_now()), head, key);
  }

  /// Closes the open batch, queues it and writes it to disk.
  void _seal() {
    _flushTimer?.cancel();
    final b = _open;
    _open = null;
    if (b == null || b.count == 0) return;
    b.sealed = b.records.takeBytes();
    _queue.add(b);
    _enforceCap();
    if (_queue.contains(b)) _enqueueIo(() => _writeBatch(b));
  }

  /// Drops the oldest idle batches while the queue is over its byte cap.
  void _enforceCap() {
    var total = _queue.fold<int>(0, (int a, _Batch b) => a + b.size);
    while (total > config.maxQueueBytes) {
      final victim =
          _queue.firstWhere((b) => !b.sending, orElse: () => _queue.first);
      if (victim.sending) break;
      total -= victim.size;
      _drop(victim);
    }
  }

  void _remove(_Batch b) {
    _queue.remove(b);
    _enqueueIo(() => _deleteBatch(b));
  }

  void _drop(_Batch b) {
    _remove(b);
    _lost += b.count;
  }

  /// 413: resend the records as two batches with fresh ids.
  void _split(_Batch b) {
    _remove(b);
    if (b.count < 2) {
      _lost += b.count;
      return;
    }
    final r = b.sealed!;
    final half = b.count >> 1;
    final cut = skipRecords(r, half);
    final now = _now();
    final halves = <_Batch>[
      _Batch(_ids.uuid7(now), b.head, b.key)
        ..sealed = Uint8List.sublistView(r, 0, cut)
        ..count = half,
      _Batch(_ids.uuid7(now), b.head, b.key)
        ..sealed = Uint8List.sublistView(r, cut)
        ..count = b.count - half,
    ];
    _queue.insertAll(0, halves);
    for (final h in halves) {
      _enqueueIo(() => _writeBatch(h));
    }
  }

  /// Sends queued batches one at a time until the queue is empty or sending
  /// is blocked; concurrent callers share the running loop.
  Future<void> _drain() {
    final running = _draining;
    // Wait for the running loop, then go again: it may have passed over
    // batches sealed after it looked at the queue.
    if (running != null) return running.then((_) => _drain());
    final loop = _drainLoop();
    // Assigned after the loop has started: an empty queue finishes it
    // synchronously, and clearing must not happen before this assignment.
    _draining = loop;
    return loop.whenComplete(() {
      if (identical(_draining, loop)) _draining = null;
      if (_closed || !_queue.any((x) => !x.sending)) return;
      // a batch may have been queued after the loop ended
      final wait = _blockedUntil - _now();
      if (wait <= 0) {
        unawaited(_drain());
        return;
      }
      _retryTimer?.cancel();
      _retryTimer = Timer(Duration(milliseconds: wait), () {
        _retryTimer = null;
        unawaited(_drain());
      });
    });
  }

  Future<void> _drainLoop() async {
    try {
      while (!_closed) {
        if (_now() < _blockedUntil) return;
        final b = _queue.where((x) => !x.sending).firstOrNull;
        if (b == null) return;
        await _send(b);
      }
    } catch (_) {}
  }

  /// One delivery attempt, then act on the status code (design §3.5).
  Future<void> _send(_Batch b) async {
    b.sending = true;
    var status = 0;
    String? retryAfter;
    try {
      List<int> body = encodeBatch(
        batchId: b.id,
        sentAt: _now(),
        headerTail: b.head,
        records: b.sealed!,
      );
      final headers = <String, String>{
        'authorization': 'Bearer ${config.token}',
        'content-type': 'application/octet-stream',
      };
      if (config.gzip && body.length > 1000) {
        body = gzip.encode(body);
        headers['content-encoding'] = 'gzip';
      }
      final res = await _http
          .post(_url, headers: headers, body: body)
          .timeout(config.requestTimeout);
      status = res.statusCode;
      retryAfter = res.headers['retry-after'];
    } catch (_) {
      // network error or timeout: retried with backoff below
    }
    b.sending = false;
    if (!_queue.contains(b)) return; // dropped or opted out meanwhile
    final now = _now();
    if (status >= 200 && status < 300) {
      _remove(b);
      _fails = 0;
    } else if (status == 400) {
      _drop(b);
    } else if (status == 401 || status == 403) {
      _drop(b);
      _s.blockedUntil = now + _blockMs;
      _saveState();
    } else if (status == 413) {
      _split(b);
    } else {
      final seconds = int.tryParse(retryAfter?.trim() ?? '');
      final int wait;
      if ((status == 429 || status == 503) && seconds != null && seconds > 0) {
        wait = seconds * 1000;
      } else {
        final base = min(_maxBackoffMs, 1000 * pow(2, min(_fails, 20)).toInt());
        _fails++;
        wait = (base * (0.5 + _random.nextDouble() / 2)).round();
      }
      // not persisted: a restart retries right away, like the Web SDK
      _until = max(_until, now + wait);
    }
  }

  // --- disk -----------------------------------------------------------------

  /// Serialises all disk writes in call order, swallowing their errors.
  void _enqueueIo(Future<void> Function() op) {
    _io = _io.then((_) => op()).catchError((Object _) {});
  }

  void _saveState() {
    final text = jsonEncode(_s.toJson());
    _enqueueIo(() async {
      final tmp = File('${_stateFile.path}.tmp');
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(_stateFile.path);
    });
  }

  File _batchFile(_Batch b) => File('${_queueDir.path}/${b.name}.la1');

  /// File layout: u32 header length · u32 record count (big-endian) ·
  /// header tail · framed records.
  Future<void> _writeBatch(_Batch b) async {
    if (!_queue.contains(b)) return;
    final h = b.head.length;
    final out = BytesBuilder(copy: false)
      ..add(_u32(h))
      ..add(_u32(b.count))
      ..add(b.head)
      ..add(b.sealed!);
    final tmp = File('${_batchFile(b).path}.tmp');
    await tmp.writeAsBytes(out.takeBytes(), flush: true);
    await tmp.rename(_batchFile(b).path);
  }

  Future<void> _deleteBatch(_Batch b) async {
    final f = _batchFile(b);
    if (await f.exists()) await f.delete();
  }

  Future<void> _loadQueue(int now) async {
    final oldest = now - config.maxEventAge.inMilliseconds;
    final files = <File>[];
    await for (final e in _queueDir.list()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (name.endsWith('.tmp')) {
        await e.delete();
        continue;
      }
      if (RegExp(r'^[0-9a-f]{32}\.la1$').hasMatch(name)) files.add(e);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    for (final f in files) {
      final id = fromHex(f.uri.pathSegments.last.substring(0, 32));
      try {
        final bytes = await f.readAsBytes();
        final h = _readU32(bytes, 0);
        final n = _readU32(bytes, 4);
        if (Ids.timeOf(id) < oldest || n == 0 || bytes.length < 8 + h) {
          if (Ids.timeOf(id) < oldest) _lost += n;
          await f.delete();
          continue;
        }
        _queue.add(_Batch(id, Uint8List.sublistView(bytes, 8, 8 + h), '')
          ..sealed = Uint8List.sublistView(bytes, 8 + h)
          ..count = n);
      } catch (_) {
        await f.delete().catchError((Object _) => f);
      }
    }
    _enforceCap();
  }

  Future<void> _wipeQueue() async {
    if (!await _queueDir.exists()) return;
    await for (final e in _queueDir.list()) {
      if (e is File) await e.delete();
    }
  }
}

List<int> _u32(int v) =>
    <int>[(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];

int _readU32(List<int> b, int at) =>
    (b[at] << 24) | (b[at + 1] << 16) | (b[at + 2] << 8) | b[at + 3];
