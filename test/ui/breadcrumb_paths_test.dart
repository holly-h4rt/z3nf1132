import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/providers/file_manager_provider.dart';

/// Regression of breadcrumb "label + target path" (pure function
/// `FileManagerProvider.breadcrumbPaths`).
///
/// Background (user feedback): WebDAV connection saves `/dav` in `192.168.100.1:5244/dav` as
/// `rootPath` in the connection. The old implementation always regarded the root as `/`, so
/// "/dav/115Network Disk" was divided into two segments `dav` + `115Network Disk`, and the root target was
/// counted as `/` → Click on the breadcrumbs `dav` to actually request `http://host/` (outside the
/// connection range) → **Unable to return to the network disk list** (silent and no response).
///
/// Three things nailed here:
/// ① Remote root target = connect to the real root (can be other than `/`), **never generate `/`**;
/// ② The path in the form of `cryptremote://` / `remote://` also starts from the connection root;
/// ③ The local path behavior remains unchanged (still rooted at `/`).
void main() {
  List<String> labelsOf({
    required String currentPath,
    required bool isRemoteTab,
    required String remoteRoot,
    String connName = '',
    String rootLabel = 'Root',
  }) =>
      FileManagerProvider.breadcrumbPaths(
        currentPath: currentPath,
        isRemoteTab: isRemoteTab,
        remoteRoot: remoteRoot,
        connName: connName,
        rootLabel: rootLabel,
      ).labels;

  List<String> targetsOf({
    required String currentPath,
    required bool isRemoteTab,
    required String remoteRoot,
    String connName = '',
    String rootLabel = 'Root',
  }) =>
      FileManagerProvider.breadcrumbPaths(
        currentPath: currentPath,
        isRemoteTab: isRemoteTab,
        remoteRoot: remoteRoot,
        connName: connName,
        rootLabel: rootLabel,
      ).targets;

  group('Remote root other than / (/dav for WebDAV)', () {
    test('Bare server path: "/" the root target must fall in /dav, not /', () {
      final labels = labelsOf(
        currentPath: '/dav/115 Cloud',
        isRemoteTab: true,
        remoteRoot: '/dav',
        connName: '115',
      );
      final targets = targetsOf(
        currentPath: '/dav/115 Cloud',
        isRemoteTab: true,
        remoteRoot: '/dav',
        connName: '115',
      );

      expect(labels, ['115', '115 Cloud']);
      expect(targets, ['/dav', '/dav/115 Cloud']);
      expect(targets, isNot(contains('/')), reason: 'Remote never allow build / target');
    });

    test('When the connection name is empty, the root section will return to display the last section of rootPath (dav) - exactly the section clicked by the user.', () {
      final labels = labelsOf(
        currentPath: '/dav/115 Cloud',
        isRemoteTab: true,
        remoteRoot: '/dav',
      );
      expect(labels, ['dav', '115 Cloud']);
    });

    test('rootPath with trailing slash/missing leading slash must be normalized', () {
      for (final raw in ['/dav/', 'dav', 'dav/']) {
        expect(
          targetsOf(
            currentPath: '/dav/115 Cloud',
            isRemoteTab: true,
            remoteRoot: raw,
            connName: '115',
          ),
          ['/dav', '/dav/115 Cloud'],
          reason: 'rootPath="$raw" should be normalized to /dav',
        );
      }
    });

    test('Already connecting the root: only the root segment is left, click it to return to /dav', () {
      expect(labelsOf(currentPath: '/dav', isRemoteTab: true, remoteRoot: '/dav'),
          ['dav']);
      expect(
        targetsOf(currentPath: '/dav', isRemoteTab: true, remoteRoot: '/dav'),
        ['/dav'],
      );
    });

    test('remote:// form: root target with connection prefix, not bare /', () {
      expect(
        targetsOf(
          currentPath: 'remote://abc|/dav/115 Cloud',
          isRemoteTab: true,
          remoteRoot: '/dav',
          connName: '115',
        ),
        ['remote://abc|/dav', 'remote://abc|/dav/115 Cloud'],
      );
      expect(
        labelsOf(
          currentPath: 'remote://abc|/dav/115 Cloud',
          isRemoteTab: true,
          remoteRoot: '/dav',
          connName: '115',
        ),
        ['115', '115 Cloud'],
      );
    });

    test('cryptremote:// form: root target maintains virtual prefix', () {
      expect(
        targetsOf(
          currentPath: 'cryptremote://abc|/dav/Encrypted Folder',
          isRemoteTab: true,
          remoteRoot: '/dav',
          connName: '115',
        ),
        ['cryptremote://abc|/dav', 'cryptremote://abc|/dav/Encrypted Folder'],
      );
      // Already mounting root encrypted
      expect(
        targetsOf(
          currentPath: 'cryptremote://abc|/dav',
          isRemoteTab: true,
          remoteRoot: '/dav',
          connName: '115',
        ),
        ['cryptremote://abc|/dav'],
      );
    });
  });

  group('Remote root is / (SMB / FTP / SFTP shared root) behavior unchanged', () {
    test('Accumulate step by step, the root target is /', () {
      expect(
        labelsOf(
          currentPath: '/share/docs',
          isRemoteTab: true,
          remoteRoot: '/',
          connName: 'NAS',
        ),
        ['NAS', 'share', 'docs'],
      );
      expect(
        targetsOf(
          currentPath: '/share/docs',
          isRemoteTab: true,
          remoteRoot: '/',
          connName: 'NAS',
        ),
        ['/', '/share', '/share/docs'],
      );
    });
  });

  group('Local path behavior unchanged (still rooted at /)', () {
    test('/storage/emulated/0/Download', () {
      expect(
        labelsOf(
          currentPath: '/storage/emulated/0/Download',
          isRemoteTab: false,
          remoteRoot: '/',
          rootLabel: 'Root',
        ),
        ['Root', 'storage', 'emulated', '0', 'Download'],
      );
      expect(
        targetsOf(
          currentPath: '/storage/emulated/0/Download',
          isRemoteTab: false,
          remoteRoot: '/',
        ),
        [
          '/',
          '/storage',
          '/storage/emulated',
          '/storage/emulated/0',
          '/storage/emulated/0/Download',
        ],
      );
    });

    test('Root directory: only one rootLabel left, target /', () {
      expect(
        labelsOf(currentPath: '/', isRemoteTab: false, remoteRoot: '/', rootLabel: 'Internal Storage'),
        ['Internal Storage'],
      );
      expect(
        targetsOf(currentPath: '/', isRemoteTab: false, remoteRoot: '/'),
        ['/'],
      );
    });
  });

  group('Labels and targets must correspond one-to-one (user feedback: click `0` to jump to /storage/emulated)', () {
    /// The UI uses `List.generate(labels.length)` and selects `targets[index]` according to the
    /// same subscript, so the lengths of the two must be equal, and **the target of each cell is
    /// the directory pointed to by the label of that cell**. Historical bug: The local branch
    /// labels has one less item than targets (`/` is not labeled), so all labels are collectively
    /// misaligned and point to the previous layer, and clicking `0` will return to
    /// `/storage/emulated`.
    void expectAligned({
      required String currentPath,
      required bool isRemoteTab,
      required String remoteRoot,
      String connName = '',
    }) {
      final labels = labelsOf(
        currentPath: currentPath,
        isRemoteTab: isRemoteTab,
        remoteRoot: remoteRoot,
        connName: connName,
      );
      final targets = targetsOf(
        currentPath: currentPath,
        isRemoteTab: isRemoteTab,
        remoteRoot: remoteRoot,
        connName: connName,
      );
      expect(labels.length, targets.length,
          reason: '$currentPath: The number of tags must be equal to the target number (otherwise the UI will be misaligned)');
      expect(targets.last, currentPath, reason: 'The last segment must point to the current path itself');
    }

    test('A subdirectory of /storage/emulated/0: point `0` should fall in /storage/emulated/0', () {
      const current = '/storage/emulated/0/My Folder';
      final labels =
          labelsOf(currentPath: current, isRemoteTab: false, remoteRoot: '/');
      final targets =
          targetsOf(currentPath: current, isRemoteTab: false, remoteRoot: '/');
      expectAligned(currentPath: current, isRemoteTab: false, remoteRoot: '/');

      // Press the label to find "that box" - exactly what the user pointed to
      final idx = labels.indexOf('0');
      expect(idx, isNot(-1));
      expect(targets[idx], '/storage/emulated/0',
          reason: 'Clicking on the label `0` must enter /storage/emulated/0 and cannot exit to /storage/emulated');
      expect(labels.indexOf('storage'), 1);
      expect(targets[1], '/storage');
    });

    test('Local/remote (including remote:// and cryptremote://) are always aligned', () {
      expectAligned(currentPath: '/storage/emulated/0/Download', isRemoteTab: false, remoteRoot: '/');
      expectAligned(currentPath: '/', isRemoteTab: false, remoteRoot: '/');
      expectAligned(currentPath: '/dav/115 Cloud', isRemoteTab: true, remoteRoot: '/dav', connName: '115');
      expectAligned(currentPath: '/dav', isRemoteTab: true, remoteRoot: '/dav');
      expectAligned(currentPath: '/share/docs', isRemoteTab: true, remoteRoot: '/', connName: 'NAS');
      expectAligned(
          currentPath: 'remote://abc|/dav/115 Cloud',
          isRemoteTab: true,
          remoteRoot: '/dav',
          connName: '115');
      expectAligned(
          currentPath: 'cryptremote://abc|/dav/Encrypted Folder',
          isRemoteTab: true,
          remoteRoot: '/dav',
          connName: '115');
    });
  });

  /// displayPath (2026-10-02): During the conflict, currentPath is the **ciphertext physical path**
  /// (directly accessed by the plainNameClash entry), and labels must be displayed using the
  /// decrypted virtual path; targets must still be calculated by currentPath - navigate to the
  /// physical path, and the virtual path will be hijacked to the plaintext directory by the
  /// "plaintext already exists" short-circuit.
  group('displayPath: labels use display paths and targets to maintain physical paths', () {
    const physical = '/storage/emulated/0/DCIM/jX0p4rbZYQaKUlXTWGzRBQ';
    const display = '/storage/emulated/0/DCIM/Camera';

    test('labels come from displayPath (plain text name), targets come from currentPath (physical path)', () {
      final bc = FileManagerProvider.breadcrumbPaths(
        currentPath: physical,
        isRemoteTab: false,
        remoteRoot: '/',
        rootLabel: 'Root',
        displayPath: display,
      );

      expect(bc.labels, ['Root', 'storage', 'emulated', '0', 'DCIM', 'Camera']);
      expect(bc.targets, [
        '/',
        '/storage',
        '/storage/emulated',
        '/storage/emulated/0',
        '/storage/emulated/0/DCIM',
        physical,
      ]);
    });

    test('displayPath has the same number of segments as currentPath ⇒ labels/targets still corresponds one to one', () {
      final bc = FileManagerProvider.breadcrumbPaths(
        currentPath: physical,
        isRemoteTab: false,
        remoteRoot: '/',
        displayPath: display,
      );
      expect(bc.labels.length, bc.targets.length);
      expect(bc.targets.last, physical, reason: 'The last segment must point to the current physical path');
      // The point DCIM section should fall in the physical parent directory (without the ciphertext name)
      final idx = bc.labels.indexOf('DCIM');
      expect(bc.targets[idx], '/storage/emulated/0/DCIM');
    });

    test('The behavior is completely unchanged when displayPath is not passed (existing use cases are not affected)', () {
      final bc = FileManagerProvider.breadcrumbPaths(
        currentPath: physical,
        isRemoteTab: false,
        remoteRoot: '/',
        rootLabel: 'Root',
      );
      expect(
        bc.labels,
        ['Root', 'storage', 'emulated', '0', 'DCIM', 'jX0p4rbZYQaKUlXTWGzRBQ'],
      );
      expect(bc.targets.last, physical);
    });
  });
}
