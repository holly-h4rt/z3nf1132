import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'preferences_service.dart';

/// VirusTotal scan results.
class VirusTotalResult {
  final bool found; // is already in the VT database
  final int malicious; // Number of virus reporting engines
  final int suspicious; // Number of suspicious engines
  final int harmless; // Number of safe engines
  final int undetected; // Number of undetected engines
  final String? scanDate; // Last scan date
  final String sha256; // File SHA-256
  final String? permalink; // VT report link
  final String? error; // Error message (if any)

  const VirusTotalResult({
    required this.found,
    this.malicious = 0,
    this.suspicious = 0,
    this.harmless = 0,
    this.undetected = 0,
    this.scanDate,
    required this.sha256,
    this.permalink,
    this.error,
  });

  /// Security rating: true=safe, false=risky
  bool get isSafe => found && malicious == 0 && suspicious == 0;

  /// Total detection engines
  int get totalEngines => malicious + suspicious + harmless + undetected;

  /// Hazard level description
  String get riskLevel {
    if (!found) return 'Not found';
    if (malicious > 0) return 'Dangerous ($malicious engines flagged)';
    if (suspicious > 0) return 'Suspicious';
    return 'Safe';
  }
}

/// VirusTotal API v3 Service: APK Security Scan. Users need to provide their own API Key (free
/// version has a limit of 4 requests/minute).
class VirusTotalService {
  static const String _baseUrl = 'https://www.virustotal.com/api/v3';

  /// Get the API Key saved by the user.
  static String? getApiKey() {
    return PreferencesService.getVirusTotalApiKey();
  }

  /// Save the user's API Key.
  static Future<void> saveApiKey(String key) async {
    await PreferencesService.saveVirusTotalApiKey(key);
  }

  /// Computes the SHA-256 hash of the file.
  static Future<String> computeSha256(String filePath) async {
    final file = File(filePath);
    final bytes = await file.readAsBytes();
    return sha256.convert(bytes).toString();
  }

  /// Query VirusTotal using file hashes (no need to upload files, saving time and traffic).
  static Future<VirusTotalResult> queryByHash(String sha256, {String? apiKey}) async {
    final key = apiKey ?? getApiKey();
    if (key == null || key.isEmpty) {
      return VirusTotalResult(
        found: false,
        sha256: sha256,
        error: 'Please configure a VirusTotal API key in Settings first',
      );
    }

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 30);

      final uri = Uri.parse('$_baseUrl/files/$sha256');
      final request = await client.getUrl(uri);
      request.headers.set('x-apikey', key);
      request.headers.set('Accept', 'application/json');

      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();

      if (response.statusCode == 200) {
        final data = jsonDecode(body) as Map<String, dynamic>;
        final attrs = data['data']?['attributes'] as Map<String, dynamic>?;
        final lastAnalysis = attrs?['last_analysis_stats'] as Map<String, dynamic>?;

        return VirusTotalResult(
          found: true,
          sha256: sha256,
          malicious: (lastAnalysis?['malicious'] as num?)?.toInt() ?? 0,
          suspicious: (lastAnalysis?['suspicious'] as num?)?.toInt() ?? 0,
          harmless: (lastAnalysis?['harmless'] as num?)?.toInt() ?? 0,
          undetected: (lastAnalysis?['undetected'] as num?)?.toInt() ?? 0,
          scanDate: attrs?['last_analysis_date']?.toString(),
          permalink: 'https://www.virustotal.com/gui/file/$sha256',
        );
      } else if (response.statusCode == 404) {
        return VirusTotalResult(found: false, sha256: sha256);
      } else {
        return VirusTotalResult(
          found: false,
          sha256: sha256,
          error: 'API error: HTTP ${response.statusCode}',
        );
      }
    } catch (e) {
      return VirusTotalResult(
        found: false,
        sha256: sha256,
        error: 'Network error: ${e.toString()}',
      );
    } finally {
      client?.close();
    }
  }

  /// Scan APK file: query VT after calculating hash.
  static Future<VirusTotalResult> scanFile(String filePath, {String? apiKey}) async {
    final sha256 = await computeSha256(filePath);
    return queryByHash(sha256, apiKey: apiKey);
  }

  /// Verify that the API Key is valid. Use a 64-bit zero hash to detect the endpoint: a valid Key
  /// returns 200/404 (authentication passed), an invalid Key returns 401/403.
  static Future<bool> validateApiKey(String apiKey) async {
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);

      final probe = '0000000000000000000000000000000000000000000000000000000000000000';
      final uri = Uri.parse('$_baseUrl/files/$probe');
      final request = await client.getUrl(uri);
      request.headers.set('x-apikey', apiKey);

      final response = await request.close();
      await response.drain();
      return response.statusCode == 200 || response.statusCode == 404;
    } catch (_) {
      return false;
    } finally {
      client?.close();
    }
  }

  /// Upload the file to VirusTotal and wait for the full scan results. Prioritize direct POST/files
  /// (go www.virustotal.com, proxy-friendly); only get upload_url fallback upload (signed URL,
  /// without x-apikey) when 413 (file too large) is returned.
  static Future<VirusTotalResult> uploadAndScan(
    String filePath, {
    String? apiKey,
    void Function(String status)? onStatus,
  }) async {
    final key = apiKey ?? getApiKey();
    if (key == null || key.isEmpty) {
      return VirusTotalResult(
        found: false,
        sha256: '',
        error: 'Please configure a VirusTotal API key in Settings first',
      );
    }

    final file = File(filePath);
    if (!await file.exists()) {
      return VirusTotalResult(found: false, sha256: '', error: 'File not found');
    }
    final sha256 = await computeSha256(filePath);

    // Build multipart body (field name is fixed to file)
    onStatus?.call('uploading');
    final bytes = await file.readAsBytes();
    final boundary = '----Z3nF113${DateTime.now().millisecondsSinceEpoch}';
    final rawName = filePath.split(RegExp(r'[/\\]')).last;
    final header = utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="file"; filename="$rawName"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n',
    );
    final footer = utf8.encode('\r\n--$boundary--\r\n');
    final body = BytesBuilder();
    body.add(header);
    body.add(bytes);
    body.add(footer);
    final bodyBytes = body.toBytes();

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 60);

      String? analysisId;

      // 1. Prioritize direct POST/files (go to www.virustotal.com)
      try {
        final directReq = await client.postUrl(Uri.parse('$_baseUrl/files'));
        directReq.headers.set('x-apikey', key);
        directReq.headers.set('Content-Type', 'multipart/form-data; boundary=$boundary');
        directReq.contentLength = bodyBytes.length;
        directReq.add(bodyBytes);
        final directResp = await directReq.close();
        final directBody = await directResp.transform(utf8.decoder).join();

        if (directResp.statusCode == 200) {
          analysisId = (jsonDecode(directBody)['data']?['id'] as String?) ?? '';
        } else if (directResp.statusCode != 413) {
          return VirusTotalResult(
            found: false,
            sha256: sha256,
            error: 'Upload failed: HTTP ${directResp.statusCode}',
          );
        }
        // 413 = The file is too large, continue to fallback to upload_url
      } catch (_) {
        // Direct upload exception, fallback to upload_url
      }

      // 2. Fallback: Get upload_url and upload (signature URL, without x-apikey)
      if (analysisId == null || analysisId.isEmpty) {
        final uploadUrlReq = await client.getUrl(Uri.parse('$_baseUrl/files/upload_url'));
        uploadUrlReq.headers.set('x-apikey', key);
        final uploadUrlResp = await uploadUrlReq.close();
        final uploadUrlBody = await uploadUrlResp.transform(utf8.decoder).join();
        if (uploadUrlResp.statusCode != 200) {
          return VirusTotalResult(
            found: false,
            sha256: sha256,
            error: 'Failed to get upload URL: HTTP ${uploadUrlResp.statusCode}',
          );
        }
        final uploadUrl = (jsonDecode(uploadUrlBody)['data']?['url'] as String?) ?? '';
        if (uploadUrl.isEmpty) {
          return VirusTotalResult(found: false, sha256: sha256, error: 'Failed to get upload URL: empty URL');
        }

        final uploadReq = await client.postUrl(Uri.parse(uploadUrl));
        // Signature URL authentication, do not bring x-apikey, otherwise the signature verification will fail.
        uploadReq.headers.set('Content-Type', 'multipart/form-data; boundary=$boundary');
        uploadReq.contentLength = bodyBytes.length;
        uploadReq.add(bodyBytes);
        final uploadResp = await uploadReq.close();
        final uploadBody = await uploadResp.transform(utf8.decoder).join();
        if (uploadResp.statusCode != 200) {
          return VirusTotalResult(
            found: false,
            sha256: sha256,
            error: 'Upload failed: HTTP ${uploadResp.statusCode}',
          );
        }
        analysisId = (jsonDecode(uploadBody)['data']?['id'] as String?) ?? '';
        if (analysisId.isEmpty) {
          return VirusTotalResult(found: false, sha256: sha256, error: 'No analysis ID returned after upload');
        }
      }

      // 3. Poll for analysis results (every 8 seconds, up to about 2.5 minutes)
      for (var i = 0; i < 20; i++) {
        onStatus?.call('analyzing');
        await Future.delayed(const Duration(seconds: 8));
        final analysisReq = await client.getUrl(Uri.parse('$_baseUrl/$analysisId'));
        analysisReq.headers.set('x-apikey', key);
        final analysisResp = await analysisReq.close();
        final analysisBody = await analysisResp.transform(utf8.decoder).join();
        if (analysisResp.statusCode != 200) continue;

        final attrs = jsonDecode(analysisBody)['data']?['attributes'] as Map<String, dynamic>?;
        if (attrs?['status'] != 'completed') continue;
        final stats = attrs?['stats'] as Map<String, dynamic>?;
        return VirusTotalResult(
          found: true,
          sha256: sha256,
          malicious: (stats?['malicious'] as num?)?.toInt() ?? 0,
          suspicious: (stats?['suspicious'] as num?)?.toInt() ?? 0,
          harmless: (stats?['harmless'] as num?)?.toInt() ?? 0,
          undetected: (stats?['undetected'] as num?)?.toInt() ?? 0,
          scanDate: DateTime.now().millisecondsSinceEpoch.toString(),
          permalink: 'https://www.virustotal.com/gui/file/$sha256',
        );
      }

      return VirusTotalResult(
        found: false,
        sha256: sha256,
        error: 'Analysis timed out, please check the result on the VirusTotal website later',
      );
    } catch (e) {
      return VirusTotalResult(
        found: false,
        sha256: sha256,
        error: 'Network error: ${e.toString()}',
      );
    } finally {
      client?.close();
    }
  }
}
