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
  };
}

class VaultField {
  const VaultField({
    required this.label,
    required this.value,
    this.type = VaultFieldType.text,
    this.protected = false,
  });

  final String label;
  final String value;
  final VaultFieldType type;
  final bool protected;

  bool get requiresBiometric => protected || type == VaultFieldType.password;

  Map<String, Object?> toJson() => <String, Object?>{
    'label': label,
    'value': value,
    'type': type.name,
    'protected': requiresBiometric,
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
