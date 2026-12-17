import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/network_connection_model.dart';
import 'remote/remote_client.dart';
import 'remote/ftp_client.dart';
import 'remote/sftp_client.dart';
import 'remote/smart_fallback_client.dart';
import 'remote/webdav_client.dart';
import 'remote/lan_client.dart';
import 'remote/saf_client.dart';

/// Remote connection protocol type (parsed from `NetworkConnectionModel.type`).
enum RemoteProtocolKind { sftp, ftp, webdav, smb, saf }

/// Resolve protocol type from `NetworkConnectionModel.type`.
///
/// ⚠️ `type` Field **values are not uniform**:
/// - FTP / SFTP / WebDav / saf stores fixed English constants (`_selectedType` = protocol name in the wizard);
/// - **SMB stores a localized label**; older versions also stored `SMB` / `Samba` / `CIFS`.
/// Therefore, always use lowercase ** to include ** matching, and never write string equivalent comparisons (there will be a mismatch after changing the language, which has caused
/// "SMB exclusive UI completely disappears when editing old connections").
///
/// Sequence requirements: `sftp` must precede `ftp` (`sftp` itself contains the substring `ftp`).
RemoteProtocolKind? detectRemoteProtocolKind(String? type) {
  if (type == null) return null;
  final t = type.toLowerCase();
  if (t.contains('sftp')) return RemoteProtocolKind.sftp;
  if (t.contains('saf')) return RemoteProtocolKind.saf;
  if (t.contains('smb') || t.contains('samba') || t.contains('cifs')) {
    return RemoteProtocolKind.smb;
  }
  if (t.contains('dav') || t.contains('web')) return RemoteProtocolKind.webdav;
  if (t.contains('ftp')) return RemoteProtocolKind.ftp;
  return null;
}

class NetworkConnectionsService {
  static const String _keyConnections = 'network_connections';
  static SharedPreferences? _prefs;

  static Future<void> init() async {
    _prefs ??= await SharedPreferences.getInstance();
    await _loadSecretsFromSecureStorage();
    await _migratePlaintextCredentialsIfNeeded();
  }

  /// Load the saved credentials in secure storage into the memory cache at startup for synchronized
  /// [getConnections] hydration use.
  static Future<void> _loadSecretsFromSecureStorage() async {
    final str = _prefs?.getString(_keyConnections);
    if (str == null || str.isEmpty) return;
    try {
      final list = json.decode(str) as List<dynamic>;
      for (final raw in list) {
        final id = (raw as Map<String, dynamic>)['id'] as String?;
        if (id == null || _secrets.containsKey(id)) continue;
        try {
          final value = await _secure.read(key: _credKey(id));
          if (value != null && value.isNotEmpty) {
            final decoded = json.decode(value) as Map<String, dynamic>;
            _secrets[id] = {
              'password': (decoded['password'] as String?) ?? '',
              'sshKeyPassword': (decoded['sshKeyPassword'] as String?) ?? '',
              'proxyPassword': (decoded['proxyPassword'] as String?) ?? '',
            };
          }
        } catch (_) {
          // A single read failure only affects the credential hydration of the connection and does not block startup.
        }
      }
    } catch (_) {}
  }

  static List<NetworkConnectionModel> getConnections() {
    if (_prefs == null) return [];
    final str = _prefs!.getString(_keyConnections);
    if (str == null || str.isEmpty) return [];
    try {
      final list = json.decode(str) as List<dynamic>;
      return list
          .map((e) => _hydrateCredentials(NetworkConnectionModel.fromJson(e as Map<String, dynamic>)))
          .toList();
    } catch (_) {
      return [];
    }
  }

  // ── Secure storage of credentials ────────────────────────────────────────────────────
  //
  // Connection password / SSH The private key password is highly sensitive data and was historically stored in plain text JSON
  // SharedPreferences (can be exported by cloud backup/adb backup). Now move in uniformly
  // FlutterSecureStorage（Android Keystore / iOS Keychain），SharedPreferences
  // Only the desensitized connection metadata is retained. `init()` Complete the old data migration in one go.

  static const FlutterSecureStorage _secure = FlutterSecureStorage();
  static String _credKey(String id) => 'rc_cred_$id';

  /// Connection id → {password, sshKeyPassword} (memory cache, populated during init)
  static final Map<String, Map<String, String>> _secrets = {};

  static NetworkConnectionModel _hydrateCredentials(NetworkConnectionModel conn) {
    final secrets = _secrets[conn.id];
    if (secrets == null) return conn;
    return NetworkConnectionModel(
      id: conn.id,
      name: conn.name,
      type: conn.type,
      host: conn.host,
      port: conn.port,
      username: conn.username,
      password: conn.password.isNotEmpty ? conn.password : (secrets['password'] ?? ''),
      rootPath: conn.rootPath,
      protocol: conn.protocol,
      sshKeyPath: conn.sshKeyPath,
      sshKeyPassword: conn.sshKeyPassword ?? secrets['sshKeyPassword'],
      authMethod: conn.authMethod,
      // issue #80: The proxy configuration must be hydrated with the connection object. Previously I had only backfilled
      // proxyPassword, proxyType/host/port/username is thrown as null here,
      // As a result, "the test connection goes through the proxy, and after saving and opening, the direct connection times out."
      proxyType: conn.proxyType,
      proxyHost: conn.proxyHost,
      proxyPort: conn.proxyPort,
      proxyUsername: conn.proxyUsername,
      proxyPassword: conn.proxyPassword ?? secrets['proxyPassword'],
    );
  }

  static Future<void> _storeCredentials(NetworkConnectionModel conn) async {
    _secrets[conn.id] = {
      'password': conn.password,
      'sshKeyPassword': conn.sshKeyPassword ?? '',
      'proxyPassword': conn.proxyPassword ?? '',
    };
    try {
      await _secure.write(key: _credKey(conn.id), value: json.encode(_secrets[conn.id]));
    } catch (_) {
      // Secure storage retains the memory cache when writing fails, and this session is still available; it will be retried next time it is saved.
    }
  }

  static Future<void> _deleteCredentials(String id) async {
    _secrets.remove(id);
    try {
      await _secure.delete(key: _credKey(id));
    } catch (_) {}
  }

  /// Backup export: Credentials for all connections (id → {password, sshKeyPassword}).
  ///
  /// It is only called by the global backup link; the return value must be encrypted by the backup
  /// password (see BackupSecretsCodec) before being written to the disk, and must not be written
  /// into any file or log in clear text.
  static Map<String, Map<String, String>> exportAllCredentials() {
    return _secrets.map(
      (id, secrets) => MapEntry(id, Map<String, String>.from(secrets)),
    );
  }

  /// Backup restore import: write back to the memory cache and drop into FlutterSecureStorage one
  /// by one.
  ///
  /// [credentials] looks like {id: {password, sshKeyPassword}} (from the decrypted
  /// connection_credentials section of the backup JSON). It doesn't matter if the connection id
  /// that does not exist yet is written. The credentials are aligned by id with the subsequently
  /// restored connection metadata.
  static Future<void> importAllCredentials(
    Map<String, dynamic> credentials,
  ) async {
    for (final entry in credentials.entries) {
      final value = entry.value;
      if (value is! Map) continue;
      final secrets = <String, String>{
        'password': (value['password'] as String?) ?? '',
        'sshKeyPassword': (value['sshKeyPassword'] as String?) ?? '',
        // issue #80: The proxy password is also a sensitive credential and needs to be secure along with the backup and restore.
        // storage, otherwise SOCKS5 connections that require authentication will fail after recovery.
        'proxyPassword': (value['proxyPassword'] as String?) ?? '',
      };
      _secrets[entry.key] = secrets;
      try {
        await _secure.write(key: _credKey(entry.key), value: json.encode(secrets));
      } catch (_) {
        // secure storage retains the memory cache when writing fails, and the session is still available
      }
    }
  }

  /// One-time migration: Move the old plain text password stored in SharedPreferences to secure
  /// storage, and rewrite JSON to the desensitized version (password / sshKeyPassword is blank).
  static Future<void> _migratePlaintextCredentialsIfNeeded() async {
    final str = _prefs?.getString(_keyConnections);
    if (str == null || str.isEmpty) return;
    try {
      final list = json.decode(str) as List<dynamic>;
      var migrated = false;
      for (final raw in list) {
        final map = raw as Map<String, dynamic>;
        final id = map['id'] as String?;
        if (id == null) continue;
        final password = (map['password'] as String?) ?? '';
        final sshKeyPassword = map['sshKeyPassword'] as String?;
        final proxyPassword = map['proxyPassword'] as String?;
        final hasPlaintext = password.isNotEmpty ||
            (sshKeyPassword != null && sshKeyPassword.isNotEmpty) ||
            (proxyPassword != null && proxyPassword.isNotEmpty);
        if (hasPlaintext) {
          _secrets[id] = {
            'password': password,
            'sshKeyPassword': sshKeyPassword ?? '',
            'proxyPassword': proxyPassword ?? '',
          };
          try {
            await _secure.write(key: _credKey(id), value: json.encode(_secrets[id]));
          } catch (_) {}
          map['password'] = '';
          map['sshKeyPassword'] = null;
          map['proxyPassword'] = null;
          migrated = true;
        }
      }
      if (migrated) {
        await _prefs?.setString(_keyConnections, json.encode(list));
      }
    } catch (_) {
      // Migration failure does not affect startup: the plaintext data is still in place and will be tried again at next startup.
    }
  }

  /// The serialized connection list is desensitized JSON: password / sshKeyPassword does not fall
  /// into SharedPreferences, and real credentials are only stored in secure storage (see
  /// [_storeCredentials]).
  static String _scrubbedJson(List<NetworkConnectionModel> connections) {
    return json.encode(connections.map((e) {
      final map = e.toJson();
      map['password'] = '';
      map['sshKeyPassword'] = null;
      map['proxyPassword'] = null;
      return map;
    }).toList());
  }

  static Future<void> saveConnection(NetworkConnectionModel conn) async {
    await init();
    await _storeCredentials(conn);
    final current = getConnections();
    final index = current.indexWhere((c) => c.id == conn.id);
    if (index >= 0) {
      current[index] = conn;
    } else {
      current.add(conn);
    }
    await _prefs?.setString(_keyConnections, _scrubbedJson(current));
  }

  static Future<void> deleteConnection(String id) async {
    await init();
    await _deleteCredentials(id);
    final current = getConnections();
    current.removeWhere((c) => c.id == id);
    await _prefs?.setString(_keyConnections, _scrubbedJson(current));
  }

  /// Drag sort: Write back all connections in this new order [visibleOrder].
  ///
  /// ⚠️ The list page will first filter out "offline network disk connections" before displaying
  /// them, so [visibleOrder] is usually a **subset** of the full list, and its subscript is not
  /// equal to the full subscript - pressing it directly to rewrite will squeeze out/displace the
  /// filtered entries. Here, the slots of the visible items in the full list are first collected
  /// (in ascending order), and only these slots are filled in in the new order, while the other
  /// items remain at their original positions.
  ///
  /// When the length is 0 or the number of slots is inconsistent with the input parameters (for
  /// example, connections are added or deleted elsewhere during the period), the write is directly
  /// abandoned. It is better not to sort than to lose the connection.
  static Future<void> reorderConnections(
    List<NetworkConnectionModel> visibleOrder,
  ) async {
    await init();
    final all = getConnections();
    final visibleIds = visibleOrder.map((c) => c.id).toSet();
    final slots = <int>[];
    for (var i = 0; i < all.length; i++) {
      if (visibleIds.contains(all[i].id)) slots.add(i);
    }
    if (slots.isEmpty || slots.length != visibleOrder.length) return;
    for (var k = 0; k < slots.length; k++) {
      all[slots[k]] = visibleOrder[k];
    }
    await _prefs?.setString(_keyConnections, _scrubbedJson(all));
  }

  /// Determine whether the connection type is SMB/LAN.
  ///
  /// Uses [detectRemoteProtocolKind] so localized and legacy labels match.
  static bool isSmbType(String type) =>
      detectRemoteProtocolKind(type) == RemoteProtocolKind.smb;

  /// Neutral remote client factory: Construct correct [RemoteClient] subclasses per connection
  /// model.
  ///
  /// ⚠️ Placed here (instead of `FileManagerProvider`) to avoid circular dependencies:
  /// `file_manager_provider` already depends on `crypt_stream_server`. If the crypt streaming
  /// decryption service calls `FileManagerProvider.createRemoteClient` in reverse, a loop will be
  /// formed. This method has no UI / no crypt dependencies, can be safely reused by both sides, and
  /// the logic is consistent with [FileManagerProvider.createRemoteClient]. Test injection point:
  /// fake [RemoteClient] provided by the use case when non-null.
  ///
  /// It is used to write integration tests for upper-layer links such as "remote ciphertext
  /// decryption to local/remote in-situ encryption and decryption" (the agreement of this project:
  /// do not rely on adding logs to allow users to reproduce repeatedly, and leave injection points
  /// for key classes for local verification). The production environment is always null, take the
  /// real protocol branch below.
  static RemoteClient Function(NetworkConnectionModel conn)? builderForTest;

  static RemoteClient buildRemoteClient(NetworkConnectionModel conn) {
    final fake = builderForTest;
    if (fake != null) return fake(conn);

    // ── Dual routing (issue #83): primary = local LAN direct connection (constantly bypassing the proxy), backup = fallback
    // address + optional SOCKS5. SmartFallbackRemoteClient is transparent to any file operation
    // failover, DualHostRouteTracker detects LAN and automatically switches back to the main path after recovery.
    if (conn.hasDualHost) {
      final primaryConn = NetworkConnectionModel(
        id: conn.id,
        name: conn.name,
        type: conn.type,
        host: conn.host,
        port: conn.port,
        username: conn.username,
        password: conn.password,
        rootPath: conn.rootPath,
        protocol: conn.protocol,
        sshKeyPath: conn.sshKeyPath,
        sshKeyPassword: conn.sshKeyPassword,
        authMethod: conn.authMethod,
        proxyType: 'none',
      );
      final secondaryConn = NetworkConnectionModel(
        id: conn.id,
        name: conn.name,
        type: conn.type,
        host: conn.fallbackHost!,
        port: conn.fallbackPort!,
        username: conn.username,
        password: conn.password,
        rootPath: conn.rootPath,
        protocol: conn.protocol,
        sshKeyPath: conn.sshKeyPath,
        sshKeyPassword: conn.sshKeyPassword,
        authMethod: conn.authMethod,
        proxyType: conn.fallbackUseProxy ? conn.proxyType : 'none',
        proxyHost: conn.proxyHost,
        proxyPort: conn.proxyPort,
        proxyUsername: conn.proxyUsername,
        proxyPassword: conn.proxyPassword,
      );
      return SmartFallbackRemoteClient(
        conn: conn,
        primaryClient: buildRemoteClient(primaryConn),
        secondaryClient: buildRemoteClient(secondaryConn),
      );
    }

    // Always use detectRemoteProtocolKind (including matching) instead of `conn.type == 'XXX'`:
    // type may be a localization tag. The exact comparison will be mismatched and thrown when changing languages/editing old connections.
    // ArgumentError('Unsupported connection type'), which means the entire connection cannot be opened.
    final kind = detectRemoteProtocolKind(conn.type);
    if (kind == RemoteProtocolKind.ftp) {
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
    }
    if (kind == RemoteProtocolKind.sftp) {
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
    }
    if (kind == RemoteProtocolKind.webdav) {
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
    }
    if (kind == RemoteProtocolKind.smb) {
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
    }
    if (kind == RemoteProtocolKind.saf) {
      return SafRemoteClient(rootUri: conn.rootPath);
    }
    throw ArgumentError('Unsupported connection type: ${conn.type}');
  }
}
