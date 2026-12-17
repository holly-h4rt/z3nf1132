/// The common logic of "failure determination + retry after reconstruction" for remote sessions.
///
/// Background (2026-09-20 forum user feedback): For remote connections (SFTP/SMB, etc.), after the
/// application is switched to the background, the network is switched, or the server is idle and
/// recycled, the underlying socket/native session is actually dead, but the Dart side only holds
/// its own "connected" mark and cannot sense it - so the next operation directly throws an error,
/// and the user's only way out is to exit the connection and re-enter (shown as "must log in
/// again").
///
/// Here, the process of "Which errors are considered connection failures" and "Retry once" are
/// extracted into pure logic to facilitate unit testing: The caller injects [attempt] (actual
/// operation) and [reconnect] (rebuild the client).
library;

import 'dart:async';

/// Keyword for connection/session errors (lowercase includes matches).
///
/// If it hits, it is considered that "you may be able to recover by trying again after
/// reestablishing the connection." On the contrary, authentication failure, insufficient
/// permissions, non-existent files, etc. **do not belong** here - reconnecting cannot solve them,
/// and will only wait for a handshake in vain.
///
/// Keyword sources: JSch (`Session is down` / `session is down`), smbj (`SMB session not
/// established`), dartssh2 (`SocketException`, `Broken pipe`), ftpconnect (`control connection
/// closed`) and dart:io's general socket error copy.
const List<String> kRemoteConnectionLostMarkers = <String>[
  'session is down',
  'session not found',
  'session is not connected',
  'session not established',
  'session has been closed',
  'not connected',
  'broken pipe',
  'connection reset',
  'connection closed',
  'connection aborted',
  'connection refused',
  'control connection closed',
  'channel is closed',
  'channel not opened',
  'socketexception',
  'socket closed',
  'unexpected end of file',
  'end of file',
  'pipe closed',
  'transport closed',
  'client is closed',
  // socket layer timeout = underlying connection dead (smbj `withSoTimeout` idle timeout, network outage, etc.),
  // Reestablish the connection to recover. Must be listed separately: Java's SocketTimeoutException toString is
  // "java.net.SocketTimeoutException: Read timed out" (lowercase contains read timed
  // out but does not contain socketexception), failure to make up for it will cause the session to die and become inaccessible and can only be restarted.
  // Client" (2026-09-30 troubleshooting conclusion: There is no idle timeout on the server, and the problem is determined on the client).
  'read timed out',
  'socket timed out',
  'socket timeout',
  // Dart side timeout (Future.timeout throws TimeoutException). Must include: Typical of SMB
  // The timing is "Native smbj withSoTimeout(60s) has not exploded yet, Dart side has exploded after 30s timeout".
  // The error text that reaches the judgment layer is "TimeoutException after 0:00:30...", which is the same as any of the above
  // None of the Java side markers match → The reconnection branch is never triggered after the session is suspended, and the user can only exit
  // The connection re-entered (2026-10-02 troubleshooting conclusion: the Java copywriting marker supplemented by 2f220a88 therefore failed).
  // When the session is alive but the server is simply slow, the cost is only "reestablishing the connection + trying one more time", which is acceptable.
  'timeoutexception',
  // SMB2 Status code session failure (smbj SMB2ApiException message is the status code constant
  // name, without spaces and without cause - cause chaining can't save them). Typical scenario: phone switching
  // The networking path was temporarily interrupted during the background period, and the Windows session has been recycled. TCP The first operation after recovery
  // The server directly returns STATUS_USER_SESSION_DELETED / STATUS_NETWORK_SESSION_EXPIRED
  // (2026-10-03 Freeze report: The SMB session on the server side disappears but TCP is still ESTABLISHED).
  // Note that there are underlines and no spaces in the smbj copy. Both writing methods must be covered.
  'session expired',
  'session_expired',
  'session deleted',
  'session_deleted',
  // The original text of SmbService when the session is no longer in the sessions table (the native-side session is cleared /
  // sessionId is invalid).
  'invalid or disconnected session',
  // The tree connection object cached by smbj has been closed (Share.close() after setting the disconnected flag,
  // All subsequent operations will throw "DiskShare has already been closed" - the native side cache will never
  // Invalid + checkAlive only checks connection.isConnected, so it always checks ALIVE). typical
  // Scenario: The first operation after the phone switches to the background and returns (2026-10-03 Double-ended log actual hammer: server side
  // TCP+SMB The session is alive throughout the whole process, which is purely due to the invalidation of the client cache object). Kotlin side getShare already
  // Add self-healing (if closed is found, the cache will be removed and the tree connection will be rebuilt). This marker is a side-effect of Dart:
  // In case the native self-healing is not blocked, it can be restored by rebuilding the client + retrying, and the page will no longer be frozen.
  'has already been closed',
  'share has been closed',
];

/// Does this error belong to the "connection/session has expired" category (reconnection may save
/// it).
bool isRemoteConnectionLostError(Object? error) {
  if (error == null) return false;
  // The TimeoutException thrown by Dart side Future.timeout is determined directly by type: it means
  // "The result was not obtained within the specified time." The most common cause for long connection protocols is the underlying connection.
  // Dead (silent packet loss/recycled), re-establishing the connection and retrying is the most transparent recovery path to the user.
  if (error is TimeoutException) return true;
  final s = error.toString().toLowerCase();
  if (s.isEmpty) return false;
  for (final marker in kRemoteConnectionLostMarkers) {
    if (s.contains(marker)) return true;
  }
  return false;
}

/// Execute [attempt]. When encountering a connection error, first [reconnect] and then try again.
///
/// - [maxRetries] Default 1: Retry only once. When the server is really unreachable, repeated handshakes will only make
/// It is better for the user to wait several more seconds than to throw the original error as it is.
/// - [reconnect] returns false **immediately** when it is in the reconnection cooldown period, or the rebuild itself fails.
/// Throw the original error without consuming retries.
/// - [shouldRetry] can override judgment (default [isRemoteConnectionLostError]).
/// - [onReconnected] Called back when the reconnection is successful and is about to be retried. The caller can use it for logs/light prompts.
///
/// Returns the result of [attempt]; throws the last error if all attempts fail (leaving the
/// original stack).
Future<T> retryWithRemoteReconnect<T>({
  required Future<T> Function() attempt,
  required Future<bool> Function() reconnect,
  bool Function(Object error)? shouldRetry,
  int maxRetries = 1,
  void Function(Object error, bool willRetry)? onError,
}) async {
  final canRetry = shouldRetry ?? isRemoteConnectionLostError;
  var retried = 0;
  while (true) {
    try {
      return await attempt();
    } catch (e) {
      if (retried >= maxRetries || !canRetry(e)) {
        onError?.call(e, false);
        rethrow;
      }
      final bool reconnected = await reconnect();
      if (!reconnected) {
        onError?.call(e, false);
        rethrow;
      }
      retried++;
      onError?.call(e, true);
    }
  }
}
