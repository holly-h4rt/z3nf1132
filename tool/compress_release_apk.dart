// Release APK size-reduction tool (used when publishing via GitHub Releases).
//
// Recompress STORED native libs / PNGs / tflite files from the flutter build output
// with DEFLATE (and flip extractNativeLibs to true, otherwise the installer rejects the
// APK because uncompressed .so files are not aligned). resources.arsc stays STORED and
// 4-byte aligned. This reuses ApkZipRewriter from the clone engine (same alignment as
// zipalign).
//
// The output is an UNSIGNED ZIP - the old v2/v3 signatures are invalidated by the
// rewrite, so sign it again with the release keystore (apksigner sign; the same
// certificate keeps upgrades compatible), then verify with aapt/apksigner.
//
// Usage: dart run tool/compress_release_apk.dart <in.apk> <out.apk>
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:z3nf113/services/apk_clone/apk_zip.dart';
import 'package:z3nf113/services/apk_clone/axml.dart';

void main(List<String> args) {
  if (args.length != 2) {
    stderr.writeln('usage: dart run tool/compress_release_apk.dart <in.apk> <out.apk>');
    exit(2);
  }
  final inPath = args[0];
  final outPath = args[1];

  final sourceApk = File(inPath).readAsBytesSync();
  final before = sourceApk.length;

  // ---- Manifest：extractNativeLibs false → true ----
  final archive = ZipDecoder().decodeBytes(sourceApk, verify: false);
  final mf = archive.findFile('AndroidManifest.xml');
  if (mf == null) {
    stderr.writeln('AndroidManifest.xml not found');
    exit(1);
  }
  final doc = AxmlDocument.parse(
    Uint8List.fromList(mf.content as List<int>),
  );

  int? androidNs;
  for (final node in doc.nodes) {
    if (node.kind == AxNodeKind.startNamespace &&
        doc.elementName(node.name) == 'android') {
      androidNs = node.ns;
      break;
    }
  }
  const nsUri = 'http://schemas.android.com/apk/res/android';
  androidNs ??= doc.strings.indexOf(nsUri) >= 0
      ? doc.strings.indexOf(nsUri)
      : null;
  if (androidNs == null) {
    stderr.writeln('android namespace not found in manifest');
    exit(1);
  }

  var flipped = false;
  for (final node in doc.nodes) {
    if (node.kind != AxNodeKind.startElement) continue;
    if (doc.elementName(node.name) != 'application') continue;
    _ensureExtractNativeLibs(doc, node, androidNs);
    flipped = true;
    break;
  }
  if (!flipped) {
    stderr.writeln('<application> element not found');
    exit(1);
  }
  final newManifest = doc.serialize();

  // ---- ZIP rewrite: recompress STORED entries (the rewriter keeps arsc STORED+aligned) ----
  final out = ApkZipRewriter.rewrite(
    sourceApk,
    rewriteEntry: (name, data) =>
        name == 'AndroidManifest.xml' ? newManifest : Uint8List.fromList(data),
    recompressStoredEntry: (name) => name != 'resources.arsc',
  );
  File(outPath).writeAsBytesSync(out.bytes);

  final after = out.bytes.length;
  stdout.writeln('$inPath -> $outPath');
  stdout.writeln(
    'size: $before (${(before / 1048576).toStringAsFixed(1)} MB)'
    ' -> $after (${(after / 1048576).toStringAsFixed(1)} MB),'
    ' saved ${((before - after) / 1048576).toStringAsFixed(1)} MB',
  );
}

/// Same logic as `_ensureExtractNativeLibs` in apk_clone_engine.dart:
/// make the application element carry `android:extractNativeLibs="true"` (flip it if
/// present, add it if missing, and ensure the resource map has the correct attr id).
void _ensureExtractNativeLibs(AxmlDocument doc, AxNode node, int androidNs) {
  // Resource id for android:extractNativeLibs (0x010104ea, matching the platform attr table).
  const extractNativeLibsId = 0x010104ea;
  for (final a in node.attributes) {
    if (a.ns == androidNs && doc.attrName(a) == 'extractNativeLibs') {
      a.dataType = 0x12; // INT_BOOLEAN
      a.data = 0xFFFFFFFF; // true
      a.rawValue = 0xFFFFFFFF;
      _ensureResourceId(doc, doc.attrName(a), extractNativeLibsId);
      return;
    }
  }
  final nameIdx = doc.intern('extractNativeLibs');
  node.attributes = [
    ...node.attributes,
    AxAttribute(
      ns: androidNs,
      name: nameIdx,
      rawValue: 0xFFFFFFFF,
      dataType: 0x12,
      data: 0xFFFFFFFF,
    ),
  ];
  _ensureResourceId(doc, 'extractNativeLibs', extractNativeLibsId);
}

/// The resource map maps an attribute-name string index to a resource id; when adding an
/// attribute, grow the table to that index and fill in the id so the system recognizes it.
void _ensureResourceId(AxmlDocument doc, String attrName, int resourceId) {
  final idx = doc.strings.indexOf(attrName);
  if (idx < 0) return;
  if (idx < doc.resourceIds.length) {
    doc.resourceIds[idx] = resourceId;
    return;
  }
  final expanded = List<int>.from(doc.resourceIds);
  while (expanded.length < idx) {
    expanded.add(0);
  }
  expanded.add(resourceId);
  doc.resourceIds = expanded;
}
