import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import '../../services/debug_log_service.dart';
import '../widgets/circled_back_button.dart';

/// In-app log viewer: captured Dart output plus this process's Android logcat.
///
/// Reachable from Settings > General > Diagnostics. It exists because the app
/// previously could only write diagnostics to a file; users without adb had no
/// way to see `debugPrint` or native logcat output.
class DebugLogScreen extends StatefulWidget {
  const DebugLogScreen({super.key});

  static void show(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const DebugLogScreen()));
  }

  @override
  State<DebugLogScreen> createState() => _DebugLogScreenState();
}

class _DebugLogScreenState extends State<DebugLogScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final TextEditingController _filterController = TextEditingController();

  String _filter = '';
  bool _autoRefresh = true;
  bool _loadingLogcat = false;
  List<String> _logcatLines = const <String>[];
  String _logcatError = '';
  int? _logcatPid;

  Timer? _appRefreshTimer;
  Timer? _logcatRefreshTimer;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this)..addListener(_onTabChanged);
    _appRefreshTimer = Timer.periodic(const Duration(milliseconds: 700), (_) {
      if (_isCurrentRoute) setState(() {});
    });
    _startLogcatTimer();
    unawaited(_loadLogcat());
  }

  @override
  void dispose() {
    _appRefreshTimer?.cancel();
    _logcatRefreshTimer?.cancel();
    _tabs
      ..removeListener(_onTabChanged)
      ..dispose();
    _filterController.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    if (_tabs.indexIsChanging) return;
    _startLogcatTimer();
    if (_tabs.index == 1) unawaited(_loadLogcat());
  }

  bool get _isCurrentRoute =>
      mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  void _startLogcatTimer() {
    _logcatRefreshTimer?.cancel();
    if (!_autoRefresh) return;
    _logcatRefreshTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_isCurrentRoute && _tabs.index == 1) unawaited(_loadLogcat());
    });
  }

  Future<void> _loadLogcat() async {
    if (_loadingLogcat) return;
    _loadingLogcat = true;
    final LogcatSnapshot snapshot = await DebugLogService.instance.readLogcat(
      maxLines: 800,
    );
    if (!mounted) return;
    setState(() {
      _logcatLines = snapshot.lines;
      _logcatError = snapshot.ok ? '' : snapshot.error;
      _logcatPid = snapshot.pid;
      _loadingLogcat = false;
    });
  }

  List<DebugLogLine> get _filteredAppLines {
    final List<DebugLogLine> lines = DebugLogService.instance.appLines;
    final String query = _filter.trim().toLowerCase();
    if (query.isEmpty) return lines;
    return lines
        .where((DebugLogLine line) => line.text.toLowerCase().contains(query))
        .toList(growable: false);
  }

  List<String> get _filteredLogcatLines {
    final String query = _filter.trim().toLowerCase();
    if (query.isEmpty) return _logcatLines;
    return _logcatLines
        .where((String line) => line.toLowerCase().contains(query))
        .toList(growable: false);
  }

  void _refresh() {
    setState(() {});
    if (_tabs.index == 1) unawaited(_loadLogcat());
  }

  Future<void> _copy(L10n l10n) async {
    final String text = _currentText();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.debug_logs_copied)));
  }

  Future<void> _share(L10n l10n) async {
    final String body = _exportText();
    if (body.isEmpty) return;
    try {
      final Directory dir = await getTemporaryDirectory();
      final DateTime now = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final String stamp =
          '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final File file = File('${dir.path}/z3n113-debug-$stamp.txt');
      await file.writeAsString(body, flush: true);
      if (!mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          files: <XFile>[XFile(file.path)],
          subject: l10n.debug_logs_share_subject,
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.debug_logs_export_failed('$error'))),
      );
    }
  }

  void _clear(L10n l10n) {
    if (_tabs.index == 0) {
      DebugLogService.instance.clearAppLines();
    } else {
      _logcatLines = const <String>[];
      _logcatError = '';
      _autoRefresh = false;
      _logcatRefreshTimer?.cancel();
    }
    setState(() {});
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.debug_logs_cleared)));
  }

  String _currentText() {
    if (_tabs.index == 0) {
      return _filteredAppLines
          .map((DebugLogLine line) => line.formatted)
          .join('\n');
    }
    return _filteredLogcatLines.join('\n');
  }

  String _exportText() {
    final List<String> app = _filteredAppLines
        .map((DebugLogLine line) => line.formatted)
        .toList(growable: false);
    final List<String> logcat = _filteredLogcatLines;
    final StringBuffer buffer = StringBuffer()
      ..writeln('Z3nF113 debug logs')
      ..writeln('Generated: ${DateTime.now().toIso8601String()}')
      ..writeln('PID: ${_logcatPid ?? '-'}')
      ..writeln()
      ..writeln('==== App logs (${app.length}) ====')
      ..writeln(app.join('\n'))
      ..writeln()
      ..writeln('==== Logcat (${logcat.length}) ====');
    if (_logcatError.isNotEmpty) {
      buffer.writeln('[unavailable] $_logcatError');
    }
    buffer.write(logcat.join('\n'));
    return buffer.toString();
  }

  @override
  Widget build(BuildContext context) {
    final L10n l10n = L10n.of(context);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<DebugLogLine> appLines = _filteredAppLines;
    final List<String> logcatLines = _filteredLogcatLines;

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.ui_debug_logs),
        leading: const CircledBackButton(),
        actions: <Widget>[
          IconButton(
            tooltip: l10n.ui_refresh,
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _refresh,
          ),
          PopupMenuButton<String>(
            onSelected: (String value) {
              switch (value) {
                case 'copy':
                  unawaited(_copy(l10n));
                case 'share':
                  unawaited(_share(l10n));
                case 'clear':
                  _clear(l10n);
              }
            },
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              PopupMenuItem<String>(
                value: 'copy',
                child: Row(
                  children: <Widget>[
                    const Icon(Icons.copy_rounded, size: 20),
                    const SizedBox(width: 12),
                    Text(l10n.ui_copy),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'share',
                child: Row(
                  children: <Widget>[
                    const Icon(Icons.share_rounded, size: 20),
                    const SizedBox(width: 12),
                    Text(l10n.ui_share),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'clear',
                child: Row(
                  children: <Widget>[
                    const Icon(Icons.delete_outline_rounded, size: 20),
                    const SizedBox(width: 12),
                    Text(l10n.ui_clear),
                  ],
                ),
              ),
            ],
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: <Widget>[
            Tab(text: '${l10n.debug_logs_app_tab} (${appLines.length})'),
            Tab(text: '${l10n.debug_logs_logcat_tab} (${logcatLines.length})'),
          ],
        ),
      ),
      body: Column(
        children: <Widget>[
          _warningBanner(theme, l10n),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: TextField(
              controller: _filterController,
              onChanged: (String value) => setState(() => _filter = value),
              decoration: InputDecoration(
                isDense: true,
                hintText: l10n.debug_logs_filter_hint,
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                suffixIcon: _filter.isEmpty
                    ? null
                    : IconButton(
                        tooltip: l10n.ui_close,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () {
                          _filterController.clear();
                          setState(() => _filter = '');
                        },
                      ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.sync_rounded,
                  size: 16,
                  color: scheme.onSurface.withValues(alpha: 0.6),
                ),
                const SizedBox(width: 6),
                Text(
                  l10n.debug_logs_auto_refresh,
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
                Switch(
                  value: _autoRefresh,
                  onChanged: (bool value) {
                    setState(() => _autoRefresh = value);
                    _startLogcatTimer();
                  },
                ),
                const Spacer(),
                if (_logcatPid != null)
                  Text(
                    'pid $_logcatPid',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: scheme.onSurface.withValues(alpha: 0.45),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: <Widget>[
                _buildAppList(theme, l10n, appLines),
                _buildLogcatList(theme, l10n, logcatLines),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _warningBanner(ThemeData theme, L10n l10n) {
    final ColorScheme scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.tertiaryContainer.withValues(alpha: 0.35),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.info_outline_rounded,
            size: 16,
            color: scheme.onTertiaryContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l10n.debug_logs_warning,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.35,
                color: scheme.onTertiaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAppList(ThemeData theme, L10n l10n, List<DebugLogLine> lines) {
    if (lines.isEmpty) return _emptyState(theme, l10n);
    final ColorScheme scheme = theme.colorScheme;
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
      itemCount: lines.length,
      itemBuilder: (BuildContext context, int index) {
        final DebugLogLine line = lines[lines.length - 1 - index];
        return _LogRow(
          text: line.formatted,
          color: scheme.onSurface.withValues(alpha: 0.82),
        );
      },
    );
  }

  Widget _buildLogcatList(ThemeData theme, L10n l10n, List<String> lines) {
    if (_logcatError.isNotEmpty) {
      return Column(
        children: <Widget>[
          _errorBanner(theme, l10n),
          Expanded(
            child: lines.isEmpty
                ? _emptyState(theme, l10n)
                : _logcatRows(theme, lines),
          ),
        ],
      );
    }
    if (lines.isEmpty) return _emptyState(theme, l10n);
    return _logcatRows(theme, lines);
  }

  Widget _logcatRows(ThemeData theme, List<String> lines) {
    final ColorScheme scheme = theme.colorScheme;
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
      itemCount: lines.length,
      itemBuilder: (BuildContext context, int index) {
        final String line = lines[lines.length - 1 - index];
        return _LogRow(text: line, color: _logcatColor(scheme, line));
      },
    );
  }

  Widget _errorBanner(ThemeData theme, L10n l10n) {
    final ColorScheme scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.errorContainer.withValues(alpha: 0.5),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.error_outline_rounded,
            size: 16,
            color: scheme.onErrorContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _logcatError,
              style: TextStyle(fontSize: 11.5, color: scheme.onErrorContainer),
            ),
          ),
          TextButton(
            onPressed: () => unawaited(_loadLogcat()),
            child: Text(l10n.ui_retry),
          ),
        ],
      ),
    );
  }

  Widget _emptyState(ThemeData theme, L10n l10n) {
    final ColorScheme scheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.article_outlined,
              size: 40,
              color: scheme.onSurface.withValues(alpha: 0.25),
            ),
            const SizedBox(height: 10),
            Text(
              l10n.debug_logs_empty,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurface.withValues(alpha: 0.55),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static Color _logcatColor(ColorScheme scheme, String line) {
    final RegExpMatch? match = RegExp(
      r'^\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\.\d{3}\s+\d+\s+\d+\s+([VDIWEFA])\s',
    ).firstMatch(line);
    switch (match?.group(1)) {
      case 'E':
      case 'F':
      case 'A':
        return scheme.error;
      case 'W':
        return Colors.orange;
      case 'I':
        return scheme.primary;
      default:
        return scheme.onSurface.withValues(alpha: 0.82);
    }
  }
}

class _LogRow extends StatelessWidget {
  const _LogRow({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 11,
          height: 1.35,
          color: color,
        ),
      ),
    );
  }
}
