import 'dart:io';
import '../services/remote/remote_client.dart';

class FileItemModel {
  final FileSystemEntity entity;
  final String name;
  final String path;
  final bool isDirectory;
  final int size;
  final DateTime modified;

  /// Whether this item is actually encrypted (set by CryptVFS only when listing
  /// inside an encrypted mount). Only truly encrypted items get the lock badge;
  /// others render normally.
  final bool isEncrypted;

  /// Remote file metadata — null for local files
  final RemoteFileItem? remoteSource;

  bool get isRemote => remoteSource != null;

  /// Display path used for icon and type detection.
  /// For remote encrypted items, [path] is a ciphertext virtual path (for example,
  /// `cryptremote://conn|/a/b/cipherName`); taking the extension from [path] yields
  /// a base32 ciphertext extension, so icons all appear as unknown formats. In that
  /// case [name] is the decrypted real filename, so type detection must use [displayPath].
  String get displayPath => path.startsWith('cryptremote://') ? name : path;

  FileItemModel({
    required this.entity,
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.size,
    required this.modified,
    this.remoteSource,
    this.isEncrypted = false,
  });

  factory FileItemModel.fromEntity(FileSystemEntity entity) {
    try {
      final stat = entity.statSync();
      return FileItemModel(
        entity: entity,
        name: entity.path.split(Platform.pathSeparator).last,
        path: entity.path,
        isDirectory: entity is Directory,
        size: stat.size,
        modified: stat.modified,
      );
    } catch (_) {
      return FileItemModel(
        entity: entity,
        name: entity.path.split(Platform.pathSeparator).last,
        path: entity.path,
        isDirectory: entity is Directory,
        size: 0,
        modified: DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
  }

  static Future<FileItemModel> fromEntityAsync(FileSystemEntity entity) async {
    try {
      final stat = await entity.stat();
      return FileItemModel(
        entity: entity,
        name: entity.path.split(Platform.pathSeparator).last,
        path: entity.path,
        isDirectory: entity is Directory,
        size: stat.size,
        modified: stat.modified,
      );
    } catch (_) {
      return FileItemModel(
        entity: entity,
        name: entity.path.split(Platform.pathSeparator).last,
        path: entity.path,
        isDirectory: entity is Directory,
        size: 0,
        modified: DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
  }

  factory FileItemModel.fromCustom({
    required String path,
    required bool isDirectory,
    required int size,
    required DateTime modified,
  }) {
    final entity = isDirectory ? Directory(path) : File(path);
    return FileItemModel(
      entity: entity,
      name: path.split(Platform.pathSeparator).last,
      path: path,
      isDirectory: isDirectory,
      size: size,
      modified: modified,
    );
  }

  /// Build a FileItemModel from a remote file listing result.
  /// The [entity] is a stub (Directory or File at a fake local path) so that
  /// the rest of the app (icons, file-type detection) works unchanged.
  factory FileItemModel.fromRemoteFileItem(RemoteFileItem remote) {
    final stubEntity = remote.isDirectory ? Directory(remote.path) : File(remote.path);
    return FileItemModel(
      entity: stubEntity,
      name: remote.name,
      path: remote.path,
      isDirectory: remote.isDirectory,
      size: remote.size,
      modified: remote.modified,
      remoteSource: remote,
    );
  }

  bool get isHidden => name.startsWith('.') && name != '.' && name != '..';
}
