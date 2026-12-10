import 'dart:convert';

import 'wire.dart';

/// Property values accepted by the public API.
typedef Props = Map<String, Object?>;

/// Maps a property map to typed props, applying the client-side limits that
/// would otherwise make the server drop the whole record (spec/wire.md §3):
/// at most 200 props, keys ≤ 128 bytes, string/json values ≤ 8192 bytes.
/// Offending props are skipped, never truncated.
///
/// | Dart value | Wire |
/// |---|---|
/// | `null` | null |
/// | `bool` | true / false |
/// | `int`, `BigInt` that fits int64 | int64 (`BigInt` beyond int64: string) |
/// | `double` | float64 |
/// | `String`, `Uri` | string |
/// | `DateTime` | string, ISO 8601 in UTC |
/// | `Enum` | string, its `name` |
/// | `Duration` | int64, milliseconds |
/// | `List`, `Map`, `Set` | json (values JSON cannot hold become strings) |
///
/// Anything else is ignored.
List<Prop> toProps(Props? props) {
  final list = <Prop>[];
  if (props == null) return list;
  for (final e in props.entries) {
    if (list.length >= Limits.propsPerRecord) break;
    final key = e.key;
    if (utf8.encode(key).length > Limits.keyBytes) continue;
    final p = _typed(key, e.value);
    if (p == null) continue;
    if ((p.tag == Tag.string || p.tag == Tag.json) &&
        utf8.encode(p.value! as String).length > Limits.valueBytes) {
      continue;
    }
    list.add(p);
  }
  return list;
}

final BigInt _minInt64 = BigInt.parse('-9223372036854775808');
final BigInt _maxInt64 = BigInt.parse('9223372036854775807');

Prop? _typed(String k, Object? v) {
  if (v == null) return Prop(k, Tag.nul);
  if (v is bool) return Prop(k, v ? Tag.trueValue : Tag.falseValue);
  if (v is int) return Prop(k, Tag.int64, v);
  if (v is double) return Prop(k, Tag.float64, v);
  if (v is String) return Prop(k, Tag.string, v);
  if (v is BigInt) {
    return v >= _minInt64 && v <= _maxInt64
        ? Prop(k, Tag.int64, v.toInt())
        : Prop(k, Tag.string, v.toString());
  }
  if (v is DateTime) return Prop(k, Tag.string, v.toUtc().toIso8601String());
  if (v is Enum) return Prop(k, Tag.string, v.name);
  if (v is Uri) return Prop(k, Tag.string, v.toString());
  if (v is Duration) return Prop(k, Tag.int64, v.inMilliseconds);
  if (v is Iterable || v is Map) {
    try {
      return Prop(
        k,
        Tag.json,
        jsonEncode(v is Iterable && v is! List ? v.toList() : v,
            toEncodable: _encodable),
      );
    } catch (_) {
      return null;
    }
  }
  return null;
}

Object? _encodable(Object? v) {
  if (v is DateTime) return v.toUtc().toIso8601String();
  if (v is Enum) return v.name;
  if (v is Set) return v.toList();
  return v.toString();
}
