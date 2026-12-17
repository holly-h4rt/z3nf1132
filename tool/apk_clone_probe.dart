// Engine verification probe: runs a real APK through the full clone pipeline and writes the output to a temp directory.
// Usage: dart run tool/apk_clone_probe.dart <source APK> <output APK> <new package name>
import 'dart:io';
import 'dart:typed_data';

import '../lib/services/apk_clone/apk_clone_engine.dart';

Future<void> main(List<String> args) async {
  final source = File(args[0]);
  final output = File(args[1]);
  final newPackage = args[2];

  final src = Uint8List.fromList(source.readAsBytesSync());
  stdout.writeln('source: ${source.path} (${src.length} bytes)');

  final orig = ApkCloneEngine.parsePackageName(src);
  stdout.writeln('original package: $orig');

  final sw = Stopwatch()..start();
  final cloned = ApkCloneEngine.cloneToBytes(
    sourceApk: src,
    newPackage: newPackage,
    originalPackage: orig,
  );
  sw.stop();
  stdout.writeln('cloned: ${cloned.length} bytes in ${sw.elapsedMilliseconds}ms');

  output.parent.createSync(recursive: true);
  output.writeAsBytesSync(cloned);
  stdout.writeln('written: ${output.path}');

  // Self-check: the new package name can be parsed back.
  final check = ApkCloneEngine.parsePackageName(cloned);
  stdout.writeln('verify package in cloned apk: $check');
}
