/// **Pure logic** for remote media playlist construction: does not rely on Flutter, provider or
/// network, easy for unit testing (see test/remote/remote_media_playlist_test.dart). The extension
/// decision reuses `core/im_suffix.dart` without Flutter dependencies, so this file remains pure.
///
/// Background: When clicking a video from the remote browsing page/category page, the player needs
/// to get "other videos in the same remote directory" to form a playlist. The entries are uniformly
/// written as `remote://{connId}|{remote path}`, and `VideoPlayerScreen._resolveRemotePath` creates the
/// stream on demand when switching, so there is no pre-built stream or network access here.
library;

import 'package:path/path.dart' as p;

import '../../core/im_suffix.dart';

/// Remote video extension whitelist. Keep it close to the local playlist
/// (`VideoPlayerScreen._resolvePlaylist`), and add the common remote `.rmvb/.rm/.3gp` (some NAS are
/// still saved in these formats).
const List<String> kRemoteVideoExtensions = <String>[
  '.mp4', '.mkv', '.avi', '.mov', '.flv', '.wmv', '.webm',
  '.m4v', '.ts', '.mpg', '.mpeg', '.3gp', '.rmvb', '.rm',
];

/// Remote audio extension whitelist.
const List<String> kRemoteAudioExtensions = <String>[
  '.mp3', '.aac', '.wav', '.flac', '.ogg', '.m4a', '.wma',
  '.opus', '.ape', '.aiff',
];

/// One candidate entry: [path] remote real path, [name] display name (including extension).
typedef RemoteMediaCandidate = ({String path, String name, bool isDirectory});

/// Filter out media files of the same type from directory entries and sort them in ascending order
/// by file name (case-insensitive).
///
/// Three categories are excluded:
/// - the directory itself;
/// - `cryptremote://` virtual path - the encrypted directory entry belongs to the encrypted link
/// (`_openRemoteCryptFile`, etc.), mixed into a normal `remote://` playlist will
/// The ciphertext virtual path is used as the plaintext playback address;
/// - Files with extensions not in the whitelist.
///
/// Case insensitivity: `MOV_0001.MP4` common on NAS must also be recognized.
List<RemoteMediaCandidate> selectRemoteMediaFiles(
  Iterable<RemoteMediaCandidate> candidates, {
  required bool isVideo,
}) {
  final exts = isVideo ? kRemoteVideoExtensions : kRemoteAudioExtensions;
  return candidates
      .where((c) => !c.isDirectory)
      .where((c) => !c.path.startsWith('cryptremote://'))
      .where((c) => exts.contains(effectiveExtensionWithDot(c.name)))
      .toList()
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}

/// Convert candidate list to playlist entry: `remote://{connId}|{remote path}`.
List<String> buildRemotePlaylistPaths(
  String connectionId,
  List<RemoteMediaCandidate> files,
) =>
    files.map((f) => 'remote://$connectionId|${f.path}').toList();

/// The index of the current file in the playlist. Returns 0 when it cannot be found (for example,
/// the extension is not in the whitelist, or the directory has been modified externally): It is
/// better to highlight the wrong item than to invalidate the entire "previous/next" of the player.
int remotePlaylistIndexOf(
  List<RemoteMediaCandidate> files,
  String currentPath,
) {
  final i = files.indexWhere((f) => f.path == currentPath);
  return i < 0 ? 0 : i;
}

/// `AudioPlayerScreen` The base id of the remote entry in the queue.
///
/// Take a **negative number** and naturally separate it from the audio id (positive integer) of MediaStore:
/// - `AudioPlayerScreen._updateBackgroundItem` is only checked when `song.id > 0`
/// MediaStore cover - Negative numbers will be skipped directly, and a non-existent id will not be used to harass the media library;
/// - `AudioArtworkWidget` already has a degraded branch for `id <= 100 || id == 0`, and a negative number hits the branch,
/// Show default note icon instead of empty placeholder.
const int kRemoteAudioSongIdBase = -1000;

/// The `SongModel` construction map required to convert the remote audio playlist into the
/// `AudioPlayerScreen` queue.
///
/// **Why this supports remote audio queues (rather than a "big change")**: `AudioPlayerScreen`'s
/// queue type is `List<SongModel>`, while `SongModel` is just a thin wrapper around `Map<String,
/// dynamic>`. There are already two manually constructed SongModels in the project:
///
/// - Safe encrypted audio (`file_manager_provider` in `SongModel(songMap)`, `_data`
/// Points to "temporary decryption path not in MediaStore");
/// - Custom path to scan audio (forged `_id: 800000 + n` in `media_provider`).
///
/// Remote audio is just the third similar scenario: `_data` fills in `remote://{connId}|{remote path}`,
/// and the existing `_resolveRemotePath` (WebDAV direct connection/local proxy/download cover) in
/// the player `_openTrack` will automatically parse it into a playable stream, and the same applies
/// when switching songs. So **no changes are needed** on the player side.
///
/// [playlistUris] corresponds to [titles] one-to-one, and the former is in the form of
/// `remote://{connId}|{path}`.
List<Map<String, dynamic>> buildRemoteAudioSongMaps(
  List<String> playlistUris,
  List<String> titles,
) {
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < playlistUris.length; i++) {
    final name = i < titles.length ? titles[i] : p.basename(playlistUris[i]);
    out.add(<String, dynamic>{
      '_id': kRemoteAudioSongIdBase - i,
      '_data': playlistUris[i],
      'title': p.basenameWithoutExtension(name),
      'artist': '',
      'album': '',
      'duration': 0,
      'size': 0,
      'display_name': name,
      'display_name_wo_ext': p.basenameWithoutExtension(name),
      'is_music': true,
    });
  }
  return out;
}
