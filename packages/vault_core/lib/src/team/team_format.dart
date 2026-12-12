import 'dart:convert';
import 'dart:typed_data';

import '../crypto/vault_crypto.dart';
import '../format/format_error.dart';
import '../format/vault_header.dart';
import '../keys/recovery_key.dart';

/// What the team vault formats share (SPEC §11.2–§11.6): labels, JSON,
/// base64, fingerprints and the rules for names.
abstract final class TeamFormat {
  static const String label = 'devvault/team/v1';
  static const String identitySalt = '$label/identity';
  static const String identitySignInfo = '$label/identity-sign';
  static const String identityBoxInfo = '$label/identity-box';
  static const String joinRequestLabel = '$label/join-request\n';

  static const int keyBytes = 32;
  static const int signatureBytes = 64;

  /// Longest display name, in code points.
  static const int maxNameLength = 100;

  /// Compact JSON with sorted keys, as UTF-8. Only for writing: what is
  /// signed or hashed is always the bytes as carried.
  static Uint8List encodeJson(Map<String, Object?> json) =>
      VaultCrypto.utf8Bytes(jsonEncode(sortKeys(json)));

  /// Decodes [bytes] as a JSON object, or throws [VaultFormatException]
  /// naming [what].
  static Map<String, Object?> decodeJson(List<int> bytes, String what) {
    // utf8.decode would skip a byte order mark; other readers refuse it.
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      throw VaultFormatException('$what is not UTF-8 JSON');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw VaultFormatException('$what is not UTF-8 JSON');
    }
    if (decoded is! Map<String, Object?>) {
      throw VaultFormatException('$what must be a JSON object');
    }
    return decoded;
  }

  /// Standard base64 of exactly [length] bytes (any length when null).
  static Uint8List decodeBase64(Object? value, String what, {int? length}) {
    if (value is! String) {
      throw VaultFormatException('$what must be a string');
    }
    // base64.decode also takes the URL alphabet.
    if (!_standardBase64.hasMatch(value)) {
      throw VaultFormatException('$what is not base64');
    }
    final Uint8List bytes;
    try {
      bytes = base64.decode(value);
    } on FormatException {
      throw VaultFormatException('$what is not base64');
    }
    if (length != null && bytes.length != length) {
      bytes.fillRange(0, bytes.length, 0);
      throw VaultFormatException('$what must be $length bytes');
    }
    return bytes;
  }

  /// `<prefix><base64url, no padding>`.
  static String encodeText(String prefix, List<int> bytes) =>
      '$prefix${base64Url.encode(bytes).replaceAll('=', '')}';

  /// Reads what [encodeText] wrote, white space around it ignored. Throws
  /// [VaultFormatException] naming [what].
  static Uint8List decodeText(
    String text, {
    required String prefix,
    required int maxLength,
    required String what,
  }) {
    final trimmed = text.trim();
    if (trimmed.length > maxLength || !trimmed.startsWith(prefix)) {
      throw VaultFormatException('not $what');
    }
    final body = trimmed.substring(prefix.length);
    if (!_base64Url.hasMatch(body)) throw VaultFormatException('not $what');
    try {
      return base64Url.decode(base64Url.normalize(body));
    } on FormatException {
      throw VaultFormatException('not $what');
    }
  }

  static final RegExp _standardBase64 = RegExp(r'^[A-Za-z0-9+/]*={0,2}$');
  static final RegExp _base64Url = RegExp(r'^[A-Za-z0-9_-]+$');

  /// The 100-bit fingerprint people compare (SPEC §11.4): five groups of
  /// four characters. Always show all of it.
  static String fingerprint(String kind, List<int> bytes) {
    final hash = VaultCrypto.sha256([
      ...utf8.encode('$label/fingerprint|$kind\n'),
      ...bytes,
    ]);
    final text = RecoveryKey.encodeBase32(Uint8List.sublistView(hash, 0, 15))
        .substring(0, 20);
    return [for (var i = 0; i < 20; i += 4) text.substring(i, i + 4)].join('-');
  }

  /// Whether [name] can be a member's or a vault's name (SPEC §11.6).
  static bool isValidName(String name) {
    final runes = name.runes;
    return runes.isNotEmpty &&
        runes.length <= maxNameLength &&
        name.trim() == name &&
        !runes.any(_forbiddenInNames);
  }

  static bool _forbiddenInNames(int c) =>
      c <= 0x1F ||
      (c >= 0x7F && c <= 0x9F) ||
      (c >= 0x2028 && c <= 0x202E) ||
      (c >= 0x2066 && c <= 0x2069) ||
      (c >= 0xD800 && c <= 0xDFFF) ||
      c == 0xFEFF;
}
