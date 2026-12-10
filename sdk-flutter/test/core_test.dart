// Queue, delivery, identity and lifecycle of IzlekCore against a fake server.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:izlek/src/core.dart';
import 'package:izlek/src/wire.dart';

import 'helpers/la1.dart';

class _Server {
  final List<DecodedBatch> batches = <DecodedBatch>[];
  final List<http.Request> requests = <http.Request>[];

  /// Next statuses to answer with; 200 once empty.
  final List<int> script = <int>[];
  Map<String, String> headers = const <String, String>{};

  late final MockClient client = MockClient((req) async {
    requests.add(req);
    final status = script.isEmpty ? 200 : script.removeAt(0);
    List<int> body = req.bodyBytes;
    if (req.headers['content-encoding'] == 'gzip') body = gzip.decode(body);
    if (status == 200) batches.add(decodeBatch(body));
    return http.Response('', status, headers: headers);
  });

  List<String> get events => <String>[
        for (final b in batches)
          for (final r in b.records)
            r.kind == Kind.event ? r.name : '#${r.kind}',
      ];
}

void main() {
  late Directory dir;
  late _Server server;
  var now = 1795046400000;

  IzlekCore make({
    Map<String, Object?> context = const <String, Object?>{
      'platform': 'test',
      'app_version': '1.0.0',
      'app_build': '1',
    },
    bool lifecycle = false,
    int flushAt = 20,
  }) =>
      IzlekCore(
        config: IzlekConfig(
          token: 'pk_test',
          host: 'https://in.example.com/',
          flushAt: flushAt,
          flushInterval: const Duration(hours: 1),
          captureLifecycle: lifecycle,
        ),
        directory: dir,
        context: context,
        httpClient: server.client,
        clock: () => now,
      );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('izlek_test');
    server = _Server();
    now = 1795046400000;
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('sends a batch with header identity, context and auth', () async {
    final c = make();
    c.capture('file_sent', <String, Object?>{'bytes': 1024, 'pro': false});
    await c.flush();

    expect(
        server.requests.single.url.toString(), 'https://in.example.com/v1/e');
    expect(server.requests.single.headers['authorization'], 'Bearer pk_test');
    final b = server.batches.single;
    expect(b.sdk, sdkName);
    expect(b.anonId, c.identity.anonId);
    expect(b.userId, '');
    expect(b.sessionId, c.identity.sessionId);
    expect(b.sentAt, now);
    expect(b.ctx('platform'), 'test');
    expect(b.records.single.name, 'file_sent');
    expect(b.records.single.prop('bytes'), 1024);
    expect(b.records.single.prop('pro'), false);
    expect(c.queuedBatches, 0);
    await c.close();
  });

  test('flushAt seals and sends without an explicit flush', () async {
    final c = make(flushAt: 3);
    await c.start();
    for (var i = 0; i < 3; i++) {
      c.capture('e$i');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.events, <String>['e0', 'e1', 'e2']);
    await c.close();
  });

  test(
      'identify closes the anonymous batch; same id again only sets person props',
      () async {
    final c = make();
    c.capture('before');
    c.identify('user-1', <String, Object?>{'plan': 'pro'});
    c.capture('after');
    c.identify('user-1', <String, Object?>{'plan': 'free'});
    c.identify('user-1');
    await c.flush();

    expect(server.batches.length, 2);
    expect(server.batches[0].userId, '');
    expect(server.batches[0].records.map((r) => r.name), <String>['before']);
    final second = server.batches[1];
    expect(second.userId, 'user-1');
    expect(second.records.map((r) => r.kind),
        <int>[Kind.identify, Kind.event, Kind.setPerson]);
    expect(second.records[0].prop('user_id'), 'user-1');
    expect(second.records[0].prop('plan'), 'pro');
    expect(second.records[2].prop('plan'), 'free');
    await c.close();
  });

  test('reset sends under the old identity, then starts a new anon id',
      () async {
    final c = make();
    c.identify('user-1');
    await c.start();
    final oldAnon = c.identity.anonId;
    c.reset();
    c.capture('later');
    await c.flush();

    expect(server.batches[0].userId, 'user-1');
    expect(server.batches[0].records.last.kind, Kind.reset);
    expect(server.batches[1].userId, '');
    expect(server.batches[1].anonId, isNot(oldAnon));
    expect(server.batches[1].records.single.name, 'later');
    await c.close();
  });

  test('super props and screen', () async {
    final c = make();
    c.register(<String, Object?>{'tier': 'free', 'x': 1});
    c.unregister('x');
    c.screen('Home', <String, Object?>{'tier': 'override'});
    await c.flush();
    final r = server.batches.single.records.single;
    expect(r.name, 'screen');
    expect(r.prop('screen'), 'Home');
    expect(r.prop('tier'), 'override');
    expect(r.prop('x'), isNull);
    await c.close();
  });

  test('session rolls over after 30 minutes of inactivity', () async {
    final c = make();
    c.capture('a');
    await c.start();
    final s1 = c.identity.sessionId;
    now += IzlekCore.sessionTimeoutMs + 1;
    c.capture('b');
    await c.flush();
    expect(c.identity.sessionId, isNot(s1));
    expect(server.batches.map((b) => b.sessionId).toSet().length, 2);
    await c.close();
  });

  test('a failed batch survives a restart and is resent with the same batch_id',
      () async {
    server.script.add(500);
    final c1 = make();
    c1.capture('kept');
    await c1.flush();
    expect(server.batches, isEmpty);
    final sentId = decodeBatch(server.requests.single.bodyBytes).batchId;
    await c1.close();

    now += 60000;
    final c2 = make();
    await c2.flush();
    expect(server.events, <String>['kept']);
    expect(server.batches.single.batchId, sentId);
    expect(server.batches.single.sentAt, now);
    await c2.close();
  });

  test('400 drops the batch and reports it as dropped_count', () async {
    server.script.add(400);
    final c = make();
    c.capture('bad');
    await c.flush();
    c.capture('next');
    await c.flush();
    expect(server.events, <String>['next']);
    expect(server.batches.single.ctx('dropped_count'), 1);
    await c.close();
  });

  test('401 drops the batch and blocks sending for an hour, across restarts',
      () async {
    server.script.add(401);
    final c1 = make();
    c1.capture('a');
    await c1.flush();
    c1.capture('b');
    await c1.flush();
    expect(server.requests.length, 1);
    await c1.close();

    final c2 = make();
    await c2.flush();
    expect(server.requests.length, 1);
    now += 60 * 60 * 1000 + 1;
    await c2.flush();
    expect(server.events, <String>['b']);
    await c2.close();
  });

  test('413 splits the batch in two with fresh ids', () async {
    server.script.add(413);
    final c = make();
    for (var i = 0; i < 4; i++) {
      c.capture('e$i');
    }
    await c.flush();
    expect(server.batches.length, 2);
    expect(server.events, <String>['e0', 'e1', 'e2', 'e3']);
    final firstId = decodeBatch(server.requests.first.bodyBytes).batchId;
    expect(server.batches.map((b) => b.batchId), isNot(contains(firstId)));
    await c.close();
  });

  test('429 waits for Retry-After before the next attempt', () async {
    server.script.add(429);
    server.headers = <String, String>{'retry-after': '7'};
    final c = make();
    c.capture('a');
    await c.flush();
    expect(server.batches, isEmpty);
    now += 6000;
    await c.flush();
    expect(server.requests.length, 1);
    now += 1001;
    await c.flush();
    expect(server.events, <String>['a']);
    await c.close();
  });

  test('large bodies are gzipped', () async {
    final c = make();
    c.capture('big', <String, Object?>{'s': 'x' * 4000});
    await c.flush();
    expect(server.requests.single.headers['content-encoding'], 'gzip');
    expect(server.batches.single.records.single.prop('s'), 'x' * 4000);
    await c.close();
  });

  test('opt out wipes the queue and is kept across restarts', () async {
    server.script.add(500);
    final c1 = make();
    c1.capture('a');
    await c1.flush();
    c1.optOut();
    c1.capture('b');
    await c1.close();

    final c2 = make();
    c2.capture('c');
    await c2.flush();
    expect(server.requests.length, 1);
    expect(c2.isOptedOut, isTrue);
    c2.optIn();
    c2.capture('d');
    await c2.flush();
    expect(server.events, <String>['d']);
    await c2.close();
  });

  test('lifecycle: installed, opened, backgrounded, opened again, updated',
      () async {
    final c1 = make(lifecycle: true);
    await c1.start();
    c1.setForeground(false);
    c1.setForeground(true);
    await c1.flush();
    expect(server.events, <String>[
      'app_installed',
      'app_opened',
      'app_backgrounded',
      'app_opened'
    ]);
    final opened = server.batches
        .expand((b) => b.records)
        .where((r) => r.name == 'app_opened')
        .map((r) => r.prop('from_background'));
    expect(opened, <Object?>[false, true]);
    await c1.close();

    server.batches.clear();
    final c2 = make(lifecycle: true, context: const <String, Object?>{
      'platform': 'test',
      'app_version': '1.1.0',
      'app_build': '2',
    });
    await c2.flush();
    expect(server.events, <String>['app_updated', 'app_opened']);
    final updated = server.batches.first.records.first;
    expect(updated.prop('previous_version'), '1.0.0');
    expect(updated.prop('previous_build'), '1');
    await c2.close();
  });

  test('anon id and super props persist across restarts', () async {
    final c1 = make();
    c1.register(<String, Object?>{'tier': 'pro'});
    await c1.flush();
    final anon = c1.identity.anonId;
    await c1.close();

    final c2 = make();
    c2.capture('x');
    await c2.flush();
    expect(server.batches.single.anonId, anon);
    expect(server.batches.single.records.single.prop('tier'), 'pro');
    await c2.close();
  });

  test('public methods never throw, even with junk input', () async {
    final c = make();
    c.capture('');
    c.identify('');
    c.identify('u' * 201);
    c.capture('n' * 129);
    c.capture('ok', <String, Object?>{'bad': Object()});
    await c.flush();
    expect(server.events, <String>['ok']);
    await c.close();
  });
}
