import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:xml/xml.dart' as xml;
import 'remote_client.dart';
import 'socks5_socket.dart';
import '../http_range_proxy_service.dart';
import '../webdav_debug_log.dart';

/// `getStreamUrl` The result of the redirection probe.
class _StreamTarget {
  /// Whether a redirect has occurred (OpenList "302 redirect" mode).
  final bool isRedirect;

  /// The final network disk direct link after redirection; it is only non-empty when the direct
  /// link supports Range(206).
  final String? finalUrl;

  _StreamTarget.direct()
      : isRedirect = false,
        finalUrl = null;

  _StreamTarget.redirect(this.finalUrl) : isRedirect = true;
}

class WebDavRemoteClient extends RemoteClient {
  final String host;
  final int port;
  final String username;
  final String password;
  final String protocol;
  final String rootPath;

  // Per-connection SOCKS5 proxy (to access the WebDAV server in the virtual intranet).
  final String? proxyType;
  final String? proxyHost;
  final int? proxyPort;
  final String? proxyUsername;
  final String? proxyPassword;

  bool get _useProxy =>
      proxyType == 'socks5' &&
      proxyHost != null &&
      proxyHost!.isNotEmpty &&
      proxyPort != null &&
      proxyPort! > 0;

  late HttpClient _httpClient;

  /// Whether direct streaming (without 302 redirects) is supported.
  /// Detect once via HEAD request at connect():
  /// - Ordinary WebDAV server / OpenList native proxy mode: no 302, supports direct connection (good performance)
  /// - OpenList 302 redirection mode: If there is 302, return null to let the video player use the local proxy service
  /// (After 302 redirection to the network disk direct link, media_kit cannot play normally: anti-leeching/validity/Range is not supported, etc.)
  bool _supportsDirectStreaming = true;

  /// The currently ongoing upload request (PUT) is used to immediately interrupt the underlying
  /// socket on cancellation. If it is not interrupted, the data of request.add will continue to be
  /// sent in the background, causing it to still be transmitted for more than ten seconds after
  /// cancellation, and the suspended connections will pollute the connection pool, causing
  /// subsequent DELETE to fail by reusing bad connections.
  HttpClientRequest? _activeUploadRequest;

  WebDavRemoteClient({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.protocol = 'http',
    this.rootPath = '/',
    this.proxyType,
    this.proxyHost,
    this.proxyPort,
    this.proxyUsername,
    this.proxyPassword,
  }) {
    _httpClient = _createHttpClient();
  }

  /// Construct HttpClient: If the SOCKS5 proxy is configured for this connection, the underlying
  /// TCP connection will be intercepted and established through the proxy server (used to access
  /// WebDAV in the virtual intranet).
  ///
  /// ⚠️ After setting the custom `connectionFactory`, HttpClient **will** no longer automatically
  /// perform the TLS handshake for "https" - the returned socket must be upgraded by itself in the
  /// factory (same idea as the socks5_proxy package), otherwise the HTTPS request will be sent to
  /// port 443 in plain text HTTP and fail directly.
  ///
  /// Note: The `proxyHost`/`proxyPort` parameters of `connectionFactory` come from `findProxy` that
  /// comes with dart:io. Here, `findProxy` is [ignored] to force the independent SOCKS5
  /// configuration of this connection to avoid being interfered by HTTP_PROXY in the device
  /// environment variable.
  HttpClient _createHttpClient() {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);
    if (_useProxy) {
      client.connectionFactory = (uri, _, __) async {
        final sock = await Socks5Socket.connectViaSocks5(
          proxyHost: proxyHost!,
          proxyPort: proxyPort!,
          targetHost: uri.host,
          targetPort: uri.port,
          username: proxyUsername,
          password: proxyPassword,
        );
        if (uri.scheme == 'https') {
          final secure = sock.secureForTLS(host: uri.host);
          return ConnectionTask.fromSocket(secure, () async {
            try {
              (await secure).destroy();
            } catch (_) {}
          });
        }
        return ConnectionTask.fromSocket(Future.value(sock), () => sock.destroy());
      };
    }
    return client;
  }

  String get _baseUrl {
    var sanitizedHost = host.trim();
    if (sanitizedHost.startsWith('http://')) {
      sanitizedHost = sanitizedHost.substring(7);
    } else if (sanitizedHost.startsWith('https://')) {
      sanitizedHost = sanitizedHost.substring(8);
    }
    if (sanitizedHost.contains('/')) {
      final parts = sanitizedHost.split('/');
      sanitizedHost = parts.first;
    }
    return '$protocol://$sanitizedHost:$port';
  }

  String _authHeader() {
    if (username.isEmpty && password.isEmpty) return '';
    final bytes = utf8.encode('$username:$password');
    final base64Str = base64.encode(bytes);
    return 'Basic $base64Str';
  }

  @override
  Future<void> connect() async {
    var normalizedRoot = rootPath;
    if (!normalizedRoot.startsWith('/')) {
      normalizedRoot = '/$normalizedRoot';
    }
    if (!normalizedRoot.endsWith('/')) {
      normalizedRoot = '$normalizedRoot/';
    }
    final url = Uri.parse('$_baseUrl$normalizedRoot');
    final request = await _httpClient.openUrl('PROPFIND', url);
    request.headers.set('Depth', '0');
    final auth = _authHeader();
    if (auth.isNotEmpty) {
      request.headers.set('Authorization', auth);
    }
    final response = await request.close();
    if (response.statusCode >= 400) {
      throw Exception('Failed to connect to WebDAV: ${response.statusCode}');
    }
    await response.drain();

    // Detect support for direct streaming (without 302 redirects)
    // Send HEAD request using a separate HttpClient (followRedirects: false),
    // Avoid affecting the main _httpClient's connection pool.
    try {
      final detectClient = _createHttpClient();
      detectClient.connectionTimeout = const Duration(seconds: 5);
      final detectUrl = Uri.parse('$_baseUrl$normalizedRoot');
      final detectRequest = await detectClient.openUrl('HEAD', detectUrl);
      // followRedirects is a property of HttpClientRequest, not HttpClient
      detectRequest.followRedirects = false;
      final auth = _authHeader();
      if (auth.isNotEmpty) {
        detectRequest.headers.set('Authorization', auth);
      }
      final detectResponse = await detectRequest.close();
      // 301/302/303/307/308 Redirect: Direct connection is not supported, use proxy service
      if (detectResponse.statusCode >= 300 && detectResponse.statusCode < 400) {
        _supportsDirectStreaming = false;
        debugPrint('[WebDAV] Detected ${detectResponse.statusCode} redirect, will use streaming proxy instead of direct URL');
      } else {
        _supportsDirectStreaming = true;
        debugPrint('[WebDAV] No redirect detected, direct streaming supported');
      }
      await detectResponse.drain();
      detectClient.close();
    } catch (e) {
      // HEAD request failed (server does not support HEAD / timeout, etc.), direct connection is supported by default (maintains original behavior)
      _supportsDirectStreaming = true;
      debugPrint('[WebDAV] Redirect detection failed, default to direct streaming: $e');
    }
  }

  @override
  Future<void> disconnect() async {
    _httpClient.close();
  }

  @override
  void cancel() {
    super.cancel();
    // Immediately interrupt the ongoing PUT request: otherwise the request body will still be sent in the background, and the upload will continue after cancellation.
    // More than ten seconds; and the suspended connection will pollute the HttpClient connection pool, causing subsequent DELETE to reuse the bad connection.
    // The connection failed (the symptom is "the remaining files cannot be deleted").
    try {
      _activeUploadRequest?.abort();
    } catch (_) {}
  }

  @override
  void resetCancel() {
    super.resetCancel();
    _activeUploadRequest = null;
  }

  @override
  Future<List<RemoteFileItem>> listDirectory(String path, {bool forceRefresh = false}) async {
    var normalizedPath = path;
    if (!normalizedPath.startsWith('/')) {
      normalizedPath = '/$normalizedPath';
    }
    if (!normalizedPath.endsWith('/') && normalizedPath != '/') {
      normalizedPath = '$normalizedPath/';
    }

    final url = Uri.parse(_baseUrl + Uri.encodeFull(normalizedPath));
    WebdavDebugLog.log('[webdav] PROPFIND $url');
    final request = await _httpClient.openUrl('PROPFIND', url);
    request.headers.set('Depth', '1');
    final auth = _authHeader();
    if (auth.isNotEmpty) {
      request.headers.set('Authorization', auth);
    }

    // ⚠️ The response read must have a timeout: `HttpClient.connectionTimeout` only covers "establish connection",
    // When the server does not respond to the packet after accepting the connection, it will hang indefinitely - manifested as loadDirectory
    // Never returns, the page is stuck in loading (see loadDirectory for details about "WebDAV has no timeout"
    // "Hang" description). TimeoutException is thrown after timeout, which will be judged as a connection error by the upstream and
    // Rebuild + try again, users can get clear feedback instead of waiting.
    final response = await request.close().timeout(const Duration(seconds: 20));
    WebdavDebugLog.log('[webdav] PROPFIND status ${response.statusCode}');
    if (response.statusCode >= 400) {
      throw Exception('WebDAV list error: ${response.statusCode}');
    }

    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 20));
    // ⚠️ Here you **must** unconditionally print the response body: PROPFIND XML for large directories can reach hundreds of KB,
    // Flashing logcat line by line is a synchronous blocking call, which is enough to slow down "entering the large directory" by an additional 1~2 seconds.
    // Only the length is recorded, and the WebdavDebugLog controlled switch is used when the text is required.
    WebdavDebugLog.log('[webdav] PROPFIND body ${body.length} bytes');
    final document = xml.XmlDocument.parse(body);
    
    // Find response tags under any namespace prefix case-insensitively
    final responses = document.descendants
        .whereType<xml.XmlElement>()
        .where((element) => element.name.local.toLowerCase() == 'response');

    final list = <RemoteFileItem>[];

    for (final element in responses) {
      final hrefElement = element.children
          .whereType<xml.XmlElement>()
          .where((el) => el.name.local.toLowerCase() == 'href')
          .firstOrNull;
      if (hrefElement == null) continue;
      
      var href = Uri.decodeFull(hrefElement.innerText);
      if (href.startsWith('http://') || href.startsWith('https://')) {
        final uri = Uri.parse(href);
        href = uri.path;
      }
      
      if (href == normalizedPath || href == normalizedPath.substring(0, normalizedPath.length - 1)) {
        continue;
      }

      final propstats = element.children
          .whereType<xml.XmlElement>()
          .where((el) => el.name.local.toLowerCase() == 'propstat');
      
      var isCollection = false;
      var size = 0;
      var modified = DateTime.now();

      for (final propstat in propstats) {
        final resourcetype = propstat.descendants
            .whereType<xml.XmlElement>()
            .where((el) => el.name.local.toLowerCase() == 'resourcetype')
            .firstOrNull;
        if (resourcetype != null) {
          isCollection = resourcetype.descendants
              .whereType<xml.XmlElement>()
              .where((el) => el.name.local.toLowerCase() == 'collection')
              .isNotEmpty;
        }

        final getcontentlength = propstat.descendants
            .whereType<xml.XmlElement>()
            .where((el) => el.name.local.toLowerCase() == 'getcontentlength')
            .firstOrNull;
        if (getcontentlength != null) {
          size = int.tryParse(getcontentlength.innerText) ?? 0;
        }

        final getlastmodified = propstat.descendants
            .whereType<xml.XmlElement>()
            .where((el) => el.name.local.toLowerCase() == 'getlastmodified')
            .firstOrNull;
        if (getlastmodified != null) {
          try {
            modified = HttpDate.parse(getlastmodified.innerText);
          } catch (_) {}
        }
      }

      final name = href.endsWith('/') 
          ? href.substring(0, href.length - 1).split('/').last 
          : href.split('/').last;

      if (name.isEmpty) continue;

      list.add(RemoteFileItem(
        name: name,
        path: href,
        isDirectory: isCollection,
        size: size,
        modified: modified,
      ));
    }
    return list;
  }

  @override
  Future<void> createDirectory(String path) async {
    var normalizedPath = path;
    if (!normalizedPath.startsWith('/')) {
      normalizedPath = '/$normalizedPath';
    }
    final url = Uri.parse(_baseUrl + Uri.encodeFull(normalizedPath));
    final request = await _httpClient.openUrl('MKCOL', url);
    final auth = _authHeader();
    if (auth.isNotEmpty) {
      request.headers.set('Authorization', auth);
    }
    final response = await request.close();
    // 405 Method Not Allowed / 301 Already Exists: The creation is considered successful (idempotent) to avoid secondary synchronization errors.
    if (response.statusCode == 405 || response.statusCode == 301) {
      await response.drain();
      return;
    }
    if (response.statusCode >= 400) {
      throw Exception('WebDAV folder create error: ${response.statusCode}');
    }
    await response.drain();
  }

  @override
  Future<void> createFile(String path) async {
    var normalizedPath = path;
    if (!normalizedPath.startsWith('/')) {
      normalizedPath = '/$normalizedPath';
    }
    final url = Uri.parse(_baseUrl + Uri.encodeFull(normalizedPath));
    final request = await _httpClient.openUrl('PUT', url);
    final auth = _authHeader();
    if (auth.isNotEmpty) {
      request.headers.set('Authorization', auth);
    }
    request.contentLength = 0;
    final response = await request.close();
    if (response.statusCode >= 400) {
      throw Exception('WebDAV createFile error: ${response.statusCode}');
    }
    await response.drain();
  }

  @override
  Future<void> delete(String path, bool isDir) async {
    // WebDAV deletion may occasionally fail due to network jitters or server locking files. Add retry logic.
    const maxRetries = 3;
    Exception? lastError;
    for (int attempt = 0; attempt < maxRetries; attempt++) {
      HttpClientRequest? request;
      HttpClientResponse? response;
      try {
        final url = Uri.parse(_baseUrl + Uri.encodeFull(path));
        request = await _httpClient.openUrl('DELETE', url);
        final auth = _authHeader();
        if (auth.isNotEmpty) {
          request.headers.set('Authorization', auth);
        }
        response = await request.close().timeout(const Duration(seconds: 30));
        // 404 means the file/directory does not exist and will be thrown directly without retrying.
        if (response.statusCode == 404) {
          await response.drain();
          throw Exception('WebDAV delete error: 404 (not found): $path');
        }
        if (response.statusCode >= 400) {
          throw Exception('WebDAV delete error: ${response.statusCode}');
        }
        await response.drain();
        return; // Return directly if successful
      } on TimeoutException {
        // Ensure that the response body is consumed to avoid connection leaks
        try {
          if (response != null) await response.drain();
        } catch (_) {}
        lastError = Exception('WebDAV delete timed out');
        if (attempt < maxRetries - 1) {
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      } on Exception catch (e) {
        // Ensure that the response body is consumed to avoid connection leaks
        try {
          if (response != null) await response.drain();
        } catch (_) {}
        lastError = e;
        // If it is a "file does not exist" error, it will be thrown directly without retrying.
        final msg = e.toString().toLowerCase();
        if (msg.contains('not found') ||
            msg.contains('does not exist') ||
            msg.contains('404')) {
          rethrow;
        }
        // Other errors (network jitter, server lock file, etc.) retry after delay
        if (attempt < maxRetries - 1) {
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      }
    }
    // All retries fail, throwing the last error
    throw Exception(
        'WebDAV delete failed after $maxRetries attempts: $lastError');
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    final url = Uri.parse(_baseUrl + Uri.encodeFull(oldPath));
    final request = await _httpClient.openUrl('MOVE', url);
    final auth = _authHeader();
    if (auth.isNotEmpty) {
      request.headers.set('Authorization', auth);
    }
    request.headers.set('Destination', _baseUrl + Uri.encodeFull(newPath));
    final response = await request.close();
    if (response.statusCode >= 400) {
      throw Exception('WebDAV rename error: ${response.statusCode}');
    }
    await response.drain();
  }

  /// Send GET request, **manually** follow the redirect when encountering 301/302/307/308, and
  /// [retain the Range header] after the jump.
  ///
  /// Reason: dart:io's HttpClient will discard custom headers such as Range when automatically
  /// following **cross-domain** redirection. In OpenList's "302 redirection" mode, the network disk
  /// file GET will be 302 directly linked to the cloud disk, so the random read of dragging the
  /// progress bar will degrade into the entire file and be downloaded again (large videos appear to
  /// be stuck/extremely slow). Here, manual follow-up can add Range again on the cloud disk direct
  /// link, so that 206 random reading can work normally. Cross-domain jumps no longer carry
  /// Authorization (to avoid leaking credentials to third-party cloud disk direct links, and are
  /// consistent with the default behavior of HttpClient).
  Future<HttpClientResponse> _followRedirectGet(String urlStr, {String? range}) async {
    var url = Uri.parse(urlStr);
    String? auth = _authHeader();
    for (int i = 0; i <= 3; i++) {
      final request = await _httpClient.openUrl('GET', url);
      // Automatic following must be turned off, otherwise the manual following logic of this function will never be triggered:
      // HttpClientRequest.followRedirects Default true (inherited from _httpClient),
      // dart:io will directly follow 302 inside request.close() and then return the final response.
      // So the status obtained below is already 200, and 3xx cannot be seen; what’s more serious is dart:io
      // When automatically following [cross-domain] redirection, the Range header will be discarded, causing downloadRange to get
      // The entire file is 200 instead of 206. Dragging the progress bar in OpenList 302 mode will degenerate into reloading the entire file.
      // (Performed by playback failure/stuck).
      request.followRedirects = false;
      request.maxRedirects = 0;
      if (auth != null && auth.isNotEmpty) {
        request.headers.set('Authorization', auth);
      }
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range);
      }
      final response = await request.close();
      final status = response.statusCode;
      if (status >= 300 && status < 400) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        try { await response.drain(); } catch (_) {}
        if (location == null) return response;
        // Cross-domain jump: Authorization is no longer carried; Range will be reset in the next round
        auth = null;
        url = url.resolve(location);
        continue;
      }
      return response;
    }
    throw Exception('WebDAV: too many redirects for $urlStr');
  }

  @override
  bool get supportsRangeRead => true;

  @override
  bool get rangeViaPassthrough => true;

  /// WebDAV / OpenList is a stateless HTTP protocol. Each request establishes a connection
  /// independently and supports multiple [uploadFile] running concurrently on the same client
  /// instance. After being turned on, FileManagerProvider will change multiple file pasting to
  /// bounded concurrency, overlapping the waiting of "local → server → network disk" (especially
  /// obvious in OpenList native proxy mode: a single file PUT has to wait for it to transfer data
  /// to the network disk before returning, and the serial will idle a lot of local → server
  /// bandwidth).
  @override
  bool get supportsConcurrentUpload => true;

  /// WebDAV uses **native transparent transmission**: Send the player's Range header to the remote
  /// end as it is (automatically follow 302 and retain the Range), and then return the status
  /// code/entity header and response stream as they are, without generating any local temporary
  /// files.
  @override
  Future<RemoteRangeResponse> openRangeResponse(
    String remotePath,
    String? rangeHeader, {
    required String tempDir,
    int maxChunk = 4 * 1024 * 1024,
    int? fileSize,
  }) async {
    final resp = await _followRedirectGet(
      _baseUrl + Uri.encodeFull(remotePath),
      range: rangeHeader,
    );
    final headers = <String, String>{};
    for (final name in const [
      'content-type',
      'content-length',
      'content-range',
      'accept-ranges',
      'etag',
      'last-modified',
    ]) {
      final value = resp.headers.value(name);
      if (value != null && value.isNotEmpty) headers[name] = value;
    }
    return RemoteRangeResponse(
      statusCode: resp.statusCode,
      headers: headers,
      stream: resp,
    );
  }

  @override
  Future<void> downloadFile(String remotePath, String localPath, Function(double progress) onProgress) async {
    final response = await _followRedirectGet(_baseUrl + Uri.encodeFull(remotePath));
    if (response.statusCode >= 400) {
      throw Exception('WebDAV download error: ${response.statusCode}');
    }

    final totalSize = response.contentLength;
    final file = File(localPath);
    final sink = file.openWrite();
    int downloaded = 0;
    int sinceFlush = 0;

    try {
      await for (final chunk in response) {
        if (isCancelled) break;
        sink.add(chunk);
        downloaded += chunk.length;
        sinceFlush += chunk.length;
        // issue #83: Do backpressure by await flushing every 4MB. When not flushing add() only enters
        // IOSink memory buffer, when the network speed is faster than the disk, the progress reaches 100% but the file has not been downloaded yet - the dialog is closed,
        // The progress bar at the top is still running, and the file cannot be seen in the directory (close() is emptying the entire buffer).
        // Periodic flush keeps the buffer constant ≤4MB: the progress is the actual placement progress, and the closing close is almost instantaneous.
        if (sinceFlush >= 4 * 1024 * 1024) {
          await sink.flush();
          sinceFlush = 0;
        }
        if (totalSize > 0) {
          onProgress(downloaded / totalSize);
        }
      }
    } finally {
      // IOSink.close() itself will flush and then close; there are the above periodic flushes, here are the most
      // Empty tails that are less than 4MB and no longer stuck for 10–30 seconds after reaching 100% progress.
      await sink.close();
    }
    if (isCancelled) {
      // Cancel download: Delete local unfinished half files to avoid leaving false files.
      try { await file.delete(); } catch (_) {}
      throw Exception('Cancelled');
    }
  }

  @override
  Future<void> downloadRange(String remotePath, String localPath, int startByte, int length) async {
    final response = await _followRedirectGet(
      _baseUrl + Uri.encodeFull(remotePath),
      range: 'bytes=$startByte-${startByte + length - 1}',
    );
    // 206 = Partial Content (range request successful); 200 = Server ignores Range and returns complete content
    if (response.statusCode != 206 && response.statusCode != 200) {
      throw Exception('WebDAV downloadRange error: ${response.statusCode}');
    }

    final file = File(localPath);
    final sink = file.openWrite();
    int downloaded = 0;
    try {
      await for (final chunk in response) {
        if (downloaded + chunk.length > length) {
          // Prevent the server from returning data beyond the requested range
          sink.add(chunk.sublist(0, length - downloaded));
          break;
        }
        sink.add(chunk);
        downloaded += chunk.length;
        if (downloaded >= length) break;
      }
    } finally {
      // issue #83: IOSink.close() itself will flush and then close, the additional flush()
      // Equivalent to one more fsync (large videos can be blocked for 20–30s, and the dialog box is still stuck when the progress loop is 100%).
      await sink.close();
    }
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath,
    Function(double progress) onProgress,
  ) async {
    final localFile = File(localPath);
    if (!localFile.existsSync()) throw Exception('Local file not found: $localPath');

    final totalSize = await localFile.length();

    var normalizedPath = remotePath;
    if (!normalizedPath.startsWith('/')) normalizedPath = '/$normalizedPath';

    final url = Uri.parse(_baseUrl + Uri.encodeFull(normalizedPath));
    final request = await _httpClient.openUrl('PUT', url);
    _activeUploadRequest = request;
    final auth = _authHeader();
    if (auth.isNotEmpty) {
      request.headers.set('Authorization', auth);
    }
    request.headers.contentLength = totalSize;
    request.headers.contentType = ContentType.binary;

    int uploaded = 0;
    int sinceFlush = 0;
    onProgress(0.0);

    try {
      await for (final chunk in localFile.openRead()) {
        if (isCancelled) {
          // Immediately interrupt the underlying socket and stop uploading to avoid "transmitting for more than ten seconds after cancellation" and hanging connections.
          try {
            request.abort();
          } catch (_) {}
          // Cancel upload: Delete half of the target file that has not been completed on the server to avoid leaving incomplete files.
          try { await delete(remotePath, false); } catch (_) {}
          throw Exception('Cancelled');
        }
        request.add(chunk);
        uploaded += chunk.length;
        sinceFlush += chunk.length;
        // Flush every 512KB to ensure data is actually sent from Dart IOSink internal buffer to
        // network socket. When not flushing, add() only writes to the memory buffer, uploaded to the local
        // SSD read rate increases (approximately 800MB/s) much faster than network sending (approximately 110MB/s),
        // As a result, the progress bar is completed prematurely and the real-time rate is artificially increased by about 2-7 times.
        if (sinceFlush >= 512 * 1024) {
          await request.flush();
          sinceFlush = 0;
        }
        if (totalSize > 0) {
          // Limit to 0.95: flush only ensures that data is moved from the Dart layer to the OS socket layer.
          // TCP There are still parts of the send buffer that have not been actually sent. Reserve 5% until response
          // Report 100% only after returning to avoid premature completion of the progress bar.
          onProgress((uploaded / totalSize).clamp(0.0, 0.95));
        }
      }

      await request.flush();
      final response = await request.close();
      await response.drain();

      if (response.statusCode >= 400) {
        throw Exception('WebDAV upload error: ${response.statusCode}');
      }
      onProgress(1.0);
    } finally {
      _activeUploadRequest = null;
    }
  }

  @override
  Future<String?> getStreamUrl(String remotePath) async {
    // issue #83: Connections configured with the SOCKS5 proxy will always go through the local streaming proxy (returns null).
    // The direct connection URL is handed over to media_kit/libmpv and then the player builds TCP by itself - it does not recognize this connection
    // SOCKS5 configuration, the 100.x host in the TailSocks scenario is only reachable via 127.0.0.1:1080.
    // Direct connection will inevitably fail, manifesting as infinite buffering. The local proxy flows away from the client (_createHttpClient
    // Intercepted SOCKS5), directory/download/play the same channel.
    if (_useProxy) {
      WebdavDebugLog.log('getStreamUrl: SOCKS5 connection -> null (use local proxy, the player cannot connect directly through the proxy)');
      return null;
    }
    // The proxy has been determined through connection period detection (some OpenList 302 configuration root directories are also redirected)
    if (!_supportsDirectStreaming) {
      WebdavDebugLog.log('getStreamUrl: It has been determined during the connection period that direct connection is not supported -> null (use local proxy)');
      return null;
    }
    WebdavDebugLog.log('getStreamUrl starts remotePath=$remotePath');

    // OpenList "302 Redirect" mode: Directory list (PROPFIND / root directory HEAD) returns 200 normally,
    // But when [actual file]GET is used, 302 jumps to the direct link to the network disk. During the connection period, only the root directory is detected, and the judgment will be missed.
    // This is "file redirection only", so here is a redirection detection for a single file (see _resolveStreamTarget):
    // · No redirection (normal WebDAV / OpenList native proxy) → take the direct connection below URL;
    // · There is redirection (OpenList 302 mode) → return null and use the local proxy (see the branch comment below for the reason).
    try {
      final startUrl = Uri.parse(_baseUrl + Uri.encodeFull(remotePath));
      final auth = _authHeader();
      final target = await _resolveStreamTarget(startUrl, auth.isEmpty ? null : auth);
      if (target.isRedirect) {
        // [Important decision] 302 mode will all use local agents and no longer give the direct link to the network disk to the player.
        //
        // I once tried "Following the redirection myself and handing the final network disk direct link to media_kit direct streaming" (a850432),
        // Actual measurement failed: Direct link analysis was completely successful (302 -> 115 CDN, and Range detection returned 206),
        // However, after the player obtains the direct link, no traffic is generated at all (logcat/log has no flow, and the notification bar has no rate).
        // The root cause is that the scene that can be played normally (OpenList "native proxy" mode) uses **HTTP**
        // (http://192.168.100.1:5244/dav/...), while 302 The network disk direct link parsed is
        // **HTTPS** (https://cdnfhnfile.115cdn.net/...) ——media_kit/FFmpeg in
        // Obtaining https direct link from Android will directly fail due to TLS/CA or anti-hotlink (UA/Referer) verification.
        // The performance is "I clicked play but there was no response."
        //
        // After changing to the local proxy RemoteStreamingService:
        // · Streaming is completed by the Dart client (uploading/downloading/renaming/deletion under 302 is normal, and the channel has been verified);
        // · The player only connects to http://127.0.0.1:<port>, pure HTTP, without TLS/anti-hotlinking issues;
        // · It is an in-app transmission, and the notification bar rate is visible, which is in line with user expectations.
        // Get the stream and go to HttpRangeProxyService: whichever range the player wants, get the range from the remote end and
        // Transparently transmit 206 as it is, realizing true simultaneous broadcasting (only waiting for the first segment to be buffered before broadcasting, and immediate response when dragging).
        // If the startup fails, null will be returned, and the caller will use RemoteStreamingService (sequential download).
        try {
          final proxyUrl = await HttpRangeProxyService.instance
              .start(this, remotePath);
          WebdavDebugLog.log('getStreamUrl -> Go to Range and replace $proxyUrl');
          return proxyUrl;
        } catch (e) {
          WebdavDebugLog.log('getStreamUrl -> Range reverse generation failed to start, fallback order download agent: $e');
          return null;
        }
      }
    } catch (e) {
      debugPrint('[WebDAV] Single file redirection detection failed, switch to local proxy: $e');
      WebdavDebugLog.log('getStreamUrl -> null (detect exception, use local proxy)');
      return null;
    }

    // WebDAV supports HTTP streaming: construct URL with Basic Auth embedded
    var normalizedPath = remotePath;
    if (!normalizedPath.startsWith('/')) normalizedPath = '/$normalizedPath';
    final url = '$_baseUrl${Uri.encodeFull(normalizedPath)}';
    final auth2 = _authHeader();
    if (auth2.isEmpty) {
      WebdavDebugLog.log('getStreamUrl -> WebDAV direct connection (no authentication) ${WebdavDebugLog.mask(url)}');
      return url;
    }
    // Embed credentials in URL for media_kit (format: http://user:pass@host:port/path)
    final sanitizedHost = host.trim();
    final cleanHost = sanitizedHost
        .replaceFirst('http://', '')
        .replaceFirst('https://', '')
        .split('/').first;
    // media_kit / libmpv supports HTTP Basic Auth via URL credentials
    final streamUrl =
        '$protocol://$username:$password@$cleanHost:$port${Uri.encodeFull(normalizedPath)}';
    WebdavDebugLog.log('getStreamUrl -> WebDAV direct connection (with authentication) ${WebdavDebugLog.mask(streamUrl)}');
    return streamUrl;
  }

  /// Perform redirection detection on a single file and follow the redirection to the end when a
  /// redirection occurs.
  ///
  /// Why should you follow it yourself (instead of handing the jumping OpenList URL to media_kit):
  /// FFmpeg/mpv will discard the Range header when following the cross-domain 302, and may also
  /// bring the WebDAV Authorization to the network disk and the direct link will be rejected. The
  /// player can only buffer the entire file - manifested as "in 302 mode, the video must be
  /// downloaded before it can be played." Here, the final direct link is parsed and sent directly
  /// to the player. Media_kit sends a Range request to the direct link to achieve real playback +
  /// dragging.
  ///
  /// return:
  /// - `_StreamTarget.direct()`: no redirection (plain WebDAV/OpenList native proxy);
  /// - `_StreamTarget.redirect(url)`: Redirection occurs and the final direct link supports Range(206);
  /// - `_StreamTarget.redirect(null)`: Redirect but the direct link is not available → the caller goes to the local proxy.
  Future<_StreamTarget> _resolveStreamTarget(Uri start, String? auth) async {
    final client = _createHttpClient();
    // OpenList needs to apply for a temporary direct link to the network disk before returning 302, which may take several seconds, but is relaxed to 15s.
    client.connectionTimeout = const Duration(seconds: 15);
    var sawRedirect = false;
    try {
      var url = start;
      var curAuth = auth;
      WebdavDebugLog.log('Detection starts url=${WebdavDebugLog.mask(start.toString())}');
      for (int i = 0; i <= 5; i++) {
        final req = await client.openUrl('GET', url);
        // Auto-follow must be turned off: otherwise 3xx will not be seen, and cross-domain automatic jump will lose Range.
        req.followRedirects = false;
        req.maxRedirects = 0;
        if (curAuth != null && curAuth.isNotEmpty) {
          req.headers.set('Authorization', curAuth);
        }
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
        final resp = await req.close();
        final status = resp.statusCode;
        final location = resp.headers.value(HttpHeaders.locationHeader);
        WebdavDebugLog.log(
            'hop=$i url=${WebdavDebugLog.mask(url.toString())} status=$status location=${WebdavDebugLog.mask(location ?? "(none)")}');

        if (status >= 300 && status < 400) {
          try { await resp.drain(); } catch (_) {}
          if (location == null) {
            WebdavDebugLog.log('Result: $status but no Location -> go to local proxy');
            return _StreamTarget.redirect(null);
          }
          sawRedirect = true;
          // Cross-domain jump: no longer carries Authorization to avoid leaking WebDAV credentials to the network disk direct link
          curAuth = null;
          url = url.resolve(location);
          continue;
        }

        if (status >= 200 && status < 300) {
          // 206 = Direct link supports Range (dragable/true streaming); 200 = Server ignores Range,
          // The player can only buffer the entire file, so it is better to leave it to the local proxy.
          // Note: When 200, the response body is [entire file] and must not be drained, otherwise the entire file will be downloaded.
          final rangeOk = status == 206;
          if (rangeOk) {
            try { await resp.drain(); } catch (_) {}
          }
          if (!sawRedirect) {
            WebdavDebugLog.log('Result: No redirection -> Direct WebDAV URL');
            return _StreamTarget.direct();
          }
          if (rangeOk) {
            WebdavDebugLog.log(
                'Result: 302 has been resolved as a direct link (supports Range) url=${WebdavDebugLog.mask(url.toString())}');
            return _StreamTarget.redirect(url.toString());
          }
          WebdavDebugLog.log('Result: 302 but the direct link does not support Range (returns 200) -> use local proxy');
          return _StreamTarget.redirect(null);
        }

        // Other status codes (4xx/5xx, etc.): detection failed, use local agent
        try { await resp.drain(); } catch (_) {}
        WebdavDebugLog.log('Result: Detection returns $status -> Use local agent');
        return _StreamTarget.redirect(null);
      }
      WebdavDebugLog.log('Result: Redirect more than 5 hops -> go to local proxy');
      return _StreamTarget.redirect(null);
    } catch (e) {
      WebdavDebugLog.log('Result: Detection exception $e -> Use local agent');
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<int> getFileSize(String remotePath) async {
    // Previously, it was fixed to return -1, which caused the local agent (RemoteStreamingService) to only use chunked 200.
    // (Accept-Ranges: none) Response: The progress bar does not move, and the dragging progress bar is stuck in "Caching".
    // Here the real getcontentlength is read through PROPFIND(Depth:0) instead.
    // Use PROPFIND instead of HEAD: GET/HEAD of the file in OpenList 302 mode will jump to the network disk direct link.
    // And PROPFIND is answered by OpenList itself (207), which can get the real size without triggering redirection.
    var normalizedPath = remotePath;
    if (!normalizedPath.startsWith('/')) normalizedPath = '/$normalizedPath';
    try {
      final url = Uri.parse(_baseUrl + Uri.encodeFull(normalizedPath));
      final request = await _httpClient.openUrl('PROPFIND', url);
      request.headers.set('Depth', '0');
      final auth = _authHeader();
      if (auth.isNotEmpty) {
        request.headers.set('Authorization', auth);
      }
      final response = await request.close();
      if (response.statusCode >= 400) {
        WebdavDebugLog.log(
            'getFileSize: PROPFIND returns ${response.statusCode} path=$normalizedPath');
        return -1;
      }
      final body = await response.transform(utf8.decoder).join();
      final document = xml.XmlDocument.parse(body);
      final sizeText = document.descendants
          .whereType<xml.XmlElement>()
          .where((el) => el.name.local.toLowerCase() == 'getcontentlength')
          .map((el) => el.innerText.trim())
          .firstWhere((t) => t.isNotEmpty, orElse: () => '');
      await response.drain();
      if (sizeText.isNotEmpty) {
        return int.tryParse(sizeText) ?? -1;
      }
      WebdavDebugLog.log(
          'getFileSize: 207 There is no getcontentlength path=$normalizedPath in the response');
    } catch (e) {
      debugPrint('[WebDAV] getFileSize failed: $e');
      WebdavDebugLog.log('getFileSize exception path=$normalizedPath: $e');
    }
    return -1;
  }
}
