import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/ui/widgets/conflict_dialog.dart';

/// `resolveConflictFileInfo` - The only value entry for the conflict dialog "size/modification
/// time".
///
/// The boundary here directly determines what the dialog displays when pasting duplicate names remotely:
/// - Remote entries are brought in by the caller (no local stat is done);
/// - The local target stat outputs the real value;
/// - **Empty path / non-existent path must be "unknown"**: Dart's `File('').stat()` does not throw an exception,
/// Instead, it returns `size: -1 / 1970-01-01`. The old implementation directly displays these two placeholder values to the user.
/// ("0 B · 1970-01-01" on the dialog - size=-1 will become 0 B through formatBytes).
void main() {
  test('The caller gave the information → adopt it as it is, without doing local stat', () async {
    final given = ConflictFileInfo(
      size: 12345,
      modified: DateTime(2026, 9, 19, 23, 40),
    );
    // The path is deliberately given to something that does not exist, which proves that stat will not be used.
    final resolved = await resolveConflictFileInfo(
      File('/definitely/not/here/zzz'),
      given,
    );
    expect(resolved.size, 12345);
    expect(resolved.modified, DateTime(2026, 9, 19, 23, 40));
  });

  test('Local real file → Get the real size and modification time', () async {
    final dir = await Directory.systemTemp.createTemp('conflict_info_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final file = File('${dir.path}/a.bin');
    await file.writeAsBytes(List.filled(2048, 3));

    final resolved = await resolveConflictFileInfo(file, null);
    expect(resolved.size, 2048);
    expect(resolved.modified, isNotNull);
    expect(resolved.modified!.millisecondsSinceEpoch, greaterThan(0));
  });

  test('Path does not exist → unknown (size/modified are both null, not 0/1970)', () async {
    final resolved = await resolveConflictFileInfo(
      File('${Directory.systemTemp.path}/z3nf113_zzz_not_exists/a.bin'),
      null,
    );
    expect(resolved.size, isNull);
    expect(resolved.modified, isNull);
  });

  test('Empty path (remote scenario where the old caller passes File(\'\') → unknown, not -1 B / 1970-01-01', () async {
    final resolved = await resolveConflictFileInfo(File(''), null);
    expect(resolved.size, isNull, reason: 'Dart will return -1, which must not be used as the real size');
    expect(resolved.modified, isNull, reason: 'Dart will return 1970-01-01, which must not be regarded as the real time');
  });
}
