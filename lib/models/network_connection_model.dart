class NetworkConnectionModel {
  final String id;
  final String name;
  final String type;
  final String host;
  final int port;
  final String username;
  final String password;
  final String rootPath;
  final String protocol;
  // SSH Key authentication related fields (only used by SFTP)
  final String? sshKeyPath;
  final String? sshKeyPassword;
  final String authMethod; // 'password' or 'key'

  // ── Per-connection proxy (SOCKS5)──
  // Purpose: Let FTP / WebDAV / SMB / SFTP connect out of the network through the SOCKS5 proxy,
  // To access the network disk/file server in the "Virtual Intranet".
  // proxyType == null / 'none' means not to enable proxy; 'socks5' means use SOCKS5.
  // proxyHost / proxyPort / proxyUsername are plain text configurations (same level as host/port,
  // is not high-sensitivity); proxyPassword is high-sensitivity and falls into FlutterSecureStorage (see
  // _secrets of network_connections_service).
  final String? proxyType;
  final String? proxyHost;
  final int? proxyPort;
  final String? proxyUsername;
  final String? proxyPassword;

  // ──Dual routing/intelligent fallback (issue #83)──
  // One connection stores two endpoints: primary = direct connection to the local LAN (always bypassing the proxy, intranet bandwidth priority),
  // Device = remote address (Tailscale 100.x, etc., can connect to its own SOCKS5 proxy).
  // When opening the storage, a short timeout is used to detect the main address. If it is reachable, it will be directly connected, and if it is unreachable, it will be seamlessly switched to standby;
  // After returning home, every time the connection is opened, it will be re-detected and automatically switch back to the fast LAN path (Option B).
  // fallbackHost == null means dual routing (normal single-endpoint connection) is not enabled.
  final String? fallbackHost;
  final int? fallbackPort;
  final bool fallbackUseProxy;
  final bool showRouteIndicator;
  final bool showVpnIndicator;
  final int routePingIntervalSec;

  NetworkConnectionModel({
    required this.id,
    required this.name,
    required this.type,
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.rootPath = '/',
    this.protocol = 'http',
    this.sshKeyPath,
    this.sshKeyPassword,
    this.authMethod = 'password',
    this.proxyType,
    this.proxyHost,
    this.proxyPort,
    this.proxyUsername,
    this.proxyPassword,
    this.fallbackHost,
    this.fallbackPort,
    this.fallbackUseProxy = true,
    this.showRouteIndicator = true,
    this.showVpnIndicator = true,
    this.routePingIntervalSec = 5,
  });

  /// A working SOCKS5 proxy is configured (correct type and complete host/port).
  bool get hasProxy =>
      proxyType != null &&
      proxyType != 'none' &&
      proxyHost != null &&
      proxyHost!.isNotEmpty &&
      proxyPort != null &&
      proxyPort! > 0;

  /// Whether dual routing (standby remote address + complete ports) is configured.
  bool get hasDualHost =>
      fallbackHost != null &&
      fallbackHost!.trim().isNotEmpty &&
      fallbackPort != null &&
      fallbackPort! > 0;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'type': type,
        'host': host,
        'port': port,
        'username': username,
        'password': password,
        'rootPath': rootPath,
        'protocol': protocol,
        'sshKeyPath': sshKeyPath,
        'sshKeyPassword': sshKeyPassword,
        'authMethod': authMethod,
        'proxyType': proxyType,
        'proxyHost': proxyHost,
        'proxyPort': proxyPort,
        'proxyUsername': proxyUsername,
        'proxyPassword': proxyPassword,
        'fallbackHost': fallbackHost,
        'fallbackPort': fallbackPort,
        'fallbackUseProxy': fallbackUseProxy,
        'showRouteIndicator': showRouteIndicator,
        'showVpnIndicator': showVpnIndicator,
        'routePingIntervalSec': routePingIntervalSec,
      };

  factory NetworkConnectionModel.fromJson(Map<String, dynamic> json) =>
      NetworkConnectionModel(
        id: json['id'] as String,
        name: json['name'] as String,
        type: json['type'] as String,
        host: json['host'] as String,
        port: json['port'] as int,
        username: json['username'] as String,
        password: json['password'] as String,
        rootPath: (json['rootPath'] as String?) ?? '/',
        protocol: (json['protocol'] as String?) ?? 'http',
        sshKeyPath: json['sshKeyPath'] as String?,
        sshKeyPassword: json['sshKeyPassword'] as String?,
        authMethod: (json['authMethod'] as String?) ?? 'password',
        proxyType: (json['proxyType'] as String?) ?? 'none',
        proxyHost: json['proxyHost'] as String?,
        proxyPort: json['proxyPort'] as int?,
        proxyUsername: json['proxyUsername'] as String?,
        proxyPassword: json['proxyPassword'] as String?,
        fallbackHost: json['fallbackHost'] as String?,
        fallbackPort: json['fallbackPort'] as int?,
        fallbackUseProxy: (json['fallbackUseProxy'] as bool?) ?? true,
        showRouteIndicator: (json['showRouteIndicator'] as bool?) ?? true,
        showVpnIndicator: (json['showVpnIndicator'] as bool?) ?? true,
        routePingIntervalSec: (json['routePingIntervalSec'] as int?) ?? 5,
      );
}
