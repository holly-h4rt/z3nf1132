import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'lyric_parser.dart';
import 'preferences_service.dart';

/// Lyrics source identifier (search results/download actions are dispatched to the corresponding
/// implementation according to this).
enum LyricSourceId { qq, kugou, lrclib }

/// User-configurable "lyrics search source" (prefs key `lyric_search_source`).
///
/// [auto] is the default: QQ / Kugou / LRCLIB **Three sources concurrent** search, the results are
/// merged into the same list (word by word priority, the rest are arranged in a fixed order of
/// sources, see [LyricSearchService.searchAll]); Any single source has coverage gaps, and
/// concurrent merging can only search all at once. When a specific source is selected, only that
/// source will be searched, and other sources will not be rolled back. Only save the name string to
/// PreferencesService to avoid reverse dependence.
enum LyricSearchSource { auto, qq, kugou, lrclib }

/// Restored by persistent string; unknown values (including remnants of old versions) and users
/// that have never been set fall back to [LyricSearchSource.auto].
LyricSearchSource lyricSearchSourceFromName(String? name) {
  for (final s in LyricSearchSource.values) {
    if (s.name == name) return s;
  }
  return LyricSearchSource.auto;
}

/// Search results for a single lyric source.
class LyricSearchResult {
  /// Song identification in the source: QQ = songmid; Kugou = FileHash; LRCLIB = track id.
  final String songId;

  /// The source from which this result came (dispatched when downloading).
  final LyricSourceId source;

  final String title;
  final String singer;
  final String? albumName;
  final int? duration; // Second

  /// Whether the lyrics are verbatim ("verbatim" logo in the results list).
  ///
  /// Kugou source is true (KRC generally has a verbatim timeline, and the bottom line is
  /// automatically identified according to the content after downloading); QQ source is always
  /// false (qrc is 3DES ciphertext, has no decryption dependency, and only produces ordinary LRC);
  /// LRCLIB source is determined by hasWordSync / syncedLyrics content.
  final bool enhanced;

  /// The lyrics text that has been returned incidentally during the search phase (LRCLIB feature:
  /// syncedLyrics is included in the search). Other sources are null and will be requested
  /// separately when downloading.
  final String? preloadedLrc;

  LyricSearchResult({
    required this.songId,
    required this.source,
    required this.title,
    required this.singer,
    this.albumName,
    this.duration,
    this.enhanced = false,
    this.preloadedLrc,
  });
}

/// Lyrics download results
class LyricDownloadResult {
  /// Enhance verbatim LRC (preferred), or null if none
  final String? enhancedLrc;
  /// Normal progressive LRC
  final String? plainLrc;

  LyricDownloadResult({this.enhancedLrc, this.plainLrc});

  /// Returns the best available lyric content (prioritizing enhancement LRC)
  String? get best => enhancedLrc ?? plainLrc;

  /// Whether it is enhanced LRC
  bool get hasEnhanced => enhancedLrc != null && enhancedLrc!.trim().isNotEmpty;
}

/// Multi-source lyrics search and download service
///
/// Three public sources, pure Flutter side HTTP request (dart:io HttpClient), no third-party backend:
/// - QQ Music (c.y.qq.com): search + fcg_query_lyric_new.fcg download, only ordinary LRC
/// (The qrc verbatim field is 3DES ciphertext, the project has no pointycastle/encrypt dependency and is not decrypted).
/// - Kugou (songsearch.kugou.com search + lyrics.kugou.com download): KRC verbatim lyrics,
/// Decrypt it into a public zero-dependency algorithm (XOR + zlib inflate) and transfer it to the A2 enhanced format of this project.
/// - LRCLIB (lrclib.net/api/search): No authentication, stable, ordinary sentence-by-sentence LRC.
///
/// Search source (PreferencesService.lyric_search_source): auto = concurrent search of three
/// sources, combined display of results; specified source = search only this source (no fallback,
/// see [searchAll]).
class LyricSearchService {
  LyricSearchService._();

  // --- QQ Music API endpoint ---
  static const String _searchUrl =
      'https://c.y.qq.com/soso/fcgi-bin/client_search_cp';
  static const String _lyricUrl =
      'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg';
  static const String _musicuUrl =
      'https://u.y.qq.com/cgi-bin/musicu.fcg';

  // --- Kugou API endpoint ---
  // Search using songsearch.kugou.com (actually reachable; old mobilecdn/mobileservices domain name
  // The certificate is broken / DNS is invalid); the lyrics use the lyrics.kugou.com old interface (krcs.kugou.com
  // The actual test has been 400 Bad Request).
  static const String _kugouSearchUrl =
      'https://songsearch.kugou.com/song_search_v2';
  static const String _kugouLyricSearchUrl =
      'https://lyrics.kugou.com/search';
  static const String _kugouLyricDownloadUrl =
      'https://lyrics.kugou.com/download';

  // --- LRCLIB API endpoint ---
  static const String _lrclibSearchUrl = 'https://lrclib.net/api/search';

  // --- KRC Decryption key (public algorithm, see _decryptKrc) ---
  static const List<int> _krcXorKey = [
    0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47, // "@Gaw^2tGQ"
    0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69, // "61-\xce\xd2ni"
  ];

  // --- Common parameters (refer to qq-music-api config.ts) ---
  static const int _gTk = 1124214810;
  static const String _loginUin = '0';
  static const String _platform = 'yqq.json';

  static Map<String, String> _commonParams() => {
        'g_tk': '$_gTk',
        'loginUin': _loginUin,
        'hostUin': '0',
        'inCharset': 'utf8',
        'outCharset': 'utf-8',
        'notice': '0',
        'platform': _platform,
        'needNewCode': '0',
      };

  // --- HTTP Client ---
  static HttpClient? _client;
  static HttpClient get _httpClient {
    _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 15);
    return _client!;
  }

  /// Send GET request (Referer can be specified)
  static Future<String?> _get(
    String url, {
    String referer = 'https://y.qq.com',
  }) async {
    try {
      final uri = Uri.parse(url);
      final req = await _httpClient.getUrl(uri);
      req.headers.set('Referer', referer);
      req.headers.set('User-Agent',
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36');
      req.headers.set('Accept', 'application/json');
      // Partial interface verification Host
      if (uri.host.isNotEmpty) {
        req.headers.set('Host', uri.host);
      }

      final resp = await req.close().timeout(
        const Duration(seconds: 10),
      );

      if (resp.statusCode != 200) {
        debugPrint('[LyricSearch] HTTP ${resp.statusCode} for $url');
        return null;
      }

      return await resp.transform(utf8.decoder).join();
    } catch (e) {
      debugPrint('[LyricSearch] GET error: $e');
      return null;
    }
  }

  /// Send POST JSON request
  static Future<String?> _postJson(
    String url,
    Map<String, dynamic> body, {
    String referer = 'https://y.qq.com',
    String origin = 'https://y.qq.com',
  }) async {
    try {
      final uri = Uri.parse(url);
      final req = await _httpClient.postUrl(uri);
      req.headers.set('Referer', referer);
      req.headers.set('Origin', origin);
      req.headers.set('Content-Type', 'application/json');
      req.headers.set('User-Agent',
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36');
      req.headers.set('Accept', 'application/json');
      if (uri.host.isNotEmpty) {
        req.headers.set('Host', uri.host);
      }

      final payload = utf8.encode(jsonEncode(body));
      req.contentLength = payload.length;
      req.add(payload);

      final resp = await req.close().timeout(
        const Duration(seconds: 10),
      );

      if (resp.statusCode != 200) {
        debugPrint('[LyricSearch] POST ${resp.statusCode} for $url');
        return null;
      }

      return await resp.transform(utf8.decoder).join();
    } catch (e) {
      debugPrint('[LyricSearch] POST error: $e');
      return null;
    }
  }

  /// Build query string with common parameters
  static String _buildQuery(Map<String, String> params) {
    return params.entries
        .map((e) =>
            '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
  }

  // ================================================================
  // Multi-source search (UI-oriented portal)
  // ================================================================

  /// The source set to be requested this time is given according to the search source settings:
  /// auto = all three sources (concurrent merge); specified source = only search this source.
  static List<LyricSourceId> _sourcesForQuery() {
    switch (
        lyricSearchSourceFromName(PreferencesService.getLyricSearchSource())) {
      case LyricSearchSource.qq:
        return const [LyricSourceId.qq];
      case LyricSearchSource.kugou:
        return const [LyricSourceId.kugou];
      case LyricSearchSource.lrclib:
        return const [LyricSourceId.lrclib];
      case LyricSearchSource.auto:
        return const [LyricSourceId.qq, LyricSourceId.kugou, LyricSourceId.lrclib];
    }
  }

  /// Multi-source aggregation search.
  ///
  /// - auto: QQ / Kugou / LRCLIB **Three sources concurrent** (each source still retains "song title + singer →
  /// Only song title" two-level query), the results are merged into **one list**: verbatim lyrics first, followed by source
  /// Arrange in a fixed order (QQ → Kugou → LRCLIB), and maintain the original ordering within the source. list item band
  /// The source field is used by the UI to label the source logo.
  /// - Specify a single source: only request this source, and the results will maintain the original order of this source.
  ///
  /// [triedSources] Record the sources actually requested this time, so that the UI will prompt
  /// "All lyrics sources are not found" when all failed (auto mode = prompt only when all three
  /// sources are empty).
  static Future<
      ({List<LyricSearchResult> results, List<LyricSourceId> triedSources})>
      searchAll({
    required String title,
    String artist = '',
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) {
      return (results: const <LyricSearchResult>[], triedSources: const <LyricSourceId>[]);
    }
    // Two-level query: first "song name singer", if empty, only the song name (singer name analysis does not reveal the details in time).
    final q1 =
        artist.trim().isEmpty ? cleanTitle : '$cleanTitle ${artist.trim()}';
    final q2 = q1 == cleanTitle ? '' : cleanTitle;

    final sources = _sourcesForQuery();

    // Single source: Maintain the original two-level query order, and the results maintain the original ordering of the source.
    if (sources.length == 1) {
      final src = sources.first;
      var list = await _searchOn(src, q1);
      if (list.isEmpty && q2.isNotEmpty) {
        list = await _searchOn(src, q2);
      }
      return (results: list, triedSources: sources);
    }

    // auto: three-source concurrency. The failed/empty results of each source do not block each other (_searchOn internal swallowed exception
    // Return an empty list), and then merge them after all are returned.
    final perSource = await Future.wait(
      sources.map((src) async {
        var list = await _searchOn(src, q1);
        if (list.isEmpty && q2.isNotEmpty) {
          list = await _searchOn(src, q2);
        }
        return list;
      }),
    );

    // Merge + stable sorting: word-by-word priority; the same level maintains "source fixed order + original order within source".
    // List.sort does not guarantee stability, and uses the original position order as a tiebreaker.
    final tagged = <({LyricSearchResult r, int order})>[];
    for (final list in perSource) {
      for (final r in list) {
        tagged.add((r: r, order: tagged.length));
      }
    }
    tagged.sort((a, b) {
      if (a.r.enhanced != b.r.enhanced) return a.r.enhanced ? -1 : 1;
      return a.order.compareTo(b.order);
    });

    final merged = [for (final t in tagged) t.r];
    debugPrint('[LyricSearch] merged ${merged.length} results from '
        '$sources (enhanced=${merged.where((r) => r.enhanced).length})');
    return (results: merged, triedSources: sources);
  }

  /// Single source search dispatch
  static Future<List<LyricSearchResult>> _searchOn(
      LyricSourceId src, String query) async {
    switch (src) {
      case LyricSourceId.qq:
        return _searchQq(query);
      case LyricSourceId.kugou:
        return _searchKugou(query);
      case LyricSourceId.lrclib:
        return _searchLrclib(query);
    }
  }

  // ================================================================
  // QQ music source: search
  // ================================================================

  /// QQ music search (type=1 song)
  static Future<List<LyricSearchResult>> _searchQq(String query) async {
    if (query.trim().isEmpty) return [];

    final params = <String, String>{
      ..._commonParams(),
      'format': 'json',
      'w': query,
      'n': '15',
      'p': '1',
      'type': '1', // song
      't': '0',
      'ct': '24',
      'qqmusic_ver': '1298',
      'remoteplace': 'txt.yqq.song',
      'aggr': '1',
      'cr': '1',
      'lossless': '0',
      'flag_qc': '0',
    };

    final url = '$_searchUrl?${_buildQuery(params)}';
    final body = await _get(url);
    if (body == null) return [];

    try {
      final data = jsonDecode(body) as Map<String, dynamic>;
      final songList = data['data']?['song']?['list'];

      if (songList == null || songList is! List) return [];

      final results = <LyricSearchResult>[];
      for (final item in songList) {
        if (item is! Map<String, dynamic>) continue;

        final songmid = item['songmid'] as String?;
        final title = item['songname'] as String? ?? '';
        final singer = item['singer'] is List
            ? (item['singer'] as List)
                .map((s) => (s['name'] ?? '').toString())
                .join(' / ')
            : (item['singer']?['name'] ?? '').toString();
        final albumName = item['albumname'] as String?;
        final duration = item['interval'] as int?;

        if (songmid != null && songmid.isNotEmpty && title.isNotEmpty) {
          results.add(LyricSearchResult(
            songId: songmid,
            source: LyricSourceId.qq,
            title: title,
            singer: singer,
            albumName: albumName,
            duration: duration,
            // qrc is 3DES ciphertext (no decryption dependency), the QQ source only outputs ordinary LRC
            enhanced: false,
          ));
        }
      }

      return results;
    } catch (e) {
      debugPrint('[LyricSearch] parse qq search error: $e');
      return [];
    }
  }

  // ================================================================
  // Kugou Source: Search + KRC Download/Decrypt → A2 Enhanced LRC
  // ================================================================

  /// Kugou search (song_search_v2). SongName/SingerName may have <em> highlighting tags, which
  /// should be stripped off. Kugou lyrics library generally has KRC word-for-word lyrics, and the
  /// results are marked enhanced=true (after downloading, they will still be automatically
  /// recognized according to the content, and some pure word-for-word entries will naturally
  /// degenerate into ordinary LRC).
  static Future<List<LyricSearchResult>> _searchKugou(String query) async {
    if (query.trim().isEmpty) return [];

    final url =
        '$_kugouSearchUrl?format=json&keyword=${Uri.encodeQueryComponent(query)}&page=1&pagesize=15';
    final body = await _get(url, referer: 'https://www.kugou.com/');
    if (body == null) return [];

    try {
      final data = jsonDecode(body) as Map<String, dynamic>;
      final lists = data['data']?['lists'];
      if (lists == null || lists is! List) return [];

      final results = <LyricSearchResult>[];
      for (final item in lists) {
        if (item is! Map<String, dynamic>) continue;

        final hash = (item['FileHash'] ?? item['fileHash'])?.toString();
        final title = _stripKugouEm(item['SongName'] ?? item['songname']);
        final singer =
            _stripKugouEm(item['SingerName'] ?? item['singername'] ?? '');
        final albumName = _stripKugouEm(item['AlbumName'] ?? item['albumname']);
        final duration = (item['Duration'] ?? item['duration']) is int
            ? item['Duration'] as int
            : int.tryParse('${item['Duration'] ?? ''}');

        if (hash != null && hash.isNotEmpty && title.isNotEmpty) {
          results.add(LyricSearchResult(
            songId: hash,
            source: LyricSourceId.kugou,
            title: title,
            singer: singer,
            albumName: albumName.isEmpty ? null : albumName,
            duration: duration,
            enhanced: true,
          ));
        }
      }

      return results;
    } catch (e) {
      debugPrint('[LyricSearch] parse kugou search error: $e');
      return [];
    }
  }

  /// Strip the <em> highlight tag from Kugou search results and clean up the white space
  static String _stripKugouEm(dynamic field) {
    final s = field?.toString() ?? '';
    return s
        .replaceAll(RegExp(r'</?em>'), '')
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .trim();
  }

  /// Kugou lyrics download: hash → lyrics.kugou.com two-step encryption KRC → decrypt → transfer to
  /// A2.
  static Future<LyricDownloadResult?> _fetchKugouLyric(
      LyricSearchResult song) async {
    if (song.songId.isEmpty) return null;

    // Step 1: Use hash to find candidates in Kugou Lyrics Library (duration uses milliseconds to participate in matching).
    final durMs = (song.duration ?? 0) * 1000;
    final searchUrl =
        '$_kugouLyricSearchUrl?ver=2049&man=yes&client=pc&keyword=%20&duration=$durMs&hash=${Uri.encodeQueryComponent(song.songId)}';
    final searchBody = await _get(searchUrl, referer: 'https://www.kugou.com/');
    if (searchBody == null) return null;

    String? id;
    String? accessKey;
    try {
      final data = jsonDecode(searchBody) as Map<String, dynamic>;
      final candidates = data['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        debugPrint('[LyricSearch] kugou no lyric candidate for ${song.songId}');
        return null;
      }
      // The candidate with krctype==1 (KRC verbatim) is chosen first, otherwise the first one is chosen.
      Map<String, dynamic>? pick;
      for (final c in candidates) {
        if (c is! Map<String, dynamic>) continue;
        if ('${c['krctype']}' == '1') {
          pick = c;
          break;
        }
        pick ??= c;
      }
      id = pick?['id']?.toString();
      accessKey = pick?['accesskey']?.toString();
    } catch (e) {
      debugPrint('[LyricSearch] parse kugou lyric search error: $e');
      return null;
    }
    if (id == null || id.isEmpty || accessKey == null || accessKey.isEmpty) {
      return null;
    }

    // Step 2: Use id + accesskey to encrypt KRC (base64).
    final dlUrl =
        '$_kugouLyricDownloadUrl?ver=1&client=pc&id=${Uri.encodeQueryComponent(id)}&accesskey=${Uri.encodeQueryComponent(accessKey)}&fmt=krc&charset=utf8';
    final dlBody = await _get(dlUrl, referer: 'https://www.kugou.com/');
    if (dlBody == null) return null;

    String? base64Content;
    try {
      final data = jsonDecode(dlBody) as Map<String, dynamic>;
      if ('${data['status']}' != '200') {
        debugPrint('[LyricSearch] kugou download status=${data['status']}');
        return null;
      }
      base64Content = data['content']?.toString();
    } catch (e) {
      debugPrint('[LyricSearch] parse kugou download error: $e');
      return null;
    }
    if (base64Content == null || base64Content.isEmpty) return null;

    final krcText = _decryptKrc(base64Content);
    if (krcText == null) return null;

    return _krcToDownloadResult(krcText);
  }

  /// KRC Decryption (public zero-dependency algorithm, refer to LDDC KuGouDecrypt):
  /// 1. base64 decoding → the first 4 bytes are the "krc1" magic number (plain text);
  /// 2. Cipher text starting from byte 4 byte by byte and 16-byte key rolling XOR (i % key.length);
  /// 3. zlib inflate (comes with dart:convert) gets UTF-8 KRC text.
  /// KRC The text contains verbatim [line header + word tag], which will be fed directly to LyricParser after being converted to A2.
  static String? _decryptKrc(String base64Content) {
    try {
      final normalized = base64Content
          .replaceAll('\n', '')
          .replaceAll('\r', '')
          .replaceAll('-', '+')
          .replaceAll('_', '/');
      final raw = base64.decode(normalized);
      // Compatible with responses with/without the "krc1" magic number (lyrics.kugou.com is measured with the magic number).
      var start = 0;
      if (raw.length > 4 &&
          raw[0] == 0x6B &&
          raw[1] == 0x72 &&
          raw[2] == 0x63 &&
          raw[3] == 0x31) {
        start = 4; // "krc1"
      }
      if (raw.length <= start) return null;

      final plain = List<int>.generate(raw.length - start, (i) {
        return raw[start + i] ^ _krcXorKey[i % _krcXorKey.length];
      });
      return utf8.decode(zlib.decode(plain), allowMalformed: true);
    } catch (e) {
      debugPrint('[LyricSearch] krc decrypt error: $e');
      return null;
    }
  }

  // --- KRC → A2 enhanced LRC conversion ---

  /// KRC Line header: [line start ms, line duration ms]
  static final RegExp _krcLineHead = RegExp(r'^\s*\[(\d+),\d+\]');

  /// KRC Word tag: <word start ms (relative to line start), word duration ms, 0> word text
  static final RegExp _krcWordTag = RegExp(r'<(\d+),\d+,\d+>([^<]*)');

  /// Convert the decrypted KRC text to the A2 enhanced format (`[mm:ss.xx]<mm:ss.xx>word`) of this
  /// project.
  ///
  /// - KRC The word timestamp is milliseconds relative to the beginning of the line. After converting to absolute time, it is taken as a hundredth of a second;
  /// - Lines with [language:...] and metadata lines are skipped;
  /// - Translated/transliterated lines (plain text lines without word tags) are duplicated at the same timestamp as the original lines:
  /// As long as there are word-level lines, all plain text lines are discarded; only the entire line without word-level is output as sentence by sentence LRC.
  static LyricDownloadResult _krcToDownloadResult(String krcText) {
    final enhancedBuf = StringBuffer();
    final plainBuf = StringBuffer();
    var enhancedLines = 0;
    var plainLines = 0;
    var hasWordLines = false;
    final plainTextLines = <String>[]; // (start, text)

    for (final rawLine in krcText.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      // Metadata rows ([id:][ar:][ti:][offset:][language:...], etc.)
      if (RegExp(r'^\[[^,\]]*\]').hasMatch(line)) continue;

      final head = _krcLineHead.firstMatch(line);
      if (head == null) continue;
      final startMs = int.tryParse(head.group(1)!) ?? 0;
      final rest = line.substring(head.end);

      // Collect word tags
      final words = <({int relMs, String text})>[];
      for (final m in _krcWordTag.allMatches(rest)) {
        final relMs = int.tryParse(m.group(1)!) ?? 0;
        final text = _sanitizeKrcWord(m.group(2) ?? '');
        if (text.isEmpty) continue;
        words.add((relMs: relMs, text: text));
      }

      if (words.isNotEmpty) {
        hasWordLines = true;
        enhancedBuf.write('[${_formatTimestamp(startMs)}]');
        for (final w in words) {
          enhancedBuf
              .write('<${_formatTimestamp(startMs + w.relMs)}>${w.text}');
        }
        enhancedBuf.writeln();
        enhancedLines++;
      } else {
        // Wordless tag: plain text line (may be a translation line, or the whole song may be sentence by sentence KRC)
        final plain = _sanitizeKrcWord(rest).trim();
        if (plain.isNotEmpty) {
          plainTextLines.add(plain);
          plainBuf.writeln('[${_formatTimestamp(startMs)}]$plain');
          plainLines++;
        }
      }
    }

    // There are word-level lines → Output enhancement LRC (discard translated lines); otherwise degenerate to normal sentence-by-sentence LRC.
    if (hasWordLines && enhancedLines > 0) {
      return LyricDownloadResult(enhancedLrc: enhancedBuf.toString());
    }
    if (plainLines > 0) {
      return LyricDownloadResult(plainLrc: plainBuf.toString());
    }
    // Theoretically it is not reachable (the decrypted content has been confirmed before calling), and it will return null and take the failure path.
    return LyricDownloadResult();
  }

  /// Word text cleaning: strip out timestamp/tag characters that might break the LRC structure
  static String _sanitizeKrcWord(String s) {
    return s.replaceAll(RegExp(r'[\[\]<>]'), '');
  }

  /// milliseconds → mm:ss.xx (hundredths of seconds, rounded)
  static String _formatTimestamp(int ms) {
    var v = ms < 0 ? 0 : ms;
    final cs = (v / 10).round(); // Hundreds of seconds
    final minutes = cs ~/ 6000;
    final remain = cs % 6000;
    final seconds = remain ~/ 100;
    final hundredths = remain % 100;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(minutes)}:${two(seconds)}.${two(hundredths)}';
  }

  // ================================================================
  // LRCLIB Source: Search (Search returns lyrics text)
  // ================================================================

  /// LRCLIB Search (no authentication). Only entries with non-empty syncedLyrics are collected
  /// (plain text lyrics have no timeline and will be blank lines after parsing, which is useless
  /// for this player).
  static Future<List<LyricSearchResult>> _searchLrclib(String query) async {
    if (query.trim().isEmpty) return [];

    final url = '$_lrclibSearchUrl?q=${Uri.encodeQueryComponent(query)}';
    final body = await _get(url, referer: 'https://lrclib.net/');
    if (body == null) return [];

    try {
      final list = jsonDecode(body);
      if (list is! List) return [];

      final results = <LyricSearchResult>[];
      for (final item in list) {
        if (item is! Map<String, dynamic>) continue;
        if (item['instrumental'] == true) continue;
        if (results.length >= 15) break;

        final synced = item['syncedLyrics']?.toString();
        if (synced == null || synced.trim().isEmpty) continue;

        final trackName = (item['trackName'] ?? '').toString();
        if (trackName.isEmpty) continue;

        // hasWordSync (word-level synchronization tag) or there are <> tags in the content are counted verbatim.
        final hasWord = item['hasWordSync'] == true ||
            RegExp(r'<\d{1,3}:\d{1,2}').hasMatch(synced);

        results.add(LyricSearchResult(
          songId: '${item['id'] ?? ''}',
          source: LyricSourceId.lrclib,
          title: trackName,
          singer: (item['artistName'] ?? '').toString(),
          albumName: (item['albumName'] ?? '').toString(),
          duration: (item['duration'] is num)
              ? (item['duration'] as num).round()
              : null,
          enhanced: hasWord,
          preloadedLrc: synced,
        ));
      }

      return results;
    } catch (e) {
      debugPrint('[LyricSearch] parse lrclib search error: $e');
      return [];
    }
  }

  // ================================================================
  // QQ music source: lyrics download (main interface + backup interface)
  // ================================================================

  /// Determine whether the response is a negative business code (-1310, -1900, etc., indicating
  /// access is denied)
  static bool _hasNegativeBizCode(Map<String, dynamic> data) {
    for (final key in ['retcode', 'code', 'subcode']) {
      final val = num.tryParse(data[key]?.toString() ?? '');
      if (val != null && val < 0) return true;
    }
    return false;
  }

  /// Main interface: c.y.qq.com/lyric/... (traditional lyrics interface)
  static Future<LyricDownloadResult?> _fetchLyricPrimary(
      String songmid) async {
    if (songmid.isEmpty) return null;

    final params = <String, String>{
      ..._commonParams(),
      'songmid': songmid,
      'format': 'json',
      'pcachetime': DateTime.now().millisecondsSinceEpoch.toString(),
    };

    final url = '$_lyricUrl?${_buildQuery(params)}';
    final body = await _get(url, referer: 'https://y.qq.com/portal/player.html');
    if (body == null) return null;

    try {
      final data = jsonDecode(body) as Map<String, dynamic>;

      // A negative business code indicates interface rejection.
      if (_hasNegativeBizCode(data)) {
        debugPrint('[LyricSearch] Primary lyric returned negative code for $songmid, trying fallback...');
        return null; // trigger backup interface
      }

      final plainLrc = _decodeLyric(data['lyric']);
      if (plainLrc == null) return null;

      // ⚠️ Do not read the qrc field: qrc is 3DES encrypted ciphertext, and the project does not have pointycastle/encrypt
      // The dependency cannot be decrypted - previously the ciphertext was returned as enhancedLrc. Once the interface delivers this field, it will
      // Save the gibberish as lyrics. QQ source only produces ordinary LRC, verbatim provided by Kugou KRC source.
      return LyricDownloadResult(plainLrc: plainLrc);
    } catch (e) {
      debugPrint('[LyricSearch] parse primary lyric error: $e');
      return null;
    }
  }

  /// Alternate interface: u.y.qq.com/cgi-bin/musicu.fcg (new version of lyrics interface)
  static Future<LyricDownloadResult?> _fetchLyricMusicu(
      String songmid) async {
    if (songmid.isEmpty) return null;

    final body = {
      'req_0': {
        'module': 'music.musichallSong.PlayLyricInfo',
        'method': 'GetPlayLyricInfo',
        'param': {
          'songMID': songmid,
          'songID': 0,
          'trans_t': 0,
          'roma_t': 0,
          'qrc_t': 0, // No additional request for qrc (ciphertext cannot be decrypted)
          'crypt': 1,
          'lrc_t': 0,
          'interval': 0,
        },
      },
      'loginUin': _loginUin,
      'comm': {
        'uin': _loginUin,
        'format': 'json',
        'ct': 24,
        'cv': 0,
      },
    };

    final resp = await _postJson(
      _musicuUrl,
      body,
      referer: 'https://y.qq.com/portal/player.html',
    );

    if (resp == null) return null;

    try {
      final data = jsonDecode(resp) as Map<String, dynamic>;
      final lyricData =
          data['req_0']?['data'] as Map<String, dynamic>? ??
          data['PlayLyricInfo']?['data'] as Map<String, dynamic>?;

      if (lyricData == null) return null;

      final plainLrc = _decodeLyric(lyricData['lyric']);
      if (plainLrc == null) return null;

      // Same as the main interface: qrc ciphertext is not decrypted, only ordinary LRC is output.
      return LyricDownloadResult(plainLrc: plainLrc);
    } catch (e) {
      debugPrint('[LyricSearch] parse musicu lyric error: $e');
      return null;
    }
  }

  /// Get QQ lyrics based on songmid (priority to the main interface, failure to downgrade the
  /// backup interface).
  ///
  /// QQ source only returns ordinary line-by-line LRC (qrc verbatim field is 3DES ciphertext, no
  /// decryption dependency).
  static Future<LyricDownloadResult?> fetchLyric(String songmid) async {
    if (songmid.isEmpty) return null;

    // Try the main interface first
    final primary = await _fetchLyricPrimary(songmid);
    if (primary != null) return primary;

    // Downgrade to musicu alternative interface
    debugPrint('[LyricSearch] Falling back to musicu for $songmid');
    return _fetchLyricMusicu(songmid);
  }

  // ================================================================
  // Base64 / text decoding
  // ================================================================

  /// Decode QQ Music lyrics field (may be base64 encoded)
  static String? _decodeLyric(dynamic field) {
    if (field == null) return null;

    if (field is String) {
      if (field.isEmpty) return null;
      // May be base64 encoded
      try {
        final decoded = utf8.decode(const Base64Decoder().convert(field));
        if (decoded.trim().isNotEmpty) return decoded;
      } catch (_) {
        // Either base64 or plain text
        return field;
      }
    }

    if (field is Map<String, dynamic>) {
      final lyric = field['lyric'] as String?;
      if (lyric != null && lyric.isNotEmpty) return lyric;
    }

    return null;
  }

  // ================================================================
  // Download by result (source dispatch)
  // ================================================================

  /// Dispatch downloads by source of search results. Returns the lyrics content, or returns null on
  /// failure.
  static Future<LyricDownloadResult?> _downloadFrom(LyricSearchResult song) async {
    switch (song.source) {
      case LyricSourceId.qq:
        return fetchLyric(song.songId);
      case LyricSourceId.kugou:
        return _fetchKugouLyric(song);
      case LyricSourceId.lrclib:
        // LRCLIB The lyrics text has been included in the search stage and can be used directly; it is only enhanced if there are verbatim tags in the content.
        final lrc = song.preloadedLrc;
        if (lrc == null || lrc.trim().isEmpty) return null;
        final hasWord = RegExp(r'<\d{1,3}:\d{1,2}').hasMatch(lrc);
        return LyricDownloadResult(
          enhancedLrc: hasWord ? lrc : null,
          plainLrc: hasWord ? null : lrc,
        );
    }
  }

  // ================================================================
  // Search + Download — Your gateway to the UI
  // ================================================================

  // ================================================================
  // Lyrics on the market
  // ================================================================

  /// Candidates for lyrics storage directory: Priority is given to the same directory as the audio
  /// (visible to users, easy for self-management); when the same directory is not writable
  /// (restricted directory / read-only mount) or the path is not a local real path (remote
  /// streaming), return to the application private lyrics directory - otherwise "automatically
  /// download lyrics" will fail silently because it cannot be written, and the user will only see
  /// "no lyrics" but not know why.
  static Future<List<String>> _lyricSaveDirs(
    String audioPath,
    String? saveDir,
  ) async {
    final dirs = <String>[];
    if (saveDir != null && saveDir.isNotEmpty) dirs.add(saveDir);
    // Only the local absolute path can be said to be "in the same directory as the audio"; remote (remote:///http) is skipped.
    if (audioPath.startsWith('/')) dirs.add(p.dirname(audioPath));
    try {
      final support = await getApplicationSupportDirectory();
      dirs.add(p.join(support.path, 'lyrics'));
    } catch (_) {}
    return dirs;
  }

  /// Write the lyrics content to the first writable directory, parse and register the mapping.
  /// Returns null on all failures.
  static Future<({List<LyricLine> lyrics, String sourcePath})?> _writeLrcFile({
    required String content,
    required String baseName,
    required List<String> dirs,
    required String audioPath,
  }) async {
    if (baseName.isEmpty) return null;
    // The line breaks in lyrics from each source are different and should be processed uniformly.
    final fixed = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    for (final dir in dirs) {
      try {
        final target = Directory(dir);
        if (!target.existsSync()) target.createSync(recursive: true);
        final file = File(p.join(dir, '$baseName.lrc'));
        await file.writeAsString(fixed, flush: true);
        final lyrics = LyricParser.parse(fixed);
        if (lyrics.isEmpty) continue;
        // Save mapping
        await PreferencesService.saveLyricMapping(audioPath, file.path);
        return (lyrics: lyrics, sourcePath: file.path);
      } catch (e) {
        debugPrint('[LyricSearch] Save lyric to $dir failed: $e');
      }
    }
    return null;
  }

  /// Search multiple sources and automatically download the first available lyrics as a.lrc file.
  ///
  /// Returns the parsed lyrics and file path, or returns null on failure.
  static Future<({List<LyricLine> lyrics, String sourcePath})?> searchAndDownload({
    required String title,
    required String artist,
    required String audioPath,
    String? saveDir,
  }) async {
    if (kDebugMode) {
      debugPrint('[LyricSearch] Searching: $title - $artist');
    }

    // Clean query string
    String cleanQuery(String s) {
      // Remove bracket content (feat, live, remix, etc.)
      return s
          .replaceAll(RegExp(r'\([^)]*\)'), '')
          .replaceAll(RegExp(r'（[^）]*）'), '')
          .replaceAll(RegExp(r'\[[^\]]*\]'), '')
          .trim();
    }

    final multi = await searchAll(
      title: cleanQuery(title),
      artist: cleanQuery(artist),
    );
    final results = multi.results;

    if (results.isEmpty) {
      debugPrint('[LyricSearch] No results for: $title - $artist '
          '(tried: ${multi.triedSources})');
      return null;
    }

    // Try to download the lyrics of all results, giving priority to those with enhanced LRC
    LyricDownloadResult? bestResult;
    LyricSearchResult? bestSong;

    for (final song in results) {
      final lyricResult = await _downloadFrom(song);
      if (lyricResult == null) continue;

      if (lyricResult.hasEnhanced) {
        bestResult = lyricResult;
        bestSong = song;
        break; // Find the enhancement LRC and use it directly
      }

      // The next best thing: Normal LRC
      if (bestResult == null && lyricResult.plainLrc != null) {
        bestResult = lyricResult;
        bestSong = song;
      }
    }

    if (bestResult == null) {
      debugPrint('[LyricSearch] No usable lyric found');
      return null;
    }

    final lrcContent = bestResult.best;
    if (lrcContent == null) return null;

    // Save as a.lrc file (the same directory is preferred, if it cannot be written, it will return to the application's private lyrics directory)
    final saved = await _writeLrcFile(
      content: lrcContent,
      baseName: p.basenameWithoutExtension(audioPath),
      dirs: await _lyricSaveDirs(audioPath, saveDir),
      audioPath: audioPath,
    );
    if (saved == null) {
      debugPrint('[LyricSearch] Save file error: no writable lyric dir');
      return null;
    }

    debugPrint(
      '[LyricSearch] Downloaded: ${bestSong?.title ?? "?"} - ${bestResult.hasEnhanced ? "enhancedLRC" : "plainLRC"} (${saved.lyrics.length} lines, ${saved.lyrics.where((l) => l.hasWordTimestamps).length} word-by-word)',
    );

    return saved;
  }

  /// Download the lyrics of the specified song (called after the user manually selects it from the
  /// search results list).
  ///
  /// The download implementation is dispatched to the corresponding source according to the result
  /// source. Returns the parsed lyrics and path, or returns null on failure.
  static Future<({List<LyricLine> lyrics, String sourcePath})?> downloadForSong({
    required LyricSearchResult song,
    required String audioPath,
    String? saveDir,
  }) async {
    if (kDebugMode) {
      debugPrint('[LyricSearch] Downloading selected: ${song.title} - ${song.singer} (${song.songId}, source=${song.source.name})');
    }

    final lyricResult = await _downloadFrom(song);
    if (lyricResult == null) return null;

    final lrcContent = lyricResult.best;
    if (lrcContent == null) return null;

    final saved = await _writeLrcFile(
      content: lrcContent,
      baseName: p.basenameWithoutExtension(audioPath),
      dirs: await _lyricSaveDirs(audioPath, saveDir),
      audioPath: audioPath,
    );
    if (saved == null) {
      debugPrint('[LyricSearch] Save selected lyric error: no writable dir');
      return null;
    }

    debugPrint(
      '[LyricSearch] Saved selected lyric: ${song.title} (${saved.lyrics.length} lines)',
    );
    return saved;
  }
}
