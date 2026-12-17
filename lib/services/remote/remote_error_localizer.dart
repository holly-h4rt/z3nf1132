import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// Unified mapping of English exceptions thrown by remote clients (FTP / WebDAV / SFTP / SMB/LAN)
/// into friendly localized text prompts.
///
/// Design trade-off: The bottom 100+ places `throw Exception(English)` are no longer changed one by one,
/// but all **user-visible** display points are changed to call this function. The original English
/// exception is still retained by the caller in the log/details area (to facilitate
/// troubleshooting), and the UI only displays the localized [message].
///
/// Mappings are matched by keyword, with priority from most specific to most general (the order is
/// priority).
String localizeRemoteError(dynamic error, L10n l10n) {
  final raw = error?.toString() ?? '';
  final s = raw.toLowerCase();

  // 1) User actively cancels (most specific, priority)
  if (s.contains('cancelled')) return l10n.remote_err_cancelled;

  // 2) Authentication failed: Login/key/permission denied
  //    SMB : "Authentication failed for 'root'" / STATUS_LOGON_FAILURE(0xC000006D)
  //    FTP : 530 / "login incorrect"
  // SFTP: "Permission denied (publickey,password)" / "Unable to parse SSH private key"
  //    WebDAV: 401 / 403
  if (s.contains('logon failure') ||
      s.contains('status_logon') ||
      s.contains('0xc000006d') ||
      s.contains('authentication failed') ||
      s.contains('auth failed') ||
      s.contains('login failed') ||
      s.contains('login incorrect') ||
      s.contains('530 ') ||
      s.contains('permission denied') ||
      s.contains('access denied') ||
      s.contains('\u65e0\u6cd5\u89e3\u6790 ssh \u79c1\u94a5') ||
      s.contains('private key')) {
    return l10n.remote_err_auth;
  }

  // 3) The server returns a clear status code → bring the status code, or merge it into authentication/not found
  final codeMatch = RegExp(r'(?:status\s*code[:\s]+)?(\d{3})').firstMatch(raw);
  if (codeMatch != null) {
    final code = codeMatch.group(1)!;
    final n = int.tryParse(code);
    if (n == 401 || n == 403 || n == 530) return l10n.remote_err_auth;
    if (n == 404) return l10n.remote_err_not_found;
    if (n != null && n >= 500 && n < 600) return l10n.remote_err_server(code);
  }

  // 4) The file/folder does not exist (including WebDAV 404 not found, local file not found)
  if (s.contains('not found')) return l10n.remote_err_not_found;

  // 5) Not connected/session not established
  if (s.contains('not connected') ||
      s.contains('session not established') ||
      s.contains('returned empty session id')) {
    return l10n.remote_err_not_connected;
  }

  // 5b) The connection/session has been recycled: background switching, network switching, and server idle disconnection will all end up here.
  // This type of error is not an authentication or path issue and can be recovered by re-establishing the connection - reuse the existing
  // "The connection to the server has been disconnected, trying to reconnect." Copy ([remote_err_reconnect]).
  // Placed before 6) timeout: JSch/smbj's session invalidation text often also contains "timed out",
  // But "connection lost" is a more accurate description of the situation encountered by users than "operation timeout".
  if (s.contains('session is down') ||
      s.contains('session not found') ||
      s.contains('session has been closed') ||
      s.contains('broken pipe') ||
      s.contains('connection reset') ||
      s.contains('connection closed') ||
      s.contains('connection aborted') ||
      s.contains('channel is closed') ||
      s.contains('channel not opened') ||
      s.contains('socketexception') ||
      s.contains('socket closed') ||
      s.contains('end of file') ||
      s.contains('pipe closed') ||
      s.contains('transport closed') ||
      s.contains('client is closed') ||
      s.contains('is closed')) {
    return l10n.remote_err_reconnect;
  }

  // 6) Timeout
  if (s.contains('timed out') || s.contains('timeout')) {
    return l10n.remote_err_timeout;
  }

  // 7) Reconnection is limited/failed to reconnect
  if (s.contains('reconnect throttled') || s.contains('reconnection failed')) {
    return l10n.remote_err_reconnect;
  }

  // 8) Connection class (address/port/network/connection closed/too many redirects/PASV illegal)
  if (s.contains('could not connect') ||
      s.contains('connection failed') ||
      s.contains('connect failed') ||
      s.contains('smb connect') ||
      s.contains('control connection closed') ||
      s.contains('too many redirects') ||
      s.contains('invalid pasv')) {
    return l10n.remote_err_connection;
  }

  // 9) Open the folder
  if (s.contains('cannot open directory') || s.contains('failed to open directory')) {
    return l10n.remote_err_dir_open;
  }

  // 10) Create folder/file
  if (s.contains('failed to create directory') ||
      s.contains('create directory') ||
      s.contains('folder create') ||
      s.contains('createfile')) {
    return l10n.remote_err_create_dir;
  }

  // 11) Rename
  if (s.contains('failed to rename') || s.contains('rename')) {
    return l10n.remote_err_rename;
  }

  // 12) Delete
  if (s.contains('delete failed') ||
      s.contains('failed to delete') ||
      s.contains('delete timed out') ||
      s.contains('delete error')) {
    return l10n.remote_err_delete;
  }

  // 13) Download (including legacy Chinese "download" in SFTP errors)
  if (s.contains('download failed') ||
      s.contains('download returned false') ||
      s.contains('downloadrange') ||
      s.contains('download range') ||
      s.contains('\u4e0b\u8f7d')) {
    return l10n.remote_err_download;
  }

  // 14) Upload (including legacy Chinese "upload" in errors)
  if (s.contains('upload failed') ||
      s.contains('upload returned false') ||
      s.contains('upload timed out') ||
      s.contains('\u4e0a\u4f20')) {
    return l10n.remote_err_upload;
  }

  // 15) Universal failure (all in all)
  if (s.contains('returned false') ||
      s.contains('failed after') ||
      s.contains('failed') ||
      s.contains('error')) {
    return l10n.remote_err_generic;
  }

  return l10n.remote_err_generic;
}
