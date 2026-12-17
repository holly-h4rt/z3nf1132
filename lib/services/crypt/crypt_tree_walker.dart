/// Encrypted directory tree traversal tool.
///
/// Deliberately made **Pure Dart** (only relies on `dart:io`): `CryptOperations` transitively
/// depends on `flutter_secure_storage`, which cannot be run without Flutter on this machine; and
/// the "directory rename sequence" is the easiest part of encryption/decryption to make mistakes,
/// and if it is wrong, the data will be destroyed. After being independent into a module, you can
/// directly use the native VM to run regression (see `.local/verify_tree_walker.dart` and
/// `test/crypt/crypt_parallel_batch_test.dart`).
library;

import 'dart:io';

/// Directory tree traversal toolset.
class CryptTreeWalker {
  CryptTreeWalker._();

  /// Recursively list all file paths under [dirPath] (returns an empty list if the directory does
  /// not exist).
  ///
  /// The order of elements is not guaranteed and the caller should not rely on it.
  static Future<List<String>> listFilesRecursive(String dirPath) async {
    final files = <String>[];
    final dir = Directory(dirPath);
    if (!await dir.exists()) return files;

    final entities = await dir.list(recursive: true).toList();
    for (final entity in entities) {
      if (entity is File) files.add(entity.path);
    }
    return files;
  }

  /// Collect all **subdirectories** under [dirPath] and arrange them in "last order" = **deepest
  /// first**.
  ///
  /// ## Why must it be in this order?
  ///
  /// In-place encryption/decryption requires changing the directory name as well. Renaming a
  /// subdirectory will not affect the path of its parent directory. On the contrary, it will
  /// invalidate all the "already collected deep paths". Therefore, it must be modified from the
  /// deepest to the shallowest; the original implementation relied on recursion to naturally
  /// satisfy the need. After changing to the two-stage process of "first processing files in
  /// parallel, and then uniformly changing directory names", the same order must be explicitly
  /// guaranteed.
  ///
  /// **Does not include** [dirPath] itself - the top-level directory name is processed separately
  /// by the caller (the root directory of the mount point has special semantics, and changing the
  /// name will make `containsPath` mismatched, causing the decryption layer to not be able to find
  /// the mount point after restarting).
  static Future<List<String>> listSubDirsDeepestFirst(String dirPath) async {
    final out = <String>[];
    await _collectPostOrder(Directory(dirPath), out);
    return out;
  }

  /// Post-order traversal: first recurse the subtree, and then append yourself to [out].
  static Future<void> _collectPostOrder(Directory dir, List<String> out) async {
    final entities = await dir.list().toList();
    for (final entity in entities) {
      if (entity is! Directory) continue;
      await _collectPostOrder(entity, out);
      out.add(entity.path);
    }
  }
}
