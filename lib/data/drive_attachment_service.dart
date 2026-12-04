import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:mime/mime.dart';

class DriveAttachmentService {
  DriveAttachmentService({http.Client? client})
    : _client = client ?? http.Client();

  static const String driveScope = 'https://www.googleapis.com/auth/drive.file';
  static const String _folderMime = 'application/vnd.google-apps.folder';
  static const String _filesEndpoint =
      'https://www.googleapis.com/drive/v3/files';
  static const String _uploadEndpoint =
      'https://www.googleapis.com/upload/drive/v3/files';
  final http.Client _client;

  Future<bool> hasInternetConnection() async {
    final uri = Uri.parse(_filesEndpoint).replace(
      queryParameters: const <String, String>{
        'fields': 'files(id)',
        'pageSize': '1',
      },
    );
    try {
      // An HTTP response (including 401/403 without an access token) proves
      // the phone can reach Google's API. Firebase connectivity is unrelated.
      await _client
          .get(
            uri,
            headers: const <String, String>{'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 4));
      return true;
    } on SocketException {
      return false;
    } on HandshakeException {
      return false;
    } on HttpException {
      return false;
    } on TimeoutException {
      return false;
    } on http.ClientException {
      return false;
    }
  }

  Future<String> findOrCreateFolder(String accessToken) async {
    final query =
        "name='One Key' and mimeType='$_folderMime' and trashed=false";
    final listUri = Uri.parse(_filesEndpoint).replace(
      queryParameters: <String, String>{
        'q': query,
        'fields': 'files(id,name)',
        'spaces': 'drive',
        'pageSize': '100',
      },
    );
    final listed = await _client.get(listUri, headers: _headers(accessToken));
    _requireSuccess(listed.statusCode, listed.body);
    final files = (jsonDecode(listed.body) as Map<String, dynamic>)['files'];
    if (files is List && files.isNotEmpty) {
      final id = (files.first as Map<String, dynamic>)['id'] as String?;
      if (id != null && id.isNotEmpty) return id;
    }

    final created = await _client.post(
      Uri.parse(_filesEndpoint),
      headers: <String, String>{
        ..._headers(accessToken),
        'Content-Type': 'application/json; charset=utf-8',
      },
      body: jsonEncode(<String, Object?>{
        'name': 'One Key',
        'mimeType': _folderMime,
      }),
    );
    _requireSuccess(created.statusCode, created.body);
    final folderId =
        (jsonDecode(created.body) as Map<String, dynamic>)['id'] as String?;
    if (folderId == null || folderId.isEmpty) {
      throw const DriveAttachmentException(
        'Google Drive did not return the One Key folder ID.',
      );
    }
    return folderId;
  }

  Future<String> upload({
    required String accessToken,
    required String folderId,
    required String attachmentId,
    required String path,
    required String fileName,
    required String mimeType,
    required void Function(double progress) onProgress,
  }) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const DriveAttachmentException(
        'The selected file is no longer on this phone.',
      );
    }
    final size = await file.length();
    final type = mimeType.isEmpty
        ? (lookupMimeType(fileName) ?? 'application/octet-stream')
        : mimeType;
    final start = await _client.post(
      Uri.parse('$_uploadEndpoint?uploadType=resumable'),
      headers: <String, String>{
        ..._headers(accessToken),
        'Content-Type': 'application/json; charset=utf-8',
        'X-Upload-Content-Type': type,
        'X-Upload-Content-Length': '$size',
      },
      body: jsonEncode(<String, Object?>{
        'name': fileName,
        'mimeType': type,
        'parents': <String>[folderId],
        'appProperties': <String, String>{'oneKeyAttachmentId': attachmentId},
      }),
    );
    if (start.statusCode != 200 && start.statusCode != 201) {
      _requireSuccess(start.statusCode, start.body);
    }
    final location = start.headers['location'];
    if (location == null || location.isEmpty) {
      throw const DriveAttachmentException(
        'Google Drive did not start the file upload.',
      );
    }

    final request = http.StreamedRequest('PUT', Uri.parse(location))
      ..contentLength = size
      ..headers.addAll(<String, String>{
        ..._headers(accessToken),
        'Content-Type': type,
        if (size > 0) 'Content-Range': 'bytes 0-${size - 1}/$size',
      });
    var sent = 0;
    final stream = file.openRead().map((chunk) {
      sent += chunk.length;
      onProgress(size == 0 ? 1 : (sent / size).clamp(0, 1));
      return chunk;
    });
    final responseFuture = _client.send(request);
    await request.sink.addStream(stream);
    await request.sink.close();
    final response = await responseFuture;
    final responseBody = await response.stream.bytesToString();
    if (response.statusCode != 200 && response.statusCode != 201) {
      _requireSuccess(response.statusCode, responseBody);
    }
    final fileId =
        (jsonDecode(responseBody) as Map<String, dynamic>)['id'] as String?;
    if (fileId == null || fileId.isEmpty) {
      throw const DriveAttachmentException(
        'Google Drive completed the upload without returning a file ID.',
      );
    }
    onProgress(1);
    return fileId;
  }

  Future<void> download({
    required String accessToken,
    required String fileId,
    required String destination,
    required void Function(double progress) onProgress,
  }) async {
    final request = http.Request(
      'GET',
      Uri.parse('$_filesEndpoint/${Uri.encodeComponent(fileId)}?alt=media'),
    )..headers.addAll(_headers(accessToken));
    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final body = await response.stream.bytesToString();
      _requireSuccess(response.statusCode, body);
    }
    final expected =
        int.tryParse(response.headers['content-length'] ?? '') ?? 0;
    var received = 0;
    final output = File(destination).openWrite();
    try {
      await output.addStream(
        response.stream.map((chunk) {
          received += chunk.length;
          if (expected > 0) onProgress((received / expected).clamp(0, 1));
          return chunk;
        }),
      );
      await output.flush();
      onProgress(1);
    } finally {
      await output.close();
    }
  }

  Future<void> delete({
    required String accessToken,
    required String fileId,
  }) async {
    final response = await _client.delete(
      Uri.parse('$_filesEndpoint/${Uri.encodeComponent(fileId)}'),
      headers: _headers(accessToken),
    );
    if (response.statusCode != 204 && response.statusCode != 404) {
      _requireSuccess(response.statusCode, response.body);
    }
  }

  Future<List<DriveFolderFile>> listFilesInFolder({
    required String accessToken,
    required String folderId,
  }) async {
    final files = <DriveFolderFile>[];
    String? pageToken;
    do {
      final uri = Uri.parse(_filesEndpoint).replace(
        queryParameters: <String, String>{
          'q':
              "'${folderId.replaceAll("'", r"\'")}' in parents and trashed=false",
          'fields': 'nextPageToken,files(id,name)',
          'spaces': 'drive',
          'pageSize': '1000',
          if (pageToken case final String token) 'pageToken': token,
        },
      );
      final response = await _client.get(uri, headers: _headers(accessToken));
      _requireSuccess(response.statusCode, response.body);
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      final values = result['files'];
      if (values is List) {
        for (final value in values) {
          if (value is! Map) continue;
          final id = value['id'] as String?;
          if (id == null || id.isEmpty) continue;
          files.add(
            DriveFolderFile(id: id, name: value['name'] as String? ?? ''),
          );
        }
      }
      pageToken = result['nextPageToken'] as String?;
    } while (pageToken != null && pageToken.isNotEmpty);
    return files;
  }

  Map<String, String> _headers(String token) => <String, String>{
    'Authorization': 'Bearer $token',
    'Accept': 'application/json',
  };

  void _requireSuccess(int status, String body) {
    if (status >= 200 && status < 300) return;
    var message = 'Google Drive request failed ($status).';
    try {
      final error = (jsonDecode(body) as Map<String, dynamic>)['error'];
      if (error is Map && error['message'] is String) {
        message = error['message'] as String;
      }
    } catch (_) {
      // Keep the status-only message for non-JSON responses.
    }
    throw DriveAttachmentException(message, statusCode: status);
  }
}

class DriveFolderFile {
  const DriveFolderFile({required this.id, required this.name});

  final String id;
  final String name;
}

class DriveAttachmentException implements Exception {
  const DriveAttachmentException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;

  static bool isOfflineError(Object error) =>
      error is SocketException ||
      error is HandshakeException ||
      error is HttpException ||
      error is TimeoutException ||
      error is http.ClientException;

  @override
  String toString() => message;
}
