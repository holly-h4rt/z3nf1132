import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/remote/remote_session_recovery.dart';

/// There are two cornerstones of remote session self-healing: **failure determination** and **retry
/// after reconstruction**.
///
/// Background (2026-09-20 forum user feedback): SFTP The deletion failed after switching to the
/// background, and you must exit the connection and re-enter. If the judgment is too wide, the
/// "authentication failed/the file does not exist" will wait for a reconnection handshake in vain;
/// if the judgment is too narrow, the "session has been recycled" scenario will not be saved.
/// Similarly, the number of retries must be exactly 1.
void main() {
  group('isRemoteConnectionLostError (connection failure determination)', () {
    test('JSch session was recycled → hit', () {
      expect(isRemoteConnectionLostError(Exception('Session is down')), isTrue);
      expect(
        isRemoteConnectionLostError(Exception('SFTP session not found: abc-123')),
        isTrue,
      );
    });

    test('smbj session not established → hit', () {
      expect(
        isRemoteConnectionLostError(
          Exception('SMB session not established. Call connect() first.'),
        ),
        isTrue,
      );
    });

    test('Connection class exception for dart:io/dartssh2 → hit', () {
      expect(isRemoteConnectionLostError(Exception('Broken pipe')), isTrue);
      expect(
        isRemoteConnectionLostError(Exception('Connection reset by peer')),
        isTrue,
      );
      expect(
        isRemoteConnectionLostError(Exception('SocketException: Connection closed')),
        isTrue,
      );
      expect(isRemoteConnectionLostError(Exception('channel is closed')), isTrue);
      expect(
        isRemoteConnectionLostError(Exception('unexpected end of file')),
        isTrue,
      );
    });

    test('FTP Control connection recycled → hit', () {
      expect(
        isRemoteConnectionLostError(Exception('control connection closed')),
        isTrue,
      );
    });

    test('Dart side timeout (main manifestation of session suspended animation) → hit', () {
      // SMB Timing: The native smbj withSoTimeout(60s) has not exploded yet, and the Dart side will explode after 30s timeout.
      // It is this TimeoutException that reaches the decision layer - if it is not included, the reconnect branch will take forever
      // Not triggered (2026-10-02 troubleshooting: 2f220a88 only filled the Java copywriting marker, so it failed).
      expect(
        isRemoteConnectionLostError(
          TimeoutException('Future not completed', const Duration(seconds: 30)),
        ),
        isTrue,
      );
      // When the upper layer wraps the timeout into a normal Exception and then throws it, it relies on the copywriting marker to cover it up.
      expect(
        isRemoteConnectionLostError(
          Exception('TimeoutException after 0:00:30.000000: Future not completed'),
        ),
        isTrue,
      );
    });

    test('Authentication failed / Insufficient permissions / File does not exist → Missed (reconnecting cannot save it, don’t wait in vain)', () {
      expect(
        isRemoteConnectionLostError(
          Exception("SMB connect failed: STATUS_LOGON_FAILURE"),
        ),
        isFalse,
      );
      expect(
        isRemoteConnectionLostError(Exception('Permission denied (publickey)')),
        isFalse,
      );
      expect(
        isRemoteConnectionLostError(Exception('Failed to list directory: not found')),
        isFalse,
      );
      expect(isRemoteConnectionLostError(null), isFalse);
      expect(isRemoteConnectionLostError(''), isFalse);
    });
  });

  group('retryWithRemoteReconnect (retry once after rebuilding)', () {
    test('First success → does not trigger reconnection', () async {
      var attempts = 0;
      var reconnects = 0;
      final result = await retryWithRemoteReconnect<String>(
        attempt: () async {
          attempts++;
          return 'ok';
        },
        reconnect: () async {
          reconnects++;
          return true;
        },
      );
      expect(result, 'ok');
      expect(attempts, 1);
      expect(reconnects, 0);
    });

    test('Non-connection type error → do not reconnect, throw the original error', () async {
      var reconnects = 0;
      await expectLater(
        retryWithRemoteReconnect<void>(
          attempt: () async => throw Exception('Permission denied'),
          reconnect: () async {
            reconnects++;
            return true;
          },
        ),
        throwsA(predicate((e) => e.toString().contains('Permission denied'))),
      );
      expect(reconnects, 0);
    });

    test('Connection failure + reconnection successful → try again and succeed', () async {
      var attempts = 0;
      var reconnects = 0;
      final retryFlags = <bool>[];
      final result = await retryWithRemoteReconnect<String>(
        attempt: () async {
          attempts++;
          if (attempts == 1) throw Exception('Session is down');
          return 'recovered';
        },
        reconnect: () async {
          reconnects++;
          return true;
        },
        onError: (_, willRetry) => retryFlags.add(willRetry),
      );
      expect(result, 'recovered');
      expect(attempts, 2, reason: 'Only retry once');
      expect(reconnects, 1);
      expect(retryFlags, [true], reason: 'When the reconnection is successful, the caller should be informed that "will try again"');
    });

    test('Reconnection is intercepted by cooling (reconnect returns false) → throw the original error immediately', () async {
      var attempts = 0;
      var reconnects = 0;
      final retryFlags = <bool>[];
      await expectLater(
        retryWithRemoteReconnect<void>(
          attempt: () async {
            attempts++;
            throw Exception('Session is down');
          },
          reconnect: () async {
            reconnects++;
            return false; // within cooling window
          },
          onError: (_, willRetry) => retryFlags.add(willRetry),
        ),
        throwsA(predicate((e) => e.toString().contains('Session is down'))),
      );
      expect(attempts, 1, reason: 'If reconnection fails, you should not try again.');
      expect(reconnects, 1);
      expect(retryFlags, [false]);
    });

    test('Reconnection is successful but retry still fails → Throw the second error and do not try again.', () async {
      var attempts = 0;
      var reconnects = 0;
      await expectLater(
        retryWithRemoteReconnect<void>(
          attempt: () async {
            attempts++;
            if (attempts == 1) throw Exception('Session is down');
            throw Exception('Session is down again');
          },
          reconnect: () async {
            reconnects++;
            return true;
          },
        ),
        throwsA(predicate((e) => e.toString().contains('again'))),
      );
      expect(attempts, 2);
      expect(reconnects, 1);
    });

    test('maxRetries=2 → allow two consecutive rebuilds', () async {
      var attempts = 0;
      var reconnects = 0;
      final result = await retryWithRemoteReconnect<String>(
        attempt: () async {
          attempts++;
          if (attempts <= 2) throw Exception('Broken pipe');
          return 'ok-after-2';
        },
        reconnect: () async {
          reconnects++;
          return true;
        },
        maxRetries: 2,
      );
      expect(result, 'ok-after-2');
      expect(attempts, 3);
      expect(reconnects, 2);
    });
  });
}
