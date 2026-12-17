/// Remote encrypted directory enumeration (client decrypted file name)
///
/// Get the ciphertext name on the backend through [RemoteClient.listDirectory], and then use
/// [RcloneCrypt] to decrypt the file name/directory name locally, so the list shows the real name
/// after decryption, and no file content is downloaded (zero network content traffic, zero key
/// outgoing).
///
/// The entry virtual path is unified as `cryptremote://{connId}|{serverEncryptedPath}` for
/// streaming decryption ([CryptStreamServer]) and subsequent navigation reuse.
library;

import '../remote/remote_client.dart';
import 'crypt_mount.dart';
import 'crypt_operations.dart';
import 'rclone_crypt.dart';

class RemoteCryptDirectoryLister {
  final CryptMountPoint _mount;
  final RemoteClient _client;

  RemoteCryptDirectoryLister(this._mount, this._client);

  /// Enumerate remote encrypted directories
  ///
  /// [virtualDirPath] Virtual directory path (`cryptremote://{connId}|{serverEncryptedPath}`).
  /// When [onlyEncrypted] is true, only entries whose file names/directory names can be successfully decrypted are returned.
  /// Used in the safe "encrypted in place" list to avoid showing normal unencrypted files on the backend as encrypted.
  Future<List<CryptFileEntry>> listDirectory(
    String virtualDirPath, {
    bool showHidden = false,
    bool onlyEncrypted = false,
  }) async {
    final serverPath = _mount.virtualToRemoteServerPath(virtualDirPath);
    final items = await _client.listDirectory(serverPath);

    final entries = <CryptFileEntry>[];
    for (final item in items) {
      final physicalName = item.name;

      // Skip rclone crypt configuration file
      if (physicalName == 'rclone.conf' || physicalName == '.rclone.conf') {
        continue;
      }

      String virtualName;
      var decryptionSucceeded = false;
      try {
        virtualName = item.isDirectory
            ? _mount.crypt.decryptDirName(physicalName)
            : _mount.crypt.decryptFileName(physicalName);
        decryptionSucceeded = true;
      } catch (_) {
        // Decryption failed, may not be an encrypted entry, keep the original name
        virtualName = physicalName;
      }

      if (onlyEncrypted && !decryptionSucceeded) continue;
      if (!showHidden && virtualName.startsWith('.')) continue;

      final childVirtualPath =
          'cryptremote://${_mount.remoteConnId}|${item.path}';

      var size = item.size;
      if (!item.isDirectory && decryptionSucceeded) {
        // Only ciphertext entries convert server-side bytes into decrypted size; ordinary files (in the mixed directory
        // (plaintext that coexists with ciphertext) directly use the size reported by the server, otherwise it will be displayed as 0.
        try {
          size = calculateDecryptedSize(item.size);
        } catch (_) {
          size = item.size;
        }
      }

      entries.add(CryptFileEntry(
        name: virtualName,
        virtualPath: childVirtualPath,
        physicalPath: childVirtualPath,
        isDirectory: item.isDirectory,
        size: size,
        modified: item.modified,
        isEncrypted: decryptionSucceeded,
      ));
    }

    entries.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return entries;
  }
}
