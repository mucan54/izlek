/// Izlek Flutter SDK: event capture, identity, on-disk queue and delivery
/// over the LA1 wire format (spec/wire.md).
///
/// ```dart
/// await Izlek.init(token: 'pk_…', host: 'https://in.example.com');
/// Izlek.capture('file_sent', {'bytes': 1024, 'files': 1});
/// Izlek.identify('user-17', {'plan': 'pro'});
/// ```
///
/// Runs on Android, iOS, macOS, Windows and Linux (it needs `dart:io`; the
/// web is served by the Web SDK). No public method throws.
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'src/core.dart';
import 'src/props.dart';

export 'src/core.dart' show IzlekConfig, IzlekCore, IzlekIdentity, sdkName;
export 'src/props.dart' show Props;

/// The app-wide client. Every call before [init] has completed is kept and
/// applied once it has; calls without any [init] are ignored.
abstract final class Izlek {
  static IzlekCore? _core;
  static _Lifecycle? _lifecycle;
  static Future<void>? _starting;

  /// The running client, or null before [init].
  static IzlekCore? get core => _core;

  /// Starts the client. Call once, after `WidgetsFlutterBinding
  /// .ensureInitialized()`. Later calls return the first call's future.
  ///
  /// [context] adds static fields to every batch header, over the automatic
  /// ones (`platform`, `os`, `os_version`, `device_model`, `device_type`,
  /// `app_version`, `app_build`, `locale`).
  static Future<void> init({
    required String token,
    required String host,
    int flushAt = 20,
    Duration flushInterval = const Duration(seconds: 30),
    int maxQueueBytes = 5 * 1024 * 1024,
    bool captureLifecycle = true,
    bool gzip = true,
    Props context = const <String, Object?>{},
    http.Client? httpClient,
  }) {
    return _starting ??= () async {
      try {
        if (token.isEmpty || host.isEmpty) return;
        final base = await getApplicationSupportDirectory();
        final dir = Directory('${base.path}/izlek/$token');
        final state = WidgetsBinding.instance.lifecycleState;
        final core = IzlekCore(
          config: IzlekConfig(
            token: token,
            host: host,
            flushAt: flushAt,
            flushInterval: flushInterval,
            maxQueueBytes: maxQueueBytes,
            captureLifecycle: captureLifecycle,
            gzip: gzip,
          ),
          directory: dir,
          context: <String, Object?>{...await deviceContext(), ...context},
          httpClient: httpClient,
          foreground: state == null || state == AppLifecycleState.resumed,
        );
        _core = core;
        _lifecycle = _Lifecycle(core)..attach();
        await core.start();
      } catch (e) {
        debugPrint('izlek: init failed: $e');
      }
    }();
  }

  /// Records an event. [props] are merged over the super props.
  static void capture(String event, [Props? props]) =>
      _core?.capture(event, props);

  /// Records a `screen` event (see also [IzlekNavigatorObserver]).
  static void screen(String name, [Props? props]) => _core?.screen(name, props);

  /// Links this install to [userId]; again with the same id only sends
  /// [personProps].
  static void identify(String userId, [Props? personProps]) =>
      _core?.identify(userId, personProps);

  static void setPersonProps(Props props) => _core?.setPersonProps(props);

  /// Super props: merged into every event, kept across launches.
  static void register(Props props) => _core?.register(props);

  static void unregister(String key) => _core?.unregister(key);

  /// Log out: new anonymous id, no user id, new session.
  static void reset() => _core?.reset();

  /// Stops collection and deletes the queue; kept across launches.
  static void optOut() => _core?.optOut();

  static void optIn() => _core?.optIn();

  /// Sends everything queued now.
  static Future<void> flush() => _core?.flush() ?? Future<void>.value();

  /// Current identity, or null before [init].
  static IzlekIdentity? get identity => _core?.identity;

  /// Stops the client (tests, account switches). [init] may be called again.
  static Future<void> shutdown() async {
    _lifecycle?.detach();
    _lifecycle = null;
    final core = _core;
    _core = null;
    _starting = null;
    await core?.close();
  }

  /// The automatic batch context for this device.
  static Future<Props> deviceContext() async {
    final m = <String, Object?>{};
    try {
      m['locale'] = PlatformDispatcher.instance.locale.toLanguageTag();
    } catch (_) {}
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.isNotEmpty) m['app_version'] = info.version;
      if (info.buildNumber.isNotEmpty) m['app_build'] = info.buildNumber;
    } catch (_) {}
    try {
      final d = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await d.androidInfo;
        m['platform'] = 'android';
        m['os'] = 'Android';
        m['os_version'] = a.version.release;
        m['device_model'] = '${a.manufacturer} ${a.model}'.trim();
        m['device_type'] = _shortestSideDp() >= 600 ? 'tablet' : 'phone';
      } else if (Platform.isIOS) {
        final i = await d.iosInfo;
        m['platform'] = 'ios';
        m['os'] = i.systemName;
        m['os_version'] = i.systemVersion;
        m['device_model'] = i.utsname.machine;
        m['device_type'] =
            i.model.toLowerCase().contains('ipad') ? 'tablet' : 'phone';
      } else if (Platform.isMacOS) {
        final i = await d.macOsInfo;
        m['platform'] = 'macos';
        m['os'] = 'macOS';
        m['os_version'] =
            '${i.majorVersion}.${i.minorVersion}.${i.patchVersion}';
        m['device_model'] = i.model;
        m['device_type'] = 'desktop';
      } else if (Platform.isWindows) {
        final i = await d.windowsInfo;
        m['platform'] = 'windows';
        m['os'] = 'Windows';
        m['os_version'] = i.displayVersion.isNotEmpty
            ? '${i.displayVersion} (${i.buildNumber})'
            : '${i.buildNumber}';
        m['device_type'] = 'desktop';
      } else if (Platform.isLinux) {
        final i = await d.linuxInfo;
        m['platform'] = 'linux';
        m['os'] = 'Linux';
        if (i.versionId != null) m['os_version'] = '${i.name} ${i.versionId}';
        m['device_type'] = 'desktop';
      }
    } catch (_) {
      m['platform'] ??= Platform.operatingSystem;
    }
    return m;
  }

  static double _shortestSideDp() {
    try {
      final v = PlatformDispatcher.instance.views.first;
      final s = v.physicalSize / v.devicePixelRatio;
      return s.shortestSide;
    } catch (_) {
      return 0;
    }
  }
}

/// Feeds app foreground/background changes to the client.
class _Lifecycle {
  _Lifecycle(this._core);

  final IzlekCore _core;
  AppLifecycleListener? _listener;

  void attach() {
    _listener = AppLifecycleListener(
      onResume: () => _core.setForeground(true),
      onHide: () => _core.setForeground(false),
    );
  }

  void detach() {
    _listener?.dispose();
    _listener = null;
  }
}

/// Records a `screen` event for each named route that is pushed or
/// returned to. Add it to `MaterialApp.navigatorObservers`; for GoRouter,
/// to `GoRouter(observers: …)`.
class IzlekNavigatorObserver extends NavigatorObserver {
  IzlekNavigatorObserver({this.nameOf});

  /// Screen name for a route; null skips it. Defaults to the route's name.
  final String? Function(Route<dynamic> route)? nameOf;

  void _record(Route<dynamic>? route) {
    if (route is! PageRoute) return;
    final name = (nameOf ?? (r) => r.settings.name)(route);
    if (name != null && name.isNotEmpty) Izlek.screen(name);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _record(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _record(newRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _record(previousRoute);
}
