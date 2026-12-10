// Shared LA1 vectors (spec/vectors/wire.json): the encoder must produce the
// vector bytes exactly, like the Web and KMP SDKs.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:izlek/src/props.dart';
import 'package:izlek/src/wire.dart';

import 'helpers/la1.dart';

Map<String, Object?> _vectors() {
  // `flutter test` runs with the package root as the working directory.
  final f = File('../spec/vectors/wire.json');
  return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
}

/// Vector props → the encoder's typed list.
List<Prop> _typed(List<Object?> list) => <Prop>[
      for (final p in list.cast<Map<String, Object?>>())
        switch (p['t']) {
          'null' => Prop(p['k']! as String, Tag.nul),
          'bool' => Prop(p['k']! as String,
              p['v'] == true ? Tag.trueValue : Tag.falseValue),
          'int' =>
            Prop(p['k']! as String, Tag.int64, int.parse(p['v']! as String)),
          'float' =>
            Prop(p['k']! as String, Tag.float64, _float(p['v']! as String)),
          'string' => Prop(p['k']! as String, Tag.string, p['v']),
          'json' => Prop(p['k']! as String, Tag.json, p['v']),
          _ => throw StateError('unknown type ${p['t']}'),
        },
    ];

double _float(String s) => switch (s) {
      'NaN' => double.nan,
      'Infinity' => double.infinity,
      '-Infinity' => double.negativeInfinity,
      _ => double.parse(s),
    };

List<int> _encode(Map<String, Object?> b) {
  final records = <int>[];
  for (final r in (b['records']! as List).cast<Map<String, Object?>>()) {
    records.addAll(encodeRecord(
      r['kind']! as int,
      fromHex(r['uuid']! as String),
      r['ts']! as int,
      r['name']! as String,
      _typed(r['props']! as List),
    ));
  }
  return encodeBatch(
    batchId: fromHex(b['batch_id']! as String),
    sentAt: b['sent_at']! as int,
    headerTail: encodeHeaderTail(
      sdk: b['sdk']! as String,
      anonId: b['anon_id']! as String,
      userId: b['user_id']! as String,
      sessionId: fromHex(b['session_id']! as String),
      context: _typed(b['context']! as List),
    ),
    records: records,
  );
}

void main() {
  final wire = _vectors();
  final valid = (wire['valid']! as List).cast<Map<String, Object?>>();

  test('wire.json valid[]: encoder output is byte-identical', () {
    expect(valid.length, greaterThanOrEqualTo(6));
    for (final v in valid) {
      expect(toHex(_encode((v['batch']! as Map).cast<String, Object?>())),
          v['hex'],
          reason: v['name']! as String);
    }
  });

  test('wire.json valid[]: the test decoder reads the vector bytes back', () {
    for (final v in valid) {
      final want = (v['batch']! as Map).cast<String, Object?>();
      final got = decodeBatch(fromHex(v['hex']! as String));
      expect(got.batchId, want['batch_id'], reason: v['name']! as String);
      expect(got.sentAt, want['sent_at']);
      expect(got.anonId, want['anon_id']);
      expect(got.records.length, (want['records']! as List).length);
    }
  });

  group('varint / zigzag edges', () {
    String enc(void Function(ByteWriter w) f) {
      final w = ByteWriter();
      f(w);
      return toHex(w.take());
    }

    test('u64 max is 10 bytes', () {
      expect(enc((w) => w.varint(-1)), 'ffffffffffffffffff01');
    });
    test('zigzag int64 extremes', () {
      expect(enc((w) => w.zigzag(0)), '00');
      expect(enc((w) => w.zigzag(-1)), '01');
      expect(enc((w) => w.zigzag(1)), '02');
      // int64 min → 2^64-1, int64 max → 2^64-2
      expect(
          enc((w) => w.zigzag(-9223372036854775808)), 'ffffffffffffffffff01');
      expect(enc((w) => w.zigzag(9223372036854775807)), 'feffffffffffffffff01');
    });
    test('NaN is canonical', () {
      expect(enc((w) => w.float64(double.nan)), '000000000000f87f');
    });
  });

  group('toProps', () {
    test('maps Dart values to wire tags', () {
      final p = toProps(<String, Object?>{
        'n': null,
        't': true,
        'f': false,
        'i': 42,
        'd': 1.5,
        's': 'x',
        'big': BigInt.parse('99999999999999999999'),
        'date': DateTime.utc(2026, 12, 10, 8, 30),
        'dur': const Duration(seconds: 2),
        'list': <Object>[1, 'a'],
        'map': <String, Object>{'a': 1},
        'skip': Object(),
      });
      final tags = {for (final x in p) x.key: (x.tag, x.value)};
      expect(tags['n'], (Tag.nul, null));
      expect(tags['t'], (Tag.trueValue, null));
      expect(tags['f'], (Tag.falseValue, null));
      expect(tags['i'], (Tag.int64, 42));
      expect(tags['d'], (Tag.float64, 1.5));
      expect(tags['s'], (Tag.string, 'x'));
      expect(tags['big'], (Tag.string, '99999999999999999999'));
      expect(tags['date'], (Tag.string, '2026-12-10T08:30:00.000Z'));
      expect(tags['dur'], (Tag.int64, 2000));
      expect(tags['list'], (Tag.json, '[1,"a"]'));
      expect(tags['map'], (Tag.json, '{"a":1}'));
      expect(tags.containsKey('skip'), isFalse);
    });

    test('drops props over the wire limits', () {
      final p = toProps(<String, Object?>{
        'k' * 129: 1,
        'long': 'x' * 8193,
        'ok': 'x' * 8192,
        for (var i = 0; i < 300; i++) 'p$i': i,
      });
      expect(p.length, 200);
      expect(p.any((x) => x.key == 'long'), isFalse);
      expect(p.any((x) => x.key.length == 129), isFalse);
      expect(p.first.key, 'ok');
    });
  });
}
