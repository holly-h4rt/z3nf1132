import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// File name (single-segment name) legality problem type.
enum FileNameProblem {
  /// The name is empty or contains all whitespace characters.
  empty,

  /// The name contains path separators (/ or \).
  separator,

  /// The name is. or.. (path traversal segment).
  dotSegment,

  /// The name contains control characters (U+0000-U+001F / U+007F).
  controlChar,

  /// The name ends with. (which will be silently stripped under Windows/FAT semantics and easily
  /// confused with the extension).
  trailingDot,
}

/// Verify whether [name] is a valid single-segment file name: non-blank, no path separator (/ or
/// \), not. /.., no control characters, not ending with.
///
/// Background: Rename/batch rename/new had zero validation on user input. When '/' is added to the
/// name, `p.join(dirname, name)` will spell out the nested path (a.jpg → a.jpg/a.jpg), rename()
/// will fail because the parent directory does not exist, and then the fallback logic will actually
/// create the parent directory and copy it into it - the symptom is "automatically create a folder
/// with the same name, and the files are placed in the folder." Batch rename "find/replace"
/// injection is another source of entry.
///
/// If it is legal, it returns null; if it is illegal, it returns the specific reason (mapped to
/// localized text by the UI layer).
FileNameProblem? validateFileName(String name) {
  if (name.trim().isEmpty) return FileNameProblem.empty;
  if (name.contains('/') || name.contains('\\')) {
    return FileNameProblem.separator;
  }
  if (name == '.' || name == '..') return FileNameProblem.dotSegment;
  for (final unit in name.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) return FileNameProblem.controlChar;
  }
  if (name.endsWith('.')) return FileNameProblem.trailingDot;
  return null;
}

/// Clean [name] into a valid single-segment name ("automatic correction" scenarios such as batch
/// renaming): replace the path separator with '_', strip off control characters, remove leading and
/// trailing whitespace and trailing dots. Returns null if the clean result is empty (the caller
/// should discard the entry).
String? sanitizeFileName(String name) {
  var out = name.replaceAll('/', '_').replaceAll('\\', '_');
  out = out.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '');
  out = out.trim();
  while (out.endsWith('.')) {
    out = out.substring(0, out.length - 1).trim();
  }
  if (out.isEmpty) return null;
  return out;
}

/// Map [problem] to localized text (common to dialog warning/SnackBar).
String fileNameProblemText(L10n l10n, FileNameProblem problem) {
  switch (problem) {
    case FileNameProblem.empty:
      return l10n.msg_please_enter_name;
    case FileNameProblem.separator:
      return l10n.msg_name_invalid_separator;
    case FileNameProblem.dotSegment:
      return l10n.msg_name_invalid_dot;
    case FileNameProblem.controlChar:
    case FileNameProblem.trailingDot:
      return l10n.msg_name_invalid_chars;
  }
}
