import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/core/utils.dart';

/// QQ / WeChat and other IM will append the sequence number when the target directory already has a
/// file with the same name: `app.apk` → `app.apk.1`.
///
/// This set of tests locks the normalized boundaries of "valid extensions" - it determines icons, categories, thumbnails,
/// Opening method, APK installation entrance, accidental damage (the real name is changed) or missed judgment (`.apk.1` cannot be recognized)
/// will directly become user-visible bugs:
/// - Missing judgment: `.apk.1` is used as a zip bundle to decompress and install → "No response after clicking the installation button";
/// - Accidental injury: strip `.zip.001` (the real extension of the volume) into `.zip`, or change `README.1`.
void main() {
  group('hasImAppendedSuffix (whether IM appends the sequence number)', () {
    test('Typical IM append → true', () {
      expect(FileUtils.hasImAppendedSuffix('app.apk.1'), isTrue);
      expect(FileUtils.hasImAppendedSuffix('movie.mp4.2'), isTrue);
      expect(FileUtils.hasImAppendedSuffix('a.zip.12'), isTrue);
      expect(FileUtils.hasImAppendedSuffix('note.txt.999'), isTrue);
      expect(FileUtils.hasImAppendedSuffix('com.tencent.mm.apk.1'), isTrue);
      expect(FileUtils.hasImAppendedSuffix('photo.jpg.9999'), isTrue);
    });

    test('normal filename → false', () {
      expect(FileUtils.hasImAppendedSuffix('app.apk'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('archive.tar.gz'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('noext'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('.nomedia'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('app.apk.'), isFalse);
    });

    test('There is no extension before the dot → false (`README.1` may be the user’s real file name, no guess)', () {
      expect(FileUtils.hasImAppendedSuffix('README.1'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('file.2'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('x.1'), isFalse);
    });

    test('leading zeros (zip/rar roll) → false, never strip', () {
      expect(FileUtils.hasImAppendedSuffix('archive.zip.001'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('archive.rar.002'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('a.7z.010'), isFalse);
    });

    test('Very long numbers/containing non-numbers → false (unlike IM append, keep conservative)', () {
      expect(FileUtils.hasImAppendedSuffix('app.apk.10000'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('app.apk.1a'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('app.apk.1 2'), isFalse);
      expect(FileUtils.hasImAppendedSuffix('app.apk.-1'), isFalse);
    });
  });

  group('stripImAppendedSuffix (remove IM appended sequence number)', () {
    test('regular peel', () {
      expect(FileUtils.stripImAppendedSuffix('app.apk.1'), 'app.apk');
      expect(FileUtils.stripImAppendedSuffix('archive.tar.gz.2'), 'archive.tar.gz');
    });

    test('Full paths only process the last segment', () {
      expect(
        FileUtils.stripImAppendedSuffix('/storage/emulated/0/Download/app.apk.1'),
        '/storage/emulated/0/Download/app.apk',
      );
      // Directory names with `.1` are not affected (only the last paragraph is processed)
      expect(
        FileUtils.stripImAppendedSuffix('/storage/emulated/0/a.1/app.apk'),
        '/storage/emulated/0/a.1/app.apk',
      );
    });

    test('Windows backslash delimiter is also supported', () {
      expect(
        FileUtils.stripImAppendedSuffix(r'C:\Users\me\app.apk.1'),
        r'C:\Users\me\app.apk',
      );
    });

    test('Return what should not be peeled off as it is', () {
      expect(FileUtils.stripImAppendedSuffix('README.1'), 'README.1');
      expect(FileUtils.stripImAppendedSuffix('archive.zip.001'), 'archive.zip.001');
      expect(FileUtils.stripImAppendedSuffix('app.apk'), 'app.apk');
      expect(FileUtils.stripImAppendedSuffix('/a/b/c'), '/a/b/c');
    });
  });

  group('effectiveExtension / effectiveExtensionWithDot', () {
    test('Take the extension after normalization', () {
      expect(FileUtils.effectiveExtension('app.apk.1'), 'apk');
      expect(FileUtils.effectiveExtensionWithDot('app.apk.1'), '.apk');
      expect(FileUtils.effectiveExtension('/d/movie.mp4.2'), 'mp4');
      expect(FileUtils.effectiveExtensionWithDot('/d/movie.mp4.2'), '.mp4');
    });

    test('Uniform case to lower case', () {
      expect(FileUtils.effectiveExtensionWithDot('photo.JPG'), '.jpg');
      expect(FileUtils.effectiveExtensionWithDot('Photo.JpG.1'), '.jpg');
    });

    test('no extension / leading dot → empty string', () {
      expect(FileUtils.effectiveExtensionWithDot('noext'), '');
      expect(FileUtils.effectiveExtensionWithDot('.nomedia'), '');
      expect(FileUtils.effectiveExtensionWithDot('app.apk.'), '');
      expect(FileUtils.effectiveExtension('noext'), '');
    });

    test('For multi-segment extensions, only the last segment is taken (.001 is still visible in sub-volumes)', () {
      expect(FileUtils.effectiveExtensionWithDot('archive.tar.gz'), '.gz');
      expect(FileUtils.effectiveExtensionWithDot('archive.zip.001'), '.001');
    });
  });

  group('Type determination access normalization (effect visible to users)', () {
    test('Installation package: apk.1 must be recognized, otherwise it will be decompressed and installed as a zip', () {
      expect(FileUtils.isInstallPackage('app.apk.1'), isTrue);
      expect(FileUtils.isInstallPackage('app.apk'), isTrue);
      expect(FileUtils.isInstallPackage('bundle.xapk.1'), isTrue);
      expect(FileUtils.isInstallPackage('archive.zip.1'), isFalse);
      expect(FileUtils.getInstallPackageTypeLabel('app.apk.1'), 'APK');
      expect(FileUtils.getInstallPackageTypeLabel('bundle.xapk.2'), 'XAPK');
      expect(FileUtils.getIconForFile('app.apk.1'), Icons.android_rounded);
    });

    test('Pictures/Video/Audio', () {
      expect(FileUtils.isImage('photo.jpg.1'), isTrue);
      expect(FileUtils.isVideo('clip.mp4.1'), isTrue);
      expect(FileUtils.isAudio('song.mp3.1'), isTrue);
      expect(FileUtils.getImageTypeLabel('photo.jpg.1'), 'JPG');
      expect(FileUtils.getVideoTypeLabel('clip.mkv.3'), 'MKV');
      expect(FileUtils.getAudioTypeLabel('song.flac.1'), 'FLAC');
    });

    test('SVG is judged separately (isImage deliberately excludes SVG)', () {
      expect(FileUtils.isSvg('icon.svg.1'), isTrue);
      expect(FileUtils.isSvg('icon.svg'), isTrue);
      expect(FileUtils.isImage('icon.svg.1'), isFalse);
      expect(FileUtils.isSvg('icon.png.1'), isFalse);
      expect(FileUtils.isSvg('note.txt'), isFalse);
    });

    test('Application icon extraction entrance: apk.1 must be consistent with the original apk (otherwise only the general icon will remain)', () {
      // The only difference from isInstallPackage is.aab (AAB cannot bring up the launcher icon).
      expect(FileUtils.canExtractApkIcon('app.apk.1'), isTrue);
      expect(FileUtils.canExtractApkIcon('app.apk'), isTrue);
      expect(FileUtils.canExtractApkIcon('bundle.xapk.2'), isTrue);
      expect(FileUtils.canExtractApkIcon('bundle.apks.1'), isTrue);
      expect(FileUtils.canExtractApkIcon('bundle.apkm.9'), isTrue);
      expect(FileUtils.canExtractApkIcon('bundle.aab'), isFalse);
      expect(FileUtils.canExtractApkIcon('archive.zip.1'), isFalse);
      expect(FileUtils.canExtractApkIcon('archive.zip.001'), isFalse);
      expect(FileUtils.canExtractApkIcon('app.apk.01'), isFalse); // Leading zeros = volume/sequence number exception
      expect(FileUtils.canExtractApkIcon('apk.1'), isFalse); // No extension before dot
    });

    test('Compressed package/documentation', () {
      expect(FileUtils.isArchive('data.zip.1'), isTrue);
      expect(FileUtils.isArchive('data.zip'), isTrue);
      expect(FileUtils.isDocument('report.pdf.1'), isTrue);
      expect(FileUtils.isDocument('report.pdf'), isTrue);
      expect(FileUtils.getDocumentTypeLabel('report.pdf.1'), 'PDF');
    });

    test('text/code', () {
      expect(FileUtils.isTextOrCode('note.txt.1'), isTrue);
      expect(FileUtils.isTextOrCode('main.dart.1'), isTrue);
      expect(FileUtils.isTextOrCode('app.apk.1'), isFalse);
    });
  });

  group('Return to guardrails (should not be affected by this normalization change)', () {
    test('The zip volume.001 is still a compressed package, and the label 001 is retained.', () {
      expect(FileUtils.isArchive('archive.zip.001'), isTrue);
      expect(FileUtils.getArchiveTypeLabel('archive.zip.001'), '001');
    });

    test('Multi-segment extensions are not affected', () {
      expect(FileUtils.isArchive('archive.tar.gz'), isTrue);
      expect(FileUtils.getArchiveTypeLabel('archive.tar.gz'), 'GZ');
      expect(FileUtils.isArchive('archive.tar.bz2'), isTrue);
    });

    test('The determination of ordinary file names is exactly the same as before normalization.', () {
      expect(FileUtils.isInstallPackage('app.apk'), isTrue);
      expect(FileUtils.isImage('photo.png'), isTrue);
      expect(FileUtils.isVideo('clip.mp4'), isTrue);
      expect(FileUtils.isAudio('song.mp3'), isTrue);
      expect(FileUtils.isArchive('data.zip'), isTrue);
      expect(FileUtils.isDocument('report.docx'), isTrue);
      expect(FileUtils.isTextOrCode('lib/main.dart'), isTrue);
      expect(FileUtils.isInstallPackage('photo.png'), isFalse);
    });

    test('Files without extension are treated as text (historical behavior)', () {
      expect(FileUtils.isTextOrCode('hosts'), isTrue);
      expect(FileUtils.isTextOrCode('/etc/hosts'), isTrue);
    });

    test('Similar but non-IM appended names will not be rewritten, and the judgment will remain the same.', () {
      // These two are "no extension before the dot", judged by the original name: neither stripped nor suddenly turned into a document/installation package
      expect(FileUtils.stripImAppendedSuffix('README.1'), 'README.1');
      expect(FileUtils.isInstallPackage('README.1'), isFalse);
      expect(FileUtils.isDocument('README.1'), isFalse);
    });
  });
}
