import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/network_connections_service.dart';

/// Connection type identification (`NetworkConnectionModel.type`).
///
/// ⚠️ The **values of this field are not uniform**, which is a pitfall:
/// - FTP / SFTP / WebDav / SAF stores fixed English constants;
/// - **SMB stores localized tags** (Chinese "LAN/SMB", English "LAN/SMB", Traditional Chinese
/// "LAN/SMB"), historical versions also include `SMB` / `Samba` / `CIFS`.
/// The old code uses `type == 'FTP'` for equivalent comparison. When changing the language/editing the old connection, it will mismatch and throw
/// `ArgumentError('Unsupported connection type')` - The entire connection cannot be opened.
void main() {
  group('detectRemoteProtocolKind (protocol identification)', () {
    test('Fixed English constants', () {
      expect(detectRemoteProtocolKind('FTP'), RemoteProtocolKind.ftp);
      expect(detectRemoteProtocolKind('WebDav'), RemoteProtocolKind.webdav);
      expect(detectRemoteProtocolKind('saf'), RemoteProtocolKind.saf);
    });

    test('SFTP must be hit before FTP (sftp itself contains the substring ftp)', () {
      expect(detectRemoteProtocolKind('SFTP'), RemoteProtocolKind.sftp);
      expect(detectRemoteProtocolKind('sftp'), RemoteProtocolKind.sftp);
    });

    test('Localized tags for SMB (case-insensitive)', () {
      expect(detectRemoteProtocolKind('LAN/SMB'), RemoteProtocolKind.smb);
      expect(detectRemoteProtocolKind('lan/smb'), RemoteProtocolKind.smb);
      expect(detectRemoteProtocolKind('SMB (LAN)'), RemoteProtocolKind.smb);
    });

    test('Historical value of SMB (v1.x saved in Samba / CIFS)', () {
      expect(detectRemoteProtocolKind('SMB'), RemoteProtocolKind.smb);
      expect(detectRemoteProtocolKind('Samba'), RemoteProtocolKind.smb);
      expect(detectRemoteProtocolKind('CIFS'), RemoteProtocolKind.smb);
      expect(detectRemoteProtocolKind('smb'), RemoteProtocolKind.smb);
    });

    test('WebDAV tag (WEB sharing)', () {
      expect(detectRemoteProtocolKind('WEB share'), RemoteProtocolKind.webdav);
      expect(detectRemoteProtocolKind('webdav'), RemoteProtocolKind.webdav);
    });

    test('SAF directory (called SAF Folder in the wizard)', () {
      expect(detectRemoteProtocolKind('SAF Folder'), RemoteProtocolKind.saf);
    });

    test('Unknown / empty value → null (hand to the caller to throw Unsupported connection type)', () {
      expect(detectRemoteProtocolKind(''), isNull);
      expect(detectRemoteProtocolKind(null), isNull);
      expect(detectRemoteProtocolKind('unknown-proto'), isNull);
    });
  });

  group('isSmbType (consistent with old call site with type branch)', () {
    test('Localization tags/historical values/standard values all hit', () {
      for (final t in ['LAN/SMB', 'lan/smb', 'SMB (LAN)', 'SMB', 'Samba', 'CIFS']) {
        expect(NetworkConnectionsService.isSmbType(t), isTrue, reason: t);
      }
    });

    test('Other protocols are not affected', () {
      for (final t in ['FTP', 'SFTP', 'WebDav', 'saf', '']) {
        expect(NetworkConnectionsService.isSmbType(t), isFalse, reason: t);
      }
    });
  });
}
