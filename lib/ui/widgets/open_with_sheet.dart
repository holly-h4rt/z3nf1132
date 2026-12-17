import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/icon_fonts/broken_icons.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// Optional external application when "Always + External" (native `getOpenWithApps` returns via
/// `queryIntentActivities`, third-party first, system application last).
class ExternalOpenWithApp {
  final String packageName;
  final String label;
  final bool isSystem;

  /// Whether it is this application (the first item in the list, checked by default in the dialog).
  final bool isSelf;

  /// Application icon (96px PNG, native rendering; empty on failure → fallback to universal icon).
  final Uint8List? icon;

  const ExternalOpenWithApp({
    required this.packageName,
    required this.label,
    required this.isSystem,
    this.isSelf = false,
    this.icon,
  });

  static ExternalOpenWithApp? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final pkg = raw['packageName'];
    if (pkg is! String || pkg.isEmpty) return null;
    final iconRaw = raw['icon'];
    final Uint8List? icon =
        (iconRaw is Uint8List && iconRaw.isNotEmpty) ? iconRaw : null;
    return ExternalOpenWithApp(
      packageName: pkg,
      label: (raw['label'] as String?) ?? pkg,
      isSystem: raw['isSystem'] == true,
      isSelf: raw['isSelf'] == true,
      icon: icon,
    );
  }
}

/// Pop-up window selection result: this application ([isNative]) or an external application
/// ([app]), [always] corresponds to the "Always" button at the bottom (false = "Only this time").
class OpenWithAppChoice {
  final bool isNative;
  final ExternalOpenWithApp? app;
  final bool always;

  const OpenWithAppChoice({
    required this.isNative,
    this.app,
    required this.always,
  });
}

/// Unify the "Open with" dialog (refer to ES file manager style).
///
/// Different from the old two-level dialog (first select this application/external, then select the
/// application): here it is done in one step - the first item in the list is fixed to this
/// application and **checked by default**, followed by external applications (with real icons) that
/// can open the file; "Always/Only this time" at the bottom determines whether to remember the
/// selection by extension. The three-dot menu, long-press menu, browse page/category page/remote
/// file are all opened in one dialog for the first time.
class OpenWithAppDialog extends StatefulWidget {
  /// Created by the caller **before** `showDialog` to avoid rebuilding repeated queries.
  final Future<List<ExternalOpenWithApp>> appsFuture;

  const OpenWithAppDialog({super.key, required this.appsFuture});

  @override
  State<OpenWithAppDialog> createState() => _OpenWithAppDialogState();
}

class _OpenWithAppDialogState extends State<OpenWithAppDialog> {
  /// 0 = this application (checked by default), i>0 = apps[i-1].
  int _selectedIndex = 0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 36, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.65,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 20),
            Text(
              L10n.of(context).open_with_title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
                fontSize: 17,
              ),
            ),
            const SizedBox(height: 8),
            Flexible(
              // ⚠️ FutureBuilder must directly return the scrollable list: it cannot be nested in the inner layer
              // Column(min) + shrinkWrap ListView——Column will give the child unbounded height,
              // The shrinkWrap list is expanded according to the complete content, and the dialog border is overflowed when applied for a long time.
              child: FutureBuilder<List<ExternalOpenWithApp>>(
                future: widget.appsFuture,
                builder: (context, snap) {
                  final apps = snap.data ?? const <ExternalOpenWithApp>[];
                  // Cache for _submit (submit can only happen after the list has been rendered)
                  _cachedApps = apps;
                  final waiting = snap.connectionState == ConnectionState.waiting;
                  // Loading fails/placeholder row is displayed when there is no application (clicking the button is invalid at this time, see _submit)
                  final showPlaceholder =
                      !waiting && apps.isEmpty;
                  return ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount:
                        apps.length + (waiting ? 1 : 0) + (showPlaceholder ? 1 : 0),
                    itemBuilder: (context, i) {
                      if (waiting && i == 0) {
                        return const Padding(
                          padding: EdgeInsets.symmetric(
                              horizontal: 16, vertical: 4),
                          child: LinearProgressIndicator(minHeight: 2),
                        );
                      }
                      if (showPlaceholder) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 24),
                          child: Center(
                            child: Text(
                              L10n.of(context).open_with_no_apps,
                              style: TextStyle(
                                fontSize: 13,
                                color: theme.colorScheme.onSurface
                                    .withValues(alpha: 0.5),
                              ),
                            ),
                          ),
                        );
                      }
                      final app = apps[waiting ? i - 1 : i];
                      final selected = (waiting ? i - 1 : i) == _selectedIndex;
                      return ListTile(
                        dense: true,
                        onTap: () => setState(() => _selectedIndex = waiting ? i - 1 : i),
                        leading: app.icon != null
                            ? ClipRRect(
                                borderRadius: BorderRadius.circular(20),
                                child: Image.memory(
                                  app.icon!,
                                  width: 40,
                                  height: 40,
                                  fit: BoxFit.cover,
                                ),
                              )
                            : CircleAvatar(
                                backgroundColor: theme.colorScheme.primary
                                    .withValues(alpha: 0.12),
                                child: Icon(
                                  app.isSelf ? Broken.folder : Icons.apps,
                                  size: 20,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                        title: Text(
                          app.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: selected ? FontWeight.w600 : null,
                          ),
                        ),
                        subtitle: app.isSelf
                            ? null
                            : Text(
                                app.packageName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: theme.colorScheme.onSurface
                                      .withValues(alpha: 0.5),
                                ),
                              ),
                        trailing: _RadioDot(selected: selected, theme: theme),
                      );
                    },
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
            const Divider(height: 1),
            Row(children: [
              Expanded(
                child: TextButton(
                  onPressed: () => _submit(context, always: true),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: const RoundedRectangleBorder(),
                  ),
                  child: Text(
                    L10n.of(context).open_always,
                    style: TextStyle(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              Container(width: 1, height: 24, color: theme.dividerColor),
              Expanded(
                child: TextButton(
                  onPressed: () => _submit(context, always: false),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: const RoundedRectangleBorder(),
                  ),
                  child: Text(
                    L10n.of(context).msgdb75b769,
                    style: TextStyle(color: theme.colorScheme.primary),
                  ),
                ),
              ),
            ]),
          ],
        ),
      ),
    );
  }

  void _submit(BuildContext context, {required bool always}) {
    final apps = _cachedApps;
    // Do not respond when the list has not been loaded (or is empty after loading failure) to avoid crossing the boundary.
    if (apps == null || apps.isEmpty) return;
    final app = apps[_selectedIndex.clamp(0, apps.length - 1)];
    Navigator.pop(
      context,
      OpenWithAppChoice(
        isNative: app.isSelf,
        app: app.isSelf ? null : app,
        always: always,
      ),
    );
  }

  /// The cached application list in FutureBuilder (see assignment instructions in build).
  List<ExternalOpenWithApp>? _cachedApps;
}

/// Radio dot: checked = theme color solid + white check; unchecked = hollow stroke.
class _RadioDot extends StatelessWidget {
  final bool selected;
  final ThemeData theme;

  const _RadioDot({required this.selected, required this.theme});

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? theme.colorScheme.primary : Colors.transparent,
        border: Border.all(
          color: selected
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurface.withValues(alpha: 0.35),
          width: 2,
        ),
      ),
      child: selected
          ? const Icon(Icons.check, size: 14, color: Colors.white)
          : null,
    );
  }
}
