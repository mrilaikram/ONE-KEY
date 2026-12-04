import 'dart:convert';

enum VaultFieldType {
  text,
  username,
  password,
  email,
  phone,
  address,
  name,
  postalCode,
  nic,
  note,
  image,
  document,
}

extension VaultFieldTypeLabel on VaultFieldType {
  String get label => switch (this) {
    VaultFieldType.text => 'Text',
    VaultFieldType.username => 'Username',
    VaultFieldType.password => 'Password',
    VaultFieldType.email => 'Email',
    VaultFieldType.phone => 'Phone',
    VaultFieldType.address => 'Address',
    VaultFieldType.name => 'Name',
    VaultFieldType.postalCode => 'Postal code',
    VaultFieldType.nic => 'NIC / ID number',
    VaultFieldType.note => 'Note',
    VaultFieldType.image => 'Image',
    VaultFieldType.document => 'Document',
  };
}

class VaultAttachment {
  const VaultAttachment({
    required this.id,
    required this.fileName,
    required this.mimeType,
    required this.sizeBytes,
    this.driveFileId,
  });

  final String id;
  final String fileName;
  final String mimeType;
  final int sizeBytes;
  final String? driveFileId;

  bool get isUploaded => driveFileId != null && driveFileId!.isNotEmpty;

  VaultAttachment copyWith({String? driveFileId}) => VaultAttachment(
    id: id,
    fileName: fileName,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    driveFileId: driveFileId ?? this.driveFileId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'fileName': fileName,
    'mimeType': mimeType,
    'sizeBytes': sizeBytes,
    if (driveFileId != null) 'driveFileId': driveFileId,
  };

  factory VaultAttachment.fromJson(Map<String, Object?> json) =>
      VaultAttachment(
        id: json['id'] as String,
        fileName: json['fileName'] as String? ?? 'Attachment',
        mimeType: json['mimeType'] as String? ?? 'application/octet-stream',
        sizeBytes: json['sizeBytes'] as int? ?? 0,
        driveFileId: json['driveFileId'] as String?,
      );
}

class VaultField {
  // The `attachment` argument retains source compatibility with callers that
  // still create a single-file field.
  const VaultField({
    required String label,
    required String value,
    VaultFieldType type = VaultFieldType.text,
    bool protected = false,
    List<VaultAttachment> attachments = const <VaultAttachment>[],
    VaultAttachment? attachment,
  }) : this._(
         label: label,
         value: value,
         type: type,
         protected: protected,
         attachments: attachments,
         legacyAttachment: attachment,
       );

  const VaultField._({
    required this.label,
    required this.value,
    this.type = VaultFieldType.text,
    this.protected = false,
    this.attachments = const <VaultAttachment>[],
    this.legacyAttachment,
  });

  final String label;
  final String value;
  final VaultFieldType type;
  final bool protected;
  final List<VaultAttachment> attachments;
  final VaultAttachment? legacyAttachment;

  List<VaultAttachment> get allAttachments =>
      attachments.isEmpty && legacyAttachment != null
      ? <VaultAttachment>[legacyAttachment!]
      : attachments;

  /// First attachment retained for compatibility with records and callers
  /// written before fields supported multiple files.
  VaultAttachment? get attachment =>
      allAttachments.isEmpty ? null : allAttachments.first;

  bool get requiresBiometric => protected || type == VaultFieldType.password;

  VaultField copyWith({
    List<VaultAttachment>? attachments,
    VaultAttachment? attachment,
  }) => VaultField(
    label: label,
    value: value,
    type: type,
    protected: protected,
    attachments:
        attachments ??
        (attachment == null ? allAttachments : <VaultAttachment>[attachment]),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'label': label,
    'value': value,
    'type': type.name,
    'protected': requiresBiometric,
    if (allAttachments.isNotEmpty)
      'attachments': allAttachments.map((item) => item.toJson()).toList(),
  };

  factory VaultField.fromJson(Map<String, Object?> json) {
    final type = VaultFieldType.values.firstWhere(
      (value) => value.name == json['type'],
      orElse: () => VaultFieldType.text,
    );
    return VaultField(
      label: json['label'] as String? ?? '',
      value: json['value'] as String? ?? '',
      type: type,
      protected:
          (json['protected'] as bool? ?? false) ||
          type == VaultFieldType.password,
      attachments: json['attachments'] is List
          ? (json['attachments'] as List)
                .whereType<Map>()
                .map(
                  (item) => VaultAttachment.fromJson(
                    item.map((key, value) => MapEntry(key.toString(), value)),
                  ),
                )
                .toList(growable: false)
          : json['attachment'] is Map
          ? <VaultAttachment>[
              VaultAttachment.fromJson(
                (json['attachment'] as Map).map(
                  (key, value) => MapEntry(key.toString(), value),
                ),
              ),
            ]
          : const <VaultAttachment>[],
    );
  }
}

class VaultRecord {
  const VaultRecord({
    required this.id,
    required this.title,
    required this.category,
    required this.fields,
    required this.updatedAt,
    this.deleted = false,
  });

  final String id;
  final String title;
  final String category;
  final List<VaultField> fields;
  final int updatedAt;
  final bool deleted;

  VaultRecord copyWith({
    String? title,
    String? category,
    List<VaultField>? fields,
    int? updatedAt,
    bool? deleted,
  }) => VaultRecord(
    id: id,
    title: title ?? this.title,
    category: category ?? this.category,
    fields: fields ?? this.fields,
    updatedAt: updatedAt ?? this.updatedAt,
    deleted: deleted ?? this.deleted,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'title': title,
    'category': category,
    'fields': fields.map((field) => field.toJson()).toList(),
    'updatedAt': updatedAt,
    'deleted': deleted,
  };

  String encode() => jsonEncode(toJson());

  factory VaultRecord.fromJson(Map<String, Object?> json) => VaultRecord(
    id: json['id'] as String,
    title: json['title'] as String? ?? '',
    category: json['category'] as String? ?? 'Other',
    fields: (json['fields'] as List<Object?>? ?? <Object?>[])
        .whereType<Map<Object?, Object?>>()
        .map(
          (field) => VaultField.fromJson(
            field.map((key, value) => MapEntry(key.toString(), value)),
          ),
        )
        .toList(growable: false),
    updatedAt: json['updatedAt'] as int? ?? 0,
    deleted: json['deleted'] as bool? ?? false,
  );
}
