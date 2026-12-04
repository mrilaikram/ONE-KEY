import 'vault_record.dart';

class LocalAttachment {
  const LocalAttachment({
    required this.id,
    required this.path,
    required this.status,
    this.driveFileId,
  });

  final String id;
  final String path;
  final String status;
  final String? driveFileId;
}

class PendingDriveAttachment {
  const PendingDriveAttachment({
    required this.id,
    required this.recordId,
    required this.recordTitle,
    required this.label,
    required this.attachment,
    required this.path,
  });

  final String id;
  final String recordId;
  final String recordTitle;
  final String label;
  final VaultAttachment attachment;
  final String path;
}
