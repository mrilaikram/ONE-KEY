import 'package:flutter/services.dart';

class DriveBackgroundPlatform {
  static const MethodChannel _channel = MethodChannel(
    'onekey/drive_background',
  );

  Future<bool> ensureNotificationPermission() async =>
      await _channel.invokeMethod<bool>('ensureNotificationPermission') ??
      false;

  Future<void> startTransfer({
    required String accessToken,
    required String folderId,
    required List<Map<String, Object?>> tasks,
  }) => _channel.invokeMethod<void>('startTransfer', <String, Object?>{
    'accessToken': accessToken,
    'folderId': folderId,
    'tasks': tasks,
  });

  Future<Map<String, Object?>> readState() async {
    final value = await _channel.invokeMapMethod<String, Object?>(
      'getTransferState',
    );
    return value ?? const <String, Object?>{};
  }

  Future<List<Map<String, Object?>>> readResults() async {
    final values = await _channel.invokeListMethod<Object?>(
      'readTransferResults',
    );
    return <Map<String, Object?>>[
      for (final value in values ?? const <Object?>[])
        if (value is Map)
          value.map((key, item) => MapEntry(key.toString(), item)),
    ];
  }

  Future<void> acknowledgeResults(List<String> keys) =>
      _channel.invokeMethod<void>('ackTransferResults', <String, Object?>{
        'keys': keys,
      });
}
