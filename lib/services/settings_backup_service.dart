import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../models/network_connection_model.dart';
import '../services/network_connections_service.dart';
import '../services/remote/remote_client.dart';
import '../services/remote/ftp_client.dart';
import '../services/remote/sftp_client.dart';
import '../services/remote/webdav_client.dart';
import '../services/remote/lan_client.dart';
import '../services/remote/saf_client.dart';
import '../services/backup_secrets_codec.dart';
import '../services/crypt/crypt_mount_service.dart';
import '../services/crypt/crypt_profile.dart';
import '../services/crypt/crypt_profile_service.dart';

class BackupFileInfo {
  final String name;
  final String path;
  final int size;
  final DateTime modified;

  BackupFileInfo({
    required this.name,
    required this.path,
    required this.size,
    required this.modified,
  });
}

/// Recovery results: In addition to success, the recovery status of sensitive blocks must also be
/// exposed. Issue #79 Post-encrypted backup is not allowed to be skipped: success=false when the
/// password fails and no settings are changed; secretsRestored is only used for result statistics
/// and UI copywriting.
class SettingsRestoreResult {
  final bool success;

  /// Whether the backup file contains encryption-sensitive blocks (v2 and contains secrets)
  final bool hasSecrets;

  /// Whether the sensitive block was successfully recovered (= false and hasSecrets = true means it
  /// was skipped by the user or the password has not passed)
  final bool secretsRestored;

  const SettingsRestoreResult({
    required this.success,
    this.hasSecrets = false,
    this.secretsRestored = false,
  });
}

class SettingsBackupService {
  static const String defaultBackupDirPath =
      '/storage/emulated/0/Z3nF113/Backups/Settings';
  static const String _backupFileNamePrefix = 'z3nf113_settings_backup';
  static const String _backupDirPrefKey = 'settings_backup_dir_path';

  /// Backup file format version: v2 = {schema, settings, secrets?}; v1 = flat prefs table
  static const int _schemaVersion = 2;

  /// Get the currently configured backup directory path (local absolute path or
  /// remote://{connId}|{remotePath})
  static Future<String> getBackupDirPath() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_backupDirPrefKey) ?? defaultBackupDirPath;
  }

  /// Persistent backup directory path
  static Future<void> setBackupDirPath(String path) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_backupDirPrefKey, path);
  }

  /// Determine whether the path is a remote path
  static bool isRemotePath(String path) => path.startsWith('remote://');

  /// Parse the remote path, return (connectionId, remoteDirectoryPath) or null
  static (String connectionId, String remotePath)? parseRemotePath(String path) {
    if (!isRemotePath(path)) return null;
    final payload = path.substring('remote://'.length);
    final sepIndex = payload.indexOf('|');
    if (sepIndex < 0) return null;
    return (payload.substring(0, sepIndex), payload.substring(sepIndex + 1));
  }

  /// Construct remote path string
  static String buildRemotePath(String connectionId, String remotePath) {
    return 'remote://$connectionId|$remotePath';
  }

  /// Create a remote client matching the connection type
  static RemoteClient? _createRemoteClient(NetworkConnectionModel conn) {
    if (conn.type == 'FTP') {
      return FtpRemoteClient(
        host: conn.host,
        port: conn.port,
        username: conn.username,
        password: conn.password,
        proxyType: conn.proxyType,
        proxyHost: conn.proxyHost,
        proxyPort: conn.proxyPort,
        proxyUsername: conn.proxyUsername,
        proxyPassword: conn.proxyPassword,
      );
    } else if (conn.type == 'SFTP') {
      return SftpRemoteClient(
        host: conn.host,
        port: conn.port,
        username: conn.username,
        password: conn.password,
        sshKeyPath: conn.sshKeyPath,
        sshKeyPassword: conn.sshKeyPassword,
        authMethod: conn.authMethod,
        proxyType: conn.proxyType,
        proxyHost: conn.proxyHost,
        proxyPort: conn.proxyPort,
        proxyUsername: conn.proxyUsername,
        proxyPassword: conn.proxyPassword,
      );
    } else if (conn.type == 'WebDav') {
      return WebDavRemoteClient(
        host: conn.host,
        port: conn.port,
        username: conn.username,
        password: conn.password,
        protocol: conn.protocol,
        rootPath: conn.rootPath,
        proxyType: conn.proxyType,
        proxyHost: conn.proxyHost,
        proxyPort: conn.proxyPort,
        proxyUsername: conn.proxyUsername,
        proxyPassword: conn.proxyPassword,
      );
    } else if (NetworkConnectionsService.isSmbType(conn.type)) {
      return LanClient(
        host: conn.host,
        port: conn.port,
        username: conn.username,
        password: conn.password,
        proxyType: conn.proxyType,
        proxyHost: conn.proxyHost,
        proxyPort: conn.proxyPort,
        proxyUsername: conn.proxyUsername,
        proxyPassword: conn.proxyPassword,
      );
    } else if (conn.type == 'saf') {
      return SafRemoteClient(rootUri: conn.rootPath);
    }
    return null;
  }

  /// Find saved remote connections by connection ID
  static NetworkConnectionModel? _findConnection(String id) {
    final connections = NetworkConnectionsService.getConnections();
    try {
      return connections.firstWhere((c) => c.id == id);
    } catch (_) {
      return null;
    }
  }

  /// List all JSON backup files in the specified directory
  static Future<List<BackupFileInfo>> listBackupFiles(String dirPath) async {
    final files = <BackupFileInfo>[];

    if (isRemotePath(dirPath)) {
      final remote = parseRemotePath(dirPath);
      if (remote == null) return files;
      final (connId, remotePath) = remote;
      final conn = _findConnection(connId);
      if (conn == null) return files;

      final client = _createRemoteClient(conn);
      if (client == null) return files;

      try {
        await client.connect();
        final items = await client.listDirectory(remotePath);
        for (final item in items) {
          if (item.isDirectory) continue;
          if (!item.name.toLowerCase().endsWith('.json')) continue;
          files.add(BackupFileInfo(
            name: item.name,
            path: buildRemotePath(connId, item.path),
            size: item.size,
            modified: item.modified,
          ));
        }
      } catch (_) {
        // ignore
      } finally {
        try {
          await client.disconnect();
        } catch (_) {}
      }
    } else {
      final dir = Directory(dirPath);
      if (!await dir.exists()) return files;
      final entities = await dir.list().toList();
      for (final entity in entities) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.toLowerCase().endsWith('.json')) continue;
        final stat = await entity.stat();
        files.add(BackupFileInfo(
          name: name,
          path: entity.path,
          size: stat.size,
          modified: stat.modified,
        ));
      }
    }

    files.sort((a, b) => b.modified.compareTo(a.modified));
    return files;
  }

  /// Generate backup file name with date and time
  static String _generateBackupFileName() {
    final now = DateTime.now();
    final ts =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}';
    return '${_backupFileNamePrefix}_$ts.json';
  }

  /// Sensitive key blacklist: These keys contain credentials/passwords/tokens/access hashes and
  /// never enter clear text JSON. Option A (2026-10-03 user decision): They are entered into the
  /// `secrets` encryption block as a whole, encrypted with the backup password entered by the user
  /// and then written to disk (see BackupSecretsCodec); leaving the password blank = sensitive
  /// items will not be backed up.
  static const Set<String> _sensitivePrefKeys = {
    // Safe/remote guard access credentials (scrypt+salt hash, not clear text, but also encrypted block)
    'vault_salt',
    'vault_password_hash',
    'vault_password_scheme',
    'vault_v2_pwcheck',
    'remote_guard_salt',
    'remote_guard_hash',
    // FTP Server password
    'ftp_password',
    // Web share access password
    'web_share_password',
    // VirusTotal API Key
    'virustotal_api_key',
  };

  /// Back up all current SharedPreferences settings to the JSON file.
  ///
  /// [passphrase] Backup password: When non-empty, encrypt sensitive credentials
  /// ([_sensitivePrefKeys] + remote connection password/SSH password + mount point password +
  /// encrypted file) into the `secrets` block; leave blank = only back up non-sensitive settings
  /// (the file structure is exactly the same as the old v1 flat format).
  static Future<bool> backupSettings(
    BuildContext context, {
    String? passphrase,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final allPrefs = prefs.getKeys();
      final Map<String, dynamic> backupData = {};

      // Exclude the backup path itself to avoid restoring the old backup directory path after recovery;
      // Sensitive keys are unified into secrets encrypted blocks (with password) or not backed up as a whole (without password)
      final keysToBackup = allPrefs
          .where((k) => k != _backupDirPrefKey && !_sensitivePrefKeys.contains(k))
          .toList();

      for (final key in keysToBackup) {
        final value = prefs.get(key);
        backupData[key] = value;
      }

      final String jsonString;
      final hasPassphrase = passphrase != null && passphrase.isNotEmpty;
      if (hasPassphrase) {
        final secretsPayload = await _collectSecretsPayload(prefs);
        final secretsBlock =
            await BackupSecretsCodec.encrypt(secretsPayload, passphrase);
        jsonString = const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
          'schema': _schemaVersion,
          'settings': backupData,
          'secrets': secretsBlock,
        });
      } else {
        // No password: maintain the flat structure of v1, and old versions of applications can be restored
        jsonString = const JsonEncoder.withIndent('  ').convert(backupData);
      }

      final dirPath = await getBackupDirPath();
      final fileName = _generateBackupFileName();

      if (isRemotePath(dirPath)) {
        final remote = parseRemotePath(dirPath);
        if (remote == null) throw Exception('Invalid remote backup path');
        final (connId, remotePath) = remote;
        final conn = _findConnection(connId);
        if (conn == null) throw Exception('Remote connection not found');

        final client = _createRemoteClient(conn);
        if (client == null) throw Exception('Unsupported remote connection type');

        // Make sure the remote directory exists
        await client.connect();
        try {
          await client.createDirectory(remotePath);
        } catch (_) {
          // Directory may already exist, ignore
        }

        final tempDir = await getTemporaryDirectory();
        final tempFile = File(p.join(tempDir.path, fileName));
        await tempFile.writeAsString(jsonString);

        final targetRemotePath = remotePath.endsWith('/') ? '$remotePath$fileName' : '$remotePath/$fileName';
        await client.uploadFile(tempFile.path, targetRemotePath, (_) {});
        await tempFile.delete();
        try {
          await client.disconnect();
        } catch (_) {}
      } else {
        final backupDir = Directory(dirPath);
        if (!await backupDir.exists()) {
          await backupDir.create(recursive: true);
        }
        final backupFile = File(p.join(backupDir.path, fileName));
        await backupFile.writeAsString(jsonString);
      }

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).ui_backup_success)),
        );
      }
      return true;
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).ui_backup_failed(e.toString()))),
        );
      }
      return false;
    }
  }

  /// Collect sensitive information payload (which will be fully encrypted before being written to
  /// disk).
  ///
  /// Covers four types of credentials:
  /// 1. prefs sensitive keys (access control hash/ftp/web_share/token, etc.)
  /// 2. Remote connection password + SSH private key password (FlutterSecureStorage)
  /// 3. Encrypted mount point password (FlutterSecureStorage, aligned according to physical path)
  /// 4. Encrypted configuration file + path binding (CryptProfile multi-password architecture)
  static Future<Map<String, dynamic>> _collectSecretsPayload(
    SharedPreferences prefs,
  ) async {
    final prefsSecrets = <String, dynamic>{};
    for (final key in _sensitivePrefKeys) {
      final value = prefs.get(key);
      if (value != null) prefsSecrets[key] = value;
    }

    Map<String, dynamic> connectionCredentials = {};
    try {
      connectionCredentials =
          NetworkConnectionsService.exportAllCredentials().map(
        (id, secrets) => MapEntry(id, <String, dynamic>{...secrets}),
      );
    } catch (_) {}

    Map<String, dynamic> mountPasswords = {};
    try {
      mountPasswords = await CryptMountService.exportPasswords();
    } catch (_) {}

    String? cryptProfiles;
    String? cryptProfileBindings;
    try {
      final profiles = await CryptProfileService.instance.loadProfiles();
      if (profiles.isNotEmpty) {
        cryptProfiles = jsonEncode(profiles.map((pr) => pr.toJson()).toList());
      }
      final bindings = await CryptProfileService.instance.loadBindings();
      if (bindings.isNotEmpty) {
        cryptProfileBindings = jsonEncode(bindings);
      }
    } catch (_) {}

    return <String, dynamic>{
      'prefs': prefsSecrets,
      'connection_credentials': connectionCredentials,
      'mount_passwords': mountPasswords,
      if (cryptProfiles != null) 'crypt_profiles': cryptProfiles,
      if (cryptProfileBindings != null) 'crypt_profile_bindings': cryptProfileBindings,
    };
  }

  /// Write the decrypted sensitive information payload back to each storage (prefs / secure
  /// storage). Each segment is independently fault-tolerant: failure of one segment does not affect
  /// the recovery of the rest.
  static Future<void> _applySecrets(Map<String, dynamic> secrets) async {
    final prefs = await SharedPreferences.getInstance();

    final prefsSecrets = secrets['prefs'];
    if (prefsSecrets is Map<String, dynamic>) {
      for (final entry in prefsSecrets.entries) {
        final key = entry.key;
        final value = entry.value;
        try {
          if (value is String) {
            await prefs.setString(key, value);
          } else if (value is int) {
            await prefs.setInt(key, value);
          } else if (value is double) {
            await prefs.setDouble(key, value);
          } else if (value is bool) {
            await prefs.setBool(key, value);
          } else if (value is List) {
            await prefs.setStringList(key, value.cast<String>());
          }
        } catch (_) {}
      }
    }

    final creds = secrets['connection_credentials'];
    if (creds is Map<String, dynamic>) {
      try {
        await NetworkConnectionsService.importAllCredentials(creds);
      } catch (_) {}
    }

    final mounts = secrets['mount_passwords'];
    if (mounts is Map<String, dynamic>) {
      try {
        await CryptMountService.restorePasswords(mounts);
      } catch (_) {}
    }

    final profilesRaw = secrets['crypt_profiles'];
    if (profilesRaw is String && profilesRaw.isNotEmpty) {
      try {
        final list = jsonDecode(profilesRaw);
        if (list is List) {
          final profiles = list
              .whereType<Map<String, dynamic>>()
              .map(CryptProfile.fromJson)
              .toList();
          await CryptProfileService.instance.saveProfiles(profiles);
        }
      } catch (_) {}
    }

    final bindingsRaw = secrets['crypt_profile_bindings'];
    if (bindingsRaw is String && bindingsRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(bindingsRaw);
        if (decoded is Map) {
          await CryptProfileService.instance.saveBindings(
            decoded.map((k, v) => MapEntry(k.toString(), v.toString())),
          );
        }
      } catch (_) {}
    }
  }

  /// Restore settings to SharedPreferences from JSON backup file.
  ///
  /// [askPassphrase]: When backing up the `secrets` encrypted block, the service calls back the UI
  /// to get the password; Return null/empty string = user cancels ⇒ The entire restore is invalid
  /// (no settings are written, issue #79); [wrongPassphrase] = The last password was wrong, and the
  /// UI should prompt for re-entry. Password verification is completed before any disk writes, and
  /// encrypted backups must enter the correct password before they can be restored. v1 legacy flat
  /// backups (no secrets block) are not affected.
  static Future<SettingsRestoreResult> restoreSettings(
    BuildContext context,
    String filePath, {
    Future<String?> Function(bool wrongPassphrase)? askPassphrase,
  }) async {
    try {
      if (!filePath.toLowerCase().endsWith('.json')) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).ui_restore_invalid_file)),
          );
        }
        return const SettingsRestoreResult(success: false);
      }

      String jsonString;
      if (isRemotePath(filePath)) {
        final remote = parseRemotePath(filePath);
        if (remote == null) throw Exception('Invalid remote backup path');
        final (connId, remotePath) = remote;
        final conn = _findConnection(connId);
        if (conn == null) throw Exception('Remote connection not found');

        final client = _createRemoteClient(conn);
        if (client == null) throw Exception('Unsupported remote connection type');

        await client.connect();
        final tempDir = await getTemporaryDirectory();
        final tempFile = File(p.join(tempDir.path, p.basename(remotePath)));
        await client.downloadFile(remotePath, tempFile.path, (_) {});
        jsonString = await tempFile.readAsString();
        await tempFile.delete();
        try {
          await client.disconnect();
        } catch (_) {}
      } else {
        final file = File(filePath);
        if (!await file.exists()) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(L10n.of(context).ui_restore_invalid_file)),
            );
          }
          return const SettingsRestoreResult(success: false);
        }
        jsonString = await file.readAsString();
      }

      final decoded = jsonDecode(jsonString);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid backup file');
      }

      // v2: {schema, settings, secrets?}; v1 (legacy/no password): flat prefs table
      Map<String, dynamic> backupData;
      Map<String, dynamic>? secretsBlock;
      if (decoded['schema'] == _schemaVersion &&
          decoded['settings'] is Map<String, dynamic>) {
        backupData = decoded['settings'] as Map<String, dynamic>;
        final rawSecrets = decoded['secrets'];
        if (rawSecrets is Map<String, dynamic>) secretsBlock = rawSecrets;
      } else {
        backupData = decoded;
      }

      final prefs = await SharedPreferences.getInstance();

      // ── issue #79: Encrypted backups must first decrypt sensitive blocks before allowing changes to local settings ──
      // The old implementation first calls prefs.clear() and then asks for the password. Even though all sensitive data is lost when the user skips/cancels,
      // But it still returns success=true and restarts - exactly what issue #79 reported "It doesn't matter if you don't enter the password."
      // Restored.” According to the maintainer's reply in #79: You must enter the correct password to encrypt the backup file
      // to recover. Therefore, password verification and decryption are placed before writing:
      // · Password cancellation/leaving blank ⇒ The entire recovery is invalid, and prefs remains unchanged;
      // · Password error ⇒ Retry; Sensitive block damaged ⇒ Overall failure without changing settings.
      Map<String, dynamic>? decryptedSecrets;
      if (secretsBlock != null) {
        if (askPassphrase == null) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                  content: Text(L10n.of(context).ui_restore_passphrase_required)),
            );
          }
          return SettingsRestoreResult(success: false, hasSecrets: true);
        }
        var wrong = false;
        while (true) {
          final pass = await askPassphrase(wrong);
          if (pass == null || pass.isEmpty) {
            // User cancellation: the entire restore is invalid, and the above prefs has not been moved.
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                    content:
                        Text(L10n.of(context).ui_restore_passphrase_required)),
              );
            }
            return SettingsRestoreResult(success: false, hasSecrets: true);
          }
          try {
            decryptedSecrets =
                await BackupSecretsCodec.decrypt(secretsBlock, pass);
            break;
          } on BackupPassphraseException {
            wrong = true;
          } on FormatException {
            // Sensitive block damage: no retry, overall failure without changing any settings
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(L10n.of(context)
                      .ui_restore_failed(L10n.of(context).ui_restore_invalid_file)),
                ),
              );
            }
            return SettingsRestoreResult(success: false, hasSecrets: true);
          }
        }
      }

      // At this point the password has been verified (or the backup itself does not contain sensitive blocks) before writing begins.
      await prefs.clear();

      // item-by-item recovery
      for (final entry in backupData.entries) {
        final key = entry.key;
        final value = entry.value;

        if (value is String) {
          await prefs.setString(key, value);
        } else if (value is int) {
          await prefs.setInt(key, value);
        } else if (value is double) {
          await prefs.setDouble(key, value);
        } else if (value is bool) {
          await prefs.setBool(key, value);
        } else if (value is List) {
          await prefs.setStringList(key, value.cast<String>());
        }
      }

      // Restore password for encrypted mount points to FlutterSecureStorage (compatible with older v1 backups)
      try {
        final cryptPasswords = backupData['_crypt_mount_passwords'];
        if (cryptPasswords is Map<String, dynamic>) {
          // Resave the mount point configuration (will trigger password writing to FlutterSecureStorage)
          final mounts = await CryptMountService.loadMountPoints();
          for (final m in mounts) {
            final savedPw = cryptPasswords[m.physicalPath];
            if (savedPw is String && savedPw.isNotEmpty) {
              final updated = m.copyWith(password: savedPw);
              await CryptMountService.addMountPoint(updated);
            }
          }
        }
      } catch (_) {}

      // Apply verified and decrypted sensitive blocks (including remote connection passwords, safe configurations, etc.)
      if (decryptedSecrets != null) {
        await _applySecrets(decryptedSecrets);
      }

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).ui_restore_success)),
        );
      }
      return SettingsRestoreResult(
        success: true,
        hasSecrets: secretsBlock != null,
        secretsRestored: decryptedSecrets != null,
      );
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).ui_restore_failed(e.toString()))),
        );
      }
      return const SettingsRestoreResult(success: false);
    }
  }
}
