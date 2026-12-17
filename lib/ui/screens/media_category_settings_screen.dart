import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/preferences_service.dart';
import '../../providers/media_provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/network_connections_service.dart';
import '../../l10n/generated/app_localizations.dart';
import '../../models/media_type.dart';
import 'internal_file_picker_screen.dart';
import '../widgets/remote_path_picker.dart';
import '../widgets/circled_back_button.dart';

/// The Category Settings page for a single media category.
/// Enter from the settings button in the upper right corner of MediaCategoryScreen, which contains three major sections:
/// 1. Intelligent filtering (noise filter main switch + rules)
/// 2. Default scan location (exclude/restore)
/// 3. Customize scanning location (local/remote path addition or deletion)
class MediaCategorySettingsScreen extends StatefulWidget {
  final MediaType mediaType;

  const MediaCategorySettingsScreen({super.key, required this.mediaType});

  @override
  State<MediaCategorySettingsScreen> createState() =>
      _MediaCategorySettingsScreenState();
}

class _MediaCategorySettingsScreenState
    extends State<MediaCategorySettingsScreen> {
  late bool _enabled;
  late bool _excludeDotPrefixedFiles;

  @override
  void initState() {
    super.initState();
    _enabled = PreferencesService.getMediaNoiseFilter(_categoryName);
    _excludeDotPrefixedFiles =
        PreferencesService.getExcludeDotPrefixedFiles();
  }

  void _setExcludeDotPrefixedFiles(bool value) {
    setState(() => _excludeDotPrefixedFiles = value);
    // Single global switch: Synchronize the browsing page and the category page to avoid conflicts between the two settings.
    context.read<FileManagerProvider>().setExcludeDotPrefixedFiles(value);
  }

  /// MediaType → MediaProvider The class name used internally (consistent with the
  /// PreferencesService key).
  String get _categoryName {
    switch (widget.mediaType) {
      case MediaType.images:
        return 'Images';
      case MediaType.videos:
        return 'Videos';
      case MediaType.audios:
        return 'Audio';
      case MediaType.documents:
        return 'Documents';
      case MediaType.archives:
        return 'Archives';
      case MediaType.downloads:
        return 'Download';
      case MediaType.apks:
        return 'APKs';
      case MediaType.screenshots:
        return 'Screenshots';
    }
  }

  String _categoryTitle(BuildContext context) {
    final l10n = L10n.of(context);
    switch (widget.mediaType) {
      case MediaType.images:
        return l10n.cat_images;
      case MediaType.videos:
        return l10n.cat_videos;
      case MediaType.audios:
        return l10n.cat_audios;
      case MediaType.documents:
        return l10n.cat_documents;
      case MediaType.archives:
        return l10n.msgc806d0fa;
      case MediaType.downloads:
        return l10n.cat_downloads;
      case MediaType.apks:
        return l10n.msg03070d08;
      case MediaType.screenshots:
        return l10n.cat_screenshots;
    }
  }

  IconData get _categoryIcon {
    switch (widget.mediaType) {
      case MediaType.images:
        return Broken.image;
      case MediaType.videos:
        return Broken.video;
      case MediaType.audios:
        return Broken.music;
      case MediaType.documents:
        return Broken.document;
      case MediaType.archives:
        return Broken.archive;
      case MediaType.downloads:
        return Broken.document_download;
      case MediaType.apks:
        return Broken.box;
      case MediaType.screenshots:
        return Broken.camera;
    }
  }

  String _ruleSubtitle(BuildContext context) {
    final l10n = L10n.of(context);
    switch (widget.mediaType) {
      case MediaType.images:
        return l10n.ui_noise_filter_images_subtitle;
      case MediaType.videos:
        return l10n.ui_noise_filter_videos_subtitle;
      case MediaType.audios:
        return l10n.ui_noise_filter_audios_subtitle;
      case MediaType.screenshots:
        return l10n.ui_noise_filter_screenshots_subtitle;
      case MediaType.documents:
        return l10n.ui_noise_filter_documents_subtitle;
      case MediaType.archives:
        return l10n.ui_noise_filter_archives_subtitle;
      case MediaType.downloads:
        return l10n.ui_noise_filter_downloads_subtitle;
      case MediaType.apks:
        return l10n.ui_noise_filter_apks_subtitle;
    }
  }

  /// Default scanning position for each category (consistent with historical implementation).
  List<String> _getDefaultPaths(BuildContext context) {
    final l10n = L10n.of(context);
    switch (_categoryName) {
      case 'Images':
        return [l10n.msge86bd662, '/storage/emulated/0/DCIM', '/storage/emulated/0/Pictures'];
      case 'Videos':
        return [l10n.msge86bd662, '/storage/emulated/0/DCIM', '/storage/emulated/0/Movies'];
      case 'Audio':
        return [l10n.msg16166a01, '/storage/emulated/0/Music'];
      case 'Documents':
        return ['/storage/emulated/0/Documents', l10n.msgbb34b7ec];
      case 'Archives':
        return ['/storage/emulated/0/Download', l10n.msgbb34b7ec];
      case 'Download':
        return ['/storage/emulated/0/Download', '/storage/emulated/0/Downloads'];
      case 'APKs':
        return ['/storage/emulated/0/Download', l10n.msgbb34b7ec];
      case 'Screenshots':
        return [
          l10n.msg26a1f2d9,
          '/storage/emulated/0/DCIM/Screenshots',
          '/storage/emulated/0/Pictures/Screenshots',
        ];
      default:
        return [];
    }
  }

  Future<void> _setEnabled(bool value) async {
    await PreferencesService.saveMediaNoiseFilter(_categoryName, value);
    setState(() => _enabled = value);
  }

  Future<void> _restoreDefault() async {
    await PreferencesService.saveMediaNoiseFilter(_categoryName, true);
    setState(() => _enabled = true);
  }

  BoxDecoration _cardDecoration(ThemeData theme) {
    return BoxDecoration(
      color: theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(
        color: theme.colorScheme.onSurface.withValues(alpha: 0.08),
      ),
    );
  }

  Widget _sectionTitle(ThemeData theme, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
      child: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          fontWeight: FontWeight.bold,
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.ui_category_settings_title),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(
            top: 16,
            left: 16,
            right: 16,
            bottom: MediaQuery.of(context).padding.bottom + 24,
          ),
          children: [
            _buildHeaderCard(theme, l10n),
            const SizedBox(height: 20),
            _sectionTitle(theme, l10n.ui_media_filter_master_switch),
            _buildMasterSwitchCard(theme, l10n),
            const SizedBox(height: 12),
            _buildRulesCard(theme, l10n),
            const SizedBox(height: 20),
            _sectionTitle(theme, l10n.ui_default_scan_locations),
            _buildDefaultLocationsCard(theme),
            const SizedBox(height: 20),
            _sectionTitle(theme, l10n.msg21de5dd7),
            _buildCustomLocationsCard(theme),
            const SizedBox(height: 20),
            _sectionTitle(theme, l10n.ui_excluded_folders_title),
            _buildExcludedFoldersCard(theme),
            const SizedBox(height: 24),
            Center(
              child: TextButton.icon(
                icon: Icon(Broken.refresh, color: theme.colorScheme.primary),
                label: Text(l10n.ui_media_filter_restore_default),
                onPressed: _restoreDefault,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderCard(ThemeData theme, L10n l10n) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              _categoryIcon,
              color: theme.colorScheme.primary,
              size: 26,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _categoryTitle(context),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  l10n.ui_category_settings_description,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMasterSwitchCard(ThemeData theme, L10n l10n) {
    return Container(
      decoration: _cardDecoration(theme),
      child: SwitchListTile(
        value: _enabled,
        activeColor: theme.colorScheme.primary,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        secondary: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(
            Broken.filter,
            color: theme.colorScheme.primary,
            size: 22,
          ),
        ),
        title: Text(
          l10n.ui_media_filter_master_switch,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
        ),
        subtitle: Text(
          l10n.ui_media_filter_master_hint,
          style: TextStyle(
            fontSize: 12,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
          ),
        ),
        onChanged: _setEnabled,
      ),
    );
  }

  Widget _buildRulesCard(ThemeData theme, L10n l10n) {
    return Container(
      decoration: _cardDecoration(theme),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Text(
              l10n.ui_media_filter_rules,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.bold,
                color: theme.colorScheme.primary,
              ),
            ),
          ),
          // Independent from "Smart Filtering": Even after turning off noise filtering, you can still exclude clicked/recycle bin files.
          SwitchListTile(
            value: _excludeDotPrefixedFiles,
            activeColor: theme.colorScheme.primary,
            contentPadding: const EdgeInsets.symmetric(horizontal: 16),
            secondary: Icon(
              Broken.eye_slash,
              color: theme.colorScheme.primary,
              size: 22,
            ),
            title: Text(
              l10n.ui_filter_dot_prefixed_title,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
            ),
            subtitle: Text(
              l10n.ui_filter_dot_prefixed_desc,
              style: TextStyle(
                fontSize: 11,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
              ),
            ),
            onChanged: _setExcludeDotPrefixedFiles,
          ),
          Opacity(
            opacity: _enabled ? 1.0 : 0.45,
            child: IgnorePointer(
              ignoring: !_enabled,
              child: Column(
                children: [
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                    leading: Icon(
                      _categoryIcon,
                      color: theme.colorScheme.primary,
                      size: 22,
                    ),
                    title: Text(
                      _ruleSubtitle(context),
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    trailing: Switch(
                      value: _enabled,
                      activeColor: theme.colorScheme.primary,
                      onChanged: _setEnabled,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  /// Default scan locations: Lists system default directories by category, which can be
  /// excluded/restored.
  Widget _buildDefaultLocationsCard(ThemeData theme) {
    return Consumer<MediaProvider>(
      builder: (context, provider, _) {
        final defaultPaths = _getDefaultPaths(context);
        final excluded =
            provider.excludedDefaultPaths[_categoryName] ?? const <String>[];
        if (defaultPaths.isEmpty) return const SizedBox.shrink();
        return Container(
          decoration: _cardDecoration(theme),
          child: Column(
            children: defaultPaths.map((path) {
              final isExcluded = excluded.contains(path);
              return _defaultPathRow(theme, provider, path, isExcluded);
            }).toList(),
          ),
        );
      },
    );
  }

  Widget _defaultPathRow(
    ThemeData theme,
    MediaProvider provider,
    String path,
    bool isExcluded,
  ) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: isExcluded
            ? theme.colorScheme.error.withValues(alpha: 0.03)
            : theme.colorScheme.primary.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isExcluded
              ? theme.colorScheme.error.withValues(alpha: 0.1)
              : theme.colorScheme.primary.withValues(alpha: 0.1),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.folder_shared_outlined,
            size: 16,
            color: isExcluded
                ? theme.colorScheme.error.withValues(alpha: 0.5)
                : theme.colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              path,
              style: TextStyle(
                fontSize: 12,
                color: isExcluded
                    ? theme.colorScheme.onSurface.withValues(alpha: 0.4)
                    : theme.colorScheme.onSurface.withValues(alpha: 0.85),
                decoration: isExcluded ? TextDecoration.lineThrough : null,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (isExcluded)
            IconButton(
              icon: const Icon(
                Icons.add_circle_outline,
                color: Colors.green,
                size: 18,
              ),
              tooltip: L10n.of(context).msg5c29ad2f,
              onPressed: () =>
                  provider.includeDefaultCategoryPath(_categoryName, path),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              visualDensity: VisualDensity.compact,
            )
          else
            IconButton(
              icon: const Icon(
                Broken.trash,
                color: Colors.redAccent,
                size: 18,
              ),
              tooltip: L10n.of(context).ui_exclude_location,
              onPressed: () =>
                  provider.excludeDefaultCategoryPath(_categoryName, path),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }

  /// Custom scan location: local/remote path addition and deletion.
  Widget _buildCustomLocationsCard(ThemeData theme) {
    return Consumer<MediaProvider>(
      builder: (context, provider, _) {
        final fileManager = context.read<FileManagerProvider>();
        final customPaths =
            provider.customCategoryPaths[_categoryName] ?? const <String>[];
        return Container(
          decoration: _cardDecoration(theme),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (customPaths.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 12.0,
                    horizontal: 12,
                  ),
                  child: Text(
                    L10n.of(context).msg4bb81f99,
                    style: TextStyle(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                      fontSize: 12,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                )
              else
                ...customPaths.map(
                  (path) => _customPathRow(theme, provider, path),
                ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton.icon(
                      onPressed: () async {
                        final pickedPaths =
                            await InternalFilePickerScreen.show(
                          context,
                          rootPath: fileManager.rootPath,
                          pickDirectory: true,
                        );
                        if (pickedPaths != null && pickedPaths.isNotEmpty) {
                          for (final p in pickedPaths) {
                            provider.addCustomCategoryPath(_categoryName, p);
                          }
                        }
                      },
                      icon: const Icon(Broken.folder_add, size: 16),
                      label: Text(
                        L10n.of(context).ui_add_custom_path,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: theme.colorScheme.primary,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        backgroundColor:
                            theme.colorScheme.primary.withValues(alpha: 0.08),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        final remotePath = await showRemotePathPicker(context);
                        if (remotePath != null) {
                          provider.addCustomCategoryPath(
                            _categoryName,
                            remotePath,
                          );
                        }
                      },
                      icon: const Icon(Broken.wifi, size: 16),
                      label: Text(
                        L10n.of(context).ui_add_remote_path,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: theme.colorScheme.primary,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        backgroundColor:
                            theme.colorScheme.primary.withValues(alpha: 0.08),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Widget _customPathRow(
    ThemeData theme,
    MediaProvider provider,
    String path,
  ) {
    final isRemote = path.startsWith('remote://');
    String displayPath;
    IconData pathIcon;
    if (isRemote) {
      final uriPart = path.substring('remote://'.length);
      final separatorIndex = uriPart.indexOf('|');
      final connId = separatorIndex > 0 ? uriPart.substring(0, separatorIndex) : '';
      final remotePath =
          separatorIndex > 0 ? uriPart.substring(separatorIndex + 1) : '/';
      final conn = NetworkConnectionsService.getConnections()
          .where((c) => c.id == connId)
          .firstOrNull;
      displayPath = '${conn?.name ?? connId}:$remotePath';
      pathIcon = Broken.wifi;
    } else {
      displayPath = path;
      pathIcon = Broken.folder;
    }
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(
            pathIcon,
            size: 16,
            color: isRemote ? theme.colorScheme.primary : Colors.grey,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              displayPath,
              style: const TextStyle(fontSize: 12),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            icon: const Icon(
              Broken.trash,
              color: Colors.redAccent,
              size: 18,
            ),
            onPressed: () =>
                provider.removeCustomCategoryPath(_categoryName, path),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  /// Blocked folder: After adding, this category will no longer scan/index files in this folder.
  Widget _buildExcludedFoldersCard(ThemeData theme) {
    return Consumer<MediaProvider>(
      builder: (context, provider, _) {
        final fileManager = context.read<FileManagerProvider>();
        final excludedFolders =
            provider.excludedFolders[_categoryName] ?? const <String>[];
        return Container(
          decoration: _cardDecoration(theme),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (excludedFolders.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 12.0,
                    horizontal: 12,
                  ),
                  child: Text(
                    L10n.of(context).ui_excluded_folders_empty,
                    style: TextStyle(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                      fontSize: 12,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                )
              else
                ...excludedFolders.map(
                  (path) => _excludedFolderRow(theme, provider, path),
                ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: TextButton.icon(
                  onPressed: () async {
                    final pickedPaths = await InternalFilePickerScreen.show(
                      context,
                      rootPath: fileManager.rootPath,
                      pickDirectory: true,
                    );
                    if (pickedPaths != null && pickedPaths.isNotEmpty) {
                      for (final p in pickedPaths) {
                        provider.addExcludedFolder(_categoryName, p);
                      }
                    }
                  },
                  icon: const Icon(Broken.folder_add, size: 16),
                  label: Text(
                    L10n.of(context).ui_add_excluded_folder,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  style: TextButton.styleFrom(
                    foregroundColor: theme.colorScheme.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    backgroundColor:
                        theme.colorScheme.primary.withValues(alpha: 0.08),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Widget _excludedFolderRow(
    ThemeData theme,
    MediaProvider provider,
    String path,
  ) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.error.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: theme.colorScheme.error.withValues(alpha: 0.1),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.folder_off_outlined,
            size: 16,
            color: theme.colorScheme.error.withValues(alpha: 0.6),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              path,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            icon: const Icon(
              Broken.trash,
              color: Colors.redAccent,
              size: 18,
            ),
            tooltip: L10n.of(context).ui_remove_excluded_folder,
            onPressed: () => provider.removeExcludedFolder(_categoryName, path),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}
