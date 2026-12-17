import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'apk_signer.dart';
import 'apk_zip.dart';
import 'arsc.dart';
import 'axml.dart';

/// APK Clone engine: Repackage an application into a **compatible installation** clone installation
/// package (pure Dart).
///
/// Processing chain: Read source APK → Rewrite binary Manifest (package name / authorities / custom
/// permission / taskAffinity / extractNativeLibs) → Rewrite package name of resources.arsc →
/// Rearrange ZIP (arsc STORED+alignment) → Insert APK Signature Scheme v2 signature block → Output
/// single-file installation package.
///
/// Compatibility boundaries (consistent with similar App Cloner tools):
/// - Clone package signature ≠ original signature ⇒ strong signature verification application (bank/payment/Google service) after cloning
/// Not available;
/// - Only supports **single APK** application; App Bundle split application (splitSourceDirs is not empty)
/// It is up to the caller to intercept prompts at the UI level.
class ApkCloneEngine {
  ApkCloneEngine._();

  /// Resolve the package name from the manifest of source APK.
  static String? parsePackageName(Uint8List sourceApk) {
    try {
      final archive = ZipDecoder().decodeBytes(sourceApk, verify: false);
      final f = archive.findFile('AndroidManifest.xml');
      if (f == null) return null;
      final doc = AxmlDocument.parse(
        Uint8List.fromList(f.content as List<int>),
      );
      return _readPackageAttr(doc);
    } catch (_) {
      return null;
    }
  }

  static String? _readPackageAttr(AxmlDocument doc) {
    for (final node in doc.nodes) {
      if (node.kind != AxNodeKind.startElement) continue;
      if (doc.elementName(node.name) != 'manifest') continue;
      for (final a in node.attributes) {
        if (doc.attrName(a) == 'package' && a.ns == 0xFFFFFFFF) {
          return doc.attrStringValue(a);
        }
      }
      break;
    }
    return null;
  }

  /// Performs a clone, returning the complete new APK bytes.
  ///
  /// [originalPackage] is automatically parsed from the source APK when null is passed.
  static Uint8List cloneToBytes({
    required Uint8List sourceApk,
    required String newPackage,
    String? originalPackage,
  }) {
    final archive = ZipDecoder().decodeBytes(sourceApk, verify: false);
    final manifestFile = archive.findFile('AndroidManifest.xml');
    if (manifestFile == null) {
      throw const ApkCloneException('AndroidManifest.xml not found');
    }
    final manifestBytes = Uint8List.fromList(manifestFile.content as List<int>);

    final origPkg =
        originalPackage ?? _readPackageAttr(AxmlDocument.parse(manifestBytes));
    if (origPkg == null || origPkg.isEmpty) {
      throw const ApkCloneException('cannot read package name from manifest');
    }

    // ---- 1. Manifest rewritten ----
    final doc = AxmlDocument.parse(manifestBytes);
    _rewriteManifest(doc, originalPackage: origPkg, newPackage: newPackage);
    final newManifest = doc.serialize();

    // ---- 2. resources.arsc package name + string pool rewriting ----
    Uint8List? Function(String, List<int>) rewriteEntry = (name, data) =>
        name == 'AndroidManifest.xml' ? newManifest : null;
    final arscFile = archive.findFile('resources.arsc');
    if (arscFile != null) {
      final newArsc = ArscRewriter.rewrite(
        Uint8List.fromList(arscFile.content as List<int>),
        origPkg,
        newPackage,
      );
      rewriteEntry = (name, data) {
        if (name == 'AndroidManifest.xml') return newManifest;
        if (name == 'resources.arsc') return newArsc;
        return null;
      };
    }

    // ---- 3. ZIP rearrangement (arsc STORED+align, remove old signatures)----
    final zip = ApkZipRewriter.rewrite(sourceApk, rewriteEntry: rewriteEntry);

    // ---- 4. v2 signature ----
    return ApkV2Signer.sign(
      zip.bytes,
      centralDirOffset: zip.centralDirOffset,
      eocdOffset: zip.eocdOffset,
    );
  }

  /// Hardening/packing signature library (identify common Android hardening solutions by library
  /// name/path fragment).
  ///
  /// If any one is hit, it means that the application's runtime identity (package name,
  /// ContentProvider authority, file path, etc.) is written into the native library or shell
  /// payload that is protected and decrypted at runtime - simply rewriting the manifest + arsc
  /// string pool cannot cover these references. Cloned package installations can coexist, but the
  /// runtime is likely to crash or not work properly due to identity mismatch.
  static const Map<String, String> _kHardeningMarkers = <String, String>{
    'libexec.so': 'iJiami',
    'ijm_lib': 'iJiami',
    'libzxprotect.so': 'Tencent Aegis',
    'libshella': '360 Jiagu',
    'libshellx': '360 Jiagu',
    'libjiagu': '360 Jiagu',
    'libxguard': 'Baidu Protect',
    'libmsaoaidsec.so': 'Baidu Protect',
    'libnllvm': 'NetEase Yidun',
    'libnleaves.so': 'NetEase Yidun',
    'libg3c_': 'NetEase Yidun',
    'libdexhelper.so': 'iJiami',
    'libdexjni.so': 'iJiami',
    'libsgmain.so': 'Alibaba Security',
    'libsgsecuritybody.so': 'Alibaba Security',
    'libmobisec.so': 'Tongdun/NQ Protect',
    'libappsecurity.so': 'Generic app protector',
  };

  /// Scan the source APK and return the hit reinforcement scheme labels; an empty list indicates
  /// that no reinforcement features were identified.
  ///
  /// At the same time, heuristics are used to tell the truth: APK is large in size but extremely
  /// small in dex ⇒ The real code is packaged into the native payload (typical packing
  /// characteristics). The return order does not guarantee stability beyond deduplication.
  static List<String> detectHardening(Uint8List sourceApk) {
    final markers = <String>{};
    var totalDexSize = 0;
    final apkSize = sourceApk.length;
    try {
      final archive = ZipDecoder().decodeBytes(sourceApk, verify: false);
      for (final f in archive.files) {
        final name = f.name.toLowerCase();
        if (name.endsWith('.so') ||
            name.contains('ijm_lib') ||
            name.contains('libexec')) {
          for (final k in _kHardeningMarkers.keys) {
            if (name.contains(k.toLowerCase())) {
              markers.add(_kHardeningMarkers[k]!);
            }
          }
        }
        if (name.endsWith('.dex')) totalDexSize += f.size;
      }
    } catch (_) {
      return const [];
    }
    // Heuristic: large APK + small dex ⇒ code packing (real dex in native payload).
    if (apkSize > 8 * 1024 * 1024 && totalDexSize < 256 * 1024) {
      markers.add('Packed code (tiny DEX)');
    }
    return markers.toList();
  }
}

class ApkCloneException implements Exception {
  final String message;
  const ApkCloneException(this.message);
  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Manifest rewrites the rules
// ---------------------------------------------------------------------------

/// The value contains the original package name prefix and the attribute name that needs to be
/// changed accordingly (the component class name `name` is not in this column: the class is still
/// in the original dex, and the class name has nothing to do with the manifest package. If it is
/// changed, the class will not be found).
const _kPrefixReplaceAttrNames = <String>{
  'authorities',
  'permission',
  'readPermission',
  'writePermission',
  'taskAffinity',
  'sharedUserId',
  'targetPackage',
  'process',
};

/// Custom permission definition elements (`name` will always be prefixed with the new package name
/// to avoid conflict with the original application permission with the same name - permissions with
/// the same name and different signatures will be rejected when installing Android 12+).
const _kPermissionElements = <String>{
  'permission',
  'permission-group',
  'permission-tree',
};

void _rewriteManifest(
  AxmlDocument doc, {
  required String originalPackage,
  required String newPackage,
}) {
  // String index of android namespace (ns field stores URI string index).
  // Priority is given to the uri index of the namespace declaration node; individual manifests do not have namespace.
  // Node (attribute still has ns index), at this time directly check URI from the string pool.
  int? androidNs;
  for (final node in doc.nodes) {
    if (node.kind == AxNodeKind.startNamespace &&
        doc.elementName(node.name) == 'android') {
      androidNs = node.ns;
      break;
    }
  }
  androidNs ??=
      doc.strings.indexOf('http://schemas.android.com/apk/res/android') >= 0
      ? doc.strings.indexOf('http://schemas.android.com/apk/res/android')
      : null;

  final usesPermissionNames = <String>{
    'uses-permission',
    'uses-permission-sdk-23',
    'uses-permission-sdk-m',
  };

  for (final node in doc.nodes) {
    if (node.kind != AxNodeKind.startElement) continue;
    final elem = doc.elementName(node.name);

    if (elem == 'manifest') {
      _replaceAttrByName(
        doc,
        node,
        'package',
        0xFFFFFFFF,
        (v) => newPackage,
        exactMatch: true,
      );
      // android:sharedUserId canonically be declared in the **manifest element** (not application).
      // Clone package signature ≠ original signature, if retained, installation will be directly rejected due to incompatibility of the shared UID signature
      // ("The software package conflicts with the existing software package"); the clone runs as an independent sandbox and is removed directly.
      _removeAttrByName(doc, node, 'sharedUserId', androidNs);
      continue;
    }

    if (elem == 'original-package') {
      // <original-package android:name="original package name"> will cause the installer to register the cloned package as
      // The upgrade channel of the original application ⇒ "conflicts" with the installed original application. The entire pair of elements is removed.
      _removeElementPair(doc, node);
      continue;
    }

    if (elem == 'application') {
      // Remove the entire sharedUserId: clone package signature ≠ original signature, retaining sharedUserId will cause
      // Shared UID signature is incompatible and directly refused to be installed ("conflicts with existing software packages"); clone as
      // Runs in an independent sandbox and does not need to share UID with the original application.
      _removeAttrByName(doc, node, 'sharedUserId', androidNs);
      // extractNativeLibs=true: ZIP reused STORED native lib after rearrangement is no longer
      // Ensure page alignment (zipalign alignment information does not migrate with entries), uncompressed so must rely on
      // Decompress and implement during installation to avoid page alignment verification.
      if (androidNs != null) {
        _ensureExtractNativeLibs(doc, node, androidNs);
      }
      // The application-level taskAffinity/process equivalent package name identification must also be changed accordingly.
      // Otherwise, the cloned package shares the process name/task affinity with the original application ⇒ Installation report
      // "The package conflicts with an existing package."
      _replacePrefixAttrs(doc, node, originalPackage, newPackage);
      continue;
    }

    if (_kPermissionElements.contains(elem)) {
      // Name rewriting is consistent with the rules of uses-permission: the prefix segment of the package name is replaced with a prefix.
      // The remaining sections are prepended with the new package name - to avoid inconsistencies between definitions and usage declarations.
      // (The definition was changed to X, and the usage statement was changed to Y ⇒ The permissions were mismatched and lost).
      _replaceAttrByName(doc, node, 'name', androidNs, (v) {
        if (v.startsWith('$newPackage.')) return v;
        final replaced = _replacePrefix(v, originalPackage, newPackage);
        return replaced == v ? '$newPackage.$v' : replaced;
      });
      _replacePrefixAttrs(doc, node, originalPackage, newPackage);
      continue;
    }

    if (elem == 'provider') {
      // authorities may be multiple values separated by commas/blanks/semicolons, replaced paragraph by paragraph——
      // Missing any changes will conflict with the provider of the same name as the original application (already installed) ⇒ Installation report
      // "The package conflicts with an existing package." Here **full** rewrite: package name prefix segment is done
      // Prefix replacement, the remaining segments (non-package name authority of third-party SDK, are also used by the original application
      // Registration occupation) uniformly append the clone suffix to ensure that it is completely staggered with the original application.
      _replaceAttrByName(
        doc,
        node,
        'authorities',
        androidNs,
        (v) => v
            .split(RegExp(r'[,\s;]+'))
            .where((s) => s.trim().isNotEmpty)
            .map((s) {
              final seg = s.trim();
              final fixed = seg.startsWith('$originalPackage.')
                  ? newPackage + seg.substring(originalPackage.length)
                  : (seg == originalPackage
                        ? newPackage
                        : '$seg.${_cloneSuffix(newPackage)}');
              return fixed;
            })
            .join(','),
      );
      _replacePrefixAttrs(doc, node, originalPackage, newPackage);
      continue;
    }

    if (usesPermissionNames.contains(elem)) {
      // Only the usage statement of the custom permission is replaced (android.permission.* is left unchanged).
      _replaceAttrByName(
        doc,
        node,
        'name',
        androidNs,
        (v) => _replacePrefix(v, originalPackage, newPackage),
      );
      continue;
    }

    if (elem == 'instrumentation') {
      _replaceAttrByName(
        doc,
        node,
        'targetPackage',
        androidNs,
        (v) => _replacePrefix(v, originalPackage, newPackage),
      );
      continue;
    }

    // activity/service/receiver/activity-alias etc.: taskAffinity only.
    _replacePrefixAttrs(doc, node, originalPackage, newPackage);
  }
}

void _replacePrefixAttrs(
  AxmlDocument doc,
  AxNode node,
  String originalPackage,
  String newPackage,
) {
  for (final a in node.attributes) {
    final name = doc.attrName(a);
    if (!_kPrefixReplaceAttrNames.contains(name)) continue;
    final v = doc.attrStringValue(a);
    if (v == null) continue;
    final fixed = _replacePrefix(v, originalPackage, newPackage);
    if (fixed != v) _setString(doc, a, fixed);
  }
}

void _replaceAttrByName(
  AxmlDocument doc,
  AxNode node,
  String attrName,
  int? androidNs,
  String Function(String) transform, {
  bool exactMatch = false,
}) {
  for (final a in node.attributes) {
    if (doc.attrName(a) != attrName) continue;
    if (!exactMatch && androidNs != null && a.ns != androidNs) {
      // Attributes with the same name in non-android: namespaces are not processed (custom styleable, etc.).
      if (a.ns != 0xFFFFFFFF) continue;
    }
    final v = doc.attrStringValue(a);
    if (v == null) continue;
    _setString(doc, a, transform(v));
    return; // Until single-value attributes such as package / authorities are processed
  }
}

String _replacePrefix(String v, String originalPackage, String newPackage) {
  if (v == originalPackage) return newPackage;
  // Idempotent protection: The provider branch has prefixed the authorities, and then
  // _replacePrefixAttrs cannot be replaced twice when scanning the same attribute again (otherwise it will appear
  // "xxx.zclone1.zclone1" double tail suffix).
  if (v == newPackage || v.startsWith('$newPackage.')) return v;
  if (v.startsWith('$originalPackage.')) {
    return newPackage + v.substring(originalPackage.length);
  }
  return v;
}

/// The clone suffix (the increment of newPackage relative to originalPackage, such as `.zclone1`)
/// is used to add a unique suffix to the authority that is not prefixed by the package name.
String _cloneSuffix(String newPackage) {
  final lastDot = newPackage.lastIndexOf('.');
  return lastDot < 0 ? '.${newPackage}' : newPackage.substring(lastDot);
}

/// Remove attributes by attribute name (check the namespace when ns is not empty to avoid
/// accidentally deleting custom styleable items with the same name).
void _removeAttrByName(
  AxmlDocument doc,
  AxNode node,
  String attrName,
  int? androidNs,
) {
  node.attributes = node.attributes.where((a) {
    if (doc.attrName(a) != attrName) return true;
    if (androidNs != null && a.ns != androidNs) return true;
    return false;
  }).toList();
}

/// Remove an empty element: the start node and the immediately following end node with the same
/// name are deleted in pairs. Only used for manifest-level empty elements (original-package, etc.),
/// and does not handle cases containing child nodes.
void _removeElementPair(AxmlDocument doc, AxNode startNode) {
  final idx = doc.nodes.indexOf(startNode);
  if (idx < 0) return;
  doc.nodes.removeAt(idx);
  if (idx < doc.nodes.length &&
      doc.nodes[idx].kind == AxNodeKind.endElement &&
      doc.nodes[idx].name == startNode.name) {
    doc.nodes.removeAt(idx);
  }
}

void _setString(AxmlDocument doc, AxAttribute a, String value) {
  // The string pool keeps the original index unchanged, appends the tail ⇒ to the new string, and references to other attr are not affected.
  final idx = doc.intern(value);
  a.dataType = 0x03; // STRING
  a.data = idx;
  a.rawValue = idx;
}

/// Make sure the application element has `android:extractNativeLibs="true"`.
void _ensureExtractNativeLibs(AxmlDocument doc, AxNode node, int androidNs) {
  // The resource id of android:extractNativeLibs (0x010104ea, consistent with the platform attr table,
  // The aapt dump xmltree parsing result is this value; writing the wrong id will cause the attribute to not be recognized by the system).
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

/// The resource map gives the resource id according to the "attribute name string index"; when
/// adding a new attribute, expand the table to the corresponding index and fill in the id so that
/// the system can identify the attribute.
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
