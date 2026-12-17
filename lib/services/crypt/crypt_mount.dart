/// CryptVFS mount point model and management
///
/// The mount point is a local directory configured for rclone crypt encryption. Within the mount
/// point, file names and file contents are automatically encrypted/decrypted.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'rclone_crypt.dart';

/// Encrypted mount point
class CryptMountPoint {
  /// The physical path of the mount point (the directory where the encrypted files are actually
  /// stored)
  final String physicalPath;

  /// Encryption configuration (password, salt, filename encryption mode, etc.)
  final RcloneCryptConfig config;

  /// Mount point name (for display)
  final String name;

  /// rclone crypt encryptor example
  late final RcloneCrypt crypt;

  /// Whether it is sandbox mode (encrypted files are moved to a dedicated sandbox directory in
  /// sandbox mode)
  final bool isSandboxMode;

  // ── Remote encrypted directory (client decryption, v1 read-only) ──────────────────────────────
  //
  // The ciphertext is stored on the original backend (SFTP/WebDAV/SMB/FTP) and is pulled in chunks by the client and decrypted.
  // Difference from local mount point: there is no disk physical path, [physicalPath] for remote mount point
  // This is the virtual root `cryptremote://{connId}|{serverBasePath}`.

  /// Remote connection id (corresponding to the connection in [NetworkConnectionsService])
  final String? remoteConnId;

  /// The **ciphertext** root directory on the server side (its content is the rclone crypt
  /// encryption name)
  final String? remoteBasePath;

  /// Encryption profile id used (used to retrieve password/salt by profile)
  final String? remoteProfileId;

  CryptMountPoint({
    required this.physicalPath,
    required this.config,
    String? name,
    this.isSandboxMode = false,
    this.remoteConnId,
    this.remoteBasePath,
    this.remoteProfileId,
  }) : name = name ?? (remoteBasePath ?? p.basename(physicalPath)) {
    crypt = RcloneCrypt(config: config);
  }

  /// Create a **remote** encrypted mount point (the ciphertext is in the backend and the client
  /// decrypts it).
  factory CryptMountPoint.remote({
    required String connId,
    required String basePath,
    required RcloneCryptConfig config,
    String? profileId,
    String? name,
  }) {
    return CryptMountPoint(
      physicalPath: 'cryptremote://$connId|$basePath',
      config: config,
      name: name ?? basePath,
      remoteConnId: connId,
      remoteBasePath: basePath,
      remoteProfileId: profileId,
    );
  }

  /// Whether to remote (client-side decryption) mount point
  bool get isRemote => remoteConnId != null && remoteBasePath != null;

  /// Virtual root of the remote mount point: `cryptremote://{connId}|{serverBasePath}`
  String get remoteVirtualRoot => 'cryptremote://$remoteConnId|$remoteBasePath';

  /// Restore the virtual path (`cryptremote://{connId}|{serverEncryptedPath}`) to the real path
  /// (ciphertext name) of the server and pass it to [RemoteClient] for remote enumeration/streaming
  /// decryption.
  String virtualToRemoteServerPath(String virtualPath) {
    final sep = virtualPath.indexOf('|');
    if (sep < 0) return virtualPath;
    return virtualPath.substring(sep + 1);
  }

  /// Create a copy and modify specified fields
  CryptMountPoint copyWith({
    String? physicalPath,
    RcloneCryptConfig? config,
    String? name,
    bool? isSandboxMode,
    String? password,
    String? remoteConnId,
    String? remoteBasePath,
    String? remoteProfileId,
  }) {
    // When only password is passed (such as _loadMountsWithPassword is rebuilt with the current safe password),
    // A copy must be derived from an existing config. The old way of writing `config!` is when config is null
    // A Null check exception will be thrown, causing the overall import/list loading to fail.
    final baseConfig = config ?? this.config;
    final connId = remoteConnId ?? this.remoteConnId;
    final basePath = remoteBasePath ?? this.remoteBasePath;
    final profId = remoteProfileId ?? this.remoteProfileId;
    final String phys;
    if (remoteConnId != null && remoteBasePath != null) {
      // Recompute virtual root when explicitly changing remote backend
      phys = 'cryptremote://$remoteConnId|$remoteBasePath';
    } else {
      phys = physicalPath ?? this.physicalPath;
    }
    return CryptMountPoint(
      physicalPath: phys,
      config: password != null ? baseConfig.copyWith(password: password) : baseConfig,
      name: name ?? this.name,
      isSandboxMode: isSandboxMode ?? this.isSandboxMode,
      remoteConnId: connId,
      remoteBasePath: basePath,
      remoteProfileId: profId,
    );
  }

  /// Determine whether the given path is within this mount point
  bool containsPath(String path) {
    // Remote mount points: match by virtual root prefix (`://` cannot be handled by p.normalize).
    if (isRemote) {
      final root = remoteVirtualRoot;
      return path == root || path.startsWith('$root/');
    }
    final normalizedPhysical = p.normalize(physicalPath);
    final normalizedPath = p.normalize(path);
    if (normalizedPath == normalizedPhysical) return true;
    // Use p.separator instead of hardcoding '/': normalize is followed by a backslash on Windows,
    // Hardcoding '/' will cause the subpath to never match (Android/Linux does not have this problem).
    return normalizedPath.startsWith(normalizedPhysical + p.separator);
  }

  /// Convert virtual path (decrypted relative path) to physical path (encrypted absolute path)
  String virtualToPhysical(String virtualPath) {
    final relative = p.relative(virtualPath, from: physicalPath);
    if (relative == '.' || relative.isEmpty) {
      return physicalPath;
    }

    // Segmented encryption path
    final segments = p.split(relative);
    final encryptedSegments = <String>[];

    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      final isLast = i == segments.length - 1;

      if (isLast) {
        // The last paragraph may be a file (with suffix) or a directory (without suffix)
        // Here, the file name is encrypted (plus suffix), which will be processed during directory enumeration.
        encryptedSegments.add(crypt.encryptFileName(segment));
      } else {
        // The middle section is the directory
        encryptedSegments.add(crypt.encryptDirName(segment));
      }
    }

    return p.join(physicalPath, p.joinAll(encryptedSegments));
  }

  /// Convert physical path (encrypted absolute path) to virtual path (decrypted relative path)
  String physicalToVirtual(String physicalPath) {
    final relative = p.relative(physicalPath, from: this.physicalPath);
    if (relative == '.' || relative.isEmpty) {
      return physicalPath;
    }

    final segments = p.split(relative);
    final decryptedSegments = <String>[];

    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      try {
        // First try to decrypt by file name (the suffix will be automatically removed)
        decryptedSegments.add(crypt.decryptFileName(segment));
      } catch (_) {
        try {
          // Try decrypting by directory name again
          decryptedSegments.add(crypt.decryptDirName(segment));
        } catch (_) {
          // Decryption failed, original text retained
          decryptedSegments.add(segment);
        }
      }
    }

    return p.join(this.physicalPath, p.joinAll(decryptedSegments));
  }

  /// Analyze the physical path that actually exists on the disk corresponding to the virtual path
  /// (asynchronous, with full coverage).
  ///
  /// ⚠️ Why can’t you just use [virtualToPhysical]:
  /// `virtualToPhysical` re-encrypts the virtual name to get the ciphertext name, `decryptFileName` is
  /// Decrypt the ciphertext name to get the virtual name. The two are not symmetrical - when decrypting, the encryption suffix will be stripped off first and then decoded.
  /// When encrypting, a suffix will be appended according to the configuration. So when the mount point is configured with "File Name Encoding/Encryption Suffix"
  /// When it is inconsistent with the one used when the file was originally encrypted (typical scenario:
  /// · OpenList uses base64 + **empty suffix**, and the local mount point configuration is still `.bin`;
  /// · After the user clears the suffix in the encryption settings, this application file was previously encrypted with `.bin`),
  /// Directory enumeration (using decryptFileName) can display the decrypted name normally, but
  /// `virtualToPhysical` The calculated name does not exist on disk → when opening the file File.exists()
  /// is false → the picture cannot be opened, and the audio and video have a non-existent path and cannot be played.
  ///
  /// Bottom line priority:
  /// 1. The virtual path itself exists → the file is already in plain text (decrypted) and can be used directly;
  /// 2. `virtualToPhysical` result exists → normal mapping;
  /// 3. `virtualToPhysical` The result exists after adding and subtracting suffixes → The compatible suffix configuration is inconsistent;
  /// 4. Scan the parent directory and look for entries with "decrypted name == virtual basename"
  /// (The enumeration logic of CryptDirectoryLister is the inverse operation of each other and will definitely hit);
  /// 5. If neither exists, the mapping result will be returned (the caller will judge it as empty/report an error by itself).
  Future<String> resolvePhysicalPath(String virtualPath) async {
    // 1) Decrypted plain text files/directories
    if (await _pathExists(virtualPath)) return virtualPath;

    // 2) Standard mapping
    String mapped;
    try {
      mapped = virtualToPhysical(virtualPath);
    } catch (_) {
      return virtualPath;
    }
    if (await _pathExists(mapped)) return mapped;

    // 3) The suffix is inconsistent: try to remove/add the configured encryption suffix
    //
    // ⚠️ Directory scenarios must have this step: the directory name in rclone does not have an encryption suffix.
    // But virtualToPhysical uses encryptFileName (suffix will be added) for the last paragraph.
    // So the path calculated by "Enter the encrypted folder" must not exist. After removing the suffix, it is the directory ciphertext name.
    final suffix = config.encryptedSuffix;
    if (suffix.isNotEmpty) {
      final withoutSuffix = mapped.endsWith(suffix)
          ? mapped.substring(0, mapped.length - suffix.length)
          : mapped;
      if (withoutSuffix != mapped && await _pathExists(withoutSuffix)) {
        return withoutSuffix;
      }
      final withSuffix = mapped.endsWith(suffix) ? mapped : '$mapped$suffix';
      if (withSuffix != mapped && await _pathExists(withSuffix)) {
        return withSuffix;
      }
    }

    // 4) Directory scanning to find out: reverse search by decrypted name
    try {
      final parent = Directory(p.dirname(virtualPath));
      if (await parent.exists()) {
        final target = p.basename(virtualPath);
        await for (final entity in parent.list()) {
          final name = p.basename(entity.path);
          if (name == target) return entity.path;
          try {
            if (crypt.decryptFileName(name) == target) return entity.path;
          } catch (_) {}
          try {
            if (crypt.decryptDirName(name) == target) return entity.path;
          } catch (_) {}
        }
      }
    } catch (_) {}

    return mapped;
  }

  /// Whether the path exists as a file or directory.
  ///
  /// ⚠️ Can't just use `File(path).exists()`: it will always be false for **directories**, which
  /// will make [resolvePhysicalPath] skip the correct mapping, fall back to expensive directory
  /// scans, and even return a non-existent path if the scan also fails.
  static Future<bool> _pathExists(String path) async {
    try {
      if (await File(path).exists()) return true;
    } catch (_) {}
    try {
      if (await Directory(path).exists()) return true;
    } catch (_) {}
    return false;
  }

  /// Serialized to JSON (for persistent storage, without password)
  Map<String, dynamic> toJson() {
    return {
      'physicalPath': physicalPath,
      'name': name,
      'isSandboxMode': isSandboxMode,
      'config': config.toJson(),
      if (remoteConnId != null) 'remoteConnId': remoteConnId,
      if (remoteBasePath != null) 'remoteBasePath': remoteBasePath,
      if (remoteProfileId != null) 'remoteProfileId': remoteProfileId,
    };
  }

  /// Deserialize from JSON (requires additional password)
  factory CryptMountPoint.fromJson(Map<String, dynamic> json, String password) {
    return CryptMountPoint(
      physicalPath: json['physicalPath'] as String,
      name: json['name'] as String?,
      isSandboxMode: json['isSandboxMode'] as bool? ?? false,
      config: RcloneCryptConfig.fromJson(json['config'] as Map<String, dynamic>, password),
      remoteConnId: json['remoteConnId'] as String?,
      remoteBasePath: json['remoteBasePath'] as String?,
      remoteProfileId: json['remoteProfileId'] as String?,
    );
  }
}

/// Mount point manager
///
/// Manage all encrypted mount points and provide mount/unmount/query functions.
class CryptMountManager {
  final List<CryptMountPoint> _mountPoints = [];

  /// All mount points (read-only view)
  List<CryptMountPoint> get mountPoints => List.unmodifiable(_mountPoints);

  /// Mount an encrypted directory
  void mount(CryptMountPoint mountPoint) {
    final existing = _findMountPoint(mountPoint.physicalPath);
    if (existing != null) {
      throw StateError('Path already mounted: ${mountPoint.physicalPath}');
    }
    _mountPoints.add(mountPoint);
  }

  /// Unmount an encrypted directory
  bool unmount(String physicalPath) {
    final index = _mountPoints.indexWhere((m) => p.equals(m.physicalPath, physicalPath));
    if (index >= 0) {
      _mountPoints.removeAt(index);
      return true;
    }
    return false;
  }

  /// Find the mount point containing the given path
  CryptMountPoint? findMountPointForPath(String path) {
    CryptMountPoint? bestMatch;
    for (final mount in _mountPoints) {
      if (mount.containsPath(path)) {
        if (bestMatch == null ||
            mount.physicalPath.length > bestMatch.physicalPath.length) {
          bestMatch = mount;
        }
      }
    }
    return bestMatch;
  }

  /// Determine whether the path is within any mount point
  bool isEncryptedPath(String path) {
    return findMountPointForPath(path) != null;
  }

  /// Find the mount point of the specified physical path
  CryptMountPoint? _findMountPoint(String physicalPath) {
    for (final mount in _mountPoints) {
      if (p.equals(mount.physicalPath, physicalPath)) {
        return mount;
      }
    }
    return null;
  }

  /// Unmount all mount points
  void unmountAll() {
    _mountPoints.clear();
  }
}
