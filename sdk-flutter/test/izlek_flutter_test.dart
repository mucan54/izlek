// The Flutter facade: init, device context and lifecycle wiring.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:izlek/izlek.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'helpers/la1.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final batches = <DecodedBatch>[];

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('izlek_flutter');
    batches.clear();
    PackageInfo.setMockInitialValues(
      appName: 'demo',
      packageName: 'dev.izlek.demo',
      version: '2.3.4',
      buildNumber: '56',
      buildSignature: '',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => dir.path,
    );
  });

  tearDown(() async {
    await Izlek.shutdown();
    await dir.delete(recursive: true);
  });

  test('calls before init are ignored; init sends context and lifecycle',
      () async {
    Izlek.capture('too_early');
    await Izlek.init(
      token: 'pk_x',
      host: 'https://in.example.com',
      context: const <String, Object?>{'channel': 'beta'},
      httpClient: MockClient((req) async {
        batches.add(decodeBatch(req.bodyBytes));
        return http.Response('', 200);
      }),
    );
    Izlek.capture('hello', <String, Object?>{'n': 1});
    await Izlek.flush();

    final b = batches.single;
    expect(b.sdk, sdkName);
    expect(b.ctx('app_version'), '2.3.4');
    expect(b.ctx('app_build'), '56');
    expect(b.ctx('platform'), Platform.operatingSystem);
    expect(b.ctx('channel'), 'beta');
    expect(b.ctx('locale'), isA<String>());
    expect(b.records.map((r) => r.name),
        <String>['app_installed', 'app_opened', 'hello']);
    await Izlek.shutdown(); // waits for disk writes
    expect(File('${dir.path}/izlek/pk_x/state.json').existsSync(), isTrue);
  });

  test('going to the background seals and sends the open batch', () async {
    await Izlek.init(
      token: 'pk_x',
      host: 'https://in.example.com',
      httpClient: MockClient((req) async {
        batches.add(decodeBatch(req.bodyBytes));
        return http.Response('', 200);
      }),
    );
    await Izlek.flush();
    batches.clear();
    Izlek.capture('work');
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await Izlek.flush();
    expect(batches.expand((b) => b.records).map((r) => r.name),
        <String>['work', 'app_backgrounded']);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await Izlek.flush();
    final opened = batches.expand((b) => b.records).last;
    expect(opened.name, 'app_opened');
    expect(opened.prop('from_background'), true);
  });
}
