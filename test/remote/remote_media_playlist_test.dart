import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/remote/remote_media_playlist.dart';

/// Pure logical unit test of remote video/audio playlist.
///
/// These functions determine "which files will appear in the player list after clicking a video
/// from the remote browsing page." The error is very subtle: no one will notice if there is one
/// missing file, but the player will directly black out if there is one more ciphertext path.
void main() {
  RemoteMediaCandidate file(String path, {bool isDir = false}) =>
      (path: path, name: path.split('/').last, isDirectory: isDir);

  group('selectRemoteMediaFiles · Filter', () {
    test('Keep only video whitelist extensions', () {
      final result = selectRemoteMediaFiles([
        file('/m/a.mp4'),
        file('/m/b.txt'),
        file('/m/c.mkv'),
        file('/m/d.jpg'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['a.mp4', 'c.mkv']);
    });

    test('Extensions are not case sensitive (IMG_0001.MP4 is common on NAS)', () {
      final result = selectRemoteMediaFiles([
        file('/m/MOV_0001.MP4'),
        file('/m/clip.MkV'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['clip.MkV', 'MOV_0001.MP4']);
    });

    test('Exclude directories: even names disguised as.mp4', () {
      final result = selectRemoteMediaFiles([
        file('/m/looks-like.mp4', isDir: true),
        file('/m/real.mp4'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['real.mp4']);
    });

    test('Exclude the cryptremote:// virtual path (the encrypted directory takes an independent link and cannot be mixed into the plaintext list)', () {
      final result = selectRemoteMediaFiles([
        (path: 'cryptremote://c1|/enc/abc.mp4', name: 'real name.mp4', isDirectory: false),
        file('/m/plain.mp4'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['plain.mp4']);
    });

    test('No extension/hidden files/names without dots are excluded', () {
      final result = selectRemoteMediaFiles([
        file('/m/.nomedia'),
        file('/m/README'),
        file('/m/ok.mp4'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['ok.mp4']);
    });

    test('Audio and video whitelists are not compatible with each other', () {
      final items = [
        file('/m/a.mp4'),
        file('/m/b.mp3'),
        file('/m/c.flac'),
      ];

      expect(selectRemoteMediaFiles(items, isVideo: true).map((e) => e.name),
          ['a.mp4']);
      expect(selectRemoteMediaFiles(items, isVideo: false).map((e) => e.name),
          ['b.mp3', 'c.flac']);
    });

    test('Format that is common remotely but rare locally is also in the whitelist (rmvb/rm/3gp/ts)', () {
      final result = selectRemoteMediaFiles([
        file('/m/a.rmvb'),
        file('/m/b.RM'),
        file('/m/c.3gp'),
        file('/m/d.ts'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['a.rmvb', 'b.RM', 'c.3gp', 'd.ts']);
    });

    test('Empty input returns an empty list', () {
      expect(selectRemoteMediaFiles(const [], isVideo: true), isEmpty);
    });

    test('Sort: by filename case-insensitive ascending order (as opposed to case-sensitive order)', () {
      // Uppercase ASCII is smaller than lowercase, direct compareTo will get B, a, c; what is required is a, B, c
      final result = selectRemoteMediaFiles([
        file('/m/c.mp4'),
        file('/m/B.mp4'),
        file('/m/a.mp4'),
      ], isVideo: true);

      expect(result.map((e) => e.name), ['a.mp4', 'B.mp4', 'c.mp4']);
    });
  });

  group('buildRemotePlaylistPaths', () {
    test('Uniformly constructed as remote://{connId}|{remote path}', () {
      final uris = buildRemotePlaylistPaths('conn-1', [
        file('/Movies/a.mp4'),
        file('/Movies/sub/b.mp4'),
      ]);

      expect(uris, [
        'remote://conn-1|/Movies/a.mp4',
        'remote://conn-1|/Movies/sub/b.mp4',
      ]);
    });

    test('The connection ID and path separated by English vertical bars can be reversely resolved (consistent with the player _resolveRemotePath convention)', () {
      final uri = buildRemotePlaylistPaths('c1', [file('/a b/c.mp4')]).single;
      final body = uri.substring('remote://'.length);
      final sep = body.indexOf('|');

      expect(body.substring(0, sep), 'c1');
      expect(body.substring(sep + 1), '/a b/c.mp4');
    });
  });

  group('remotePlaylistIndexOf', () {
    test('Hitting the current file returns its index', () {
      final files = [
        file('/m/a.mp4'),
        file('/m/b.mp4'),
        file('/m/c.mp4'),
      ];

      expect(remotePlaylistIndexOf(files, '/m/b.mp4'), 1);
    });

    test('Returns 0 if it misses (I would rather not select it than let the previous/next one become invalid)', () {
      final files = [file('/m/a.mp4'), file('/m/b.mp4')];

      expect(remotePlaylistIndexOf(files, '/other/x.mp4'), 0);
    });

    test('Empty list returns 0', () {
      expect(remotePlaylistIndexOf(const [], '/m/a.mp4'), 0);
    });

    test('Match only by full path, files in different directories with the same name are not counted as hits', () {
      final files = [file('/m/a.mp4'), file('/n/a.mp4')];

      expect(remotePlaylistIndexOf(files, '/n/a.mp4'), 1);
      expect(remotePlaylistIndexOf(files, '/x/a.mp4'), 0);
    });
  });

  group('End-to-end: directory entry → playlist', () {
    test('Get list, title and current index from SMB directory entry', () {
      final entries = [
        (path: '/Public/Movies/2.mp4', name: '2.mp4', isDirectory: false),
        (path: '/Public/Movies/1.mp4', name: '1.mp4', isDirectory: false),
        (path: '/Public/Movies/cover.jpg', name: 'cover.jpg', isDirectory: false),
        (path: '/Public/Movies/Sub', name: 'Sub', isDirectory: true),
      ];
      final files = selectRemoteMediaFiles(entries, isVideo: true);

      expect(buildRemotePlaylistPaths('smb1', files), [
        'remote://smb1|/Public/Movies/1.mp4',
        'remote://smb1|/Public/Movies/2.mp4',
      ]);
      expect(files.map((f) => f.name).toList(), ['1.mp4', '2.mp4']);
      expect(remotePlaylistIndexOf(files, '/Public/Movies/2.mp4'), 1);
    });
  });

  group('buildRemoteAudioSongMaps · Remote audio queue', () {
    test('Each entry is mapped to a SongModel construction map, _data is remote:// URI', () {
      final maps = buildRemoteAudioSongMaps(
        ['remote://smb1|/Music/a.mp3', 'remote://smb1|/Music/b.flac'],
        ['a.mp3', 'b.flac'],
      );

      expect(maps.length, 2);
      expect(maps[0]['_data'], 'remote://smb1|/Music/a.mp3');
      expect(maps[0]['title'], 'a');
      expect(maps[0]['display_name'], 'a.mp3');
      expect(maps[0]['display_name_wo_ext'], 'a');
      expect(maps[0]['is_music'], true);
      expect(maps[1]['_data'], 'remote://smb1|/Music/b.flac');
    });

    test('All ids are negative: skip MediaStore cover query', () {
      final maps = buildRemoteAudioSongMaps(
        ['remote://c|/1.mp3', 'remote://c|/2.mp3', 'remote://c|/3.mp3'],
        ['1.mp3', '2.mp3', '3.mp3'],
      );
      final ids = maps.map((m) => m['_id'] as int).toList();

      expect(ids.every((id) => id < 0), true,
          reason: 'AudioPlayerScreen only checks the MediaStore cover when song.id > 0');
    });

    test('ids are different from each other: otherwise the queue highlighting will be misaligned', () {
      final maps = buildRemoteAudioSongMaps(
        ['remote://c|/1.mp3', 'remote://c|/2.mp3'],
        ['1.mp3', '2.mp3'],
      );
      final ids = maps.map((m) => m['_id'] as int).toSet();
      expect(ids.length, 2);
    });

    test('id falls within AudioArtworkWidget\'s degradation range (<= 100)', () {
      final maps = buildRemoteAudioSongMaps(['remote://c|/1.mp3'], ['1.mp3']);
      expect((maps.single['_id'] as int) <= 100, true);
    });

    test('Leave artist/album blank, press l10n on the player to display "Unknown artist/single"', () {
      final maps = buildRemoteAudioSongMaps(['remote://c|/1.mp3'], ['1.mp3']);
      expect(maps.single['artist'], '');
      expect(maps.single['album'], '');
      expect(maps.single['duration'], 0);
    });

    test('If titles are shorter than playlist, they will not cross the boundary. Use URI to deduce the file name.', () {
      final maps = buildRemoteAudioSongMaps(
        ['remote://c|/dir/song.mp3', 'remote://c|/dir/other.mp3'],
        ['song.mp3'],
      );
      expect(maps.length, 2);
      expect(maps[0]['title'], 'song');
      expect(maps[1]['title'], 'other');
    });

    test('An empty list returns empty (the caller degenerates into single play accordingly)', () {
      expect(buildRemoteAudioSongMaps(const [], const []), isEmpty);
    });

    test('Extension left in display_name, removed from title (consistent with local audio behavior)', () {
      final maps = buildRemoteAudioSongMaps(
        ['remote://c|/Music/zhou - qingtian.mp3'],
        ['zhou - qingtian.mp3'],
      );
      expect(maps.single['title'], 'zhou - qingtian');
      expect(maps.single['display_name'], 'zhou - qingtian.mp3');
    });
  });
}
