import 'package:flutter/material.dart';
import '../core/icon_fonts/broken_icons.dart';
import '../core/utils.dart';
import '../l10n/generated/app_localizations.dart';
import 'file_item_model.dart';

/// Enum for filtering the browse page by category.
/// `none` means no filtering, keeping all files and folders.
enum CategoryFilterType {
  none,
  images,
  videos,
  audios,
  documents,
  archives,
  apks,
  others,
}

extension CategoryFilterTypeExtension on CategoryFilterType {
  /// Display name, reusing the existing category strings to reduce duplicate translation.
  String label(BuildContext context) {
    final l10n = L10n.of(context);
    switch (this) {
      case CategoryFilterType.none:
        return l10n.ui_all_files;
      case CategoryFilterType.images:
        return l10n.cat_images;
      case CategoryFilterType.videos:
        return l10n.cat_videos;
      case CategoryFilterType.audios:
        return l10n.cat_audios;
      case CategoryFilterType.documents:
        return l10n.cat_documents;
      case CategoryFilterType.archives:
        return l10n.msgc806d0fa;
      case CategoryFilterType.apks:
        return l10n.msg03070d08;
      case CategoryFilterType.others:
        return l10n.ui_filter_others;
    }
  }

  /// Corresponding icon.
  IconData get icon {
    switch (this) {
      case CategoryFilterType.none:
        return Broken.filter;
      case CategoryFilterType.images:
        return Broken.image;
      case CategoryFilterType.videos:
        return Broken.video;
      case CategoryFilterType.audios:
        return Broken.music;
      case CategoryFilterType.documents:
        return Broken.document;
      case CategoryFilterType.archives:
        return Broken.box;
      case CategoryFilterType.apks:
        return Icons.android_rounded;
      case CategoryFilterType.others:
        return Broken.more_circle;
    }
  }

  /// Whether the given file matches. Folders always match so navigation remains usable.
  bool matches(FileItemModel file) {
    if (file.isDirectory) return true;
    final path = file.path;
    switch (this) {
      case CategoryFilterType.none:
        return true;
      case CategoryFilterType.images:
        return FileUtils.isImage(path);
      case CategoryFilterType.videos:
        return FileUtils.isVideo(path);
      case CategoryFilterType.audios:
        return FileUtils.isAudio(path);
      case CategoryFilterType.documents:
        return FileUtils.isDocument(path);
      case CategoryFilterType.archives:
        return FileUtils.isArchive(path);
      case CategoryFilterType.apks:
        // effectiveExtension already ignores IM-appended suffixes (`app.apk.1` → `apk`).
        final ext = FileUtils.effectiveExtension(path);
        return ext == 'apk' || ext == 'aab';
      case CategoryFilterType.others:
        final ext = FileUtils.effectiveExtension(path);
        return !FileUtils.isImage(path) &&
            !FileUtils.isVideo(path) &&
            !FileUtils.isAudio(path) &&
            !FileUtils.isDocument(path) &&
            !FileUtils.isArchive(path) &&
            ext != 'apk' &&
            ext != 'aab';
    }
  }

  /// String identifier used for persistence.
  String get value {
    switch (this) {
      case CategoryFilterType.none:
        return '';
      case CategoryFilterType.images:
        return 'images';
      case CategoryFilterType.videos:
        return 'videos';
      case CategoryFilterType.audios:
        return 'audios';
      case CategoryFilterType.documents:
        return 'documents';
      case CategoryFilterType.archives:
        return 'archives';
      case CategoryFilterType.apks:
        return 'apks';
      case CategoryFilterType.others:
        return 'others';
    }
  }
}

CategoryFilterType categoryFilterTypeFromString(String? value) {
  switch (value) {
    case 'images':
      return CategoryFilterType.images;
    case 'videos':
      return CategoryFilterType.videos;
    case 'audios':
      return CategoryFilterType.audios;
    case 'documents':
      return CategoryFilterType.documents;
    case 'archives':
      return CategoryFilterType.archives;
    case 'apks':
      return CategoryFilterType.apks;
    case 'others':
      return CategoryFilterType.others;
    default:
      return CategoryFilterType.none;
  }
}

/// Parse a comma-separated persistence string into a multi-select set.
/// An empty string or null returns an empty set (meaning no filtering, show everything).
Set<CategoryFilterType> categoryFilterTypeSetFromString(String? value) {
  if (value == null || value.isEmpty) return {};
  return value
      .split(',')
      .where((s) => s.isNotEmpty)
      .map((s) => categoryFilterTypeFromString(s))
      .where((t) => t != CategoryFilterType.none)
      .toSet();
}

/// Serialize a multi-select set into a comma-separated string for persistence.
String categoryFilterTypesToString(Set<CategoryFilterType> set) {
  return set.map((t) => t.value).where((v) => v.isNotEmpty).join(',');
}

/// Determine whether a file matches any selected category (folders always match).
/// An empty [selected] set means no filtering.
bool matchesAnyCategory(Set<CategoryFilterType> selected, FileItemModel file) {
  if (file.isDirectory) return true;
  if (selected.isEmpty) return true;
  return selected.any((t) => t.matches(file));
}
