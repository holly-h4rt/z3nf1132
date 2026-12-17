import 'dart:collection';
import 'dart:typed_data';

/// Memory cache of thumbnails **bytes** (compressed JPEG/PNG on the native side), **double upper
/// limit on number of entries and total bytes**.
///
/// ## Why this class is needed (direct origin of issue #58) The thumbnails of the video grid on the
/// category page were originally cached using `static final Map<String, Uint8List>`, **only in but
/// not out**: Each video the user slides will leave a thumbnail byte permanently in the memory, and
/// thousands of videos are hundreds of MB. issue #52 / #53 / #58 The common feature of the three
/// ANR reports is that `RssHwmKb ≈ 1.2 GB`, the main thread is blocked in the Dart code - GC storm
/// under high memory pressure is the typical cause of "the main isolate not processing input events
/// for a long time".
///
/// Here it is changed to LRU (hit will move to the end of the queue, and the oldest will be
/// eliminated if it exceeds the limit), and **allows the entire system to be cleared when the
/// system has low memory** (see `MemoryPressureRelief`), ensuring that there is a clear ceiling for
/// memory usage.
///
/// Note: Clearing only affects the memory, and the thumbnail cache on the disk/native side is not
/// affected - the eliminated entries can be regenerated next time, at the cost of one native call,
/// which is acceptable.
class ThumbByteCache {
  ThumbByteCache._();

  /// The maximum number of thumbnails to keep.
  static const int maxEntries = 120;

  /// Maximum number of bytes occupied (12 MB). 120 photos × average ~100 KB is roughly equivalent,
  /// whichever comes first.
  static const int maxBytes = 12 * 1024 * 1024;

  /// Insertion order = LRU order (hit/write is moved to the end, the head of the queue is the
  /// longest unused).
  static final LinkedHashMap<String, Uint8List> _map = LinkedHashMap();
  static int _bytes = 0;

  static int get byteSize => _bytes;
  static int get length => _map.length;

  static Uint8List? get(String key) {
    if (!_map.containsKey(key)) return null;
    final value = _map.remove(key);
    if (value == null) return null;
    _map[key] = value; // Once hit, it will be refreshed as "Recently Used"
    return value;
  }

  static bool containsKey(String key) => _map.containsKey(key);

  static void put(String key, Uint8List value) {
    if (value.isEmpty) return;
    if (_map.containsKey(key)) {
      _bytes -= _map.remove(key)?.length ?? 0;
    }
    _map[key] = value;
    _bytes += value.length;
    _evict();
  }

  static void remove(String key) {
    final old = _map.remove(key);
    if (old != null) _bytes -= old.length;
  }

  /// Overall clearing (self-healing action when low system memory/detected UI freeze).
  static void clearAll() {
    _map.clear();
    _bytes = 0;
  }

  static void _evict() {
    while (_map.length > maxEntries || _bytes > maxBytes) {
      if (_map.isEmpty) break;
      final oldestKey = _map.keys.first;
      final oldest = _map.remove(oldestKey);
      _bytes -= oldest?.length ?? 0;
    }
  }
}
