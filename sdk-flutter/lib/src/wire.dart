// LA1 wire primitives and batch encoder (spec/wire.md).
//
// Byte-for-byte compatible with the Web and KMP SDKs: the shared vectors in
// spec/vectors/wire.json are the reference (test/wire_vectors_test.dart).

import 'dart:convert';
import 'dart:typed_data';

/// Prop tags of spec/wire.md §2.
abstract final class Tag {
  static const int nul = 0;
  static const int falseValue = 1;
  static const int trueValue = 2;
  static const int int64 = 3;
  static const int float64 = 4;
  static const int string = 5;
  static const int json = 6;
}

/// Record kinds of spec/wire.md §2.
abstract final class Kind {
  static const int event = 0;
  static const int identify = 1;
  static const int setPerson = 2;
  static const int reset = 3;
}

/// One typed property. [value] is an `int` for [Tag.int64], a `double` for
/// [Tag.float64], a `String` for [Tag.string] / [Tag.json], unused otherwise.
class Prop {
  const Prop(this.key, this.tag, [this.value]);

  final String key;
  final int tag;
  final Object? value;
}

/// The wire's limits that make the server drop a property or a record
/// (spec/wire.md §3).
abstract final class Limits {
  static const int propsPerRecord = 200;
  static const int keyBytes = 128;
  static const int valueBytes = 8192;
  static const int nameBytes = 128;
  static const int idBytes = 200;
  static const int recordBytes = 65536;
  static const int recordsPerBatch = 500;
}

/// A growable byte buffer with the LA1 primitives.
class ByteWriter {
  final BytesBuilder _b = BytesBuilder(copy: false);

  int get length => _b.length;

  void byte(int v) => _b.addByte(v & 0xff);

  void bytes(List<int> v) => _b.add(v);

  /// Unsigned LEB128, shortest form. A negative Dart `int` is read as its
  /// unsigned 64-bit pattern, so the full u64 range is covered.
  void varint(int v) {
    while (v & ~0x7f != 0) {
      _b.addByte((v & 0x7f) | 0x80);
      v = v >>> 7;
    }
    _b.addByte(v);
  }

  /// Zigzag-encoded int64 as a varint.
  void zigzag(int v) => varint((v << 1) ^ (v >> 63));

  /// `varint(len)` + UTF-8 bytes.
  void string(String s) {
    final b = utf8.encode(s);
    varint(b.length);
    _b.add(b);
  }

  /// IEEE-754 double, little-endian; NaN is always the canonical quiet NaN.
  void float64(double v) {
    if (v.isNaN) {
      _b.add(const <int>[0, 0, 0, 0, 0, 0, 0xf8, 0x7f]);
      return;
    }
    final d = ByteData(8)..setFloat64(0, v, Endian.little);
    _b.add(d.buffer.asUint8List());
  }

  /// PropList := varint(count) (key tag value){count}
  void propList(List<Prop> props) {
    varint(props.length);
    for (final p in props) {
      string(p.key);
      byte(p.tag);
      switch (p.tag) {
        case Tag.int64:
          zigzag(p.value! as int);
        case Tag.float64:
          float64(p.value! as double);
        case Tag.string:
        case Tag.json:
          string(p.value! as String);
      }
    }
  }

  Uint8List take() => _b.takeBytes();
}

/// `varint(len)` + body.
Uint8List frame(List<int> body) {
  final w = ByteWriter()
    ..varint(body.length)
    ..bytes(body);
  return w.take();
}

/// A framed Record (length prefix included).
Uint8List encodeRecord(
  int kind,
  List<int> uuid,
  int ts,
  String name,
  List<Prop> props,
) {
  final w = ByteWriter()
    ..byte(kind)
    ..bytes(uuid)
    ..varint(ts)
    ..string(name)
    ..propList(props);
  return frame(w.take());
}

/// The identity part of a HeaderBody: everything after `batch_id` and
/// `sent_at`. Fixed when a batch is opened; `sent_at` is stamped per send.
Uint8List encodeHeaderTail({
  required String sdk,
  required String anonId,
  required String userId,
  required List<int> sessionId,
  required List<Prop> context,
}) {
  final w = ByteWriter()
    ..string(sdk)
    ..string(anonId)
    ..string(userId)
    ..bytes(sessionId)
    ..propList(context);
  return w.take();
}

const List<int> _magic = <int>[0x4c, 0x41, 0x31, 0x00]; // "LA1\0"

/// Batch := "LA1\0" Header Record*
Uint8List encodeBatch({
  required List<int> batchId,
  required int sentAt,
  required List<int> headerTail,
  required List<int> records,
}) {
  final h = ByteWriter()
    ..bytes(batchId)
    ..varint(sentAt)
    ..bytes(headerTail);
  final w = ByteWriter()
    ..bytes(_magic)
    ..bytes(frame(h.take()))
    ..bytes(records);
  return w.take();
}

/// Byte offset just after the first [count] framed records of [records].
int skipRecords(List<int> records, int count) {
  var i = 0;
  for (var n = 0; n < count && i < records.length; n++) {
    var len = 0;
    var shift = 0;
    int c;
    do {
      c = records[i++];
      len |= (c & 0x7f) << shift;
      shift += 7;
    } while (c & 0x80 != 0);
    i += len;
  }
  return i;
}

/// Lower-case hex.
String toHex(List<int> b) {
  final s = StringBuffer();
  for (final x in b) {
    s.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return s.toString();
}

/// Inverse of [toHex]; input length must be even.
Uint8List fromHex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}
