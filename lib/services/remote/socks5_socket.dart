import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Pure Dart SOCKS5 client helper (no third-party dependencies).
///
/// Purpose: Let FTP / WebDAV / SFTP (Dart fallback) connect out of the network through the SOCKS5
/// proxy to access the file server in the "virtual intranet" that is only reachable by the proxy.
///
/// Why write it yourself instead of using a package: `assignToHttpClient` of the ready-made package
/// (socks5_proxy 2.x) uses `InternetAddress(uri.host, type: unix)` internally as the export
/// address, which has hidden dangers for non-Unix targets; and the per-connection proxy requires a
/// fully controllable handshake. SOCKS5 The handshake protocol is short (RFC 1928 +
/// username/password extension RFC 1929), and self-implementation is reliable and easy to test
/// alone.
///
/// The export host name resolution is handed over to the proxy (`atyp=0x03` domain name), so the
/// scenario where "the intranet host can only be resolved on the proxy side" can also work - this
/// is the typical form of "virtual intranet disk".
///
/// The difference between the two entrances (⚠️ [RawSocket] in Dart is not a subtype of [Socket], both
/// There is no public interconversion API, the entry must be selected according to the caller's API form):
/// - [connectRawViaSocks5]: Returns [RawSocket]. Control connection of ftpconnect fork
/// Use `read()/write()` raw buffer API, which requires this form.
/// - [connectViaSocks5]: Returns [Socks5TunnelSocket] that implements [Socket].
/// `Socket` is a single subscription stream: if handshake reading is performed directly on the returned socket, the
/// The subscription of the stream will allow the upper layer (HttpClient / `await for`) to listen to the times for the second time
/// "Stream has already been listened to". so shake hands read away
/// `asBroadcastStream()`, the returned wrapper class exposes `stream` as a broadcast stream -
/// The upper layer "first listening" occurs on the broadcast stream and is always legal (same idea as the socks5_proxy package).
class Socks5Socket {
  Socks5Socket._();

  /// Establish a transparent TCP channel to [targetHost]:[targetPort] via SOCKS5 proxy
  /// [proxyHost]:[proxyPort], and return [RawSocket] that has completed the handshake (for the
  /// caller, it is a socket directly connected to the target).
  ///
  /// Used by the control connection of ftpconnect fork (its API form is RawSocket).
  ///
  /// [username]/[password] Optional; go to RFC 1929 username/password authentication when provided.
  /// [timeout] Limit the wait for each phase of the handshake (default 15s).
  static Future<RawSocket> connectRawViaSocks5({
    required String proxyHost,
    required int proxyPort,
    required String targetHost,
    required int targetPort,
    String? username,
    String? password,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final proxy = await RawSocket.connect(proxyHost, proxyPort, timeout: timeout);
    try {
      final reader = _RawSockReader(proxy, timeout);
      await _handshake(_SocksWriter.raw(proxy), reader, targetHost, targetPort,
          username: username, password: password);
      return proxy; // Handshake completed: this socket is now a transparent channel to the target
    } catch (e) {
      // The proxy connection must be closed if the handshake fails to avoid leaks.
      try {
        proxy.close();
      } catch (_) {}
      rethrow;
    }
  }

  /// Establish a transparent TCP channel through the SOCKS5 proxy and return the package that
  /// implements [Socket] (handshake has been completed).
  ///
  /// For use by callers consuming with [Socket] API such as WebDAV (HttpClient.connectionFactory),
  /// FTP data connections, etc. HTTPS After the caller gets the return value, the target calls
  /// [Socks5TunnelSocket.secureForTLS] to do the TLS upgrade (`HttpClient` will not complete the
  /// TLS handshake by itself after setting the custom `connectionFactory`.
  static Future<Socks5TunnelSocket> connectViaSocks5({
    required String proxyHost,
    required int proxyPort,
    required String targetHost,
    required int targetPort,
    String? username,
    String? password,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final proxy = await Socket.connect(proxyHost, proxyPort, timeout: timeout);
    try {
      // Broadcast stream: Use it for reading during the handshake period; after the handshake, the wrapper class continues to expose stream as the broadcast stream.
      // The upper layer's subscription to the broadcast stream (the first subscriber) is legal and will not consume data from each other with handshake reads.
      final bcast = proxy.asBroadcastStream();
      final reader = _BcastSockReader(bcast, timeout);
      await _handshake(_SocksWriter.stream(proxy), reader, targetHost, targetPort,
          username: username, password: password);
      // Cancel handshake period subscription: by default onCancel of asBroadcastStream will pause the underlying subscription.
      // Subsequently arriving data remains in the OS receiving buffer, and is continued to be consumed after the upper layer subscribes to the broadcast stream.
      await reader.dispose();
      return Socks5TunnelSocket(proxy, bcast);
    } catch (e) {
      try {
        proxy.destroy();
      } catch (_) {}
      rethrow;
    }
  }

  /// SOCKS5 Handshake shared protocol flow (RFC 1928 + RFC 1929).
  static Future<void> _handshake(
    _SocksWriter w,
    _SockReader reader,
    String targetHost,
    int targetPort, {
    String? username,
    String? password,
  }) async {
    // ── 1. Greetings: SOCKS version 5 + supported method list ──
    final useAuth = username != null && username.isNotEmpty;
    final methods = useAuth ? <int>[0x00, 0x02] : <int>[0x00];
    w.writeBytes(<int>[0x05, methods.length, ...methods]);
    final greeting = await reader.readExact(2);
    if (greeting[0] != 0x05) {
      throw const SocketException('SOCKS5 proxy returned unsupported version');
    }
    final selected = greeting[1];
    if (selected == 0x02) {
      // ── 2. Username/password authentication (RFC 1929)──
      final u = utf8.encode(username!);
      final p = utf8.encode(password ?? '');
      if (u.length > 255 || p.length > 255) {
        throw const SocketException('SOCKS5 proxy auth too long');
      }
      w.writeBytes(<int>[0x01, u.length, ...u, p.length, ...p]);
      final authReply = await reader.readExact(2);
      if (authReply[0] != 0x01 || authReply[1] != 0x00) {
        throw const SocketException('SOCKS5 proxy authentication failed');
      }
    } else if (selected != 0x00) {
      throw SocketException(
        'SOCKS5 proxy requires unsupported method 0x${selected.toRadixString(16)}',
      );
    }

    // ── 3. CONNECT request (in domain name form, handed over to the proxy for resolution)──
    final hostBytes = utf8.encode(targetHost);
    if (hostBytes.length > 255) {
      throw const SocketException('SOCKS5 target host too long');
    }
    w.writeBytes(<int>[
      0x05, // VER
      0x01, // CMD = CONNECT
      0x00, // RSV
      0x03, // ATYP = domain name
      hostBytes.length,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
    ]);

    // ── 4. Read response (VER REP RSV ATYP)──
    final rep = await reader.readExact(4);
    if (rep[0] != 0x05) {
      throw const SocketException('SOCKS5 proxy returned malformed reply');
    }
    if (rep[1] != 0x00) {
      throw SocketException(
        'SOCKS5 proxy CONNECT failed (code 0x${rep[1].toRadixString(16)})',
      );
    }

    // ── 5. Discard the binding address + port (not needed by the caller)──
    final atyp = rep[3];
    int addrLen;
    if (atyp == 0x01) {
      addrLen = 4; // IPv4
    } else if (atyp == 0x04) {
      addrLen = 16; // IPv6
    } else if (atyp == 0x03) {
      final lenByte = await reader.readExact(1);
      addrLen = lenByte[0]; // Domain name length
    } else {
      throw SocketException(
          'SOCKS5 proxy returned unsupported ATYP 0x${atyp.toRadixString(16)}');
    }
    await reader.readExact(addrLen + 2);
  }
}

/// Handshake period writing side abstraction (RawSocket.write / Socket.add two forms).
class _SocksWriter {
  final void Function(List<int> bytes) _send;
  _SocksWriter.raw(RawSocket s) : _send = ((b) => s.write(Uint8List.fromList(b)));
  _SocksWriter.stream(Socket s) : _send = s.add;
  void writeBytes(List<int> bytes) => _send(bytes);
}

/// Read-side abstraction during handshake (read exactly N bytes).
abstract class _SockReader {
  Future<Uint8List> readExact(int n);
}

/// RawSocket version: [RawSocket.read] Non-blocking, returns bytes if there is data, and null if
/// there is no data. The proxy response during the handshake period usually arrives in
/// milliseconds, and you can wait with a very short poll (RawSocket is a single subscription
/// stream, and it can no longer be monitored by the upper layer after subscription, so stream
/// subscription is not introduced).
class _RawSockReader implements _SockReader {
  final RawSocket _socket;
  final Duration _timeout;
  _RawSockReader(this._socket, this._timeout);

  @override
  Future<Uint8List> readExact(int n) async {
    final out = <int>[];
    final sw = Stopwatch()..start();
    while (out.length < n) {
      final chunk = _socket.read(n - out.length);
      if (chunk != null && chunk.isNotEmpty) {
        out.addAll(chunk);
      } else {
        if (sw.elapsed > _timeout) {
          throw const SocketException('SOCKS5 handshake read timeout');
        }
        await Future.delayed(const Duration(milliseconds: 2));
      }
    }
    return Uint8List.fromList(out);
  }
}

/// Socket broadcast streaming version: one subscription, internal buffering, reading exactly N
/// bytes.
class _BcastSockReader implements _SockReader {
  final Stream<Uint8List> _stream;
  final Duration _timeout;
  StreamSubscription<Uint8List>? _sub;
  final List<int> _buf = <int>[];

  _BcastSockReader(this._stream, this._timeout) {
    _sub = _stream.listen(
      _buf.addAll,
      onError: (Object _) {}, // The error is reflected on the reading side (readExact cannot get the data → timeout)
      cancelOnError: false,
    );
  }

  @override
  Future<Uint8List> readExact(int n) async {
    final sw = Stopwatch()..start();
    while (_buf.length < n) {
      if (sw.elapsed > _timeout) {
        throw const SocketException('SOCKS5 handshake read timeout');
      }
      // Broadcast stream events are delivered asynchronously, leaving the event loop and other data behind.
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    final out = Uint8List.fromList(_buf.sublist(0, n));
    _buf.removeRange(0, n);
    return out;
  }

  Future<void> dispose() async {
    // Cancel the last broadcast subscription: asBroadcastStream default onCancel will pause the bottom layer
    // By subscribing (not canceling), the data will not be lost and will be handed over to the upper layer to continue reading.
    await _sub?.cancel();
    _sub = null;
  }
}

/// Passthrough wrapper for [Socket]: the only difference is that `stream` is exposed as a broadcast
/// stream on the underlying socket.
///
/// Why packaging is needed: [Socket] is a single subscription stream, and the handshake has already
/// subscribed to the underlying stream through `asBroadcastStream()`; if the original [Socket] is
/// handed over directly to the upper layer (HttpClient / `await for`), they will throw "Stream has
/// already been listened to" when they listen again. Inherit [Stream] and let `map/first/last/...`
/// and other derived methods use this class `listen` (i.e. broadcast stream).
class Socks5TunnelSocket extends Stream<Uint8List> implements Socket {
  final Socket _raw;
  final Stream<Uint8List> _bcast;

  Socks5TunnelSocket(this._raw, this._bcast);

  /// Do TLS upgrade to the underlying real socket (HTTPS target).
  ///
  /// `SecureSocket.secure` internally calls the private `_detachRaw()` of the real Socket. Only the
  /// **real** Socket can be passed (the packaging class will cause NoSuchMethodError), and it will
  /// be repackaged after the upgrade is completed. [host] The target hostname must be passed
  /// explicitly (otherwise SNI/certificate verification will use the proxy address).
  Future<Socket> secureForTLS({String? host}) async {
    final sec = await SecureSocket.secure(_raw, host: host);
    return Socks5TunnelSocket(sec, sec.asBroadcastStream());
  }

  // ── Stream<Uint8List>: The only thing that needs to be covered is listen (the rest of the derived methods go here)──
  @override
  StreamSubscription<Uint8List> listen(void Function(Uint8List event)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    return _bcast.listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  // ── IOSink ──
  @override
  void add(List<int> data) => _raw.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _raw.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => _raw.addStream(stream);

  @override
  void write(Object? obj) => _raw.write(obj);

  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      _raw.writeAll(objects, separator);

  @override
  void writeln([Object? obj = '']) => _raw.writeln(obj);

  @override
  void writeCharCode(int charCode) => _raw.writeCharCode(charCode);

  @override
  Future<void> flush() => _raw.flush();

  @override
  Future<void> close() => _raw.close();

  @override
  void destroy() => _raw.destroy();

  // ── IOSink.encoding ──
  @override
  Encoding get encoding => _raw.encoding;

  @override
  set encoding(Encoding value) => _raw.encoding = value;

  // ── Socket information and control ──
  @override
  InternetAddress get address => _raw.address;

  @override
  int get port => _raw.port;

  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;

  @override
  int get remotePort => _raw.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);

  @override
  Future<void> get done => _raw.done;
}
