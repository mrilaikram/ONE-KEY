import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../core/crypto/vault_crypto.dart';
import '../domain/local_attachment.dart';
import '../domain/vault_record.dart';
import 'drive_attachment_service.dart';

enum VaultOpenResult { ready, newVault, needsRecovery }

enum RecoveryKeyBackupStatus {
  checking,
  backedUp,
  notBackedUp,
  emailMismatch,
  unavailable,
}

class VaultResetDetectedException implements Exception {
  const VaultResetDetectedException();
}

class VaultRepository {
  VaultRepository({
    FirebaseAuth? auth,
    FirebaseDatabase? database,
    FlutterSecureStorage? secureStorage,
    DriveAttachmentService? driveService,
  }) : _authOverride = auth,
       _databaseOverride = database,
       _secureStorage = secureStorage ?? const FlutterSecureStorage(),
       _driveService = driveService ?? DriveAttachmentService();

  static const String googleWebClientId = String.fromEnvironment(
    'GOOGLE_WEB_CLIENT_ID',
  );
  static const Uuid _uuid = Uuid();
  static const int _credentialKdfIterations = 120000;
  static const int _cloudCiphertextChunkSize = 192 * 1024;
  static const int _cloudCiphertextChunksPerWrite = 4;
  static const int _cloudCiphertextChunkThreshold = 256 * 1024;

  final FirebaseAuth? _authOverride;
  final FirebaseDatabase? _databaseOverride;
  FirebaseAuth get _auth => _authOverride ?? FirebaseAuth.instance;
  FirebaseDatabase get _database =>
      _databaseOverride ?? FirebaseDatabase.instance;
  final FlutterSecureStorage _secureStorage;
  final DriveAttachmentService _driveService;
  Database? _localDatabase;
  String? _activeUid;
  List<int>? _vaultKey;
  String? _vaultGeneration;
  String? _pendingGeneration;
  String? _pendingRecoveryEnvelope;
  GoogleSignInAccount? _driveAccount;
  List<VaultRecord> _records = <VaultRecord>[];
  List<PendingDriveAttachment> _pendingDriveAttachments =
      <PendingDriveAttachment>[];
  final Set<String> _pendingBackupIds = <String>{};
  int _pendingDriveDeletionCount = 0;
  Future<void>? _realtimeReconnect;
  DateTime? _lastRealtimeReconnectAt;
  Future<void>? _driveAccountRestore;

  List<VaultRecord> get records => List<VaultRecord>.unmodifiable(_records);
  int get pendingBackupCount => _pendingBackupIds.length;
  int get pendingDriveUploadCount => _pendingDriveAttachments.length;
  int get pendingDriveDeletionCount => _pendingDriveDeletionCount;
  List<PendingDriveAttachment> get pendingDriveAttachments =>
      List<PendingDriveAttachment>.unmodifiable(_pendingDriveAttachments);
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
    final credential = await _auth.signInWithCredential(
      GoogleAuthProvider.credential(idToken: idToken),
    );
    final user = credential.user;
    if (user == null ||
        _normalizeEmail(user.email) != _normalizeEmail(account.email)) {
      await _auth.signOut();
      throw StateError(
        'Sign in to One Key and Google Drive with the same Google email.',
      );
    }
    // Keep the selected Google identity in memory, but do not request Drive
    // scopes here. Opening the vault must not wait for Drive consent.
    _driveAccount = account;
    await _secureStorage.write(
      key: _driveAccountName(user.uid),
      value: _normalizeEmail(account.email),
    );
    return credential;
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
    _driveAccount = null;
    _driveAccountRestore = null;
    _records = <VaultRecord>[];
    _pendingDriveAttachments = <PendingDriveAttachment>[];
    _pendingBackupIds.clear();
    _pendingDriveDeletionCount = 0;
    _lastSyncError = null;
    final database = _localDatabase;
    _localDatabase = null;
    await database?.close();
  }

  Future<void> _waitForRealtimeConnection() async {
    final connected = await ensureRealtimeConnection(
      timeout: const Duration(seconds: 10),
    );
    if (!connected) {
      throw TimeoutException(
        'Could not connect to Firebase Realtime Database.',
      );
    }
  }

  Future<bool> ensureRealtimeConnection({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      await _database.goOnline();
    } catch (_) {
      // The database client may already be starting its connection.
    }
    try {
      return await waitForRealtimeConnection(timeout: timeout);
    } catch (_) {
      return false;
    }
  }

  Future<void> _reconnectRealtimeDatabase() {
    final active = _realtimeReconnect;
    if (active != null) return active;
    final reconnect = () async {
      try {
        await _database.goOffline();
      } catch (_) {
        // Always follow a shutdown attempt with goOnline.
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await _database.goOnline();
    }();
    late final Future<void> tracked;
    tracked = reconnect.whenComplete(() {
      if (identical(_realtimeReconnect, tracked)) _realtimeReconnect = null;
    });
    _realtimeReconnect = tracked;
    return tracked;
  }

  /// Restarts a stalled RTDB socket at most once per cooldown window.
  ///
  /// This is called by the controller only after `.info/connected` stays false
  /// or a realtime request times out, so ordinary navigation never interrupts
  /// an active database session.
  Future<void> recoverRealtimeConnection() async {
    final active = _realtimeReconnect;
    if (active != null) {
      await active;
      return;
    }
    final now = DateTime.now();
    final last = _lastRealtimeReconnectAt;
    if (last != null && now.difference(last) < const Duration(seconds: 20)) {
      return;
    }
    _lastRealtimeReconnectAt = now;
    await _reconnectRealtimeDatabase();
  }

  Future<bool> waitForRealtimeConnection({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    try {
      await realtimeConnectionChanges
          .firstWhere((connected) => connected)
          .timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  Future<void> _discardLocalVault(
    String uid, {
    bool deleteDatabaseFile = true,
  }) async {
    await _secureStorage.delete(key: _keyName(uid));
    await _secureStorage.delete(key: _generationName(uid));
    await _secureStorage.delete(key: _pendingRecoveryCodeName(uid));
    await _secureStorage.delete(key: _issuedRecoveryCodeName(uid));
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
    _pendingDriveDeletionCount = 0;
    _activeUid = uid;
    await _openLocalDatabase(uid);
  }

  Future<VaultOpenResult> openForUser(User user) async {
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
    final reference = _vaultReference(user.uid);
    final metadata = await Future.wait<DataSnapshot>(<Future<DataSnapshot>>[
      reference.child('generation').get(),
      reference.child('recoveryEnvelope').get(),
      reference.child('recordIndex').get(),
    ]).timeout(const Duration(seconds: 12));
    _pendingGeneration = metadata[0].value as String?;
    final envelopeValue = _mapValue(metadata[1].value);
    if (envelopeValue.isNotEmpty) {
      _pendingRecoveryEnvelope = jsonEncode(envelopeValue);
      await _secureStorage.write(
        key: _recoveryEnvelopeName(user.uid),
        value: _pendingRecoveryEnvelope,
      );
      return VaultOpenResult.needsRecovery;
    }

    var existingRecords = _mapValue(metadata[2].value);
    if (existingRecords.isEmpty) {
      final legacySnapshot = await reference
          .child('records')
          .get()
          .timeout(const Duration(seconds: 12));
      existingRecords = _mapValue(legacySnapshot.value);
    }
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
    final recoveryCode = await _secureStorage.read(
      key: _pendingRecoveryCodeName(uid),
    );
    if (recoveryCode == null || recoveryCode.isEmpty) {
      throw StateError('The recovery key is missing. Retry vault setup.');
    }
    await _secureStorage.write(
      key: _issuedRecoveryCodeName(uid),
      value: recoveryCode,
    );
    final envelope = (jsonDecode(envelopeString) as Map).map(
      (key, value) => MapEntry(key.toString(), value),
    );
    await _waitForRealtimeConnection();
    // Publish only the encrypted envelope. The plaintext recovery code is
    // uploaded only through the explicit Settings opt-in flow.
    await _vaultReference(uid).update(<String, Object?>{
      'generation': _vaultGeneration ?? _uuid.v4(),
      'recoveryEnvelope': envelope,
    });
    await _secureStorage.delete(key: _pendingRecoveryCodeName(uid));
    await _secureStorage.delete(key: _pendingEnvelopeName(uid));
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
      key: _issuedRecoveryCodeName(uid),
      value: base64Url
          .encode(VaultCrypto.decodeSecret(recoveryCode))
          .replaceAll('=', ''),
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

  Stream<bool> get realtimeConnectionChanges => _database
      .ref('.info/connected')
      .onValue
      .map((event) => event.snapshot.value == true);

  Future<bool> hasInternetConnection() => _driveService.hasInternetConnection();

  Future<void> connectDrive() async {
    final accessToken = await _driveAccessToken(requestPermission: true);
    final uid = _requireUid();
    final folderId = await _driveService.findOrCreateFolder(accessToken);
    await _secureStorage.write(key: _driveFolderName(uid), value: folderId);
    await _secureStorage.write(
      key: _driveAccountName(uid),
      value: _normalizeEmail(_auth.currentUser?.email),
    );
  }

  Future<void> syncDriveAttachments() async {
    // Keep Drive work behind an explicit action. Firebase sync must not prompt
    // for a Google account or make extra Drive requests in the background.
    await _driveAccessToken(requestPermission: true);
    await _maintainDriveAttachments();
  }

  Future<Map<String, Object?>> prepareDriveBackgroundWork() async {
    final accessToken = await _driveAccessToken(requestPermission: true);
    final uid = _requireUid();
    var folderId = await _secureStorage.read(key: _driveFolderName(uid));
    if (folderId == null || folderId.isEmpty) {
      folderId = await _driveService.findOrCreateFolder(accessToken);
      await _secureStorage.write(key: _driveFolderName(uid), value: folderId);
    }

    final linkedDriveIds = _linkedDriveFileIds(_records);
    final localRows = await _localDb.query('attachments');
    final localDriveIds = <String>{
      for (final row in localRows)
        if (row['drive_file_id'] is String &&
            (row['drive_file_id'] as String).isNotEmpty)
          row['drive_file_id']! as String,
    };
    final protectedDriveIds = <String>{...linkedDriveIds, ...localDriveIds};
    final remoteFiles = await _driveService.listFilesInFolder(
      accessToken: accessToken,
      folderId: folderId,
    );
    for (final file in remoteFiles) {
      if (!protectedDriveIds.contains(file.id)) {
        await _queueDriveDeletion(file.id);
      }
    }

    final deletionRows = await _localDb.query(
      'drive_deletions',
      orderBy: 'queued_at ASC',
    );
    for (final row in deletionRows) {
      final driveFileId = row['drive_file_id']! as String;
      if (protectedDriveIds.contains(driveFileId)) {
        await _localDb.delete(
          'drive_deletions',
          where: 'drive_file_id = ?',
          whereArgs: <Object?>[driveFileId],
        );
      }
    }
    final tasks = <Map<String, Object?>>[
      for (final pending in _pendingDriveAttachments)
        <String, Object?>{
          'action': 'upload',
          'ownerUid': uid,
          'attachmentId': pending.id,
          'path': pending.path,
          'fileName': pending.attachment.fileName,
          'mimeType': pending.attachment.mimeType,
        },
      for (final row in deletionRows)
        if (!protectedDriveIds.contains(row['drive_file_id']! as String))
          <String, Object?>{
            'action': 'delete',
            'ownerUid': uid,
            'driveFileId': row['drive_file_id']! as String,
          },
    ];
    await _refreshPendingAttachmentCache();
    return <String, Object?>{
      'accessToken': accessToken,
      'folderId': folderId,
      'tasks': tasks,
    };
  }

  Future<void> finishDriveBackgroundTask(Map<String, Object?> result) async {
    if (result['ownerUid'] != _activeUid) return;
    final action = result['action'] as String?;
    final error = (result['error'] as String? ?? '').trim();
    if (action == 'delete') {
      final driveFileId = result['driveFileId'] as String? ?? '';
      if (error.isEmpty && driveFileId.isNotEmpty) {
        await _localDb.delete(
          'drive_deletions',
          where: 'drive_file_id = ?',
          whereArgs: <Object?>[driveFileId],
        );
      }
      await _refreshPendingAttachmentCache();
      return;
    }
    if (action != 'upload') return;

    final attachmentId = result['attachmentId'] as String? ?? '';
    if (attachmentId.isEmpty) return;
    if (error.isNotEmpty) {
      await setAttachmentStatus(attachmentId, 'failed');
      await _refreshPendingAttachmentCache();
      return;
    }
    final driveFileId = result['uploadedDriveFileId'] as String? ?? '';
    if (driveFileId.isEmpty) {
      await setAttachmentStatus(attachmentId, 'failed');
      await _refreshPendingAttachmentCache();
      return;
    }

    VaultRecord? linkedRecord;
    for (final record in _records) {
      if (record.fields.any(
        (field) => field.allAttachments.any((item) => item.id == attachmentId),
      )) {
        linkedRecord = record;
        break;
      }
    }
    if (linkedRecord == null) {
      await _localDb.delete(
        'attachments',
        where: 'id = ?',
        whereArgs: <Object?>[attachmentId],
      );
      await _queueDriveDeletion(driveFileId);
      await _refreshPendingAttachmentCache();
      return;
    }

    final attachmentRows = await _localDb.query(
      'attachments',
      columns: <String>['local_path'],
      where: 'id = ?',
      whereArgs: <Object?>[attachmentId],
      limit: 1,
    );
    final localPath = attachmentRows.isEmpty
        ? null
        : attachmentRows.first['local_path'] as String?;
    await _localDb.insert('attachments', <String, Object?>{
      'id': attachmentId,
      'local_path': localPath,
      'status': 'uploaded',
      'drive_file_id': driveFileId,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    final updatedFields = linkedRecord.fields
        .map((field) {
          var changed = false;
          final attachments = field.allAttachments
              .map((attachment) {
                if (attachment.id != attachmentId) return attachment;
                changed = true;
                return attachment.copyWith(driveFileId: driveFileId);
              })
              .toList(growable: false);
          return changed ? field.copyWith(attachments: attachments) : field;
        })
        .toList(growable: false);
    await save(linkedRecord.copyWith(fields: updatedFields));
  }

  Future<RecoveryKeyBackupStatus> recoveryKeyBackupStatus() async {
    final uid = _requireUid();
    try {
      await _waitForRealtimeConnection();
      final reference = _vaultReference(uid).child('accountRecovery');
      final snapshots = await Future.wait<DataSnapshot>(<Future<DataSnapshot>>[
        reference.child('email').get().timeout(const Duration(seconds: 8)),
        reference
            .child('recoveryKey')
            .get()
            .timeout(const Duration(seconds: 8)),
      ]);
      final email = _normalizeEmail(snapshots[0].value as String?);
      final recoveryCode = snapshots[1].value as String?;
      if (email.isEmpty || recoveryCode == null || recoveryCode.isEmpty) {
        return RecoveryKeyBackupStatus.notBackedUp;
      }
      if (email != _normalizeEmail(_auth.currentUser?.email)) {
        return RecoveryKeyBackupStatus.emailMismatch;
      }
      return RecoveryKeyBackupStatus.backedUp;
    } catch (_) {
      return RecoveryKeyBackupStatus.unavailable;
    }
  }

  Future<void> uploadRecoveryKeyBackup({String? recoveryCode}) async {
    final uid = _requireUid();
    final user = _auth.currentUser;
    final email = _normalizeEmail(user?.email);
    if (email.isEmpty || user?.emailVerified != true) {
      throw StateError('Verify the Google email signed in to One Key first.');
    }
    final entered = recoveryCode?.trim().isNotEmpty == true
        ? recoveryCode!.trim()
        : await _secureStorage.read(key: _issuedRecoveryCodeName(uid));
    if (entered == null || entered.isEmpty) {
      throw StateError(
        'Your recovery key is not saved on this device. Enter it once to enable the backup.',
      );
    }

    final encodedEnvelope = await _loadRecoveryEnvelope(uid);
    final envelopeMap = (jsonDecode(encodedEnvelope) as Map).map(
      (key, value) => MapEntry(key.toString(), value),
    );
    late final List<int> decodedKey;
    try {
      decodedKey = await VaultCrypto.decrypt(
        CipherEnvelope.fromJson(envelopeMap),
        VaultCrypto.decodeSecret(entered),
        associatedData: 'one-key-vault-key:$uid:v1',
      );
    } catch (_) {
      throw StateError('That recovery key does not match this vault.');
    }
    if (!_constantTimeEqual(decodedKey, _requireKey())) {
      throw StateError('That recovery key does not match this vault.');
    }

    // Preserve the generated code's canonical Base64URL spelling. This is the
    // same key the user received; no new recovery key is generated here.
    final exactCode = base64Url
        .encode(VaultCrypto.decodeSecret(entered))
        .replaceAll('=', '');
    await _waitForRealtimeConnection();
    await _vaultReference(uid)
        .child('accountRecovery')
        .update(<String, Object?>{
          'email': user!.email,
          'recoveryKey': exactCode,
          'backupEnabled': true,
          'uploadedAt': ServerValue.timestamp,
        });
    await _secureStorage.write(
      key: _issuedRecoveryCodeName(uid),
      value: exactCode,
    );
  }

  Future<void> _restoreDriveAccount(String uid) async {
    if (_driveAccount != null) return;
    final active = _driveAccountRestore;
    if (active != null) return active;
    late final Future<void> tracked;
    tracked = _doRestoreDriveAccount(uid).whenComplete(() {
      if (identical(_driveAccountRestore, tracked)) _driveAccountRestore = null;
    });
    _driveAccountRestore = tracked;
    return tracked;
  }

  Future<void> _doRestoreDriveAccount(String uid) async {
    try {
      final expectedEmail = _normalizeEmail(
        await _secureStorage.read(key: _driveAccountName(uid)),
      );
      if (expectedEmail.isEmpty ||
          expectedEmail != _normalizeEmail(_auth.currentUser?.email)) {
        return;
      }
      await _initializeGoogleSignIn();
      final attempt = GoogleSignIn.instance.attemptLightweightAuthentication();
      if (attempt == null) return;
      final account = await attempt;
      if (_activeUid == uid &&
          _normalizeEmail(_auth.currentUser?.email) == expectedEmail &&
          account != null &&
          _normalizeEmail(account.email) == expectedEmail) {
        _driveAccount = account;
      }
    } catch (_) {
      // Never show an account picker while restoring a saved Drive selection.
    }
  }

  Future<String> _driveAccessToken({bool requestPermission = false}) async {
    await _initializeGoogleSignIn();
    await _restoreDriveAccount(_requireUid());
    var account = _driveAccount;
    final signedInEmail = _normalizeEmail(_auth.currentUser?.email);
    // This method is called only by an explicit Drive action. It is safe to
    // show the account picker here, while keeping ordinary app launch silent.
    account ??= await GoogleSignIn.instance.authenticate();
    if (signedInEmail.isEmpty ||
        _normalizeEmail(account.email) != signedInEmail) {
      throw StateError(
        'Choose the same Google account that is signed in to One Key.',
      );
    }
    _driveAccount = account;
    await _secureStorage.write(
      key: _driveAccountName(_requireUid()),
      value: signedInEmail,
    );
    final client = account.authorizationClient;
    final authorization = await client.authorizationForScopes(<String>[
      DriveAttachmentService.driveScope,
    ]);
    if (authorization != null) return authorization.accessToken;
    if (!requestPermission) {
      throw StateError('Google Drive access has not been granted.');
    }
    return (await client.authorizeScopes(<String>[
      DriveAttachmentService.driveScope,
    ])).accessToken;
  }

  String _normalizeEmail(String? email) => (email ?? '').trim().toLowerCase();

  Future<String> uploadAttachment({
    required String attachmentId,
    required String filePath,
    required String fileName,
    required String mimeType,
    required void Function(double progress) onProgress,
  }) async {
    final token = await _driveAccessToken(requestPermission: true);
    final uid = _requireUid();
    var folderId = await _secureStorage.read(key: _driveFolderName(uid));
    if (folderId == null || folderId.isEmpty) {
      folderId = await _driveService.findOrCreateFolder(token);
      await _secureStorage.write(key: _driveFolderName(uid), value: folderId);
    }
    final fileId = await _driveService.upload(
      accessToken: token,
      folderId: folderId,
      attachmentId: attachmentId,
      path: filePath,
      fileName: fileName,
      mimeType: mimeType,
      onProgress: onProgress,
    );
    await _localDb.insert('attachments', <String, Object?>{
      'id': attachmentId,
      'local_path': filePath,
      'status': 'uploaded',
      'drive_file_id': fileId,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return fileId;
  }

  Future<void> setAttachmentStatus(String id, String status) async {
    final changed = await _localDb.update(
      'attachments',
      <String, Object?>{
        'status': status,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    if (changed == 0) {
      await _localDb.insert('attachments', <String, Object?>{
        'id': id,
        'status': status,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      });
    }
  }

  Future<void> cacheLocalAttachment({
    required String id,
    required String filePath,
    String status = 'staged',
  }) async {
    await _localDb.insert('attachments', <String, Object?>{
      'id': id,
      'local_path': filePath,
      'status': status,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> localAttachmentPath(String id) async {
    final rows = await _localDb.query(
      'attachments',
      columns: <String>['local_path'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    final localPath = rows.isEmpty ? null : rows.first['local_path'] as String?;
    if (localPath == null || !await File(localPath).exists()) return null;
    return localPath;
  }

  Future<void> removeLocalAttachment(String id) async {
    final rows = await _localDb.query(
      'attachments',
      columns: <String>['local_path', 'drive_file_id'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final driveFileId = rows.first['drive_file_id'] as String?;
      if (driveFileId != null && driveFileId.isNotEmpty) {
        await _queueDriveDeletion(driveFileId);
      }
      final filePath = rows.first['local_path'] as String?;
      if (filePath != null) {
        try {
          await File(filePath).delete();
        } catch (_) {
          // The cache row is still removed if a stale file cannot be deleted.
        }
      }
    }
    await _localDb.delete(
      'attachments',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    await _refreshPendingAttachmentCache();
  }

  Future<String> downloadAttachment({
    required String attachmentId,
    required String driveFileId,
    required String fileName,
    required String destination,
    required void Function(double progress) onProgress,
  }) async {
    final token = await _driveAccessToken(requestPermission: true);
    await _driveService.download(
      accessToken: token,
      fileId: driveFileId,
      destination: destination,
      onProgress: onProgress,
    );
    await _localDb.insert('attachments', <String, Object?>{
      'id': attachmentId,
      'local_path': destination,
      'status': 'downloaded',
      'drive_file_id': driveFileId,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return destination;
  }

  Future<void> uploadPendingAttachment(
    PendingDriveAttachment pending,
    void Function(double progress) onProgress,
  ) async {
    await setAttachmentStatus(pending.id, 'uploading');
    try {
      final driveId = await uploadAttachment(
        attachmentId: pending.id,
        filePath: pending.path,
        fileName: pending.attachment.fileName,
        mimeType: pending.attachment.mimeType,
        onProgress: onProgress,
      );
      final record = _records.firstWhere((item) => item.id == pending.recordId);
      final fields = record.fields
          .map((field) {
            var changed = false;
            final attachments = field.allAttachments
                .map((attachment) {
                  if (attachment.id != pending.id) return attachment;
                  changed = true;
                  return attachment.copyWith(driveFileId: driveId);
                })
                .toList(growable: false);
            return changed ? field.copyWith(attachments: attachments) : field;
          })
          .toList(growable: false);
      await save(record.copyWith(fields: fields));
    } catch (_) {
      await setAttachmentStatus(pending.id, 'failed');
      rethrow;
    }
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
    await _secureStorage.write(
      key: _issuedRecoveryCodeName(uid),
      value: base64Url
          .encode(VaultCrypto.decodeSecret(recoveryCode))
          .replaceAll('=', ''),
    );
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
    final previousMatches = _records.where((item) => item.id == record.id);
    final previous = previousMatches.isEmpty ? null : previousMatches.first;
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
    for (final field in updated.fields) {
      for (final attachment in field.allAttachments) {
        final rows = await _localDb.query(
          'attachments',
          columns: <String>['local_path'],
          where: 'id = ?',
          whereArgs: <Object?>[attachment.id],
          limit: 1,
        );
        final localPath = rows.isEmpty ? null : rows.first['local_path'];
        await _localDb.insert('attachments', <String, Object?>{
          'id': attachment.id,
          'local_path': localPath,
          'status': attachment.isUploaded ? 'uploaded' : 'pending',
          'drive_file_id': attachment.driveFileId,
          'updated_at': updated.updatedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    }
    _pendingBackupIds.add(updated.id);
    _records = <VaultRecord>[
      for (final existing in _records)
        if (existing.id != updated.id) existing,
      if (!updated.deleted) updated,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (previous != null) {
      final stillLinkedDriveIds = _linkedDriveFileIds(_records);
      for (final field in previous.fields) {
        for (final attachment in field.allAttachments) {
          final oldDriveId = attachment.driveFileId;
          if (oldDriveId != null && !stillLinkedDriveIds.contains(oldDriveId)) {
            await _queueDriveDeletion(oldDriveId);
          }
        }
      }
    }
    await _pruneUnlinkedLocalAttachments();
    await _refreshPendingAttachmentCache();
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
    final previouslyLinkedDriveIds = _linkedDriveFileIds(_records);
    try {
      await _waitForRealtimeConnection();
      final reference = _vaultReference(uid);
      final metadata = await Future.wait<DataSnapshot>(<Future<DataSnapshot>>[
        reference
            .child('generation')
            .get()
            .timeout(const Duration(seconds: 20)),
        reference
            .child('recoveryEnvelope')
            .get()
            .timeout(const Duration(seconds: 20)),
        reference.child('resetAt').get().timeout(const Duration(seconds: 20)),
        reference
            .child('recordIndex')
            .get()
            .timeout(const Duration(seconds: 20)),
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
      var envelopeForCloud = pendingEnvelope;
      if (envelopeForCloud != null) {
        final envelope = (jsonDecode(envelopeForCloud) as Map).map(
          (field, value) => MapEntry(field.toString(), value),
        );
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
        final remoteRow = await _expandCloudCiphertext(
          uid,
          id,
          _mapValue(remoteValue),
        );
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
      final stillLinkedDriveIds = _linkedDriveFileIds(_records);
      for (final fileId in previouslyLinkedDriveIds.difference(
        stillLinkedDriveIds,
      )) {
        await _queueDriveDeletion(fileId);
      }
      await _pruneUnlinkedLocalAttachments();
      await _setSyncError(null);
    } catch (error) {
      await _setSyncError(error.toString());
      rethrow;
    }
  }

  String newRecordId() => _uuid.v4();
  String newAttachmentId() => _uuid.v4();

  Future<void> _openLocalDatabase(String uid) async {
    final dbPath = await _localDatabasePath(uid);
    _localDatabase = await openDatabase(
      dbPath,
      version: 4,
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
        await database.execute('''
          CREATE TABLE attachments (
            id TEXT PRIMARY KEY,
            local_path TEXT,
            status TEXT NOT NULL,
            drive_file_id TEXT,
            updated_at INTEGER NOT NULL
          )
        ''');
        await database.execute('''
          CREATE TABLE drive_deletions (
            drive_file_id TEXT PRIMARY KEY,
            queued_at INTEGER NOT NULL
          )
        ''');
      },
      onUpgrade: (database, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await database.execute(
            'ALTER TABLE records ADD COLUMN cloud_updated_at INTEGER',
          );
        }
        if (oldVersion < 3) {
          await database.execute('''
            CREATE TABLE attachments (
              id TEXT PRIMARY KEY,
              local_path TEXT,
              status TEXT NOT NULL,
              drive_file_id TEXT,
              updated_at INTEGER NOT NULL
            )
          ''');
        }
        if (oldVersion < 4) {
          await database.execute('''
            CREATE TABLE drive_deletions (
              drive_file_id TEXT PRIMARY KEY,
              queued_at INTEGER NOT NULL
            )
          ''');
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
    await _pruneUnlinkedLocalAttachments();
    await _refreshPendingAttachmentCache();
  }

  Future<void> _refreshPendingAttachmentCache() async {
    final localRows = await _localDb.query('attachments');
    final local = <String, Map<String, Object?>>{
      for (final row in localRows)
        row['id']! as String: row.map((key, value) => MapEntry(key, value)),
    };
    final pending = <PendingDriveAttachment>[];
    for (final record in _records) {
      for (final field in record.fields) {
        for (final attachment in field.allAttachments) {
          if (attachment.isUploaded) continue;
          final row = local[attachment.id];
          final localPath = row?['local_path'] as String?;
          final status = row?['status'] as String?;
          if (localPath == null || !await File(localPath).exists()) continue;
          if (status != 'pending' && status != 'failed') continue;
          pending.add(
            PendingDriveAttachment(
              id: attachment.id,
              recordId: record.id,
              recordTitle: record.title,
              label: field.label,
              attachment: attachment,
              path: localPath,
            ),
          );
        }
      }
    }
    _pendingDriveAttachments = pending;
    final deletionRows = await _localDb.rawQuery(
      'SELECT COUNT(*) AS count FROM drive_deletions',
    );
    _pendingDriveDeletionCount = deletionRows.isEmpty
        ? 0
        : deletionRows.first['count'] as int? ?? 0;
  }

  Set<String> _linkedAttachmentIds(List<VaultRecord> records) => <String>{
    for (final record in records)
      for (final field in record.fields)
        for (final attachment in field.allAttachments) attachment.id,
  };

  Set<String> _linkedDriveFileIds(List<VaultRecord> records) => <String>{
    for (final record in records)
      for (final field in record.fields)
        for (final attachment in field.allAttachments)
          if (attachment.driveFileId case final String id) id,
  };

  Future<void> _queueDriveDeletion(String driveFileId) async {
    if (driveFileId.isEmpty) return;
    await _localDb.insert('drive_deletions', <String, Object?>{
      'drive_file_id': driveFileId,
      'queued_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    final rows = await _localDb.rawQuery(
      'SELECT COUNT(*) AS count FROM drive_deletions',
    );
    _pendingDriveDeletionCount = rows.isEmpty
        ? 0
        : rows.first['count'] as int? ?? 0;
  }

  Future<void> _pruneUnlinkedLocalAttachments() async {
    final linkedAttachmentIds = _linkedAttachmentIds(_records);
    final linkedDriveFileIds = _linkedDriveFileIds(_records);
    final rows = await _localDb.query('attachments');
    for (final row in rows) {
      final id = row['id']! as String;
      if (linkedAttachmentIds.contains(id)) continue;
      final driveFileId = row['drive_file_id'] as String?;
      if (driveFileId != null &&
          driveFileId.isNotEmpty &&
          !linkedDriveFileIds.contains(driveFileId)) {
        await _queueDriveDeletion(driveFileId);
      }
      final localPath = row['local_path'] as String?;
      if (localPath != null) {
        try {
          await File(localPath).delete();
        } catch (_) {
          // The local row is still removed; an orphan scan can retry cleanup.
        }
      }
      await _localDb.delete(
        'attachments',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    }
  }

  Future<void> _maintainDriveAttachments() async {
    try {
      final accessToken = await _driveAccessToken(requestPermission: false);
      final uid = _requireUid();
      var folderId = await _secureStorage.read(key: _driveFolderName(uid));
      if (folderId == null || folderId.isEmpty) {
        folderId = await _driveService.findOrCreateFolder(accessToken);
        await _secureStorage.write(key: _driveFolderName(uid), value: folderId);
      }

      final linkedIds = _linkedDriveFileIds(_records);
      final localRows = await _localDb.query('attachments');
      final localIds = <String>{
        for (final row in localRows)
          if (row['drive_file_id'] is String &&
              (row['drive_file_id'] as String).isNotEmpty)
            row['drive_file_id']! as String,
      };
      final protectedIds = <String>{...linkedIds, ...localIds};

      final files = await _driveService.listFilesInFolder(
        accessToken: accessToken,
        folderId: folderId,
      );
      for (final file in files) {
        if (!protectedIds.contains(file.id)) {
          await _queueDriveDeletion(file.id);
        }
      }

      final deletions = await _localDb.query(
        'drive_deletions',
        orderBy: 'queued_at ASC',
      );
      for (final deletion in deletions) {
        final fileId = deletion['drive_file_id']! as String;
        if (protectedIds.contains(fileId)) {
          await _localDb.delete(
            'drive_deletions',
            where: 'drive_file_id = ?',
            whereArgs: <Object?>[fileId],
          );
          continue;
        }
        await _driveService.delete(accessToken: accessToken, fileId: fileId);
        await _localDb.delete(
          'drive_deletions',
          where: 'drive_file_id = ?',
          whereArgs: <Object?>[fileId],
        );
      }
      await _refreshPendingAttachmentCache();
    } catch (_) {
      // Keep deletion work durable; Settings can explicitly retry it.
      rethrow;
    }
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
    final ciphertext = row['ciphertext']! as String;
    final reference = _vaultReference(uid);
    final activePayloadSnapshot = await reference
        .child('recordPayloads/$id/active')
        .get()
        .timeout(const Duration(seconds: 12));
    final previousPayloadId = activePayloadSnapshot.value as String?;
    final useChunks = ciphertext.length > _cloudCiphertextChunkThreshold;
    String? payloadId;
    var chunkCount = 0;
    if (useChunks) {
      payloadId = _uuid.v4().replaceAll('-', '');
      final chunks = <String>[];
      for (
        var start = 0;
        start < ciphertext.length;
        start += _cloudCiphertextChunkSize
      ) {
        final end = (start + _cloudCiphertextChunkSize).clamp(
          0,
          ciphertext.length,
        );
        chunks.add(ciphertext.substring(start, end));
      }
      chunkCount = chunks.length;
      try {
        final payloadReference = reference.child(
          'recordPayloads/$id/payloads/$payloadId',
        );
        for (
          var first = 0;
          first < chunks.length;
          first += _cloudCiphertextChunksPerWrite
        ) {
          final last = (first + _cloudCiphertextChunksPerWrite).clamp(
            0,
            chunks.length,
          );
          await payloadReference
              .update(<String, Object?>{
                for (var index = first; index < last; index++)
                  'chunk_${index.toString().padLeft(6, '0')}': chunks[index],
              })
              .timeout(const Duration(seconds: 30));
        }
      } catch (_) {
        try {
          await reference
              .child('recordPayloads/$id/payloads/$payloadId')
              .remove();
        } catch (_) {
          // A retry will use a fresh payload ID; orphaned chunks are ignored.
        }
        rethrow;
      }
    }

    await reference
        .update(<String, Object?>{
          'records/$id': <String, Object?>{
            'updatedAt': updatedAt,
            'nonce': row['nonce'],
            if (useChunks) ...<String, Object?>{
              'ciphertextPayloadId': payloadId,
              'ciphertextChunkCount': chunkCount,
            } else
              'ciphertext': ciphertext,
            'mac': row['mac'],
          },
          'recordIndex/$id': updatedAt,
          'recordPayloads/$id/active': payloadId,
        })
        .timeout(const Duration(seconds: 30));

    if (previousPayloadId != null && previousPayloadId != payloadId) {
      try {
        await reference
            .child('recordPayloads/$id/payloads/$previousPayloadId')
            .remove()
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        // The new manifest is already active; stale encrypted chunks are safe.
      }
    }
  }

  Future<Map<String, Object?>> _expandCloudCiphertext(
    String uid,
    String recordId,
    Map<String, Object?> row,
  ) async {
    if (row['ciphertext'] is String) return row;
    final payloadId = row['ciphertextPayloadId'];
    final chunkCount = row['ciphertextChunkCount'];
    if (payloadId is! String ||
        payloadId.isEmpty ||
        chunkCount is! int ||
        chunkCount < 1) {
      throw const FormatException('The cloud backup record is incomplete.');
    }
    final chunksSnapshot = await _vaultReference(uid)
        .child('recordPayloads/$recordId/payloads/$payloadId')
        .get()
        .timeout(const Duration(seconds: 30));
    final chunks = _mapValue(chunksSnapshot.value);
    final ciphertext = StringBuffer();
    for (var index = 0; index < chunkCount; index++) {
      final chunk = chunks['chunk_${index.toString().padLeft(6, '0')}'];
      if (chunk is! String) {
        throw const FormatException('The cloud backup record is incomplete.');
      }
      ciphertext.write(chunk);
    }
    return <String, Object?>{...row, 'ciphertext': ciphertext.toString()};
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
  String _issuedRecoveryCodeName(String uid) => 'issued_recovery_code_$uid';
  String _pendingEnvelopeName(String uid) => 'pending_recovery_envelope_$uid';
  String _recoveryEnvelopeName(String uid) => 'recovery_envelope_$uid';
  String _credentialGateName(String uid) => 'credential_gate_$uid';
  String _credentialFailuresName(String uid) => 'credential_failures_$uid';
  String _credentialLockUntilName(String uid) => 'credential_lock_until_$uid';
  String _driveFolderName(String uid) => 'drive_folder_$uid';
  String _driveAccountName(String uid) => 'drive_account_$uid';

  String _padBase64(String value) =>
      value.padRight((value.length + 3) ~/ 4 * 4, '=');

  Map<String, Object?> _mapValue(Object? value) {
    if (value is! Map) return <String, Object?>{};
    return value.map((key, dynamic item) => MapEntry(key.toString(), item));
  }
}
