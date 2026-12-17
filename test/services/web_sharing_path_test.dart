/// Web sharing path security verification returns.
///
/// The old implementation uses `p.normalize(x).startsWith(p.normalize(root))`: the tail delimiter
/// is missing, `/root/../rootEvil` still starts with `/root` after normalization → passes the check
/// and escapes to the same level directory. New implementation uses `p.isWithin`. This test pins
/// the classic bypass samples and must all be rejected.
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/web_sharing_service.dart';

void main() {
  const root = '/storage/emulated/0';

  test('Intra-root path release', () {
    expect(WebSharingService.isWithinRoot('/storage/emulated/0/DCIM', root), isTrue);
    expect(WebSharingService.isWithinRoot('/storage/emulated/0/a/b/c.txt', root), isTrue);
    expect(WebSharingService.isWithinRoot('/storage/emulated/0', root), isTrue,
        reason: 'The root directory itself is released');
    expect(WebSharingService.isWithinRoot('/storage/emulated/0/', root), isTrue);
  });

  test('Classic prefix bypass samples are all rejected', () {
    // /root/../0evil → normalized to /storage/emulated/0evil (sibling directory at the same level)
    expect(
      WebSharingService.isWithinRoot('/storage/emulated/0/../0evil', root),
      isFalse,
      reason: 'The old startsWith implementation would pass this path',
    );
    expect(WebSharingService.isWithinRoot('/storage/emulated/0/..', root), isFalse);
    expect(WebSharingService.isWithinRoot('/storage/emulated/0/../..', root), isFalse);
    expect(WebSharingService.isWithinRoot('/storage/emulated/0evil', root), isFalse);
    expect(WebSharingService.isWithinRoot('/data/local/tmp', root), isFalse);
  });

  test('Paths containing.. but ultimately still within the root are allowed', () {
    expect(
      WebSharingService.isWithinRoot('/storage/emulated/0/DCIM/../Download', root),
      isTrue,
    );
  });

  test('Unnormalized relative confusion form rejection', () {
    expect(
      WebSharingService.isWithinRoot('/storage/emulated/0/./../../etc', root),
      isFalse,
    );
  });
}
