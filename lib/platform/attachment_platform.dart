import 'package:flutter/services.dart';

class PickedAttachment {
  const PickedAttachment({
    required this.path,
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
  });

  final String path;
  final String name;
  final String mimeType;
  final int sizeBytes;

  factory PickedAttachment.fromMap(Map<Object?, Object?> map) =>
      PickedAttachment(
        path: map['path']! as String,
        name: map['name'] as String? ?? 'Attachment',
        mimeType: map['mimeType'] as String? ?? 'application/octet-stream',
        sizeBytes: map['sizeBytes'] as int? ?? 0,
      );
}

class AttachmentPlatform {
  static const MethodChannel _channel = MethodChannel('onekey/attachments');

  static Future<PickedAttachment?> pickImage({required bool camera}) async {
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      'pickImage',
      <String, Object?>{'camera': camera},
    );
    return result == null ? null : PickedAttachment.fromMap(result);
  }

  static Future<List<PickedAttachment>> pickImages() async {
    final result = await _channel.invokeListMethod<Object?>('pickImages');
    return (result ?? const <Object?>[])
        .map(
          (item) =>
              PickedAttachment.fromMap(Map<Object?, Object?>.from(item as Map)),
        )
        .toList(growable: false);
  }

  static Future<PickedAttachment?> pickDocument() async {
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      'pickDocument',
    );
    return result == null ? null : PickedAttachment.fromMap(result);
  }

  static Future<List<PickedAttachment>> pickDocuments() async {
    final result = await _channel.invokeListMethod<Object?>('pickDocuments');
    return (result ?? const <Object?>[])
        .map(
          (item) =>
              PickedAttachment.fromMap(Map<Object?, Object?>.from(item as Map)),
        )
        .toList(growable: false);
  }

  static Future<String> newDownloadPath(String id, String name) async =>
      (await _channel.invokeMethod<String>(
        'newAttachmentPath',
        <String, Object?>{'id': id, 'name': name},
      ))!;

  static Future<void> openFile(String path, String mimeType) =>
      _channel.invokeMethod<void>('openFile', <String, Object?>{
        'path': path,
        'mimeType': mimeType,
      });

  static Future<void> shareFile(String path, String mimeType) =>
      _channel.invokeMethod<void>('shareFile', <String, Object?>{
        'path': path,
        'mimeType': mimeType,
      });

  static Future<void> deleteFile(String path) => _channel.invokeMethod<void>(
    'deleteFile',
    <String, Object?>{'path': path},
  );
}
