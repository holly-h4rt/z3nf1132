import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/remote/lan_client.dart';

/// SMB Candidate identity sequence for anonymous login.
///
/// Background (2026-09-20 forum user feedback): The old implementation hardcoded anonymity into
/// `guest` (hard-coded in the native SmbService). When encountering the OpenWrt firmware with "the
/// anonymous account is not called guest", it was directly rejected by STATUS_LOGON_FAILURE - the
/// user described it as "the file manager can enter anonymously, but Z3nF113 cannot". Now try in
/// order from "most standard → most special"; if the order is wrong, it will slow down the
/// connection or change the existing behavior, so the sequence is nailed here.
void main() {
  group('smbUsernameAttempts (SMB login identity candidates)', () {
    test('Anonymous (empty username) → Standard empty username takes precedence, followed by the bottom line', () {
      expect(
        smbUsernameAttempts(''),
        equals(<String>['', 'guest', 'anonymous', 'nobody']),
      );
    });

    test('The first name in the anonymous candidate must be an empty username (NTLMSSP anonymous is the standard practice)', () {
      expect(smbUsernameAttempts('').first, isEmpty);
    });

    test('Purely blank usernames are also treated anonymously (the input box may only contain spaces)', () {
      expect(smbUsernameAttempts('   '), equals(kSmbAnonymousUsernames));
    });

    test('The user fills in the username → only tries once (does not silently downgrade to anonymous, to avoid the security illusion of "you can enter even if you fill in the wrong words")', () {
      expect(smbUsernameAttempts('root'), equals(<String>['root']));
      expect(smbUsernameAttempts('  admin  '), equals(<String>['admin']));
    });

    test('The name filled in by the user happens to be the anonymous account name → Still only tries once', () {
      expect(smbUsernameAttempts('guest'), equals(<String>['guest']));
      expect(smbUsernameAttempts('anonymous'), equals(<String>['anonymous']));
    });

    test('Candidate constants cover three common firmware configurations: guest / anonymous / nobody', () {
      expect(kSmbAnonymousUsernames, contains('guest'));
      expect(kSmbAnonymousUsernames, contains('anonymous'));
      expect(kSmbAnonymousUsernames, contains('nobody'));
      expect(kSmbAnonymousUsernames.length, greaterThanOrEqualTo(4));
    });
  });
}
