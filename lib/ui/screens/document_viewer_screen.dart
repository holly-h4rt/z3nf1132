import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:docx_to_text/docx_to_text.dart';
import 'package:excel/excel.dart' as excel_pkg;
import 'package:excel2003/excel2003.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:provider/provider.dart';
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:xml/xml.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/preferences_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/ui/widgets/native_pdf_viewer.dart';
import 'package:z3nf113/ui/widgets/open_with_sheet.dart';

/// ── ANR protection for viewing office documents (xlsx / xls / docx / pptx) (issue #78) ──
///
/// Crash forensics: OnePlus/Android 16, v3.7.9 After opening xlsx, the main thread is in libapp.so deep stack
/// Burn CPU > 5s (input distribution timeout ANR), process RSS ~1.9GB. There are three levels of root causes:
/// ① `Excel.decodeBytes` + full table traversal is executed synchronously in the **main isolate** (pure CPU);
/// ② Use `Table` + `IntrinsicColumnWidth` for the rendering layer to build **all rows × all columns** at once
/// For widgets (not virtualized), even if the parsing is moved to the background when there are many rows, building a frame will still occupy the main thread;
/// ③ All sheets are converted to strings in permanent memory (RSS is the culprit of high explosion).
///
/// Countermeasures:
/// * Move all parsing into background isolate (see `_parseXxxIsolate` top-level function below);
/// * The parsing layer limits rows/columns (the upper memory limit is controllable); the rendering layer uses `ListView.builder` virtualization,
/// Only build visible lines + preload the next screen, you can scroll to view all parsed lines, no longer truncated to 100 lines;
/// * Very large files (> [kDocOfficeInlineSafeBytes], the same threshold as PDF) pop up "Open with"
/// Let the user choose: continue to open with Z3nF113 (parsing protection is still in effect) or a third-party application.
const int kDocOfficeInlineSafeBytes = 20 * 1024 * 1024;

/// Parsing layer: The maximum number of lines that can be read from each sheet (the excess will not
/// be parsed or stored in memory).
const int kDocSheetMaxParseRows = 5000;

/// Parsing layer: The maximum number of columns read in each sheet.
const int kDocSheetMaxParseCols = 100;

/// Rendering layer: fixed width of table cells - avoid `IntrinsicColumnWidth` cell-by-cell
/// measurement, and also allow the total width of horizontal scrolling to be calculated in advance
/// (the horizontal extent that ListView needs to determine).
const double kDocSheetColumnWidth = 128;

/// Rendering layer: Fixed row height (`itemExtent` allows the ListView to skip measuring row by row
/// and scroll faster).
const double kDocSheetRowHeight = 48;


/// xlsx (OOXML) parsing: executed in background isolate, returns "sheet name → string grid".
Map<String, List<List<String>>> _parseXlsxIsolate(Uint8List bytes) {
  final excel = excel_pkg.Excel.decodeBytes(bytes);
  final out = <String, List<List<String>>>{};
  for (final table in excel.tables.keys) {
    final sheet = excel.tables[table]!;
    final rows = <List<String>>[];
    for (final row in sheet.rows) {
      if (rows.length >= kDocSheetMaxParseRows) break;
      final rowData = <String>[];
      final cols = row.length < kDocSheetMaxParseCols
          ? row.length
          : kDocSheetMaxParseCols;
      for (var i = 0; i < cols; i++) {
        rowData.add(row[i]?.value?.toString() ?? '');
      }
      rows.add(rowData);
    }
    out[table] = rows;
  }
  return out;
}

/// xls (BIFF 2-8 binary format) parsing: executed in background isolate.
Map<String, List<List<String>>> _parseXlsIsolate(Uint8List bytes) {
  final xls = XlsReader.fromBytes(bytes);
  final out = <String, List<List<String>>>{};
  for (final sheetName in xls.sheetNames) {
    final sheet = xls.sheetByName(sheetName);
    if (sheet == null) continue;
    final rows = <List<String>>[];
    for (final r in sheet.rows) {
      if (rows.length >= kDocSheetMaxParseRows) break;
      final rowData = <String>[];
      final cols = r.length < kDocSheetMaxParseCols
          ? r.length
          : kDocSheetMaxParseCols;
      for (var i = 0; i < cols; i++) {
        rowData.add(r[i]?.toString() ?? '');
      }
      rows.add(rowData);
    }
    out[sheetName] = rows;
  }
  return out;
}

/// Docx text extraction: executed in background isolate.
String _parseDocxIsolate(Uint8List bytes) => docxToText(bytes);

/// pptx slide text extraction: executed in background isolate (zip unpacking + page-by-page XML
/// parsing). An empty page returns an empty string, and the caller (main isolate) fills in the
/// localized text.
List<String> _parsePptxIsolate(Uint8List bytes) {
  final archive = ZipDecoder().decodeBytes(bytes);
  final slideMap = <int, String>{};
  for (final file in archive.files) {
    if (file.name.startsWith('ppt/slides/slide') &&
        file.name.endsWith('.xml')) {
      final match = RegExp(r'slide(\d+)\.xml').firstMatch(file.name);
      if (match != null) {
        final slideNum = int.parse(match.group(1)!);
        final contentStr = utf8.decode(file.content as List<int>);
        final doc = XmlDocument.parse(contentStr);
        final textNodes = doc.findAllElements('a:t');
        slideMap[slideNum] = textNodes
            .map((node) => node.innerText)
            .where((t) => t.trim().isNotEmpty)
            .join('\n');
      }
    }
  }
  final sortedKeys = slideMap.keys.toList()..sort();
  return sortedKeys.map((k) => slideMap[k]!).toList();
}

class DocumentViewerScreen extends StatefulWidget {
  final String filePath;

  const DocumentViewerScreen({super.key, required this.filePath});

  @override
  State<DocumentViewerScreen> createState() => _DocumentViewerScreenState();
}

class _DocumentViewerScreenState extends State<DocumentViewerScreen> {
  String get _fileName => widget.filePath.split('/').last;
  String get _ext =>
      _fileName.contains('.')
          ? _fileName.substring(_fileName.lastIndexOf('.')).toLowerCase()
          : '';

  bool get _isPdf => _ext == '.pdf';
  bool get _isWord => _ext == '.doc' || _ext == '.docx';
  bool get _isExcel => _ext == '.xls' || _ext == '.xlsx';
  bool get _isPpt => _ext == '.ppt' || _ext == '.pptx';

  bool get _isText =>
      _ext == '.txt' ||
      _ext == '.csv' ||
      _ext == '.rtf' ||
      _ext == '.log' ||
      _ext == '.md';

  String _textContent = '';
  final Map<String, List<List<String>>> _excelSheets = {};
  String _selectedSheet = '';
  List<String> _pptSlides = [];

  /// Office document volume detection (xlsx/xls/docx/pptx, see [kDocOfficeInlineSafeBytes]).
  int? _officeFileBytes;
  bool _officeProbeDone = false;

  /// Oversized files no longer "force external opening": the "Opening method" pops up for the user
  /// to choose. Set to true when the user explicitly selects "This application (Z3nF113)" in the
  /// dialog - respect their choice and continue built-in parsing by bypassing the volume threshold
  /// (at your own risk; the parsing/rendering restrictions of ANR protection are still in effect).
  bool _officeForceInline = false;

  /// It is extremely large and the user has not selected "Continue to use Z3nF113" ⇒ The data layer
  /// skips the built-in analysis, and the interface displays the preview bottom page (guiding the
  /// user to select "Open method").
  bool get _officeTooLarge =>
      !_officeForceInline &&
      _officeProbeDone &&
      (_isExcel || _isWord || _isPpt) &&
      (_officeFileBytes ?? 0) > kDocOfficeInlineSafeBytes;

  /// The built-in parsing entry of the current Office file (injected by the detection process of
  /// initState) can be used to re-trigger the built-in parsing after selecting "This application"
  /// in "Open with".
  Future<void> Function()? _officeLoad;

  bool _isLoading = true;
  bool _isSaving = false;
  bool _isEditing = false;
  /// "Automatically wrap/display line numbers" is a **user display preference** and has nothing to
  /// do with editing/reading mode: by default, line wrapping is on, line numbers are off, and it is
  /// persistent (shares the same two preference keys with the text editor).
  bool _wordWrap = PreferencesService.getEditorWordWrap();
  bool _showLineNumbers = PreferencesService.getEditorShowLineNumbers();
  late TextEditingController _textController;
  final FocusNode _textFieldFocusNode = FocusNode();
  final List<String> _undoStack = [];

  PdfPageLayoutMode _pdfLayoutMode = PdfPageLayoutMode.continuous;
  PdfScrollDirection _pdfScrollDirection = PdfScrollDirection.vertical;
  bool _pdfEnableTextSelection = true;

  int _pdfViewerVersion = 0;

  /// The built-in PDF viewer (Syncfusion) ** parses the entire document synchronously on the main isolate ** and will
  /// Read the entire file into memory at once:
  /// * Byte source goes to `getBytes()` (the whole file is read as `Uint8List`);
  /// * Parsing is pure Dart's `PdfDocument(inputBytes:...)`, **no** put in isolate
  /// (This package only builds an isolate for "decryption/text search", and both parsing and page rendering are in the UI thread).
  ///
  /// Therefore, the larger the file, the longer the main thread is occupied - once the input
  /// distribution timeout (about 5s) is exceeded, the system determines ANR, and the user closes
  /// the application after seeing "No Response", which is manifested as "opening a large PDF and
  /// crashing". In the crash forensics, the type is ANR (reason code 6), and the main thread
  /// state=R continues to burn CPU in the Dart code. No matter how large the size is, it will be
  /// OOM due to the entire byte resident heap memory (the upper limit of the native heap is only
  /// 256MB).
  ///
  /// Therefore, when the volume exceeds this size, Syncfusion will no longer be used for direct
  /// rendering (otherwise ANR will be required), but the native PdfRenderer viewer will be used
  /// directly (background thread paging rendering, no UI lag, see NativePdfViewer). The prompt
  /// selection box "Open with other applications/try anyway" is no longer displayed, and large
  /// files can be opened immediately into the pocket viewer.
  static const int _kPdfInlineSafeBytes = 20 * 1024 * 1024;

  /// PDF Volume (null if detection fails).
  int? _pdfFileBytes;

  /// Whether the volume detection is completed - do not build the viewer before completion to avoid
  /// "starting analysis before the detection comes back".
  bool _pdfProbeDone = false;

  /// When the safe volume is exceeded, the built-in Syncfusion viewer will occupy the main thread →
  /// ANR due to synchronous parsing. This type of files will always use the native PdfRenderer
  /// viewer (background thread page rendering, no UI lag).
  bool get _shouldUseNativePdf =>
      _isPdf && _pdfProbeDone && (_pdfFileBytes ?? 0) > _kPdfInlineSafeBytes;

  @override
  void initState() {
    super.initState();
    _textController = TextEditingController();
    if (_isPdf) {
      _probePdfSize();
    } else if (_isText) {
      _loadTextFile();
    } else if (_isWord) {
      _probeOfficeSizeThen(_loadWordFile);
    } else if (_isExcel) {
      _probeOfficeSizeThen(_loadExcelFile);
    } else if (_isPpt) {
      _probeOfficeSizeThen(_loadPptFile);
    } else {
      setState(() => _isLoading = false);
    }
  }

  @override
  void dispose() {
    _textController.dispose();
    _textFieldFocusNode.dispose();
    super.dispose();
  }

  /// Get the PDF volume before opening (`File.length()` is asynchronous IO and does not occupy the
  /// main thread), and use it to decide whether to build the built-in viewer directly (see
  /// [_kPdfInlineSafeBytes]).
  Future<void> _probePdfSize() async {
    int? size;
    try {
      final file = File(widget.filePath);
      if (await file.exists()) size = await file.length();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _pdfFileBytes = size;
      _pdfProbeDone = true;
      _isLoading = false;
    });
  }

  /// First detect the size of the Office document: normal size has built-in parsing directly;
  /// oversized files are no longer forced to be opened externally, but a unified "Open with" dialog
  /// pops up within the application (the first item is this application, and the remaining third
  /// parties). It is up to the user to decide whether to continue using Z3nF113 or hand it over to
  /// a third-party application (see issue #78 for follow-up feedback).
  Future<void> _probeOfficeSizeThen(Future<void> Function() load) async {
    _officeLoad = load;
    int? size;
    try {
      final file = File(widget.filePath);
      if (await file.exists()) size = await file.length();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _officeFileBytes = size;
      _officeProbeDone = true;
    });
    final ext = FileUtils.effectiveExtensionWithDot(widget.filePath);
    // Respect the previous "always" choice: saved='native' (continue to use Z3nF113) ⇒ Directly built-in parsing,
    // No more annoying dialogs every time; saved='external:<package name>' ⇒ Open directly by the package name without dialogs.
    final saved = PreferencesService.getDefaultOpenAction(ext);
    if (_officeTooLarge && saved != null) {
      if (saved == 'native') {
        if (mounted) setState(() => _officeForceInline = true);
        await load();
        return;
      }
      if (saved.startsWith('external:')) {
        final pkg = saved.substring('external:'.length);
        await Provider.of<FileManagerProvider>(context, listen: false)
            .openWithSystemChooser(widget.filePath, packageName: pkg);
        return;
      }
    }
    if (_officeTooLarge) {
      // First collapse the circle to display the bottom page, and then click "Open Mode"; cancel to stay on the bottom page.
      // Users can still click the "External Open" button on the page to select again.
      setState(() => _isLoading = false);
      await _showOpenWithChoice();
      return;
    }
    await load();
  }

  /// "Open method" selection for very large files: reuse globally unified [OpenWithAppDialog]
  /// (This application + list of third-party applications registered by the system, with "Always/Only this time").
  /// * Select this application → Set [_officeForceInline] and continue built-in parsing;
  /// * Select a third party → go directly to the system application by package name (not the system default, you can actually select the application);
  /// * Cancel → Do nothing, stay on the bottom page.
  Future<void> _showOpenWithChoice() async {
    if (!mounted) return;
    final provider = Provider.of<FileManagerProvider>(context, listen: false);
    final choice = await provider.showOpenWithAppChoiceDialog(
      context,
      widget.filePath,
    );
    if (choice == null || !mounted) return;
    final ext = FileUtils.effectiveExtensionWithDot(widget.filePath);
    if (choice.isNative) {
      if (choice.always) {
        await PreferencesService.saveDefaultOpenAction(ext, 'native');
      }
      // The user clearly wants to continue using Z3nF113: bypass the volume threshold and continue (restricted/background) built-in parsing.
      setState(() => _officeForceInline = true);
      await _officeLoad?.call();
      return;
    }
    final pkg = choice.app!.packageName;
    if (choice.always) {
      await PreferencesService.saveDefaultOpenAction(ext, 'external:$pkg');
    }
    await provider.openWithSystemChooser(widget.filePath, packageName: pkg);
  }

  Future<void> _loadTextFile() async {
    try {
      final file = File(widget.filePath);
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        // Multi-encoding fallback decoding for large text (>512KB) is CPU intensive operation: large log/csv in main
        // Decoding on isolate will also occupy the main thread (same problem as issue #78) and move to the background.
        final String content = bytes.length > 512 * 1024
            ? await compute(_decodeBytesWithFallback, bytes)
            : _decodeBytesWithFallback(bytes);
        _textController.text = content;
        _textContent = content;
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).e11(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Try multiple encodings and decoding bytes, first UTF-8, fallback to GBK, and finally Latin1
  static String _decodeBytesWithFallback(List<int> bytes) {
    // 1. Try UTF-8 strict decoding
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {}

    // 2. Try UTF-8 with fault tolerance and check the replacement character ratio
    try {
      final content = utf8.decode(bytes, allowMalformed: true);
      final replacementCount = '\uFFFD'.allMatches(content).length;
      if (replacementCount <= bytes.length * 0.01) {
        return content;
      }
    } catch (_) {}

    // 3. Try GBK decoding (covering GB2312/GBK Chinese encoding)
    try {
      final decoded = gbk.decode(bytes);
      if (decoded.isNotEmpty) return decoded;
    } catch (_) {}

    // 4. Final fallback: Latin1 (each byte maps to a character, no failure)
    return const Latin1Decoder().convert(bytes);
  }

  Future<void> _loadWordFile() async {
    try {
      final file = File(widget.filePath);
      final bytes = await file.readAsBytes();
      // docx unpacking + XML text extraction moved into background isolate (same issue as issue #78).
      final text = await compute(_parseDocxIsolate, bytes);
      _textContent = text;
      _textController.text = text;
    } catch (e) {
      debugPrint('Error reading Word: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _loadExcelFile() async {
    try {
      if (_officeTooLarge) return;
      final file = File(widget.filePath);
      final bytes = await file.readAsBytes();

      // All parsing (zip unpacking + sheet traversal + cell conversion to string) is moved to the background isolate:
      // When executed on the main isolate, a large table will occupy the main thread for several seconds or even tens of seconds → Input distribution
      // Timeout ANR (issue #78). The parsing layer has limited rows/columns, and the memory limit is controllable.
      final sheets = _ext == '.xls'
          ? await compute(_parseXlsIsolate, bytes)
          : await compute(_parseXlsxIsolate, bytes);

      _excelSheets
        ..clear()
        ..addAll(sheets);

      if (_excelSheets.isNotEmpty) {
        _selectedSheet = _excelSheets.keys.first;
      }
    } catch (e) {
      debugPrint('Error reading Excel: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _loadPptFile() async {
    try {
      final file = File(widget.filePath);
      final bytes = await file.readAsBytes();
      // zip unpacking + page-by-page XML parsing is moved to the background isolate (same issue as issue #78);
      // Context cannot be used in isolate. Empty page copy will be localized on the main isolate side.
      final slides = await compute(_parsePptxIsolate, bytes);
      if (!mounted) return;
      final emptyLabel = L10n.of(context).msg5937f822;
      _pptSlides =
          slides.map((s) => s.isEmpty ? emptyLabel : s).toList();
    } catch (e) {
      debugPrint('Error reading PPTX: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _saveFile() async {
    setState(() => _isSaving = true);
    try {
      final file = File(widget.filePath);
      await file.writeAsString(_textController.text);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).msg360d0b37),
            duration: const Duration(seconds: 2),
          ),
        );
        setState(() => _isEditing = false);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).e9(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _openExternal() async {
    // Office documents (especially the bottom pages of very large files) no longer use the OpenFilex system default application.
    // Unifiedly pop up the "Open method" in the application to allow users to select a specific application (this application / third-party list).
    if (_isExcel || _isWord || _isPpt) {
      await _showOpenWithChoice();
      return;
    }
    await OpenFilex.open(widget.filePath);
  }

  Future<void> _createNewFile() async {
    final directory = File(widget.filePath).parent;
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final newPath = '${directory.path}/untitled_$timestamp.txt';
    final file = File(newPath);
    await file.writeAsString('');
    if (mounted) {
      Navigator.pushReplacement(context, MaterialPageRoute(
        builder: (_) => DocumentViewerScreen(filePath: newPath),
      ));
    }
  }

  void _showPdfSettings() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final theme = Theme.of(context);
            final isDark = theme.brightness == Brightness.dark;
            return Container(
              decoration: BoxDecoration(
                color: theme.scaffoldBackgroundColor,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.4 : 0.1),
                    blurRadius: 20,
                    offset: const Offset(0, -4),
                  ),
                ],
              ),
              padding: EdgeInsets.only(
                top: 16,
                left: 24,
                right: 24,
                bottom: MediaQuery.of(context).padding.bottom + 24,
              ),
              child: SafeArea(
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Handle
                      Center(
                        child: Container(
                          width: 48,
                          height: 5,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.onSurface.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(2.5),
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),
                      // Header
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.speed_rounded,
                                color: theme.colorScheme.primary,
                                size: 22,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                L10n.of(context).pdf,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 18,
                                ),
                              ),
                            ],
                          ),
                          IconButton(
                            icon: Icon(Icons.close_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.6)),
                            onPressed: () => Navigator.pop(context),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        L10n.of(context).msg09c933bf,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                        ),
                      ),
                      const SizedBox(height: 20),

                      // Quick Tuning Presets
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: theme.colorScheme.primary.withValues(alpha: 0.2),
                            width: 1,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              L10n.of(context).msg_pdf_quick_presets,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.bold,
                                color: theme.colorScheme.primary,
                              ),
                            ),
                            const SizedBox(height: 12),
                            // Preset Buttons
                            Row(
                              children: [
                                Expanded(
                                  child: _buildPresetButton(
                                    context: context,
                                    label: L10n.of(context).msg701a85d4,
                                    subtitle: L10n.of(context).msg2722d1a7,
                                    isActive: _pdfLayoutMode == PdfPageLayoutMode.continuous && _pdfEnableTextSelection,
                                    onTap: () {
                                      setModalState(() {
                                        _pdfLayoutMode = PdfPageLayoutMode.continuous;
                                        _pdfScrollDirection = PdfScrollDirection.vertical;
                                        _pdfEnableTextSelection = true;
                                      });
                                      setState(() {});
                                    },
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: _buildPresetButton(
                                    context: context,
                                    label: L10n.of(context).msg_pdf_smooth_mode,
                                    subtitle: L10n.of(context).msgb2b08d54,
                                    isActive: _pdfLayoutMode == PdfPageLayoutMode.single && !_pdfEnableTextSelection,
                                    onTap: () {
                                      setModalState(() {
                                        _pdfLayoutMode = PdfPageLayoutMode.single;
                                        _pdfScrollDirection = PdfScrollDirection.horizontal;
                                        _pdfEnableTextSelection = false;
                                      });
                                      setState(() {});
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 24),

                      // Detail Tuning header
                      Text(
                        L10n.of(context).msg_pdf_detail_tuning,
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 16),

                      // Page Layout Option
                      _buildTuningOption(
                        context: context,
                        title: L10n.of(context).msg8b519c02,
                        subtitle: _pdfLayoutMode == PdfPageLayoutMode.continuous
                            ? L10n.of(context).msg7f2cd152
                            : L10n.of(context).msg_pdf_single_page_scroll,
                        child: SegmentedButton<PdfPageLayoutMode>(
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            selectedBackgroundColor: theme.colorScheme.primary.withValues(alpha: 0.12),
                            selectedForegroundColor: theme.colorScheme.primary,
                          ),
                          segments: [
                            ButtonSegment<PdfPageLayoutMode>(
                              value: PdfPageLayoutMode.continuous,
                              icon: const Icon(Icons.view_day_outlined, size: 18),
                              label: Text(L10n.of(context).msg_pdf_continuous),
                            ),
                            ButtonSegment<PdfPageLayoutMode>(
                              value: PdfPageLayoutMode.single,
                              icon: const Icon(Icons.auto_stories_outlined, size: 18),
                              label: Text(L10n.of(context).msg_pdf_single_page),
                            ),
                          ],
                          selected: {_pdfLayoutMode},
                          onSelectionChanged: (newSelection) {
                            setModalState(() {
                              _pdfLayoutMode = newSelection.first;
                              if (_pdfLayoutMode == PdfPageLayoutMode.single) {
                                _pdfScrollDirection = PdfScrollDirection.horizontal;
                              } else {
                                _pdfScrollDirection = PdfScrollDirection.vertical;
                              }
                            });
                            setState(() {});
                          },
                        ),
                      ),
                      const SizedBox(height: 20),

                      // Scroll Direction Option
                      _buildTuningOption(
                        context: context,
                        title: L10n.of(context).msg151ea324,
                        subtitle: _pdfScrollDirection == PdfScrollDirection.vertical
                            ? L10n.of(context).msg7d45ded6
                            : L10n.of(context).msg_pdf_horizontal_scroll,
                        child: SegmentedButton<PdfScrollDirection>(
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            selectedBackgroundColor: theme.colorScheme.primary.withValues(alpha: 0.12),
                            selectedForegroundColor: theme.colorScheme.primary,
                          ),
                          segments: [
                            ButtonSegment<PdfScrollDirection>(
                              value: PdfScrollDirection.vertical,
                              icon: const Icon(Icons.swap_vert_rounded, size: 18),
                              label: Text(L10n.of(context).msg_pdf_vertical),
                            ),
                            ButtonSegment<PdfScrollDirection>(
                              value: PdfScrollDirection.horizontal,
                              icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                              label: Text(L10n.of(context).msg_pdf_horizontal),
                            ),
                          ],
                          selected: {_pdfScrollDirection},
                          onSelectionChanged: (newSelection) {
                            setModalState(() {
                              _pdfScrollDirection = newSelection.first;
                            });
                            setState(() {});
                          },
                        ),
                      ),
                      const SizedBox(height: 20),

                      // Text Selection Optimization Section
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          secondary: Icon(
                            Icons.text_format_rounded,
                            color: theme.colorScheme.primary,
                          ),
                          title: Text(L10n.of(context).msg176ef589, style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                          subtitle: Text(
                            L10n.of(context).msg864f8706,
                            style: const TextStyle(fontSize: 12),
                          ),
                          value: _pdfEnableTextSelection,
                          activeColor: theme.colorScheme.primary,
                          onChanged: (val) {
                            setModalState(() {
                              _pdfEnableTextSelection = val;
                            });
                            setState(() {});
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildPresetButton({
    required BuildContext context,
    required String label,
    required String subtitle,
    required bool isActive,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    return Material(
      color: isActive ? theme.colorScheme.primary : theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(12),
      elevation: isActive ? 2 : 0,
      shadowColor: theme.colorScheme.primary.withValues(alpha: 0.4),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isActive ? Colors.transparent : theme.colorScheme.outline.withValues(alpha: 0.2),
            ),
          ),
          child: Column(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                  color: isActive ? theme.colorScheme.onPrimary : theme.colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: isActive ? theme.colorScheme.onPrimary.withValues(alpha: 0.8) : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTuningOption({
    required BuildContext context,
    required String title,
    required String subtitle,
    required Widget child,
  }) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
        const SizedBox(height: 10),
        SizedBox(width: double.infinity, child: child),
      ],
    );
  }

  IconData get _fileIcon {
    switch (_ext) {
      case '.pdf':
        return Broken.document;
      case '.doc':
      case '.docx':
        return Broken.document_text;
      case '.xls':
      case '.xlsx':
        return Broken.document_text;
      case '.ppt':
      case '.pptx':
        return Broken.presention_chart;
      case '.txt':
      case '.md':
        return Broken.note_2;
      default:
        return Broken.document;
    }
  }

  Color get _fileColor {
    switch (_ext) {
      case '.pdf':
        return Colors.redAccent;
      case '.doc':
      case '.docx':
        return Colors.blueAccent;
      case '.xls':
      case '.xlsx':
        return Colors.green;
      case '.ppt':
      case '.pptx':
        return Colors.orangeAccent;
      case '.txt':
      case '.md':
        return Colors.purpleAccent;
      default:
        return Colors.teal;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return PopScope(
      canPop: true,
      child: Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        title: Text(
          _fileName,
          style: const TextStyle(fontSize: 14),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (_isText) ...[
            if (_isEditing) ...[
              if (_isSaving)
                const Padding(
                  padding: EdgeInsets.all(14),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else ...[
                IconButton(
                  icon: const Icon(Icons.undo_rounded),
                  onPressed: () {
                    if (_undoStack.isNotEmpty) {
                      setState(() {
                        _textController.text = _undoStack.removeLast();
                      });
                    }
                  },
                  tooltip: L10n.of(context).ui_undo,
                ),
                IconButton(
                  icon: const Icon(Icons.save_rounded),
                  onPressed: _saveFile,
                  tooltip: L10n.of(context).ui_save,
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    setState(() {
                      _isEditing = false;
                      _textController.text = _textContent;
                    });
                  },
                  tooltip: L10n.of(context).ui_cancel,
                ),
              ],
            ] else
              IconButton(
                icon: const Icon(Icons.note_add_rounded),
                onPressed: _createNewFile,
                tooltip: L10n.of(context).msgd28847a2,
              ),
          ],
          // The native back-end viewer (large files) and prompt page have no meaning of "display settings" and are hidden together.
          if (_isPdf && !_shouldUseNativePdf)
            IconButton(
              icon: const Icon(Icons.tune_rounded),
              onPressed: _showPdfSettings,
              tooltip: L10n.of(context).display_settings,
            ),
          if (_isText)
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert),
              tooltip: L10n.of(context).msg3007c452,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              position: PopupMenuPosition.under,
              elevation: 8,
              onSelected: (value) {
                if (value == 'wrap') {
                  setState(() => _wordWrap = !_wordWrap);
                  PreferencesService.saveEditorWordWrap(_wordWrap);
                } else if (value == 'line_numbers') {
                  setState(() => _showLineNumbers = !_showLineNumbers);
                  PreferencesService.saveEditorShowLineNumbers(_showLineNumbers);
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: 'wrap',
                  child: Row(children: [
                    Icon(_wordWrap ? Icons.check_box_rounded : Icons.check_box_outline_blank, size: 20),
                    const SizedBox(width: 12),
                    Text(L10n.of(context).msg452dba7c, style: TextStyle(fontWeight: FontWeight.w500)),
                  ]),
                ),
                PopupMenuItem(
                  value: 'line_numbers',
                  child: Row(children: [
                    Icon(_showLineNumbers ? Icons.check_box_rounded : Icons.check_box_outline_blank, size: 20),
                    const SizedBox(width: 12),
                    Text(L10n.of(context).msgc31f9440, style: TextStyle(fontWeight: FontWeight.w500)),
                  ]),
                ),
              ],
            ),
          IconButton(
            icon: const Icon(Icons.open_in_new_rounded),
            onPressed: _openExternal,
            tooltip: L10n.of(context).msg1d93c30b,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _isText
              ? _buildTextViewer(theme, isDark)
              : _isWord
                  ? _buildWordViewer(theme, isDark)
                  : _isExcel
                      ? _buildExcelViewer(theme, isDark)
                      : _isPpt
                          ? _buildPptViewer(theme, isDark)
          : _isPdf
              ? _buildPdfViewer(theme, isDark)
              : _buildDocumentPreview(theme, isDark),
      ),
    );
  }

  Widget _buildPdfViewer(ThemeData theme, bool isDark) {
    // The volume is rotated before the volume is detected: documents with "unknown detection results" cannot be advanced to the parser.
    if (!_pdfProbeDone) {
      return const Center(child: CircularProgressIndicator());
    }
    // Large files (>20MB): directly use the native PdfRenderer viewer (background thread paging rendering),
    // No longer use Syncfusion to synchronize parsing in UI isolate to avoid the main thread being occupied → ANR.
    // There will no longer be a dialog selection box here, and large files will be opened in the pocket viewer.
    if (_shouldUseNativePdf) {
      return NativePdfViewer(
        filePath: widget.filePath,
        onOpenExternal: _openExternal,
      );
    }
    return Container(
      color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
      child: SfPdfViewer.file(
        File(widget.filePath),
        key: ValueKey(_pdfViewerVersion),
        canShowScrollHead: true,
        canShowScrollStatus: true,
        canShowPaginationDialog: true,
        pageLayoutMode: _pdfLayoutMode,
        scrollDirection: _pdfScrollDirection,
        enableTextSelection: _pdfEnableTextSelection,
      ),
    );
  }

  Widget _buildWordViewer(ThemeData theme, bool isDark) {
    if (_textContent.isEmpty) return _buildDocumentPreview(theme, isDark);

    return Container(
      color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
      child: SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(32),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E1E2E) : Colors.white,
            borderRadius: BorderRadius.circular(12),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.4 : 0.08),
                blurRadius: 16,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: SelectableText(
            _textContent,
            style: TextStyle(
              fontSize: 15,
              height: 1.8,
              color: isDark ? Colors.white : const Color(0xFF2B2B36),
            ),
        ),
      ),
    ),
  );
}

  Widget _buildExcelViewer(ThemeData theme, bool isDark) {
    if (_excelSheets.isEmpty) return _buildDocumentPreview(theme, isDark);

    final rows = _excelSheets[_selectedSheet] ?? [];
    // The number of columns is calculated based on the widest row of the sheet, and the horizontal scrolling width can be predetermined.
    final columnCount = rows.fold<int>(
      0,
      (maxCols, row) => row.length > maxCols ? row.length : maxCols,
    );
    final tableWidth = columnCount * kDocSheetColumnWidth;

    return Column(
      children: [
        if (_excelSheets.length > 1)
          Container(
            height: 50,
            color: theme.colorScheme.surface,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: _excelSheets.keys.length,
              itemBuilder: (context, index) {
                final sheetName = _excelSheets.keys.elementAt(index);
                final isSelected = sheetName == _selectedSheet;
                return InkWell(
                  onTap: () => setState(() => _selectedSheet = sheetName),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          color: isSelected ? Colors.green : Colors.transparent,
                          width: 3,
                        ),
                      ),
                    ),
                    child: Text(
                      sheetName,
                      style: TextStyle(
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                        color: isSelected ? Colors.green : theme.colorScheme.onSurface.withValues(alpha: 0.7),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        Expanded(
          child: rows.isEmpty
              ? Center(child: Text(L10n.of(context).empty_table))
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: SizedBox(
                    width: tableWidth,
                    child: ListView.builder(
                      physics: const BouncingScrollPhysics(),
                      // Virtualization: only build visible rows, cacheExtent preloads next screen (issue #78).
                      // No more truncation to 100 lines - all parsed lines are scrollable.
                      itemCount: rows.length,
                      itemExtent: kDocSheetRowHeight,
                      scrollCacheExtent: const ScrollCacheExtent.viewport(1.0),
                      itemBuilder: (context, rowIndex) {
                        final row = rows[rowIndex];
                        final isHeader = rowIndex == 0;
                        final isEven = rowIndex.isEven;
                        return Container(
                          decoration: BoxDecoration(
                            color: isHeader
                                ? Colors.green.withValues(alpha: 0.15)
                                : (isEven
                                    ? theme.colorScheme.surface.withValues(alpha: 0.5)
                                    : Colors.transparent),
                            border: Border(
                              bottom: BorderSide(
                                color: theme.colorScheme.onSurface
                                    .withValues(alpha: 0.2),
                                width: 1,
                              ),
                            ),
                          ),
                          child: Row(
                            children: [
                              for (final cell in row)
                                Tooltip(
                                  message: cell,
                                  child: SizedBox(
                                    width: kDocSheetColumnWidth,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 6,
                                      ),
                                      child: Text(
                                        cell,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontWeight: isHeader
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildPptViewer(ThemeData theme, bool isDark) {
    if (_pptSlides.isEmpty) return _buildDocumentPreview(theme, isDark);

    return Container(
      color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
      child: ListView.builder(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.all(24),
        itemCount: _pptSlides.length,
        itemBuilder: (context, index) {
          final slideText = _pptSlides[index];
          return Container(
            margin: const EdgeInsets.only(bottom: 24),
            padding: const EdgeInsets.all(32),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF1E1E2E) : Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.orangeAccent.withValues(alpha: 0.3), width: 2),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.4 : 0.08),
                  blurRadius: 16,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Slide ${index + 1}',
                      style: const TextStyle(
                        color: Colors.orangeAccent,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1.5,
                        fontSize: 12,
                      ),
                    ),
                    const Icon(Broken.presention_chart, color: Colors.orangeAccent, size: 20),
                  ],
                ),
                const Divider(height: 24),
                SelectableText(
                  slideText,
                  style: TextStyle(
                    fontSize: 16,
                    height: 1.6,
                    color: isDark ? Colors.white : const Color(0xFF2B2B36),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildTextViewer(ThemeData theme, bool isDark) {
    final textStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: 13,
      color: isDark ? Colors.white70 : Colors.black87,
      height: 1.6,
    );
    final lineNumberStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: 13,
      color: isDark ? Colors.white38 : Colors.black38,
      height: 1.6,
    );

    if (_isEditing) {
      Widget textField = TextField(
        controller: _textController,
        focusNode: _textFieldFocusNode,
        maxLines: null,
        expands: true,
        textAlignVertical: TextAlignVertical.top,
        style: textStyle.copyWith(height: null),
        strutStyle: StrutStyle(height: 1.6, fontFamily: 'monospace', fontSize: 13),
        decoration: InputDecoration(
          border: InputBorder.none,
          filled: true,
          fillColor: isDark ? const Color(0xFF121220) : Colors.white,
          contentPadding: const EdgeInsets.all(16),
        ),
        );

      // Automatic line wrapping: wrap with horizontal scrolling when not wrapping
      if (!_wordWrap) {
        textField = SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: double.infinity),
            child: IntrinsicHeight(child: textField),
          ),
        );
      }

      // Line number
      if (_showLineNumbers) {
        final lineCount = '\n'.allMatches(_textController.text).length + 1;
        final lineNumberWidth = lineCount.toString().length * 10.0 + 24;

        return Container(
          color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              SizedBox(
                width: lineNumberWidth,
                child: ListView.builder(
                  itemCount: lineCount,
                  physics: const NeverScrollableScrollPhysics(),
                  padding: const EdgeInsets.only(top: 16, right: 8),
                  itemBuilder: (context, index) {
                    return Text(
                      '${index + 1}',
                      style: lineNumberStyle,
                      textAlign: TextAlign.right,
                    );
                  },
                ),
              ),
              Expanded(child: textField),
            ],
          ),
        );
      }

      return Container(
        color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
        padding: const EdgeInsets.all(12),
        child: textField,
      );
    }

    // read-only mode
    final textContent = _textController.text.isEmpty ? L10n.of(context).msgace80573 : _textController.text;

    Widget textWidget = SelectableText(
      textContent,
      style: textStyle,
      );

    // Automatic line wrapping in read-only mode
    if (!_wordWrap) {
      textWidget = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: double.infinity),
          child: IntrinsicWidth(child: textWidget),
        ),
      );
    }

    // Read-only mode line number
    if (_showLineNumbers) {
      final lineCount = '\n'.allMatches(textContent).length + 1;
      final lineNumberWidth = lineCount.toString().length * 10.0 + 24;

      return Container(
        color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: lineNumberWidth,
                child: Column(
                  children: List.generate(lineCount, (index) {
                    return Text(
                      '${index + 1}',
                      style: lineNumberStyle,
                      textAlign: TextAlign.right,
                    );
                  }),
                ),
              ),
              Expanded(child: textWidget),
            ],
          ),
        ),
      );
    }

    return Container(
      color: isDark ? const Color(0xFF0D0D1A) : const Color(0xFFF9F9FF),
      child: SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.all(16),
        child: textWidget,
      ),
    );
  }

  Widget _buildDocumentPreview(ThemeData theme, bool isDark) {
    final fileColor = _fileColor;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 120,
            height: 140,
            decoration: BoxDecoration(
              color: fileColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                  color: fileColor.withValues(alpha: 0.3), width: 1.5),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(_fileIcon, color: fileColor, size: 48),
                const SizedBox(height: 12),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  decoration: BoxDecoration(
                    color: fileColor,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _ext.toUpperCase().replaceAll('.', ''),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 1,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 28),
          Text(
            _fileName,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 16,
            ),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          FutureBuilder<FileStat>(
            future: FileStat.stat(widget.filePath),
            builder: (context, snap) {
              if (snap.hasData) {
                final size = snap.data!.size;
                final sizeStr = size < 1024
                    ? '$size B'
                    : size < 1024 * 1024
                        ? '${(size / 1024).toStringAsFixed(1)} KB'
                        : '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
                return Text(
                  sizeStr,
                  style: TextStyle(
                    color:
                        theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    fontSize: 13,
                  ),
                );
              }
              return const SizedBox();
            },
          ),
          const SizedBox(height: 40),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              icon: const Icon(Icons.open_in_new_rounded),
              label: Text(L10n.of(context).msg030f48bd),
              style: FilledButton.styleFrom(
                backgroundColor: fileColor,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: _openExternal,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              icon: Icon(Icons.share, color: fileColor),
              label: Text(L10n.of(context).ui_share, style: TextStyle(color: fileColor)),
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: fileColor.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(L10n.of(context).msgfd96af00)),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
