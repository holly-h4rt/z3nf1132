import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '/src/ftp_reply.dart';
import '../ftpconnect.dart';
import 'socks5_socket.dart';

class FTPSocket {
  final String host;
  final int port;
  final Logger logger;
  final int timeout;
  final SecurityType securityType;

  /// ── Z3nF113 local patch (2026-10-02) ────────────────────────────────────
  /// Whether to skip TLS certificate verification. **Default false (strict validation)**.
  ///
  /// Upstream hardcodes `onBadCertificate: (_) => true` on both the FTPS and FTPES paths, leaving
  /// the client fully open to man-in-the-middle attacks. This fork makes it explicit opt-in:
  /// verification is skipped only when the caller passes `insecureSkipVerify: true` and accepts
  /// the risk of self-signed certificates.
  final bool insecureSkipVerify;

  // ── Z3nF113 local patch (2026-10-26) ────────────────────────────────────
  // Per-connection SOCKS5 proxy (access FTP server in the virtual intranet).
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

  late RawSocket _socket;
  TransferMode transferMode = TransferMode.passive;
  TransferType _transferType = TransferType.auto;
  ListCommand listCommand = ListCommand.mlsd;
  bool supportIPV6 = false;

  /// Bytes that have been read from the socket but have not yet been consumed by any response.
  ///
  /// ── Z3nF113 local patch (2026-09-16) ────────────────────────────────────
  /// Upstream appends the data from each `read()` to the current response after `trim()`. When one
  /// TCP segment carries multiple in-flight responses, they are glued into a single response (the
  /// `\r\n` between them is stripped by `trim()`). For example, `150 Opening data connection` on the
  /// data channel and the immediately following `226 Transfer complete` become `150...226...`, so
  /// the parsed code is 150.
  ///
  /// Consequences (real failure, non-theoretical risk): `FTPDirectory.directoryContent()` reads
  /// `150` and determines that "the transmission has not yet ended", so `readResponse()` waits for
  /// `226` - but `226` was already swallowed and discarded in the previous step → **the command
  /// waits in vain until timeout → the upper layer treats the listing as failed → reconnect**. The smaller
  /// the directory and the faster the network, the easier it is for 150 and 226 to fall into the
  /// same silent window, so the symptom is exactly "it takes a long time to enter the directory
  /// occasionally".
  ///
  /// Fix: buffer at the byte level and return as soon as the **first complete response** has been
  /// parsed according to the protocol. Any remaining bytes stay in this buffer for the next
  /// `readResponse()` call, preserving the invariant that one `readResponse()` consumes exactly one
  /// response.
  final List<int> _pendingBytes = <int>[];

  /// ── Z3nF113 local patch (2026-09-16) ────────────────────────────────────
  /// Data connection (PASV/EPSV advertised port) establishment timeout.
  ///
  /// The upstream reuses the control connection timeout [timeout] (default 15~30s) directly to the
  /// data connection, and the data port in passive mode is a random high port that is **temporarily
  /// opened** by the server. If it is discarded by the firewall/kernel queue, the client will have
  /// to wait for the entire control timeout before failing to retry, which is manifested as
  /// "occasionally waiting for more than ten seconds to enter the directory." The data connection
  /// is a local and immediately identifiable connection (same computer room/LAN), and 8s is very
  /// generous.
  Duration dataConnectTimeout;

  FTPSocket(this.host, this.port, this.securityType, this.logger, this.timeout,
      {this.insecureSkipVerify = false,
      this.proxyType,
      this.proxyHost,
      this.proxyPort,
      this.proxyUsername,
      this.proxyPassword})
      : dataConnectTimeout =
            Duration(seconds: timeout < 8 ? timeout : 8);

  /// Control-connection entry point (RawSocket form).
  ///
  /// When the SOCKS5 proxy ([_useProxy]) is turned on, a transparent TCP channel is established
  /// through the proxy (the export host name is handed over to the proxy for resolution, adapting
  /// to the virtual intranet scenario where "the intranet host can only be resolved on the proxy
  /// side"); otherwise, direct connection. ⚠️ RawSocket in Dart is not a subtype of Socket. The
  /// read()/write() original buffer API of the control channel requires RawSocket, so
  /// `connectRawViaSocks5` is used.
  Future<RawSocket> _connectRawSocket(String targetHost, int targetPort,
      {required Duration timeout}) async {
    if (_useProxy) {
      return Socks5Socket.connectRawViaSocks5(
        proxyHost: proxyHost!,
        proxyPort: proxyPort!,
        targetHost: targetHost,
        targetPort: targetPort,
        username: proxyUsername,
        password: proxyPassword,
        timeout: timeout,
      );
    }
    return RawSocket.connect(targetHost, targetPort, timeout: timeout);
  }

  /// Establish a data connection (PASV/EPSV advertised port) and return a [Socket] for the caller
  /// to handle as a [Socket].
  ///
  /// The data port and control connection are on the same host ([host]), so the target host is
  /// fixed to [host]; when the proxy is enabled, it goes out of the network through
  /// `Socks5Socket.connectViaSocks5` via SOCKS5 (the returned wrapper class implements Socket, and
  /// its stream is a broadcast stream - the data channel only uses `await for`/listen once, and the
  /// semantics are consistent with the direct connection Socket).
  Future<Socket> connectDataSocket(int targetPort, Duration timeout) {
    if (_useProxy) {
      return Socks5Socket.connectViaSocks5(
        proxyHost: proxyHost!,
        proxyPort: proxyPort!,
        targetHost: host,
        targetPort: targetPort,
        username: proxyUsername,
        password: proxyPassword,
        timeout: timeout,
      );
    }
    return Socket.connect(host, targetPort, timeout: timeout);
  }

  /// Set current transfer type of socket
  ///
  /// Supported types are: [TransferType.auto], [TransferType.ascii], [TransferType.binary],
  TransferType get transferType => _transferType;

  /// Read the FTP Server response from the Stream
  ///
  /// Blocks until data is received!
  ///
  /// ── Z3nF113 local patch (2026-09-16) ────────────────────────────────────
  /// Upstream polls `RawSocket.available()` at a **fixed 300ms** interval (the original code is
  /// `await Future.delayed(Duration(milliseconds: 300))`), and `sendCommand()` calls `readResponse()`
  /// immediately after writing the command. `Future.doWhile` runs the first check **synchronously**,
  /// when the server response cannot possibly have arrived yet (at least one network RTT is
  /// required), so **every FTP command waits 300ms for nothing**.
  ///
  /// A directory listing takes 4 commands (CWD + PASV + MLSD + 226), so every "enter directory" and
  /// "go up one level" costs a fixed ≈1.2s; connection (welcome + USER + PASS), post-upload
  /// finalizeUpload polling, delete/rename/mkdir/SIZE behave the same way. This is the root cause of
  /// "FTP takes ages to load a remote directory while SFTP / SMB / WebDAV are fine": the latter three
  /// read responses in an event-driven way and have no fixed delay.
  ///
  /// Patch: poll for the first byte at 2ms granularity (back off to 25ms after 200ms to avoid
  /// spinning against abnormally slow servers); after data arrives, wait through a 10ms "silence
  /// window" before deciding the response is complete, preserving the original "ensure the response
  /// is complete" semantics (so a split TCP segment is not read halfway). If the server pauses longer
  /// than the silence window in the middle of a multi-line response, this falls back to the original
  /// recursive multi-line path (see `line[3] == '-'` below), which is no worse.
  ///
  /// Before fixing it back to the upstream, please confirm whether the upstream has fixed the
  /// polling (2.0.10 / 3.0.0 have not been fixed yet). Z3nF113 patch (2026-09-16): Added
  /// [timeoutOverride]. Upstream has a single fixed [timeout] (default 15~30s) used for both the TCP
  /// connect timeout and the command-response timeout. For liveness probes and short queries (NOOP,
  /// SIZE), 15s is far too long: when the server has silently dropped the connection, the client
  /// waits the full 15s before failing. This is the main reason "FTP sometimes takes a long time to
  /// enter a directory". Letting the caller choose a shorter timeout per command cuts the cost of a
  /// failed probe down to a few seconds.
  Future<FTPReply> readResponse({Duration? timeoutOverride}) async {
    const Duration pollInterval = Duration(milliseconds: 2);
    const Duration backoffInterval = Duration(milliseconds: 25);
    const Duration backoffAfter = Duration(milliseconds: 200);
    const Duration silenceWindow = Duration(milliseconds: 2);

    String r = '';
    Duration waited = Duration.zero;
    await Future.doWhile(() async {
      // Drain all bytes currently readable from the kernel into the buffer.
      while (_socket.available() > 0) {
        _pendingBytes.addAll(_socket.read()!);
      }

      // ① The first complete response can already be determined at the protocol level → return it immediately.
      // **Never wait for the silence window**: a response that arrives during the wait and belongs to the
      // next command would be swallowed into this response (which is exactly what upstream does).
      final first = _consumeFirstResponse();
      if (first != null) {
        r = first;
        return false;
      }

      // ② Partial data arrived but the response is still incomplete at the protocol level (TCP split it).
      if (_pendingBytes.isNotEmpty) {
        await Future.delayed(silenceWindow);
        if (_socket.available() > 0) return true; // More segments pending → keep reading
        // There is still no new data after silence: compatible with a few servers that do not end with CRLF as RFC
        // (Only send naked status codes such as "200", which can be tolerated by the upstream trim splicing implementation).
        final loose = _consumeLooseSingleLine();
        if (loose != null) {
          r = loose;
          return false;
        }
        return true; // Multiline response not yet received end line → continue waiting (until timeout)
      }

      // ③ Nothing received: polling (2ms granularity for the first 200ms, then backing off to 25ms).
      waited += pollInterval;
      await Future.delayed(
          waited < backoffAfter ? pollInterval : backoffInterval);
      return true;
    }).timeout(timeoutOverride ?? Duration(seconds: timeout), onTimeout: () {
      throw FTPConnectException('Timeout reached for Receiving response !');
    });

    if (r.startsWith("\n")) r = r.replaceFirst("\n", "");

    if (r.length < 3) throw FTPConnectException("Illegal Reply Exception", r);

    int? code;
    List<String> lines = r.split('\n');
    //get last code
    for (var line in lines) {
      if (line.length >= 3) code = int.tryParse(line.substring(0, 3)) ?? code;
    }
    //multiline response
    // Explanation: The multi-line response has been fetched all at once by _consumeFirstResponse (including the "NNN" ending line),
    // Therefore, the upstream "recursively read the next paragraph" logic is no longer needed.

    if (code == null) throw FTPConnectException("Illegal Reply Exception", r);

    FTPReply reply = FTPReply(code, r);
    logger.log('< ${reply.toString()}');
    return reply;
  }

  /// Get the first complete response from the [_pendingBytes] header (return its text and consume
  /// the corresponding bytes).
  ///
  /// Integrity criterion (RFC 959): A single-line response is `NNN<SP>...CRLF`; a multi-line
  /// response starts with `NNN-...CRLF` until the end line of `NNN<SP>...CRLF` with the same code
  /// appears. If the data is insufficient to determine, return null and wait for subsequent
  /// segmentation.
  String? _consumeFirstResponse() {
    var pos = 0;
    String? firstCode;
    var multiline = false;
    while (true) {
      final nl = _lfIndex(_pendingBytes, pos);
      if (nl < 0) return null; // No complete row yet
      var line = String.fromCharCodes(_pendingBytes.sublist(pos, nl));
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      final lineEnd = nl + 1;

      if (firstCode == null) {
        if (line.length < 3) return null;
        final code = line.substring(0, 3);
        if (int.tryParse(code) == null) return null;
        firstCode = code;
        multiline = line.length > 3 && line[3] == '-';
        if (!multiline) return _takeBytes(lineEnd);
      } else if (line.length >= 4 &&
          line.startsWith(firstCode) &&
          line[3] == ' ') {
        return _takeBytes(lineEnd);
      }
      pos = lineEnd;
    }
  }

  /// Compatibility fallback: a few servers do not terminate lines with CRLF as required by the RFC and only
  /// send naked status codes (such as `200`). After confirming that there is no subsequent data
  /// within the silent window, the entire buffer content is accepted as a single-line response.
  /// (The upstream trim splicing implementation also tolerates such servers, so the behavior
  /// remains compatible.)
  String? _consumeLooseSingleLine() {
    final text = Utf8Codec().decode(_pendingBytes, allowMalformed: true).trim();
    if (text.isEmpty || text.contains('\n')) return null;
    if (!RegExp(r'^\d{3}(\s|$)').hasMatch(text)) return null;
    _pendingBytes.clear();
    return text;
  }

  /// Take the first [n] bytes of [_pendingBytes] and return it as a consumed response.
  String _takeBytes(int n) {
    final text =
        Utf8Codec().decode(_pendingBytes.sublist(0, n), allowMalformed: true);
    _pendingBytes.removeRange(0, n);
    return text;
  }

  static int _lfIndex(List<int> bytes, int from) {
    for (var i = from; i < bytes.length; i++) {
      if (bytes[i] == 10) return i;
    }
    return -1;
  }

  /// Send a command [cmd] to the FTP Server if [waitResponse] the function waits for the reply,
  /// other wise return ''
  ///
  /// [responseTimeout] can override the response waiting timeout of this command (Z3nF113 patch,
  /// see [readResponse]).
  Future<FTPReply> sendCommand(String cmd, {Duration? responseTimeout}) {
    logger.log('> $cmd');
    _socket.write(Utf8Codec().encode('$cmd\r\n'));

    return readResponse(timeoutOverride: responseTimeout);
  }

  /// Send a command [cmd] to the FTP Server if [waitResponse] the function waits for the reply,
  /// other wise return ''
  void sendCommandWithoutWaitingResponse(String cmd) async {
    logger.log('> $cmd');
    _socket.write(Utf8Codec().encode('$cmd\r\n'));
  }

  /// Connect to the FTP Server and Login with [user] and [pass]
  Future<bool> connect(String user, String pass, {String? account}) async {
    logger.log('Connecting...');

    final timeout = Duration(seconds: this.timeout);

    try {
      // FTPS starts secure
      if (securityType == SecurityType.ftps) {
        if (_useProxy) {
          // SOCKS5 does the TLS handshake on top of the transparent channel (FTPS over SOCKS5).
          _socket = await _connectRawSocket(host, port, timeout: timeout);
          // Host must be passed explicitly: the remote end of the proxy channel is the proxy server, and the proxy address will be taken by default.
          // Doing SNI/certificate verification results in FTPS over SOCKS5 certificate name mismatch.
          _socket = await RawSecureSocket.secure(
            _socket,
            host: host,
            onBadCertificate: insecureSkipVerify ? (certificate) => true : null,
          );
        } else {
          _socket = await RawSecureSocket.connect(
            host,
            port,
            timeout: timeout,
            onBadCertificate: insecureSkipVerify ? (certificate) => true : null,
          );
        }
      } else {
        _socket = await _connectRawSocket(host, port, timeout: timeout);
      }
    } catch (e) {
      throw FTPConnectException(
          'Could not connect to $host ($port)', e.toString());
    }

    logger.log('Connection established, waiting for welcome message...');
    await readResponse();

    // FTPES needs to be upgraded prior to getting a welcome
    if (securityType == SecurityType.ftpes) {
      FTPReply lResp = await sendCommand('AUTH TLS');
      if (!lResp.isSuccessCode()) {
        lResp = await sendCommand('AUTH SSL');
        if (!lResp.isSuccessCode()) {
          throw FTPConnectException(
              'FTPES cannot be applied: the server refused both AUTH TLS and AUTH SSL commands',
              lResp.message);
        }
      }

      // Explicitly pass the host: the same as the remote end when directly connected (no behavior change), avoid when using SOCKS5 proxy
      // Use the proxy address to do SNI/certificate verification.
      _socket = await RawSecureSocket.secure(_socket,
          host: host,
          onBadCertificate: insecureSkipVerify ? (certificate) => true : null);
    }

    if ([SecurityType.ftpes, SecurityType.ftps].contains(securityType)) {
      await sendCommand('PBSZ 0');
      await sendCommand('PROT P');
    }

    // Send Username
    FTPReply lResp = await sendCommand('USER $user');

    //password required
    if (lResp.code == 331) {
      lResp = await sendCommand('PASS $pass');
      if (lResp.code == 332) {
        if (account == null) throw FTPConnectException('Account required');
        lResp = await sendCommand('ACCT $account');
        if (!lResp.isSuccessCode()) {
          throw FTPConnectException('Wrong Account', lResp.message);
        }
      } else if (!lResp.isSuccessCode()) {
        throw FTPConnectException('Wrong Username/password', lResp.message);
      }
      //account required
    } else if (lResp.code == 332) {
      if (account == null) throw FTPConnectException('Account required');
      lResp = await sendCommand('ACCT $account');
      if (!lResp.isSuccessCode()) {
        throw FTPConnectException('Wrong Account', lResp.message);
      }
    } else if (!lResp.isSuccessCode()) {
      throw FTPConnectException('Wrong username $user', lResp.message);
    }

    logger.log('Connected!');
    return true;
  }

  Future<FTPReply> openDataTransferChannel() async {
    FTPReply res = FTPReply(200, "");
    if (transferMode == TransferMode.active) {
      //todo later
    } else {
      res = await sendCommand(supportIPV6 ? 'EPSV' : 'PASV');
      if (!res.isSuccessCode()) {
        throw FTPConnectException('Could not start Passive Mode', res.message);
      }
    }

    return res;
  }

  /// Set the Transfer mode on [socket] to [mode]
  Future<void> setTransferType(TransferType pTransferType) async {
    //if we already in the same transfer type we do nothing
    if (_transferType == pTransferType) return;
    switch (pTransferType) {
      case TransferType.auto:
        // Set to ASCII mode
        await sendCommand('TYPE A');
        break;
      case TransferType.ascii:
        // Set to ASCII mode
        await sendCommand('TYPE A');
        break;
      case TransferType.binary:
        // Set to BINARY mode
        await sendCommand('TYPE I');
        break;
    }
    _transferType = pTransferType;
  }

  // Disconnect from the FTP Server
  //
  // ── Z3nF113 local patch (2026-09-16) ────────────────────────────────────
  // The upstream uses `await sendCommand('QUIT')` to wait for QUIT to respond. When the connection has been blocked by the server or intermediate
  // When the device is silently recycled (TCP is half-open), this QUIT will never receive a response and will wait in vain for a command timeout.
  // (default 15s) before throwing an exception and being swallowed by catch. In the "List Failed → Reconnect" path of this project
  // disconnect() is the first step, so the first failure list is enlarged to "15s timeout + 15s QUIT
  // Waiting in vain + reconnection handshake"**, this is exactly half the time of "FTP occasionally has to wait a long time to open the directory".
  // QUIT is just a polite notification (the server does not rely on it for cleaning), so it is changed to "Close as soon as it is sent, without waiting for response".
  Future<bool> disconnect() async {
    logger.log('Disconnecting...');

    try {
      sendCommandWithoutWaitingResponse('QUIT');
    } catch (ignored) {
      // Ignore
    }
    try {
      await _socket.close();
      _socket.shutdown(SocketDirection.both);
    } catch (ignored) {
      // Ignore
    }

    logger.log('Disconnected!');
    return true;
  }

  /// Hardly close the underlying socket: do not send QUIT, wait for any response (Z3nF113 patch,
  /// 2026-09-16).
  ///
  /// Used in scenarios where "the connection is known to be dead" (liveness detection
  /// failure/command timeout/transmission cancellation): At this time, any final action to control
  /// the connection will only result in another timeout, and direct destruction is the fastest way
  /// to reset.
  void destroy() {
    try {
      _socket.close();
    } catch (_) {}
    try {
      _socket.shutdown(SocketDirection.both);
    } catch (_) {}
  }
}
