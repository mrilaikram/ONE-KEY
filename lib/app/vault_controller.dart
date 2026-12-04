import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../data/drive_attachment_service.dart';
import '../data/vault_repository.dart';
import '../domain/vault_record.dart';
import '../domain/local_attachment.dart';
import '../platform/drive_background_platform.dart';

enum AppPhase {
  booting,
  signedOut,
  openingVault,
  newRecovery,
  needsRecovery,
  setupCredentialPassword,
  ready,
  error,
}

class VaultController extends ChangeNotifier {
  VaultController({VaultRepository? repository})
    : _repository = repository ?? VaultRepository();

  final VaultRepository _repository;
  AppPhase phase = AppPhase.booting;
  User? user;
  String? message;
  String? recoveryCode;
  String syncStatus = 'Saved on this device';
  String? _firebaseDiagnostic;

  List<VaultRecord> get records => _repository.records;
  String? get syncError => _repository.lastSyncError;
  String? get firebaseDiagnostic => _firebaseDiagnostic;
  int get pendingBackupCount => _repository.pendingBackupCount;
  int get pendingDriveUploadCount => _repository.pendingDriveUploadCount;
  int get pendingDriveDeletionCount => _repository.pendingDriveDeletionCount;
  bool get realtimeConnected => _wasRealtimeConnected;
  List<PendingDriveAttachment> get pendingDriveAttachments =>
      _repository.pendingDriveAttachments;
  RecoveryKeyBackupStatus recoveryKeyBackupStatus =
      RecoveryKeyBackupStatus.checking;
  final Map<String, double> driveProgress = <String, double>{};
  final Map<String, String> driveErrors = <String, String>{};
  bool driveTransferActive = false;
  bool driveTransferStarting = false;
  int driveTransferCompleted = 0;
  int driveTransferTotal = 0;
  double driveTransferProgress = 0;
  String driveTransferStatus = '';
  String driveTransferFileName = '';
  bool isRecordBackedUp(String id) => _repository.isRecordBackedUp(id);
  String newRecordId() => _repository.newRecordId();

  Timer? _syncRetryTimer;
  Timer? _connectionRecoveryTimer;
  StreamSubscription<bool>? _connectionSubscription;
  bool _wasRealtimeConnected = false;
  int _connectionRetryCount = 0;
  Future<void>? _syncInFlight;
  bool _syncAgain = false;
  int _syncRetryCount = 0;
  final DriveBackgroundPlatform _driveBackground = DriveBackgroundPlatform();
  Timer? _driveTransferTimer;
  bool _drivePollInFlight = false;

  static const List<Duration> _syncRetryDelays = <Duration>[
    Duration(seconds: 3),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  static const List<Duration> _connectionRetryDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 12),
    Duration(seconds: 25),
    Duration(seconds: 45),
  ];

  Future<void> initialize() async {
    _watchRealtimeConnection();
    user = _repository.currentUser;
    if (user == null) {
      phase = AppPhase.signedOut;
      notifyListeners();
      return;
    }
    await _openUser(user!);
  }

  Future<void> signIn() async {
    _watchRealtimeConnection();
    phase = AppPhase.openingVault;
    message = null;
    notifyListeners();
    try {
      final credential = await _repository.signInWithGoogle();
      final signedInUser = credential.user;
      if (signedInUser == null) {
        throw StateError('Google sign-in returned no Firebase user.');
      }
      user = signedInUser;
      await _openUser(signedInUser);
    } catch (error, stackTrace) {
      phase = AppPhase.signedOut;
      message = _readableError(error);
      if (error is FirebaseException) {
        _captureFirebaseDiagnostic(
          error,
          stackTrace,
          'Google/Firebase sign-in',
        );
      }
      notifyListeners();
    }
  }

  Future<void> retryOpen() async {
    _watchRealtimeConnection();
    final current = user ?? _repository.currentUser;
    if (current == null) {
      phase = AppPhase.signedOut;
      notifyListeners();
      return;
    }
    user = current;
    await _openUser(current);
  }

  Future<void> _openUser(User signedInUser) async {
    phase = AppPhase.openingVault;
    syncStatus = 'Checking cloud…';
    message = null;
    notifyListeners();
    try {
      final result = await _repository.openForUser(signedInUser);
      switch (result) {
        case VaultOpenResult.ready:
          phase = await _repository.hasCredentialPassword()
              ? AppPhase.ready
              : AppPhase.setupCredentialPassword;
          syncStatus = 'Checking cloud…';
          if (phase == AppPhase.ready) {
            await _pollDriveTransfer();
            unawaited(_backgroundSync());
          }
        case VaultOpenResult.newVault:
          recoveryCode = await _repository.pendingRecoveryCode();
          phase = AppPhase.newRecovery;
        case VaultOpenResult.needsRecovery:
          phase = AppPhase.needsRecovery;
      }
    } catch (error, stackTrace) {
      phase = AppPhase.error;
      message = _readableError(error);
      _captureFirebaseDiagnostic(error, stackTrace, 'Open vault');
      if (_isRealtimeConnectionError(error)) _scheduleRealtimeRecovery();
    }
    notifyListeners();
  }

  void _watchRealtimeConnection() {
    _connectionSubscription ??= _repository.realtimeConnectionChanges.listen(
      (connected) {
        if (_wasRealtimeConnected == connected) {
          if (!connected && phase == AppPhase.ready) {
            _scheduleRealtimeRecovery();
          }
          return;
        }
        _wasRealtimeConnected = connected;
        if (!connected) {
          if (phase == AppPhase.ready || phase == AppPhase.error) {
            _scheduleRealtimeRecovery();
          }
          notifyListeners();
          return;
        }
        _connectionRecoveryTimer?.cancel();
        _connectionRecoveryTimer = null;
        _connectionRetryCount = 0;
        if (phase == AppPhase.ready) unawaited(_backgroundSync());
        if (phase == AppPhase.error) unawaited(retryOpen());
        notifyListeners();
      },
      onError: (_) {
        _wasRealtimeConnected = false;
        if (phase == AppPhase.ready || phase == AppPhase.error) {
          _scheduleRealtimeRecovery();
        }
        notifyListeners();
      },
    );
  }

  Future<bool> waitForRealtimeConnection({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final connected = await _repository.ensureRealtimeConnection(
      timeout: timeout,
    );
    if (connected != _wasRealtimeConnected) {
      _wasRealtimeConnected = connected;
      if (connected) {
        if (phase == AppPhase.ready) unawaited(_backgroundSync());
      } else {
        if (phase == AppPhase.ready) _scheduleRealtimeRecovery();
      }
      notifyListeners();
    }
    return connected;
  }

  Future<bool> hasInternetConnection() => _repository.hasInternetConnection();

  Future<void> onAppResumed() async {
    try {
      final activeUser = user ?? _repository.currentUser;
      if (activeUser == null || phase == AppPhase.signedOut) return;
      unawaited(_pollDriveTransfer());
      var connected = await _repository.ensureRealtimeConnection(
        timeout: const Duration(seconds: 6),
      );
      if (!connected && (phase == AppPhase.ready || phase == AppPhase.error)) {
        await _repository.recoverRealtimeConnection();
        connected = await _repository.ensureRealtimeConnection(
          timeout: const Duration(seconds: 8),
        );
      }
      _wasRealtimeConnected = connected;
      if (connected) {
        _connectionRecoveryTimer?.cancel();
        _connectionRecoveryTimer = null;
        _connectionRetryCount = 0;
        if (phase == AppPhase.ready) {
          unawaited(_backgroundSync());
        } else if (phase == AppPhase.error) {
          await retryOpen();
        }
      } else if (phase == AppPhase.ready || phase == AppPhase.error) {
        _scheduleRealtimeRecovery();
      }
      notifyListeners();
    } catch (_) {
      if (phase == AppPhase.ready || phase == AppPhase.error) {
        _scheduleRealtimeRecovery();
      }
    }
  }

  Future<void> connectDrive() async {
    await _repository.connectDrive();
    if (phase == AppPhase.ready) await _backgroundSync();
    notifyListeners();
  }

  Future<void> syncDriveAttachments() async {
    await _repository.syncDriveAttachments();
    notifyListeners();
  }

  Future<void> startPendingDriveWork() async {
    if (driveTransferActive || driveTransferStarting) return;
    if (pendingDriveUploadCount == 0 && pendingDriveDeletionCount == 0) return;
    driveTransferStarting = true;
    driveTransferStatus = 'Preparing Drive work…';
    driveTransferError = null;
    notifyListeners();
    try {
      if (!await hasInternetConnection()) {
        driveTransferStarting = false;
        driveTransferStatus = 'Connect to the internet to start Drive work.';
        notifyListeners();
        return;
      }
      final notificationsAllowed = await _driveBackground
          .ensureNotificationPermission();
      if (!notificationsAllowed) {
        driveTransferStarting = false;
        driveTransferStatus =
            'Allow notifications to run Drive work in the background.';
        notifyListeners();
        return;
      }
      final prepared = await _repository.prepareDriveBackgroundWork();
      final rawTasks = prepared['tasks'] as List<Object?>? ?? const <Object?>[];
      final tasks = <Map<String, Object?>>[
        for (final item in rawTasks)
          if (item is Map)
            item.map((key, value) => MapEntry(key.toString(), value)),
      ];
      if (tasks.isEmpty) {
        driveTransferStarting = false;
        driveTransferStatus = 'Drive is up to date.';
        await _pollDriveTransfer();
        notifyListeners();
        return;
      }
      driveTransferTotal = tasks.length;
      driveTransferCompleted = 0;
      driveTransferProgress = 0;
      driveTransferStatus = 'Starting Drive work…';
      driveTransferStarting = false;
      driveTransferActive = true;
      notifyListeners();
      await _driveBackground.startTransfer(
        accessToken: prepared['accessToken']! as String,
        folderId: prepared['folderId']! as String,
        tasks: tasks,
      );
      _startDriveTransferPolling();
      await _pollDriveTransfer();
    } catch (error) {
      driveTransferStarting = false;
      driveTransferActive = false;
      driveTransferError = _readableError(error);
      driveTransferStatus = 'Could not start Drive work.';
      notifyListeners();
    }
  }

  String? driveTransferError;

  void _startDriveTransferPolling() {
    _driveTransferTimer?.cancel();
    _driveTransferTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_pollDriveTransfer());
    });
  }

  Future<void> _pollDriveTransfer() async {
    if (_drivePollInFlight) return;
    _drivePollInFlight = true;
    try {
      final state = await _driveBackground.readState();
      final stateOwner = state['ownerUid'] as String?;
      final currentUid = user?.uid ?? _repository.currentUser?.uid;
      final belongsToUser =
          stateOwner == null || stateOwner.isEmpty || stateOwner == currentUid;
      if (belongsToUser) {
        driveTransferActive = state['active'] == true;
        if (driveTransferActive && _driveTransferTimer == null) {
          _startDriveTransferPolling();
        }
        driveTransferCompleted = (state['completed'] as num?)?.toInt() ?? 0;
        driveTransferTotal = (state['total'] as num?)?.toInt() ?? 0;
        driveTransferProgress =
            (((state['progress'] as num?)?.toDouble() ?? 0) / 100).clamp(
              0.0,
              1.0,
            );
        driveTransferFileName = state['fileName'] as String? ?? '';
        final status = state['status'] as String? ?? '';
        if (status.isNotEmpty) driveTransferStatus = status;
      }

      final results = await _driveBackground.readResults();
      final acknowledgedKeys = <String>[];
      for (final result in results) {
        final ownerUid = result['ownerUid'] as String?;
        if (ownerUid != currentUid) continue;
        await _repository.finishDriveBackgroundTask(result);
        final error = (result['error'] as String? ?? '').trim();
        final action = result['action'] as String? ?? '';
        final id = action == 'delete'
            ? result['driveFileId'] as String? ?? ''
            : result['attachmentId'] as String? ?? '';
        if (id.isNotEmpty) {
          if (error.isEmpty) {
            driveErrors.remove(id);
          } else {
            driveErrors[id] = error;
          }
        }
        final key = result['taskKey'] as String?;
        if (key != null && key.isNotEmpty) acknowledgedKeys.add(key);
      }
      if (acknowledgedKeys.isNotEmpty) {
        await _driveBackground.acknowledgeResults(acknowledgedKeys);
        unawaited(_backgroundSync());
      }

      if (belongsToUser && !driveTransferActive) {
        _driveTransferTimer?.cancel();
        _driveTransferTimer = null;
      }
      notifyListeners();
    } catch (_) {
      // Keep the native transfer and its notification running if the UI
      // temporarily cannot read progress; the next poll can reconnect.
    } finally {
      _drivePollInFlight = false;
    }
  }

  String newAttachmentId() => _repository.newAttachmentId();

  Future<void> cacheAttachment({
    required String id,
    required String path,
    String status = 'staged',
  }) =>
      _repository.cacheLocalAttachment(id: id, filePath: path, status: status);

  Future<String?> localAttachmentPath(String id) =>
      _repository.localAttachmentPath(id);

  Future<void> removeLocalAttachment(String id) async {
    await _repository.removeLocalAttachment(id);
    if (phase == AppPhase.ready && pendingDriveDeletionCount > 0) {
      unawaited(_backgroundSync());
    }
    notifyListeners();
  }

  Future<String> uploadAttachment({
    required String id,
    required String path,
    required String fileName,
    required String mimeType,
    void Function(double progress)? onProgress,
  }) async {
    driveErrors.remove(id);
    driveProgress[id] = 0;
    notifyListeners();
    try {
      return await _repository.uploadAttachment(
        attachmentId: id,
        filePath: path,
        fileName: fileName,
        mimeType: mimeType,
        onProgress: (progress) {
          driveProgress[id] = progress;
          onProgress?.call(progress);
          notifyListeners();
        },
      );
    } catch (error) {
      driveErrors[id] = _driveErrorMessage(error);
      rethrow;
    } finally {
      driveProgress.remove(id);
      notifyListeners();
    }
  }

  Future<void> refreshRecoveryKeyBackupStatus() async {
    recoveryKeyBackupStatus = RecoveryKeyBackupStatus.checking;
    notifyListeners();
    recoveryKeyBackupStatus = await _repository.recoveryKeyBackupStatus();
    notifyListeners();
  }

  Future<void> uploadRecoveryKeyBackup({String? recoveryCode}) async {
    await _repository.uploadRecoveryKeyBackup(recoveryCode: recoveryCode);
    recoveryKeyBackupStatus = RecoveryKeyBackupStatus.backedUp;
    notifyListeners();
  }

  Future<void> uploadPendingDriveAttachments() async {
    notifyListeners();
    final pending = List<PendingDriveAttachment>.of(pendingDriveAttachments);
    if (!await hasInternetConnection()) {
      for (final attachment in pending) {
        driveErrors[attachment.id] = 'No internet connection to Google Drive. This file remains on this device.';
      }
      notifyListeners();
      return;
    }
    for (final attachment in pending) {
      driveErrors.remove(attachment.id);
      driveProgress[attachment.id] = 0;
      notifyListeners();
      try {
        await _repository.uploadPendingAttachment(attachment, (progress) {
          driveProgress[attachment.id] = progress;
          notifyListeners();
        });
      } catch (error) {
        driveErrors[attachment.id] = _driveErrorMessage(error);
      } finally {
        driveProgress.remove(attachment.id);
        notifyListeners();
      }
    }
    unawaited(_backgroundSync());
  }

  Future<String> downloadAttachment({
    required String id,
    required String driveFileId,
    required String fileName,
    required String path,
  }) async {
    driveErrors.remove(id);
    driveProgress[id] = 0;
    notifyListeners();
    try {
      return await _repository.downloadAttachment(
        attachmentId: id,
        driveFileId: driveFileId,
        fileName: fileName,
        destination: path,
        onProgress: (progress) {
          driveProgress[id] = progress;
          notifyListeners();
        },
      );
    } catch (error) {
      driveErrors[id] = _driveErrorMessage(error);
      rethrow;
    } finally {
      driveProgress.remove(id);
      notifyListeners();
    }
  }

  Future<void> confirmRecoverySaved() async {
    try {
      await _repository.confirmNewVaultRecoverySaved();
      recoveryCode = null;
      phase = AppPhase.setupCredentialPassword;
      syncStatus = 'Set up your device password';
      message = null;
    } catch (error) {
      // The new vault key and recovery code remain on this device. Keep the
      // confirmation screen visible so setup can be retried when online.
      message =
          'Your vault is ready locally, but cloud setup could not finish. ${_readableError(error)}';
    }
    notifyListeners();
  }

  Future<void> restore(String code) async {
    phase = AppPhase.openingVault;
    message = null;
    notifyListeners();
    try {
      await _repository.restoreWithRecoveryCode(code);
      phase = AppPhase.setupCredentialPassword;
      syncStatus = 'Set up your device password';
    } catch (error) {
      phase = AppPhase.needsRecovery;
      message = _readableError(error);
    }
    notifyListeners();
  }

  Future<void> createCredentialPassword(String password) async {
    try {
      await _repository.setCredentialPassword(password);
      phase = AppPhase.ready;
      syncStatus = 'Saved on this device · syncing';
      message = null;
      unawaited(_backgroundSync());
    } catch (error) {
      message = _readableError(error);
    }
    notifyListeners();
  }

  Future<bool> verifyCredentialPassword(String password) =>
      _repository.verifyCredentialPassword(password);

  Future<bool> isCredentialPasswordNumeric() =>
      _repository.isCredentialPasswordNumeric();

  Future<int> credentialPasswordRetryAfterSeconds() =>
      _repository.credentialPasswordRetryAfterSeconds();

  Future<void> changeCredentialPassword({
    required String oldPassword,
    required String newPassword,
  }) => _repository.changeCredentialPassword(
    oldPassword: oldPassword,
    newPassword: newPassword,
  );

  Future<void> resetCredentialPassword({
    required String recoveryCode,
    required String newPassword,
  }) => _repository.resetCredentialPassword(
    recoveryCode: recoveryCode,
    newPassword: newPassword,
  );

  Future<void> save(VaultRecord record) async {
    try {
      await _repository.save(record);
      syncStatus = 'Saved on this device · syncing';
      message = null;
      unawaited(_backgroundSync());
    } catch (_) {
      // The repository writes encrypted data locally before attempting cloud
      // sync, so an offline write is still a successful local save.
      syncStatus = 'Saved on this device · waiting to sync';
      message = null;
    }
    notifyListeners();
  }

  Future<void> delete(VaultRecord record) async {
    try {
      await _repository.delete(record);
      syncStatus = 'Deleted here · syncing';
      message = null;
      unawaited(_backgroundSync());
    } catch (_) {
      syncStatus = 'Deleted here · waiting to sync';
    }
    notifyListeners();
  }

  Future<void> sync() async {
    _syncRetryTimer?.cancel();
    _syncRetryTimer = null;
    syncStatus = 'Syncing';
    notifyListeners();
    await _backgroundSync();
  }

  Future<void> _backgroundSync() {
    final current = _syncInFlight;
    if (current != null) {
      _syncAgain = true;
      return current;
    }

    final task = _runBackgroundSync();
    late final Future<void> trackedTask;
    trackedTask = task.whenComplete(() {
      if (identical(_syncInFlight, trackedTask)) _syncInFlight = null;
      if (_syncAgain && phase == AppPhase.ready) {
        _syncAgain = false;
        scheduleMicrotask(() => unawaited(_backgroundSync()));
      }
    });
    _syncInFlight = trackedTask;
    return trackedTask;
  }

  Future<void> _runBackgroundSync() async {
    try {
      // Firebase can take longer to acknowledge a large encrypted record.
      // Let the database write finish instead of abandoning it at 12 seconds.
      await _repository.sync();
      if (phase == AppPhase.ready) {
        final pending = _repository.pendingBackupCount;
        syncStatus = pending == 0 ? 'Synced' : '$pending waiting to upload';
        message = null;
        if (pending == 0) {
          _syncRetryCount = 0;
          _syncRetryTimer?.cancel();
          _syncRetryTimer = null;
        } else {
          _scheduleBackgroundRetry();
        }
        notifyListeners();
      }
    } on VaultResetDetectedException {
      _syncRetryTimer?.cancel();
      _syncRetryTimer = null;
      if (phase == AppPhase.ready) {
        phase = AppPhase.needsRecovery;
        message = 'This vault changed on another device. Enter your recovery key to continue.';
        syncStatus = 'Vault reset on another device';
        notifyListeners();
      }
    } catch (error, stackTrace) {
      if (phase == AppPhase.ready) {
        _captureFirebaseDiagnostic(error, stackTrace, 'Realtime Database sync');
        if (_isRealtimeConnectionError(error)) {
          // A timeout can happen even if the initial `.info/connected=false`
          // event was missed (for example after an external picker resumes).
          // Restart the socket and let the normal connection listener retry.
          unawaited(_repository.recoverRealtimeConnection());
          _scheduleRealtimeRecovery();
        }
        final pending = _repository.pendingBackupCount;
        syncStatus = pending == 0
            ? _syncFailureStatus(error)
            : 'Saved here · ${_syncFailureStatus(error)} · $pending pending';
        _scheduleBackgroundRetry();
        notifyListeners();
      }
    }
  }

  bool _isRealtimeConnectionError(Object error) {
    if (error is TimeoutException) return true;
    if (error is! FirebaseException) return false;
    final code = error.code.toLowerCase();
    final message = (error.message ?? '').toLowerCase();
    return code.contains('network') ||
        code.contains('unavailable') ||
        code.contains('disconnected') ||
        message.contains('connection') ||
        message.contains('offline');
  }

  void _scheduleRealtimeRecovery() {
    if (_connectionRecoveryTimer != null ||
        (phase != AppPhase.ready && phase != AppPhase.error) ||
        user == null) {
      return;
    }
    final index = _connectionRetryCount.clamp(
      0,
      _connectionRetryDelays.length - 1,
    );
    final delay = _connectionRetryDelays[index];
    _connectionRetryCount++;
    _connectionRecoveryTimer = Timer(delay, () {
      _connectionRecoveryTimer = null;
      if ((phase != AppPhase.ready && phase != AppPhase.error) ||
          user == null) {
        return;
      }
      unawaited(_recoverRealtimeConnection());
    });
  }

  Future<void> _recoverRealtimeConnection() async {
    try {
      var connected = await _repository.ensureRealtimeConnection(
        timeout: const Duration(seconds: 8),
      );
      if (!connected) {
        await _repository.recoverRealtimeConnection();
        connected = await _repository.ensureRealtimeConnection(
          timeout: const Duration(seconds: 8),
        );
      }
      _wasRealtimeConnected = connected;
      if (connected) {
        _connectionRetryCount = 0;
        if (phase == AppPhase.ready) {
          unawaited(_backgroundSync());
        } else if (phase == AppPhase.error) {
          await retryOpen();
        }
        notifyListeners();
        return;
      }
    } catch (_) {
      _wasRealtimeConnected = false;
    }
    _scheduleRealtimeRecovery();
    notifyListeners();
  }

  void _scheduleBackgroundRetry() {
    if (phase != AppPhase.ready || _syncRetryTimer != null) return;
    final index = _syncRetryCount.clamp(0, _syncRetryDelays.length - 1);
    final delay = _syncRetryDelays[index];
    _syncRetryCount++;
    _syncRetryTimer = Timer(delay, () {
      _syncRetryTimer = null;
      if (phase == AppPhase.ready) {
        unawaited(_backgroundSync());
      }
    });
  }

  Future<void> signOut() async {
    _syncRetryTimer?.cancel();
    _syncRetryTimer = null;
    _connectionRecoveryTimer?.cancel();
    _connectionRecoveryTimer = null;
    _connectionRetryCount = 0;
    _syncAgain = false;
    _driveTransferTimer?.cancel();
    _driveTransferTimer = null;
    driveTransferStarting = false;
    await _connectionSubscription?.cancel();
    _connectionSubscription = null;
    _wasRealtimeConnected = false;
    recoveryKeyBackupStatus = RecoveryKeyBackupStatus.checking;
    await _repository.signOut();
    user = null;
    message = null;
    syncStatus = 'Saved on this device';
    phase = AppPhase.signedOut;
    notifyListeners();
  }

  String _readableError(Object error) {
    if (error is FirebaseException) return error.message ?? error.code;
    return error.toString().replaceFirst('Exception: ', '');
  }

  String _driveErrorMessage(Object error) {
    if (DriveAttachmentException.isOfflineError(error)) {
      return 'Could not reach Google Drive. Check the internet connection; the file remains on this device.';
    }
    if (error is DriveAttachmentException &&
        (error.statusCode == 401 || error.statusCode == 403)) {
      return 'Google Drive access is needed. Reconnect the signed-in Google account and try again.';
    }
    return 'Google Drive could not complete this request. Try again.';
  }

  String _syncFailureStatus(Object error) {
    if (error is FirebaseException) {
      final code = error.code.toLowerCase();
      if (code.contains('permission') || code.contains('unauth')) {
        return 'Firebase access denied';
      }
      if (code.contains('network') ||
          code.contains('unavailable') ||
          code.contains('disconnected')) {
        return 'Waiting for Firebase Database';
      }
      return 'Firebase error · ${error.code}';
    }
    if (error is TimeoutException) return 'Waiting for Firebase Database';
    return 'Sync failed';
  }

  void _captureFirebaseDiagnostic(
    Object error,
    StackTrace stackTrace,
    String operation,
  ) {
    final details = StringBuffer()
      ..writeln('ONE KEY FIREBASE DIAGNOSTIC')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Operation: $operation')
      ..writeln('Exception type: ${error.runtimeType}')
      ..writeln('Realtime connection: $_wasRealtimeConnected');
    if (error is FirebaseException) {
      details
        ..writeln('Plugin: ${error.plugin}')
        ..writeln('Code: ${error.code}')
        ..writeln('Message: ${error.message ?? '(none)'}');
    }
    details
      ..writeln('Error: $error')
      ..writeln('Stack trace:')
      ..write(stackTrace);
    _firebaseDiagnostic = details.toString().trimRight();
  }

  @override
  void dispose() {
    _syncRetryTimer?.cancel();
    _connectionRecoveryTimer?.cancel();
    _driveTransferTimer?.cancel();
    unawaited(_connectionSubscription?.cancel());
    super.dispose();
  }
}
