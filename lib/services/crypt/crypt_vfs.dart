/// CryptVFS - Encrypted Virtual File System
///
/// Based on the rclone crypt compatible encryption core library, a virtual file system layer is
/// provided. The files and folders in the encrypted mount point can be operated like ordinary files
/// in this application, but they will be ciphertext when opened with other file managers.
///
/// ## Core functions
/// - Mount point management: mount/unmount encrypted directories
/// - Path mapping: virtual path (after decryption) <-> physical path (after encryption)
/// - File operations: random reading and writing of encrypted files (automatic encryption and decryption)
/// - Directory enumeration: automatically decrypt file names when listing encrypted directories
/// - In-place encryption and decryption: encrypt ordinary files/folders into crypt format, or decrypt them back
///
/// ## Usage example
///
/// ```dart // Create CryptVFS instance final vfs = CryptVFS();
///
/// //Mount encrypted directory
/// final mount = CryptMountPoint(
///   physicalPath: '/storage/emulated/0/MyEncryptedFolder',
///   config: RcloneCryptConfig(
///     password: 'mypassword',
///     filenameEncryption: FilenameEncryption.standard,
///     filenameEncoding: FilenameEncoding.base32,
///     encryptedSuffix: '.bin',
///   ),
/// );
/// vfs.mount(mount);
///
/// // Enumerate encrypted directories (automatically decrypt file names)
/// final entries = await vfs.listDirectory('/storage/emulated/0/MyEncryptedFolder');
/// for (final entry in entries) {
///   print('${entry.name} (${entry.size} bytes)');
/// }
///
/// // Read encrypted file (automatic decryption)
/// final file = await vfs.openFile(
///   '/storage/emulated/0/MyEncryptedFolder/document.txt',
///   mode: CryptFileMode.read,
/// );
/// final content = await file.read(0, 1024);
/// await file.close();
///
/// // Encrypt ordinary files in place await
/// vfs.encryptFile('/storage/emulated/0/MyEncryptedFolder/photo.jpg'); ```
library;

import 'crypt_mount.dart';
import 'crypt_file.dart';
import 'crypt_operations.dart';

export 'crypt_config.dart';
export 'crypt_mount.dart';
export 'crypt_file.dart';
export 'crypt_operations.dart';
export 'rclone_crypt.dart';
export 'scrypt.dart';
export 'stream_cipher.dart';
export 'filename_cipher.dart';

/// Encrypted virtual file system
class CryptVFS {
  final CryptMountManager _mountManager = CryptMountManager();

  /// All mount points (read-only view)
  List<CryptMountPoint> get mountPoints => _mountManager.mountPoints;

  /// Mount encrypted directory
  void mount(CryptMountPoint mountPoint) {
    _mountManager.mount(mountPoint);
  }

  /// Uninstall encrypted directory
  bool unmount(String physicalPath) {
    return _mountManager.unmount(physicalPath);
  }

  /// Find the mount point containing the given path
  CryptMountPoint? findMountPoint(String path) {
    return _mountManager.findMountPointForPath(path);
  }

  /// Determine whether the path is within any encrypted mount point
  bool isEncryptedPath(String path) {
    return _mountManager.isEncryptedPath(path);
  }

  /// Convert virtual path (after decryption) to physical path (after encryption)
  ///
  /// If the path is not within any mount point, the original path is returned.
  String virtualToPhysical(String virtualPath) {
    final mount = _mountManager.findMountPointForPath(virtualPath);
    if (mount == null) return virtualPath;
    return mount.virtualToPhysical(virtualPath);
  }

  /// Convert physical path (after encryption) to virtual path (after decryption)
  ///
  /// If the path is not within any mount point, the original path is returned.
  String physicalToVirtual(String physicalPath) {
    final mount = _mountManager.findMountPointForPath(physicalPath);
    if (mount == null) return physicalPath;
    return mount.physicalToVirtual(physicalPath);
  }

  /// Enumerate encrypted directories (automatically decrypt file names)
  ///
  /// [virtualDirPath] Decrypted directory path (virtual path) [showHidden] Whether to display
  /// hidden files
  ///
  /// If the path is not within any mount point, throws an exception.
  Future<List<CryptFileEntry>> listDirectory(
    String virtualDirPath, {
    bool showHidden = false,
  }) async {
    final mount = _mountManager.findMountPointForPath(virtualDirPath);
    if (mount == null) {
      throw StateError('Path is not in any encrypted mount point: $virtualDirPath');
    }

    final lister = CryptDirectoryLister(mount);
    return lister.listDirectory(virtualDirPath, showHidden: showHidden);
  }

  /// Open encrypted files for reading and writing (automatic encryption and decryption)
  ///
  /// [virtualPath] Decrypted file path (virtual path) [mode] Open mode
  /// (read-only/write-only/append)
  ///
  /// If the path is not within any mount point, throws an exception.
  Future<CryptFile> openFile(
    String virtualPath, {
    CryptFileMode mode = CryptFileMode.read,
  }) async {
    final mount = _mountManager.findMountPointForPath(virtualPath);
    if (mount == null) {
      throw StateError('Path is not in any encrypted mount point: $virtualPath');
    }

    final physicalPath = mount.virtualToPhysical(virtualPath);
    return CryptFile.open(physicalPath, mount.crypt, mode: mode);
  }

  /// Encrypt individual files in place
  ///
  /// Encrypt ordinary files into crypt format. After encryption, the original files are replaced
  /// with encrypted files. The file must be within the mount point.
  Future<String> encryptFile(String sourcePath) async {
    final mount = _mountManager.findMountPointForPath(sourcePath);
    if (mount == null) {
      throw StateError('Path is not in any encrypted mount point: $sourcePath');
    }

    final operations = CryptOperations(mount);
    return operations.encryptFile(sourcePath);
  }

  /// Decrypt individual files in place
  ///
  /// Decrypt the crypt-encrypted file into a normal file. After decryption, the original file is
  /// replaced with the decrypted file. The file must be within the mount point.
  Future<String> decryptFile(String encryptedPath) async {
    final mount = _mountManager.findMountPointForPath(encryptedPath);
    if (mount == null) {
      throw StateError('Path is not in any encrypted mount point: $encryptedPath');
    }

    final operations = CryptOperations(mount);
    return operations.decryptFile(encryptedPath);
  }

  /// Encrypt folders in place (recursively encrypt all files and subfolders)
  Future<void> encryptDirectory(
    String sourceDirPath, {
    void Function(int processed, int total)? onProgress,
  }) async {
    final mount = _mountManager.findMountPointForPath(sourceDirPath);
    if (mount == null) {
      throw StateError('Path is not in any encrypted mount point: $sourceDirPath');
    }

    final operations = CryptOperations(mount);
    return operations.encryptDirectory(sourceDirPath, onProgress: onProgress);
  }

  /// Decrypt folders in place (recursively decrypt all files and subfolders)
  Future<void> decryptDirectory(
    String encryptedDirPath, {
    void Function(int processed, int total)? onProgress,
  }) async {
    final mount = _mountManager.findMountPointForPath(encryptedDirPath);
    if (mount == null) {
      throw StateError('Path is not in any encrypted mount point: $encryptedDirPath');
    }

    final operations = CryptOperations(mount);
    return operations.decryptDirectory(encryptedDirPath, onProgress: onProgress);
  }

  /// Unmount all mount points
  void unmountAll() {
    _mountManager.unmountAll();
  }
}
