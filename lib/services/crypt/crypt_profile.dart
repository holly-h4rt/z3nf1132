import 'crypt_config.dart';

/// Encrypted configuration file (a complete configuration of a set of "name + master password +
/// salt + file name encoding/suffix")
///
/// A file is equivalent to a remote configuration of rclone crypt. Users can save multiple files on
/// the "Encryption Settings" page to use different keys for different files/folders.
///
/// ⚠️ Password and salt are the **only** credentials for decryption by this App: once lost or
/// incorrectly changed, the corresponding ciphertext will be permanently undecipherable. Therefore
/// [CryptProfile] is only saved in FlutterSecureStorage (Android Keystore) and is never written to
/// SharedPreferences in plain text.
class CryptProfile {
  /// File unique ID (UUID v4 short version)
  final String id;

  /// File name (visible to users, **unique in the entire database**, trim + ignore case when
  /// comparing)
  final String name;

  /// master password
  final String password;

  /// Add salt (second password, can be empty)
  final String? salt;

  final FilenameEncryption filenameEncryption;
  final bool directoryNameEncryption;
  final FilenameEncoding filenameEncoding;

  /// Encrypted file suffix (default `.bin`, can be an empty string)
  final String encryptedSuffix;

  /// Creation time (milliseconds)
  final int createdAtMs;

  /// Whether it is the "current default file" (the one used when creating a new encrypted/unbound
  /// path)
  final bool isActive;

  const CryptProfile({
    required this.id,
    required this.name,
    required this.password,
    this.salt,
    this.filenameEncryption = FilenameEncryption.standard,
    this.directoryNameEncryption = true,
    this.filenameEncoding = FilenameEncoding.base32,
    this.encryptedSuffix = '.bin',
    this.createdAtMs = 0,
    this.isActive = false,
  });

  /// Generate new ID (timestamp + random number, does not rely on uuid package)
  static String newId() {
    final now = DateTime.now().microsecondsSinceEpoch;
    final rnd = (now ^ (now >> 32)) & 0x7fffffff;
    return 'p${now.toRadixString(36)}${rnd.toRadixString(36)}';
  }

  factory CryptProfile.fromJson(Map<String, dynamic> json) {
    return CryptProfile(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      password: json['password'] as String? ?? '',
      salt: json['salt'] as String?,
      filenameEncryption: FilenameEncryption.values.firstWhere(
        (e) => e.name == (json['filenameEncryption'] as String? ?? 'standard'),
        orElse: () => FilenameEncryption.standard,
      ),
      directoryNameEncryption: json['directoryNameEncryption'] as bool? ?? true,
      filenameEncoding: FilenameEncoding.values.firstWhere(
        (e) => e.name == (json['filenameEncoding'] as String? ?? 'base32'),
        orElse: () => FilenameEncoding.base32,
      ),
      encryptedSuffix: json['encryptedSuffix'] as String? ?? '.bin',
      createdAtMs: json['createdAtMs'] as int? ?? 0,
      isActive: json['isActive'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'password': password,
        if (salt != null) 'salt': salt,
        'filenameEncryption': filenameEncryption.name,
        'directoryNameEncryption': directoryNameEncryption,
        'filenameEncoding': filenameEncoding.name,
        'encryptedSuffix': encryptedSuffix,
        'createdAtMs': createdAtMs,
        'isActive': isActive,
      };

  CryptProfile copyWith({
    String? id,
    String? name,
    String? password,
    String? salt,
    FilenameEncryption? filenameEncryption,
    bool? directoryNameEncryption,
    FilenameEncoding? filenameEncoding,
    String? encryptedSuffix,
    int? createdAtMs,
    bool? isActive,
  }) {
    return CryptProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      password: password ?? this.password,
      salt: salt ?? this.salt,
      filenameEncryption: filenameEncryption ?? this.filenameEncryption,
      directoryNameEncryption:
          directoryNameEncryption ?? this.directoryNameEncryption,
      filenameEncoding: filenameEncoding ?? this.filenameEncoding,
      encryptedSuffix: encryptedSuffix ?? this.encryptedSuffix,
      createdAtMs: createdAtMs ?? this.createdAtMs,
      isActive: isActive ?? this.isActive,
    );
  }

  /// Convert to rclone crypt runtime configuration
  RcloneCryptConfig toConfig() => RcloneCryptConfig(
        password: password,
        salt: (salt == null || salt!.isEmpty) ? null : salt,
        filenameEncryption: filenameEncryption,
        directoryNameEncryption: directoryNameEncryption,
        filenameEncoding: filenameEncoding,
        encryptedSuffix: encryptedSuffix,
      );

  /// Name comparison key (trim + lowercase), used for duplication checking
  static String nameKey(String name) => name.trim().toLowerCase();

  @override
  String toString() => 'CryptProfile($id, $name)';
}
