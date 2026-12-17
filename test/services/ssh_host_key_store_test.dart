/// SSH host key TOFU storage regression (accept-new semantics).
///
/// The previous two SFTP channels did not verify the host key (MITM was left open). This test nails:
/// 1. Record fingerprints and release when connecting for the first time;
/// 2. The fingerprints are consistent and released;
/// 3. Rejection due to inconsistent fingerprints (server reinstallation/hijacking);
/// 4. Records of different hosts/ports do not interfere with each other.
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/ssh_host_key_store.dart';

void main() {
  // Memory storage for testing (FlutterSecureStorage for production environment)
  late Map<String, String> store;

  setUp(() {
    store = {};
    SshHostKeyStore.overrideStore = store;
  });

  tearDown(() {
    SshHostKeyStore.overrideStore = null;
  });

  test('Record fingerprints and release when connecting for the first time', () async {
    final ok = await SshHostKeyStore.verifyTofu(
      host: 'nas.local',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:AAAA',
    );
    expect(ok, isTrue);
    expect(store['sftp_hostkey_nas.local_22'], 'ssh-ed25519 SHA256:AAAA');
  });

  test('Fingerprint consistent release', () async {
    await SshHostKeyStore.verifyTofu(
      host: 'nas.local',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:AAAA',
    );
    final ok = await SshHostKeyStore.verifyTofu(
      host: 'nas.local',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:AAAA',
    );
    expect(ok, isTrue);
  });

  test('Fingerprint inconsistency (server change/hijack) rejected', () async {
    await SshHostKeyStore.verifyTofu(
      host: 'nas.local',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:AAAA',
    );
    final ok = await SshHostKeyStore.verifyTofu(
      host: 'nas.local',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:BBBB',
    );
    expect(ok, isFalse);
  });

  test('Fingerprints after the same algorithm change are also rejected if they are inconsistent (cross-algorithm replacement)', () async {
    await SshHostKeyStore.verifyTofu(
      host: 'box',
      port: 2222,
      keyType: 'ssh-rsa',
      fingerprint: 'SHA256:CCCC',
    );
    final ok = await SshHostKeyStore.verifyTofu(
      host: 'box',
      port: 2222,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:CCCC',
    );
    expect(ok, isFalse);
  });

  test('Different hosts/ports do not interfere with each other', () async {
    expect(
      await SshHostKeyStore.verifyTofu(
        host: 'a',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:K1',
      ),
      isTrue,
    );
    expect(
      await SshHostKeyStore.verifyTofu(
        host: 'b',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:K2',
      ),
      isTrue,
    );
    expect(
      await SshHostKeyStore.verifyTofu(
        host: 'a',
        port: 2222,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:K3',
      ),
      isTrue,
    );
    expect(
      await SshHostKeyStore.verifyTofu(
        host: 'a',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:K1',
      ),
      isTrue,
    );
  });

  test('sha256Fingerprint has the same format as OpenSSH (no padding)', () {
    final fp = SshHostKeyStore.sha256Fingerprint([1, 2, 3]);
    expect(fp.startsWith('SHA256:'), isTrue);
    expect(fp.contains('='), isFalse, reason: 'OpenSSH fingerprint does not include padding');
  });
}
