import 'dart:math';
import 'dart:typed_data';

import 'wire.dart';

/// UUIDv7 generator (RFC 9562): 48-bit unix ms, then random bits. Batch,
/// record, session and anonymous ids all use it, so stored batches sort
/// oldest first by id.
class Ids {
  Ids([Random? random]) : _random = random ?? Random.secure();

  final Random _random;

  Uint8List uuid7(int nowMs) {
    final b = Uint8List(16);
    for (var i = 6; i < 16; i++) {
      b[i] = _random.nextInt(256);
    }
    var t = nowMs;
    for (var i = 5; i >= 0; i--) {
      b[i] = t & 0xff;
      t = t >>> 8;
    }
    b[6] = (b[6] & 0x0f) | 0x70;
    b[8] = (b[8] & 0x3f) | 0x80;
    return b;
  }

  /// A UUIDv7 in its text form, used for `anon_id`.
  String uuid7String(int nowMs) => format(uuid7(nowMs));

  static String format(List<int> b) {
    final h = toHex(b);
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }

  /// The unix ms a UUIDv7 was minted at.
  static int timeOf(List<int> uuid) {
    var t = 0;
    for (var i = 0; i < 6; i++) {
      t = (t << 8) | uuid[i];
    }
    return t;
  }
}
