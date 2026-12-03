import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../core/crypto/vault_crypto.dart';
import '../domain/vault_record.dart';

enum VaultOpenResult { ready, newVault, needsRecovery }

class VaultResetDetectedException implements Exception {
  const VaultResetDetectedException();
}

class VaultRepository {
  VaultRepository({
    FirebaseAuth? auth,
    FirebaseDatabase? database,
    FlutterSecureStorage? secureStorage,
  }) : _authOverride = auth,
       _databaseOverride = database,
       _secureStorage = secureStorage ?? const FlutterSecureStorage();

  static const String googleWebClientId = String.fromEnvironment(
    'GOOGLE_WEB_CLIENT_ID',
  );
  static const Uuid _uuid = Uuid();
  static const int _credentialKdfIterations = 120000;

  final FirebaseAuth? _authOverride;
  final FirebaseDatabase? _databaseOverride;
  FirebaseAuth get _auth => _authOverride ?? FirebaseAuth.instance;
  FirebaseDatabase get _database =>
      _databaseOverride ?? FirebaseDatabase.instance;
  final FlutterSecureStorage _secureStorage;
  Database? _localDatabase;
  String? _activeUid;
  List<int>? _vaultKey;
  String? _vaultGeneration;
  String? _pendingGeneration;
  String? _pendingRecoveryEnvelope;
  List<VaultRecord> _records = <VaultRecord>[];
  final Set<String> _pendingBackupIds = <String>{};

  List<VaultRecord> get records => List<VaultRecord>.unmodifiable(_records);
  int get pendingBackupCount => _pendingBackupIds.length;
  bool isRecordBackedUp(String id) => !_pendingBackupIds.contains(id);
  User? get currentUser => _auth.currentUser;

  Future<UserCredential> signInWithGoogle() async {
    final google = GoogleSignIn.instance;
    await _initializeGoogleSignIn();
    final account = await google.authenticate();
    final idToken = account.authentication.idToken;
    if (idToken == null || idToken.isEmpty) {
      throw StateError(
        'Google did not return an ID token. Check the Firebase Android app and OAuth client configuration.',
      );
    }
    return _auth.signInWithCredential(
      GoogleAuthProvider.credential(idToken: idToken),
    );
  }

  static Future<void>? _googleSignInReady;

  Future<void> _initializeGoogleSignIn() =>
      _googleSignInReady ??= GoogleSignIn.instance.initialize(
        serverClientId: googleWebClientId.isEmpty ? null : googleWebClientId,
      );

  Future<void> signOut() async {
    await _auth.signOut();
    await GoogleSignIn.instance.signOut();
    _activeUid = null;
    _vaultKey = null;
    _vaultGeneration = null;
    _pendingGeneration = null;
    _pendingRecoveryEnvelope = null;
    _records = <VaultRecord>[];
    _pendingBackupIds.clear();
    _lastSyncError = null;
    final database = _localDatabase;
    _localDatabase = null;
    await database?.close();
  }

  Future<void> resetVault(User user) async {
    final uid = user.uid;
    await _waitForRealtimeConnection();
    final newKey = VaultCrypto.randomBytes(32);
    final recoveryCode = VaultCrypto.randomSecret();
    final generation = _uuid.v4();
    final envelope = await _wrapVaultKey(uid, newKey, recoveryCode);
    final envelopeJson = jsonEncode(envelope.toJson());

    await _secureStorage.write(
      key: _pendingResetName(uid),
      value: jsonEncode(<String, String>{
        'key': base64Url.encode(newKey).replaceAll('=', ''),
        'code': recoveryCode,
        'envelope': envelopeJson,
        'generation': generation,
      }),
    );

    try {
      await _vaultReference(uid)
          .set(<String, Object?>{
            'generation': generation,
            'resetAt': ServerValue.timestamp,
            'recoveryEnvelope': envelope.toJson(),
          })
          .timeout(const Duration(seconds: 12));
    } catch (_) {
      var checked = false;
      var committed = false;
      try {
        await _waitForRealtimeConnection();
        final current = await _vaultReference(uid)
            .get()
            .timeout(const Duration(seconds: 6));
        checked = true;
        committed = _mapValue(current.value)['generation'] == generation;
      } catch (_) {
        // Preserve the encrypted reset intent if the result is still unknown.
      }
      if (!committed) {
        if (checked) await _clearPendingReset(uid);
        throw StateError('Could not confirm the vault reset with Firebase.');
      }
    }

    await _completePendingReset(
      uid,
      encodedKey: base64Url.encode(newKey).replaceAll('=', ''),
      generation: generation,
      recoveryCode: recoveryCode,
      envelopeJson: envelopeJson,
    );
  }

  Future<void> _finishPendingReset(String uid) async {
    final pendingReset = await _secureStorage.read(key: _pendingResetName(uid));
    if (pendingReset == null) return;
    final reset = jsonDecode(pendingReset) as Map<String, dynamic>;
    final encodedKey = reset['key']! as String;
    final generation = reset['generation']! as String;
    final recoveryCode = reset['code']! as String;
    final envelopeJson = reset['envelope']! as String;

    await _waitForRealtimeConnection();
    final remote = await _vaultReference(uid)
        .get()
        .timeout(const Duration(seconds: 6));
    final root = _mapValue(remote.value);
    if (root['generation'] != generation) {
      await _clearPendingReset(uid);
      return;
    }
    await _completePendingReset(
      uid,
      encodedKey: encodedKey,
      generation: generation,
      recoveryCode: recoveryCode,
      envelopeJson: envelopeJson,
    );
  }

  Future<void> _completePendingReset(
    String uid, {
    required String encodedKey,
    required String generation,
    required String recoveryCode,
    required String envelopeJson,
  }) async {
    await _discardLocalVault(uid, deleteDatabaseFile: true);
    await _secureStorage.write(key: _keyName(uid), value: encodedKey);
    await _secureStorage.write(key: _generationName(uid), value: generation);
    await _secureStorage.write(
      key: _pendingRecoveryCodeName(uid),
      value: recoveryCode,
    );
    await _secureStorage.write(
      key: _pendingEnvelopeName(uid),
      value: envelopeJson,
    );
    await _secureStorage.write(
      key: _recoveryEnvelopeName(uid),
      value: envelopeJson,
    );
    await _clearPendingReset(uid);
    _activeUid = uid;
    _vaultKey = base64Url.decode(_padBase64(encodedKey));
    _vaultGeneration = generation;
    _pendingGeneration = generation;
    _pendingRecoveryEnvelope = envelopeJson;
  }

  Future<void> _clearPendingReset(String uid) async {
    await _secureStorage.delete(key: _pendingResetName(uid));
  }

  Future<void> _waitForRealtimeConnection() async {
    await _database
        .ref('.info/connected')
        .onValue
        .timeout(
          const Duration(seconds: 12),
          onTimeout: (sink) => sink.addError(
            TimeoutException(
              'Could not connect to Firebase Realtime Database.',
            ),
          ),
        )
        .firstWhere((event) => event.snapshot.value == true);
  }

  Future<void> _discardLocalVault(
    String uid, {
    bool deleteDatabaseFile = true,
  }) async {
    await _secureStorage.delete(key: _keyName(uid));
    await _secureStorage.delete(key: _generationName(uid));
    await _secureStorage.delete(key: _pendingRecoveryCodeName(uid));
    await _secureStorage.delete(key: _pendingEnvelopeName(uid));
    await _secureStorage.delete(key: _recoveryEnvelopeName(uid));
    await _clearCredentialPassword(uid);
    final database = _localDatabase;
    _localDatabase = null;
    await database?.close();
    if (deleteDatabaseFile) {
      await deleteDatabase(await _localDatabasePath(uid));
    }
    _vaultKey = null;
    _vaultGeneration = null;
    _pendingRecoveryEnvelope = null;
    _records = <VaultRecord>[];
    _pendingBackupIds.clear();
    _activeUid = uid;
    await _openLocalDatabase(uid);
  }

  Future<VaultOpenResult> openForUser(User user) async {
    await _finishPendingReset(user.uid);
    _activeUid = user.uid;
    _pendingRecoveryEnvelope = null;
    _records = <VaultRecord>[];
    _lastSyncError = null;
    await _openLocalDatabase(user.uid);

    final localSecret = await _secureStorage.read(key: _keyName(user.uid));
    if (localSecret != null) {
      _vaultKey = base64Url.decode(_padBase64(localSecret));
      _vaultGeneration = await _secureStorage.read(
        key: _generationName(user.uid),
      );
      await _loadLocalRecords();
      return VaultOpenResult.ready;
    }

    await _waitForRealtimeConnection();
    final remote = await _vaultReference(user.uid)
        .get()
        .timeout(const Duration(seconds: 12));
    final remoteVault = _mapValue(remote.value);
    _pendingGeneration = remoteVault['generation'] as String?;
    final envelopeValue = remoteVault['recoveryEnvelope'];
    if (envelopeValue is Map) {
      _pendingRecoveryEnvelope = jsonEncode(envelopeValue);
      await _secureStorage.write(
        key: _recoveryEnvelopeName(user.uid),
        value: _pendingRecoveryEnvelope,
      );
      return VaultOpenResult.needsRecovery;
    }

    final existingRecords = _mapValue(remoteVault['records']);
    if (existingRecords.isNotEmpty) {
      throw StateError(
        'This account has vault data but no recovery envelope. The vault cannot be safely opened.',
      );
    }

    final newKey = VaultCrypto.randomBytes(32);
    final recoveryCode = VaultCrypto.randomSecret();
    _vaultGeneration = _pendingGeneration ?? _uuid.v4();
    final wrappedKey = await _wrapVaultKey(user.uid, newKey, recoveryCode);
    _vaultKey = newKey;
    _records = <VaultRecord>[];
    _pendingRecoveryEnvelope = jsonEncode(wrappedKey.toJson());
    await _secureStorage.write(
      key: _keyName(user.uid),
      value: base64Url.encode(newKey).replaceAll('=', ''),
    );
    await _secureStorage.write(
      key: _generationName(user.uid),
      value: _vaultGeneration,
    );
    await _secureStorage.write(
      key: _pendingRecoveryCodeName(user.uid),
      value: recoveryCode,
    );
    await _secureStorage.write(
      key: _pendingEnvelopeName(user.uid),
      value: _pendingRecoveryEnvelope,
    );
    await _secureStorage.write(
      key: _recoveryEnvelopeName(user.uid),
      value: _pendingRecoveryEnvelope,
    );
    return VaultOpenResult.newVault;
  }

  Future<String?> pendingRecoveryCode() async {
    final uid = _requireUid();
    return _secureStorage.read(key: _pendingRecoveryCodeName(uid));
  }

  Future<void> confirmNewVaultRecoverySaved() async {
    final uid = _requireUid();
    final envelopeString =
        _pendingRecoveryEnvelope ??
        await _secureStorage.read(key: _pendingEnvelopeName(uid));
    if (envelopeString == null) {
      throw StateError('The recovery envelope is missing. Start setup again.');
    }
    await _secureStorage.delete(key: _pendingRecoveryCodeName(uid));
    await _secureStorage.write(
      key: _recoveryEnvelopeName(uid),
      value: envelopeString,
    );
    _pendingRecoveryEnvelope = null;
  }

  Future<void> restoreWithRecoveryCode(String recoveryCode) async {
    final uid = _requireUid();
    final envelopeString = _pendingRecoveryEnvelope;
    Map<String, Object?> envelopeMap;
    if (envelopeString != null) {
      envelopeMap = (jsonDecode(envelopeString) as Map).map(
        (key, value) => MapEntry(key.toString(), value),
      );
    } else {
      await _waitForRealtimeConnection();
      final snapshot = await _vaultReference(uid)
          .child('recoveryEnvelope')
          .get()
          .timeout(const Duration(seconds: 12));
      final remoteEnvelope = _mapValue(snapshot.value);
      if (remoteEnvelope.isEmpty) {
        throw StateError('No recovery information was found for this account.');
      }
      envelopeMap = remoteEnvelope;
    }
    final wrappedKey = CipherEnvelope.fromJson(envelopeMap);
    final encodedEnvelope = jsonEncode(envelopeMap);
    final clearKey = await VaultCrypto.decrypt(
      wrappedKey,
      VaultCrypto.decodeSecret(recoveryCode),
      associatedData: 'one-key-vault-key:$uid:v1',
    );
    _vaultKey = clearKey;
    _vaultGeneration ??= _pendingGeneration;
    await _secureStorage.write(
      key: _keyName(uid),
      value: base64Url.encode(clearKey).replaceAll('=', ''),
    );
    await _secureStorage.write(
      key: _recoveryEnvelopeName(uid),
      value: encodedEnvelope,
    );
    if (_vaultGeneration != null) {
      await _secureStorage.write(
        key: _generationName(uid),
        value: _vaultGeneration,
      );
    }
    await _loadLocalRecords();
    await _clearCredentialPassword(uid);
  }

  Future<bool> hasCredentialPassword() async {
    final uid = _requireUid();
    return await _secureStorage.read(key: _credentialGateName(uid)) != null;
  }

  Future<void> setCredentialPassword(String password) async {
    _validateCredentialPassword(password);
    final uid = _requireUid();
    final salt = VaultCrypto.randomBytes(16);
    final derived = await _credentialKdfFor(_credentialKdfIterations)
        .deriveKeyFromPassword(password: password, nonce: salt);
    final verifier = await derived.extractBytes();
    await _secureStorage.write(
      key: _credentialGateName(uid),
      value: jsonEncode(<String, Object>{
        'version': 1,
        'iterations': _credentialKdfIterations,
        'salt': base64Url.encode(salt),
        'verifier': base64Url.encode(verifier),
        'numericOnly': _containsOnlyDigits(password),
      }),
    );
    await _clearCredentialFailures(uid);
  }

  Future<bool> isCredentialPasswordNumeric() async {
    final uid = _requireUid();
    final stored = await _secureStorage.read(key: _credentialGateName(uid));
    if (stored == null) return false;
    try {
      final json = jsonDecode(stored) as Map<String, dynamic>;
      return json['numericOnly'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> verifyCredentialPassword(String password) async {
    final uid = _requireUid();
    if (await credentialPasswordRetryAfterSeconds() > 0) return false;
    final stored = await _secureStorage.read(key: _credentialGateName(uid));
    if (stored == null) return false;
    final json = jsonDecode(stored) as Map<String, dynamic>;
    final iterations = json['iterations'];
    if (json['version'] != 1 ||
        iterations is! int ||
        iterations < 10000 ||
        iterations > 1000000) {
      throw StateError('The device password settings are not supported.');
    }
    final salt = base64Url.decode(json['salt']! as String);
    final expected = base64Url.decode(json['verifier']! as String);
    final actual = await _credentialKdfFor(iterations)
        .deriveKeyFromPassword(password: password, nonce: salt);
    if (_constantTimeEqual(await actual.extractBytes(), expected)) {
      await _clearCredentialFailures(uid);
      if (iterations > _credentialKdfIterations ||
          json['numericOnly'] is! bool) {
        unawaited(_upgradeCredentialPassword(uid, password, stored));
      }
      return true;
    }
    final failures =
        int.tryParse(
          await _secureStorage.read(key: _credentialFailuresName(uid)) ?? '',
        ) ??
        0;
    final nextFailures = failures + 1;
    await _secureStorage.write(
      key: _credentialFailuresName(uid),
      value: '$nextFailures',
    );
    if (nextFailures >= 5) {
      final exponent = (nextFailures - 5).clamp(0, 7);
      final delaySeconds = (30 * (1 << exponent)).clamp(30, 3600);
      await _secureStorage.write(
        key: _credentialLockUntilName(uid),
        value:
            '${DateTime.now().add(Duration(seconds: delaySeconds)).millisecondsSinceEpoch}',
      );
    }
    return false;
  }

  Future<void> _upgradeCredentialPassword(
    String uid,
    String password,
    String expectedStored,
  ) async {
    try {
      if (await _secureStorage.read(key: _credentialGateName(uid)) !=
          expectedStored) {
        return;
      }
      final salt = VaultCrypto.randomBytes(16);
      final derived = await _credentialKdfFor(_credentialKdfIterations)
          .deriveKeyFromPassword(password: password, nonce: salt);
      final verifier = await derived.extractBytes();
      if (await _secureStorage.read(key: _credentialGateName(uid)) !=
          expectedStored) {
        return;
      }
      await _secureStorage.write(
        key: _credentialGateName(uid),
        value: jsonEncode(<String, Object>{
          'version': 1,
          'iterations': _credentialKdfIterations,
          'salt': base64Url.encode(salt),
          'verifier': base64Url.encode(verifier),
          'numericOnly': _containsOnlyDigits(password),
        }),
      );
    } catch (_) {
      // Keep the existing verifier if an opportunistic upgrade cannot finish.
    }
  }

  Pbkdf2 _credentialKdfFor(int iterations) =>
      Pbkdf2.hmacSha256(iterations: iterations, bits: 256);

  bool _containsOnlyDigits(String value) =>
      value.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(value);

  Future<int> credentialPasswordRetryAfterSeconds() async {
    final uid = _requireUid();
    final lockUntil = int.tryParse(
      await _secureStorage.read(key: _credentialLockUntilName(uid)) ?? '',
    );
    if (lockUntil == null) return 0;
    final remaining = lockUntil - DateTime.now().millisecondsSinceEpoch;
    if (remaining <= 0) {
      await _secureStorage.delete(key: _credentialLockUntilName(uid));
      return 0;
    }
    return (remaining / 1000).ceil();
  }

  Future<void> changeCredentialPassword({
    required String oldPassword,
    required String newPassword,
  }) async {
    _validateCredentialPassword(newPassword);
    if (!await verifyCredentialPassword(oldPassword)) {
      throw StateError('The current password is incorrect.');
    }
    await setCredentialPassword(newPassword);
  }

  Future<void> resetCredentialPassword({
    required String recoveryCode,
    required String newPassword,
  }) async {
    _validateCredentialPassword(newPassword);
    final uid = _requireUid();
    final envelopeString = await _loadRecoveryEnvelope(uid);
    late final List<int> recoveredKey;
    try {
      final envelopeMap = (jsonDecode(envelopeString) as Map).map(
        (key, value) => MapEntry(key.toString(), value),
      );
      recoveredKey = await VaultCrypto.decrypt(
        CipherEnvelope.fromJson(envelopeMap),
        VaultCrypto.decodeSecret(recoveryCode),
        associatedData: 'one-key-vault-key:$uid:v1',
      );
    } catch (_) {
      throw StateError(
        'The recovery key is invalid or does not match this vault.',
      );
    }
    if (!_constantTimeEqual(recoveredKey, _requireKey())) {
      throw StateError('The recovery key does not match this vault.');
    }
    await setCredentialPassword(newPassword);
  }

  Future<String> _loadRecoveryEnvelope(String uid) async {
    final pending =
        _pendingRecoveryEnvelope ??
        await _secureStorage.read(key: _pendingEnvelopeName(uid));
    if (pending != null) return pending;
    final cached = await _secureStorage.read(key: _recoveryEnvelopeName(uid));
    if (cached != null) return cached;
    await _waitForRealtimeConnection();
    final snapshot = await _vaultReference(uid)
        .child('recoveryEnvelope')
        .get()
        .timeout(const Duration(seconds: 12));
    final envelope = _mapValue(snapshot.value);
    if (envelope.isEmpty) {
      throw StateError('No recovery information was found for this account.');
    }
    final encoded = jsonEncode(envelope);
    await _secureStorage.write(key: _recoveryEnvelopeName(uid), value: encoded);
    return encoded;
  }

  void _validateCredentialPassword(String password) {
    if (password.length < 4) {
      throw StateError('Use at least 4 characters for the device password.');
    }
  }

  bool _constantTimeEqual(List<int> left, List<int> right) {
    if (left.length != right.length) return false;
    var difference = 0;
    for (var index = 0; index < left.length; index++) {
      difference |= left[index] ^ right[index];
    }
    return difference == 0;
  }

  Future<void> _clearCredentialFailures(String uid) async {
    await _secureStorage.delete(key: _credentialFailuresName(uid));
    await _secureStorage.delete(key: _credentialLockUntilName(uid));
  }

  Future<void> _clearCredentialPassword(String uid) async {
    await _secureStorage.delete(key: _credentialGateName(uid));
    await _clearCredentialFailures(uid);
  }

  Future<void> save(VaultRecord record) async {
    _requireUid();
    final key = _requireKey();
    final updated = record.copyWith(
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    final encrypted = await VaultCrypto.encrypt(
      utf8.encode(updated.encode()),
      key,
      associatedData: 'one-key-record:${updated.id}:v1',
    );
    await _localDb.insert('records', <String, Object?>{
      'id': updated.id,
      'updated_at': updated.updatedAt,
      'nonce': encrypted.nonce,
      'ciphertext': encrypted.ciphertext,
      'mac': encrypted.mac,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    _pendingBackupIds.add(updated.id);
    _records = <VaultRecord>[
      for (final existing in _records)
        if (existing.id != updated.id) existing,
      if (!updated.deleted) updated,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    await _setSyncError(null);
  }

  Future<void> delete(VaultRecord record) async {
    await save(
      record.copyWith(
        title: '',
        category: '',
        fields: const <VaultField>[],
        deleted: true,
      ),
    );
  }

  Future<void> sync() async {
    final uid = _requireUid();
    final key = _requireKey();
    try {
      await _waitForRealtimeConnection();
      final reference = _vaultReference(uid);
      final metadata = await Future.wait<DataSnapshot>(<Future<DataSnapshot>>[
        reference.child('generation').get(),
        reference.child('recoveryEnvelope').get(),
        reference.child('resetAt').get(),
        reference.child('recordIndex').get(),
      ]);
      final remoteGeneration = metadata[0].value as String?;
      final remoteEnvelope = _mapValue(metadata[1].value);
      final remoteResetAt = metadata[2].value;
      final indexSnapshot = metadata[3];
      if (remoteEnvelope.isNotEmpty) {
        await _secureStorage.write(
          key: _recoveryEnvelopeName(uid),
          value: jsonEncode(remoteEnvelope),
        );
      }

      // Older app versions did not keep a lightweight timestamp index. Read
      // that legacy list once, then future syncs only fetch changed records.
      final legacyRecords = <String, Object?>{};
      final remoteIndex = <String, int>{};
      if (indexSnapshot.value == null) {
        final legacySnapshot = await reference
            .child('records')
            .get()
            .timeout(const Duration(seconds: 20));
        legacyRecords.addAll(_mapValue(legacySnapshot.value));
        for (final entry in legacyRecords.entries) {
          final remoteRow = _mapValue(entry.value);
          final updatedAt = remoteRow['updatedAt'];
          if (updatedAt is int) remoteIndex[entry.key] = updatedAt;
        }
        if (remoteIndex.isNotEmpty) {
          await reference.child('recordIndex').update(remoteIndex);
        }
      } else {
        for (final entry in _mapValue(indexSnapshot.value).entries) {
          final updatedAt = entry.value;
          if (updatedAt is int) remoteIndex[entry.key] = updatedAt;
        }
      }

      final pendingEnvelope = await _secureStorage.read(
        key: _pendingEnvelopeName(uid),
      );
      var localGeneration = await _secureStorage.read(
        key: _generationName(uid),
      );

      if ((remoteGeneration != null &&
              localGeneration != null &&
              remoteGeneration != localGeneration) ||
          (remoteGeneration != null &&
              localGeneration == null &&
              remoteResetAt != null)) {
        _pendingGeneration = remoteGeneration;
        await _discardLocalVault(uid);
        throw const VaultResetDetectedException();
      }

      localGeneration ??= remoteGeneration ?? _uuid.v4();
      _vaultGeneration = localGeneration;
      await _secureStorage.write(
        key: _generationName(uid),
        value: localGeneration,
      );
      if (remoteGeneration == null) {
        await reference.child('generation').set(localGeneration);
      }
      if (pendingEnvelope != null) {
        final envelope = jsonDecode(pendingEnvelope) as Map<String, Object?>;
        await reference.update(<String, Object?>{
          'generation': localGeneration,
          'recoveryEnvelope': envelope,
        });
        await _secureStorage.delete(key: _pendingEnvelopeName(uid));
      }
      final localRows = await _localDb.query('records');
      final localById = <String, Map<String, Object?>>{
        for (final row in localRows)
          row['id']! as String: row.map((k, v) => MapEntry(k, v)),
      };

      for (final entry in remoteIndex.entries) {
        final id = entry.key;
        final localRow = localById[id];
        final localUpdated = localRow?['updated_at'] as int? ?? -1;
        if (entry.value <= localUpdated) continue;
        final Object? remoteValue;
        if (legacyRecords.containsKey(id)) {
          remoteValue = legacyRecords[id];
        } else {
          final snapshot = await reference
              .child('records')
              .child(id)
              .get()
              .timeout(const Duration(seconds: 20));
          remoteValue = snapshot.value;
        }
        if (remoteValue is! Map) continue;
        final remoteRow = _mapValue(remoteValue);
        final remoteRecord = await _decryptRecord(id, remoteRow, key);
        if (remoteRecord.updatedAt > localUpdated) {
          await _writeLocalRecord(remoteRecord, remoteRow);
          localById[id] = <String, Object?>{
            'id': id,
            'updated_at': remoteRecord.updatedAt,
            ...remoteRow,
          };
        }
      }

      final refreshedRows = await _localDb.query('records');
      for (final row in refreshedRows) {
        final id = row['id']! as String;
        final localUpdated = row['updated_at']! as int;
        final remoteUpdated = remoteIndex[id] ?? -1;
        if (localUpdated > remoteUpdated) {
          await _uploadRow(uid, row);
          remoteIndex[id] = localUpdated;
          await _markLocalRowBackedUp(id, localUpdated);
        } else if (localUpdated == remoteUpdated && remoteUpdated >= 0) {
          await _markLocalRowBackedUp(id, localUpdated);
        }
      }

      await _loadLocalRecords();
      await _setSyncError(null);
    } catch (error) {
      await _setSyncError(error.toString());
      rethrow;
    }
  }

  String newRecordId() => _uuid.v4();

  Future<void> _openLocalDatabase(String uid) async {
    final dbPath = await _localDatabasePath(uid);
    _localDatabase = await openDatabase(
      dbPath,
      version: 2,
      onCreate: (database, version) async {
        await database.execute('''
          CREATE TABLE records (
            id TEXT PRIMARY KEY,
            updated_at INTEGER NOT NULL,
            nonce TEXT NOT NULL,
            ciphertext TEXT NOT NULL,
            mac TEXT NOT NULL,
            cloud_updated_at INTEGER
          )
        ''');
      },
      onUpgrade: (database, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await database.execute(
            'ALTER TABLE records ADD COLUMN cloud_updated_at INTEGER',
          );
        }
      },
    );
  }

  Future<String> _localDatabasePath(String uid) async {
    final encodedUid = base64Url.encode(utf8.encode(uid)).replaceAll('=', '');
    return path.join(await getDatabasesPath(), 'one_key_$encodedUid.db');
  }

  Future<void> _loadLocalRecords() async {
    final key = _requireKey();
    final rows = await _localDb.query('records', orderBy: 'updated_at DESC');
    _pendingBackupIds
      ..clear()
      ..addAll(
        rows
            .where((row) {
              final localUpdated = row['updated_at']! as int;
              final cloudUpdated = row['cloud_updated_at'] as int?;
              return cloudUpdated == null || cloudUpdated < localUpdated;
            })
            .map((row) => row['id']! as String),
      );
    final records = await Future.wait<VaultRecord?>(
      rows.map((row) async {
        final id = row['id']! as String;
        try {
          return await _decryptRecord(id, row, key);
        } catch (_) {
          // A corrupted local row is skipped; sync can restore it from cloud.
          return null;
        }
      }),
    );
    _records =
        records
            .whereType<VaultRecord>()
            .where((record) => !record.deleted)
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  Future<VaultRecord> _decryptRecord(
    String id,
    Map<Object?, Object?> row,
    List<int> key,
  ) async {
    final envelope = CipherEnvelope(
      nonce: row['nonce'] as String,
      ciphertext: row['ciphertext'] as String,
      mac: row['mac'] as String,
    );
    final bytes = await VaultCrypto.decrypt(
      envelope,
      key,
      associatedData: 'one-key-record:$id:v1',
    );
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    return VaultRecord.fromJson(json);
  }

  Future<void> _writeLocalRecord(
    VaultRecord record,
    Map<Object?, Object?> encryptedRow,
  ) async {
    await _localDb.insert('records', <String, Object?>{
      'id': record.id,
      'updated_at': record.updatedAt,
      'nonce': encryptedRow['nonce'],
      'ciphertext': encryptedRow['ciphertext'],
      'mac': encryptedRow['mac'],
      'cloud_updated_at': encryptedRow['updatedAt'] ?? record.updatedAt,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    _pendingBackupIds.remove(record.id);
  }

  Future<void> _markLocalRowBackedUp(String id, int updatedAt) async {
    final changed = await _localDb.update(
      'records',
      <String, Object?>{'cloud_updated_at': updatedAt},
      where: 'id = ? AND updated_at = ?',
      whereArgs: <Object?>[id, updatedAt],
    );
    if (changed > 0) {
      _pendingBackupIds.remove(id);
    } else {
      _pendingBackupIds.add(id);
    }
  }

  Future<void> _uploadRow(String uid, Map<String, Object?> row) async {
    final id = row['id']! as String;
    final updatedAt = row['updated_at'];
    await _vaultReference(uid).update(<String, Object?>{
      'records/$id': <String, Object?>{
        'updatedAt': updatedAt,
        'nonce': row['nonce'],
        'ciphertext': row['ciphertext'],
        'mac': row['mac'],
      },
      'recordIndex/$id': updatedAt,
    });
  }

  Future<CipherEnvelope> _wrapVaultKey(
    String uid,
    List<int> key,
    String recoveryCode,
  ) => VaultCrypto.encrypt(
    key,
    VaultCrypto.decodeSecret(recoveryCode),
    associatedData: 'one-key-vault-key:$uid:v1',
  );

  Future<void> _setSyncError(String? value) async {
    // The sync state is exposed through the repository's in-memory controller.
    _lastSyncError = value;
  }

  String? _lastSyncError;
  String? get lastSyncError => _lastSyncError;

  Database get _localDb {
    final db = _localDatabase;
    if (db == null) throw StateError('The local vault has not been opened.');
    return db;
  }

  DatabaseReference _vaultReference(String uid) =>
      _database.ref('users/$uid/vault');

  String _requireUid() =>
      _activeUid ?? (throw StateError('No signed-in user.'));
  List<int> _requireKey() =>
      _vaultKey ?? (throw StateError('The vault is locked.'));
  String _keyName(String uid) => 'vault_key_$uid';
  String _generationName(String uid) => 'vault_generation_$uid';
  String _pendingRecoveryCodeName(String uid) => 'pending_recovery_code_$uid';
  String _pendingEnvelopeName(String uid) => 'pending_recovery_envelope_$uid';
  String _recoveryEnvelopeName(String uid) => 'recovery_envelope_$uid';
  String _pendingResetName(String uid) => 'pending_vault_reset_$uid';
  String _credentialGateName(String uid) => 'credential_gate_$uid';
  String _credentialFailuresName(String uid) => 'credential_failures_$uid';
  String _credentialLockUntilName(String uid) => 'credential_lock_until_$uid';

  String _padBase64(String value) =>
      value.padRight((value.length + 3) ~/ 4 * 4, '=');

  Map<String, Object?> _mapValue(Object? value) {
    if (value is! Map) return <String, Object?>{};
    return value.map((key, dynamic item) => MapEntry(key.toString(), item));
  }
}
