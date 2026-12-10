// Minimal LA1 decoder for the tests (strict enough to catch encoder bugs).

import 'dart:convert';
import 'dart:typed_data';

import 'package:izlek/src/wire.dart';

class DecodedProp {
  DecodedProp(this.key, this.tag, this.value);
  final String key;
  final int tag;
  final Object? value;
}

class DecodedRecord {
  DecodedRecord(this.kind, this.uuid, this.ts, this.name, this.props);
  final int kind;
  final String uuid;
  final int ts;
  final String name;
  final List<DecodedProp> props;

  Object? prop(String k) => props
      .lastWhere((p) => p.key == k, orElse: () => DecodedProp(k, -1, null))
      .value;
}

class DecodedBatch {
  DecodedBatch(this.batchId, this.sentAt, this.sdk, this.anonId, this.userId,
      this.sessionId, this.context, this.records);
  final String batchId;
  final int sentAt;
  final String sdk;
  final String anonId;
  final String userId;
  final String sessionId;
  final List<DecodedProp> context;
  final List<DecodedRecord> records;

  Object? ctx(String k) => context
      .lastWhere((p) => p.key == k, orElse: () => DecodedProp(k, -1, null))
      .value;
}

class _Reader {
  _Reader(this.b, [this.i = 0, int? end]) : end = end ?? b.length;
  final List<int> b;
  int i;
  final int end;

  int u8() {
    if (i >= end) throw const FormatException('eof');
    return b[i++];
  }

  int varint() {
    var v = 0;
    var shift = 0;
    for (var n = 0; n < 10; n++) {
      final c = u8();
      v |= (c & 0x7f) << shift;
      if (c & 0x80 == 0) return v;
      shift += 7;
    }
    throw const FormatException('varint too long');
  }

  List<int> take(int n) {
    if (i + n > end) throw const FormatException('eof');
    final r = b.sublist(i, i + n);
    i += n;
    return r;
  }

  String str() => utf8.decode(take(varint()));

  double f64() => ByteData.sublistView(Uint8List.fromList(take(8)))
      .getFloat64(0, Endian.little);

  List<DecodedProp> props() {
    final n = varint();
    return List<DecodedProp>.generate(n, (_) {
      final k = str();
      final t = u8();
      final Object? v = switch (t) {
        Tag.nul => null,
        Tag.falseValue => false,
        Tag.trueValue => true,
        Tag.int64 => () {
            final z = varint();
            return (z >>> 1) ^ -(z & 1);
          }(),
        Tag.float64 => f64(),
        Tag.string || Tag.json => str(),
        _ => throw FormatException('tag $t'),
      };
      return DecodedProp(k, t, v);
    });
  }
}

DecodedBatch decodeBatch(List<int> bytes) {
  final r = _Reader(bytes);
  if (toHex(r.take(4)) != '4c413100') throw const FormatException('magic');
  final hl = r.varint();
  final h = _Reader(bytes, r.i, r.i + hl);
  r.i += hl;
  final batchId = toHex(h.take(16));
  final sentAt = h.varint();
  final sdk = h.str();
  final anon = h.str();
  final user = h.str();
  final session = toHex(h.take(16));
  final context = h.props();
  final records = <DecodedRecord>[];
  while (r.i < bytes.length) {
    final len = r.varint();
    final x = _Reader(bytes, r.i, r.i + len);
    r.i += len;
    records.add(DecodedRecord(
        x.u8(), toHex(x.take(16)), x.varint(), x.str(), x.props()));
  }
  return DecodedBatch(
      batchId, sentAt, sdk, anon, user, session, context, records);
}
