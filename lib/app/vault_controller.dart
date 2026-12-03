import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../data/vault_repository.dart';
import '../domain/vault_record.dart';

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

  List<VaultRecord> get records => _repository.records;
  String? get syncError => _repository.lastSyncError;
  int get pendingBackupCount => _repository.pendingBackupCount;
  bool isRecordBackedUp(String id) => _repository.isRecordBackedUp(id);
  String newRecordId() => _repository.newRecordId();

  Timer? _syncRetryTimer;
  Future<void>? _syncInFlight;
  bool _syncAgain = false;
  int _syncRetryCount = 0;

  static const List<Duration> _syncRetryDelays = <Duration>[
    Duration(seconds: 3),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  Future<void> initialize() async {
    user = _repository.currentUser;
    if (user == null) {
      phase = AppPhase.signedOut;
      notifyListeners();
      return;
    }
    await _openUser(user!);
  }

  Future<void> signIn() async {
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
    } catch (error) {
      phase = AppPhase.signedOut;
      message = _readableError(error);
      notifyListeners();
    }
  }

  Future<void> retryOpen() async {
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
          if (phase == AppPhase.ready) unawaited(_backgroundSync());
        case VaultOpenResult.newVault:
          recoveryCode = await _repository.pendingRecoveryCode();
          phase = AppPhase.newRecovery;
        case VaultOpenResult.needsRecovery:
          phase = AppPhase.needsRecovery;
      }
    } catch (error) {
      phase = AppPhase.error;
      message = _readableError(error);
    }
    notifyListeners();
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

  Future<void> resetVault() async {
    final signedInUser = user ?? _repository.currentUser;
    if (signedInUser == null) {
      phase = AppPhase.signedOut;
      notifyListeners();
      return;
    }
    phase = AppPhase.openingVault;
    message = null;
    notifyListeners();
    try {
      await _repository.resetVault(signedInUser);
      user = signedInUser;
      recoveryCode = await _repository.pendingRecoveryCode();
      phase = AppPhase.newRecovery;
      syncStatus = 'New vault created';
    } catch (error) {
      phase = AppPhase.needsRecovery;
      message = 'The vault could not be reset. ${_readableError(error)}';
    }
    notifyListeners();
  }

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
        message = 'This vault was reset on another device. Enter the new recovery key to continue.';
        syncStatus = 'Vault reset on another device';
        notifyListeners();
      }
    } catch (error) {
      if (phase == AppPhase.ready) {
        final pending = _repository.pendingBackupCount;
        syncStatus = pending == 0
            ? _syncFailureStatus(error)
            : 'Saved here · ${_syncFailureStatus(error)} · $pending pending';
        _scheduleBackgroundRetry();
        notifyListeners();
      }
    }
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
    _syncAgain = false;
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

  String _syncFailureStatus(Object error) {
    if (error is FirebaseException) {
      final code = error.code.toLowerCase();
      if (code.contains('permission') || code.contains('unauth')) {
        return 'Firebase access denied';
      }
      if (code.contains('network') ||
          code.contains('unavailable') ||
          code.contains('disconnected')) {
        return 'Waiting for connection';
      }
      return 'Firebase error · ${error.code}';
    }
    if (error is TimeoutException) return 'Waiting for Firebase connection';
    return 'Sync failed';
  }

  @override
  void dispose() {
    _syncRetryTimer?.cancel();
    super.dispose();
  }
}
