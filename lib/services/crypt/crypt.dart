/// rclone crypt compatible encryption library + CryptVFS encrypted virtual file system
///
/// Fully aligned encryption format with rclone crypt backend, supporting 100% interoperability with
/// encrypted folders created by rclone, OpenList.
///
/// ## Core functions
/// - Filename/directory name encryption (standard/obfuscate/off)
/// - File content streaming encryption/decryption (NACL SecretBox XSalsa20-Poly1305)
/// - Random access (seek) support
/// - Scrypt key derivation
/// - CryptVFS encrypted virtual file system (mount point management, path mapping, automatic encryption and decryption)
/// - In-place encryption/decryption operations
///
/// ## Quick Start
///
/// ```dart import 'package:z3nf113/services/crypt/crypt.dart';
///
/// //Basic encryption
/// final crypt = RcloneCrypt(
///   config: RcloneCryptConfig(
///     password: 'mypassword',
///     filenameEncryption: FilenameEncryption.standard,
///     filenameEncoding: FilenameEncoding.base32,
///     encryptedSuffix: '.bin',
///   ),
/// );
///
/// final encrypted = crypt.encryptFileName('video.mp4'); final decrypted =
/// crypt.decryptFileName(encrypted);
///
/// // CryptVFS encrypted virtual file system
/// final vfs = CryptVFS();
/// vfs.mount(CryptMountPoint(
///   physicalPath: '/path/to/encrypted/folder',
///   config: crypt.config,
/// ));
///
/// final entries = await vfs.listDirectory('/path/to/encrypted/folder'); ```
library;

export 'crypt_config.dart';
export 'scrypt.dart';
export 'filename_cipher.dart';
export 'stream_cipher.dart';
export 'rclone_crypt.dart';
export 'crypt_mount.dart';
export 'crypt_mount_service.dart';
export 'crypt_file.dart';
export 'crypt_operations.dart';
export 'remote_crypt_file.dart';
export 'remote_crypt_directory_lister.dart';
export 'crypt_vfs.dart';
export 'crypt_stream_server.dart';
export 'vault_crypt_service.dart';
export 'vault_import_store.dart';
export 'crypt_profile.dart';
export 'crypt_profile_service.dart';
export 'remote_crypt_auto_assoc.dart';
