import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

extension on IdentityKeys {
  /// [payload] behind a valid join request signature.
  List<int> signedWith(List<int> payload) => [
    ...sign('devvault/team/v1/join-request\n', payload),
    ...payload,
  ];
}

void main() {
  late VaultCrypto crypto;
  setUpAll(() async => crypto = await VaultCrypto.init());

  String seedOf(IdentityKeys identity) =>
      identity.toStored()['seed']! as String;

  group('identity', () {
    test('the same seed gives the same keys; another gives others', () {
      final a = IdentityKeys.generate(crypto);
      final again = IdentityKeys.fromStored(crypto, a.toStored());
      expect(again.publicKeys, a.publicKeys);
      expect(again.publicKeys.hashCode, a.publicKeys.hashCode);
      expect(seedOf(again), seedOf(a));

      final b = IdentityKeys.generate(crypto);
      expect(b.publicKeys, isNot(a.publicKeys));
      expect(a.publicKeys.signPublic, isNot(a.publicKeys.boxPublic));
    });

    test('the printed form reads back, and a typo is caught', () {
      final a = IdentityKeys.generate(crypto);
      final text = a.toPrinted();
      expect(
        IdentityKeys.fromPrinted(crypto, text.toLowerCase()).publicKeys,
        a.publicKeys,
      );
      final typo = (text[0] == '2' ? '3' : '2') + text.substring(1);
      expect(
        () => IdentityKeys.fromPrinted(crypto, typo),
        throwsA(isA<RecoveryKeyFormatException>()),
      );
    });

    test('a malformed stored identity is refused', () {
      for (final bad in <Object?>[
        null,
        'seed',
        <String, Object?>{},
        {'seed': 7},
        {'seed': '***'},
        {'seed': '${'_' * 43}='},
        {'seed': base64.encode(Uint8List(31))},
        {'seed': base64.encode(Uint8List(33))},
      ]) {
        expect(
          () => IdentityKeys.fromStored(crypto, bad),
          throwsA(isA<VaultFormatException>()),
          reason: '$bad',
        );
      }
      expect(
        () => IdentityKeys.fromSeed(crypto, crypto.keyFromBytes(Uint8List(16))),
        throwsA(isA<VaultFormatException>()),
      );
    });

    test('nothing secret in toString or errors', () {
      final a = IdentityKeys.generate(crypto);
      final seed = seedOf(a);
      expect('$a', 'IdentityKeys(${a.publicKeys.fingerprint})');
      expect('$a', isNot(contains(seed)));
      try {
        IdentityKeys.fromStored(crypto, {'seed': '$seed$seed'});
        fail('accepted');
      } on VaultFormatException catch (e) {
        expect('$e', isNot(contains(seed)));
      }
    });

    test('a disposed identity can not be used', () {
      final a = IdentityKeys.generate(crypto)..dispose();
      expect(() => a.sign('label', [1]), throwsStateError);
      expect(a.toStored, throwsStateError);
      expect(a.toPrinted, throwsStateError);
      a.dispose(); // twice is fine
    });

    test('a signature holds for its key, label and bytes only', () {
      final a = IdentityKeys.generate(crypto);
      final b = IdentityKeys.generate(crypto);
      final signature = a.sign('one\n', [1, 2, 3]);
      bool check(
        MemberKeys by,
        String label,
        List<int> bytes, [
        Uint8List? s,
      ]) => crypto.verify(
        message: Uint8List.fromList([...utf8.encode(label), ...bytes]),
        signature: s ?? signature,
        publicKey: by.signPublic,
      );
      expect(check(a.publicKeys, 'one\n', [1, 2, 3]), isTrue);
      expect(check(b.publicKeys, 'one\n', [1, 2, 3]), isFalse);
      expect(check(a.publicKeys, 'two\n', [1, 2, 3]), isFalse);
      expect(check(a.publicKeys, 'one\n', [1, 2, 4]), isFalse);
      expect(check(a.publicKeys, 'one\n', [1, 2, 3], Uint8List(64)), isFalse);
      expect(check(a.publicKeys, 'one\n', [1, 2, 3], Uint8List(63)), isFalse);
    });
  });

  group('fingerprint', () {
    test('is 20 characters and covers both keys', () {
      final a = IdentityKeys.generate(crypto).publicKeys;
      final b = IdentityKeys.generate(crypto).publicKeys;
      expect(
        a.fingerprint,
        matches(RegExp(r'^([0-9A-HJKMNP-TV-Z]{4}-){4}[0-9A-HJKMNP-TV-Z]{4}$')),
      );
      final otherBox = MemberKeys(
        signPublic: a.signPublic,
        boxPublic: b.boxPublic,
      );
      final otherSign = MemberKeys(
        signPublic: b.signPublic,
        boxPublic: a.boxPublic,
      );
      expect(
        {a, b, otherBox, otherSign}.map((k) => k.fingerprint).toSet(),
        hasLength(4),
      );
    });

    test('public keys are 32 bytes', () {
      expect(
        () => MemberKeys(signPublic: Uint8List(32), boxPublic: Uint8List(31)),
        throwsA(isA<VaultFormatException>()),
      );
    });
  });

  group('join request', () {
    late IdentityKeys ana;
    setUp(() => ana = IdentityKeys.generate(crypto));

    /// The signature and payload inside [text].
    Uint8List open(String text) => base64Url.decode(
      base64Url.normalize(text.substring(JoinRequest.prefix.length)),
    );
    String close(List<int> bytes) =>
        '${JoinRequest.prefix}${base64Url.encode(bytes).replaceAll('=', '')}';
    Matcher refused = throwsA(isA<InvalidJoinRequest>());

    test('reads back, white space around it ignored', () {
      final text = JoinRequest.create(ana, 'Ana Díaz').text;
      expect(text, startsWith('devvault-join:1:'));
      final read = JoinRequest.parse(crypto, '\n $text \n');
      expect(read.name, 'Ana Díaz');
      expect(read.keys, ana.publicKeys);
      expect(read.text, text);
      expect(text, isNot(contains(seedOf(ana))));
    });

    test('a swapped name or key is refused', () {
      final bytes = open(JoinRequest.create(ana, 'Ana').text);
      final signature = bytes.sublist(0, 64);
      final payload = jsonDecode(utf8.decode(bytes.sublist(64))) as Map;
      final mallory = IdentityKeys.generate(crypto).publicKeys;
      for (final (field, value) in [
        ('name', 'Eve'),
        ('box_public', base64.encode(mallory.boxPublic)),
        ('sign_public', base64.encode(mallory.signPublic)),
      ]) {
        final changed = utf8.encode(jsonEncode({...payload, field: value}));
        expect(
          () => JoinRequest.parse(crypto, close([...signature, ...changed])),
          refused,
          reason: field,
        );
      }
    });

    test('every flipped byte is refused', () {
      final bytes = open(JoinRequest.create(ana, 'Ana').text);
      for (var i = 0; i < bytes.length; i++) {
        final copy = Uint8List.fromList(bytes)..[i] ^= 0x01;
        expect(
          () => JoinRequest.parse(crypto, close(copy)),
          refused,
          reason: 'byte $i',
        );
      }
    });

    test('a signature made for something else is refused', () {
      final bytes = open(JoinRequest.create(ana, 'Ana').text);
      final payload = bytes.sublist(64);
      final other = ana.sign('devvault/team/v1/member-list\n', payload);
      expect(
        () => JoinRequest.parse(crypto, close([...other, ...payload])),
        refused,
      );
    });

    test('malformed text is refused', () {
      final text = JoinRequest.create(ana, 'Ana').text;
      for (final bad in [
        '',
        'hello',
        JoinRequest.prefix,
        text.replaceFirst(':1:', ':2:'),
        text.replaceFirst('devvault-join', 'devvault-pair'),
        '$text=',
        '$text!',
        text.substring(0, 60),
        close(Uint8List(64)),
        close([...Uint8List(64), ...utf8.encode('[]')]),
        close([...Uint8List(64), 0xFF, 0xFE]),
        close(ana.signedWith([0xEF, 0xBB, 0xBF, ...open(text).sublist(64)])),
        '${JoinRequest.prefix}${'A' * JoinRequest.maxLength}',
      ]) {
        expect(() => JoinRequest.parse(crypto, bad), refused, reason: bad);
      }
    });

    test('a signed request with a bad name is refused', () {
      final payload = utf8.encode(
        jsonEncode({...ana.publicKeys.toJson(), 'name': 'Ana\u202Eevil'}),
      );
      final signature = ana.sign('devvault/team/v1/join-request\n', payload);
      expect(
        () => JoinRequest.parse(crypto, close([...signature, ...payload])),
        refused,
      );
    });

    test('names that can not be used', () {
      for (final bad in [
        '',
        ' ',
        ' Ana',
        'Ana ',
        'A\nB',
        'A\u0085B',
        'A\u2028B',
        'A\u2066B',
        'A\uFEFFB',
        'A\uD800',
        'x' * 101,
      ]) {
        expect(
          () => JoinRequest.create(ana, bad),
          throwsA(isA<VaultFormatException>()),
          reason: jsonEncode(bad),
        );
      }
      // Counted in code points, not UTF-16 units.
      final long = '\u{1F511}' * 100;
      final text = JoinRequest.create(ana, long).text;
      expect(JoinRequest.parse(crypto, text).name, long);
    });
  });
}
