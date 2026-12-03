import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vault/core/crypto/vault_crypto.dart';
import 'package:vault/domain/vault_record.dart';

void main() {
  test('recovery keys contain 256 bits of random material', () {
    expect(VaultCrypto.decodeSecret(VaultCrypto.randomSecret()), hasLength(32));
  });

  test('vault envelope encrypts and authenticates record data', () async {
    final key = VaultCrypto.randomBytes(32);
    final clearText = utf8.encode('private One Key record');
    final envelope = await VaultCrypto.encrypt(
      clearText,
      key,
      associatedData: 'record:test:v1',
    );

    final recovered = await VaultCrypto.decrypt(
      envelope,
      key,
      associatedData: 'record:test:v1',
    );

    expect(recovered, clearText);
    expect(envelope.nonce, isNotEmpty);
    expect(envelope.mac, isNotEmpty);
  });

  test('vault envelope rejects a different record identity', () async {
    final key = VaultCrypto.randomBytes(32);
    final envelope = await VaultCrypto.encrypt(
      utf8.encode('private value'),
      key,
      associatedData: 'record:first:v1',
    );

    await expectLater(
      VaultCrypto.decrypt(envelope, key, associatedData: 'record:second:v1'),
      throwsA(anything),
    );
  });

  test('vault record serializes its field protection and types', () {
    const record = VaultRecord(
      id: 'opaque-id',
      title: 'Personal account',
      category: 'Login',
      fields: <VaultField>[
        VaultField(
          label: 'Password',
          value: 'private',
          type: VaultFieldType.password,
          protected: true,
        ),
        VaultField(
          label: 'Email',
          value: 'person@example.test',
          type: VaultFieldType.email,
        ),
      ],
      updatedAt: 7,
    );

    final restored = VaultRecord.fromJson(
      jsonDecode(record.encode()) as Map<String, Object?>,
    );

    expect(restored.title, record.title);
    expect(restored.fields.first.protected, isTrue);
    expect(restored.fields.first.type, VaultFieldType.password);
    expect(restored.fields.last.type, VaultFieldType.email);
  });

  test('password fields require protection even if not explicitly marked', () {
    const password = VaultField(
      label: 'Password',
      value: 'private',
      type: VaultFieldType.password,
    );

    expect(password.requiresBiometric, isTrue);
    expect(password.toJson()['protected'], isTrue);
  });
}
