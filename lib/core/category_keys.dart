/// Legacy Chinese category identifiers persisted by earlier builds.
///
/// They are kept only for preference migration. New data uses the English names.
const Map<String, String> legacyCategoryNames = {
  '\u56fe\u7247': 'Images',
  '\u89c6\u9891': 'Videos',
  '\u97f3\u9891': 'Audio',
  '\u6587\u6863': 'Documents',
  '\u538b\u7f29\u5305': 'Archives',
  '\u4e0b\u8f7d': 'Download',
  '\u5b89\u88c5\u5305': 'APKs',
  '\u622a\u56fe': 'Screenshots',
  '\u7cfb\u7edf': 'System',
  '\u5b58\u50a8': 'Storage',
  '\u7a7a\u95f4': 'Space',
  '\u5de5\u5177\u7bb1': 'Toolbox',
  '\u5907\u4efd/\u6062\u590d': 'Backup/Restore',
  '\u5e94\u7528': 'Apps',
  '\u6700\u8fd1': 'Recent',
  '\u56de\u6536\u7ad9': 'Recycle Bin',
  '\u8bbe\u7f6e': 'Settings',
  '\u7f51\u7edc': 'Network',
  'FTP\u5171\u4eab': 'FTP Share',
  'Web\u5171\u4eab': 'Web Share',
  '\u5feb\u4f20': 'Quick Transfer',
  '\u4fdd\u9669\u7bb1': 'Vault',
};

String migrateCategoryName(String value) => legacyCategoryNames[value] ?? value;

Map<String, T> migrateCategoryKeyedMap<T>(Map<String, T> input) {
  final out = <String, T>{};
  input.forEach((key, value) {
    out[migrateCategoryName(key)] = value;
  });
  return out;
}
