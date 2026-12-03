import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

class CipherEnvelope {
  const CipherEnvelope({
    required this.nonce,
    required this.ciphertext,
    required this.mac,
  });

  final String nonce;
  final String ciphertext;
  final String mac;

  Map<String, Object?> toJson() => <String, Object?>{
    'nonce': nonce,
    'ciphertext': ciphertext,
    'mac': mac,
  };

  factory CipherEnvelope.fromJson(Map<Object?, Object?> json) => CipherEnvelope(
    nonce: json['nonce'] as String,
    ciphertext: json['ciphertext'] as String,
    mac: json['mac'] as String,
  );
}

class VaultCrypto {
  static final AesGcm _aes = AesGcm.with256bits();
  static final Random _secureRandom = Random.secure();

  static Uint8List randomBytes(int length) => Uint8List.fromList(
    List<int>.generate(length, (_) => _secureRandom.nextInt(256)),
  );

  static String randomSecret() =>
      base64Url.encode(randomBytes(32)).replaceAll('=', '');

  static Uint8List decodeSecret(String value) {
    final normalized = value.trim().replaceAll('-', '+').replaceAll('_', '/');
    final padded = normalized.padRight((normalized.length + 3) ~/ 4 * 4, '=');
    final result = base64.decode(padded);
    if (result.length != 32) {
      throw const FormatException(
        'Recovery key must be a 32-byte One Key code.',
      );
    }
    return Uint8List.fromList(result);
  }

  static Future<CipherEnvelope> encrypt(
    List<int> clearText,
    List<int> key, {
    required String associatedData,
  }) async {
    final nonce = randomBytes(12);
    final secretBox = await _aes.encrypt(
      clearText,
      secretKey: SecretKey(key),
      nonce: nonce,
      aad: utf8.encode(associatedData),
    );
    return CipherEnvelope(
      nonce: base64Url.encode(secretBox.nonce),
      ciphertext: base64Url.encode(secretBox.cipherText),
      mac: base64Url.encode(secretBox.mac.bytes),
    );
  }

  static Future<Uint8List> decrypt(
    CipherEnvelope envelope,
    List<int> key, {
    required String associatedData,
  }) async {
    final box = SecretBox(
      base64Url.decode(envelope.ciphertext),
      nonce: base64Url.decode(envelope.nonce),
      mac: Mac(base64Url.decode(envelope.mac)),
    );
    final clearText = await _aes.decrypt(
      box,
      secretKey: SecretKey(key),
      aad: utf8.encode(associatedData),
    );
    return Uint8List.fromList(clearText);
  }
}
