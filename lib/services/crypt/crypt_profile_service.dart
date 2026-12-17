import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'crypt_config.dart';
import 'crypt_mount_service.dart';
import 'crypt_profile.dart';

/// Storage backend abstraction for encrypted configuration files
///
/// It is extracted for testability: just inject [InMemoryCryptProfileStorage] for a unit test
/// without relying on the platform channel of Android Keystore / SharedPreferences.
abstract class CryptProfileStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Default implementation: FlutterSecureStorage (Android Keystore/iOS Keychain)
class SecureCryptProfileStorage implements CryptProfileStorage {
  const SecureCryptProfileStorage([this._storage]);

  final FlutterSecureStorage? _storage;

  FlutterSecureStorage get _s => _storage ?? const FlutterSecureStorage();

  @override
  Future<String?> read(String key) async {
    try {
      return await _s.read(key: key);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    try {
      await _s.write(key: key, value: value);
    } catch (_) {}
  }

  @override
  Future<void> delete(String key) async {
    try {
      await _s.delete(key: key);
    } catch (_) {}
  }
}

/// Memory implementation (for unit test)
class InMemoryCryptProfileStorage implements CryptProfileStorage {
  final Map<String, String> _data = {};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async => _data[key] = value;

  @override
  Future<void> delete(String key) async => _data.remove(key);
}

/// Encrypted configuration file service
///
/// Responsible for the persistence of multiple sets of "master password + salt + encoding/suffix"
/// configurations, as well as the binding relationship of "path → file".
///
/// ## Why do files and paths need to be stored separately? It is impossible to deduce from the
/// ciphertext which set of keys it used (EME file name encryption is deterministic, but it cannot
/// be verified without the key). Therefore, the browsing page cannot be "tried and solved one by
/// one" - each `CryptMountPoint` structure must run scrypt once (100~300ms), and N files will cause
/// N times of lag. The correct approach is to explicitly record the binding: if there is binding,
/// use the binding, if not, use the current default file.
class CryptProfileService {
  CryptProfileService._(this._storage);

  static CryptProfileService? _instance;

  static CryptProfileService get instance =>
      _instance ??= CryptProfileService._(const SecureCryptProfileStorage());

  /// Test entry: Inject memory storage
  static CryptProfileService withStorage(CryptProfileStorage storage) =>
      CryptProfileService._(storage);

  final CryptProfileStorage _storage;

  static const String kProfilesKey = 'crypt_profiles';
  static const String kBindingsKey = 'crypt_profile_bindings';

  /// legacy SharedPreferences key for a single set of credentials (no longer written after
  /// migration)
  static const String kLegacyPasswordKey = 'crypt_last_password';
  static const String kLegacySaltKey = 'crypt_last_salt';
  static const String kLegacyEncKey = 'crypt_last_filename_encoding';
  static const String kLegacySuffixKey = 'crypt_last_encrypted_suffix';
  static const String kMigratedFlagKey = 'crypt_profile_migrated_v1';

  /// legacy Default file name generated after migration
  static const String defaultProfileName = 'Default profile';

  /// Read all files (invalid items filtered).
  ///
  /// The first call will automatically migrate the legacy single set of credentials to the first
  /// file, ensuring that old users will not be confused.
  Future<List<CryptProfile>> loadProfiles() async {
    await ensureMigrated();
    final raw = await _storage.read(kProfilesKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      return list
          .whereType<Map<String, dynamic>>()
          .map(CryptProfile.fromJson)
          .where((p) => p.id.isNotEmpty && p.name.isNotEmpty && p.password.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveProfiles(List<CryptProfile> profiles) async {
    await _storage.write(
      kProfilesKey,
      jsonEncode(profiles.map((p) => p.toJson()).toList()),
    );
  }

  /// Whether the name already exists (trim + ignore case). [exceptId] is used to exclude when
  /// editing itself.
  static bool nameExistsIn(
    List<CryptProfile> profiles,
    String name, {
    String? exceptId,
  }) {
    final key = CryptProfile.nameKey(name);
    if (key.isEmpty) return false;
    return profiles.any(
      (p) => p.id != exceptId && CryptProfile.nameKey(p.name) == key,
    );
  }

  Future<bool> nameExists(String name, {String? exceptId}) async =>
      nameExistsIn(await loadProfiles(), name, exceptId: exceptId);

  /// Add or update a file.
  ///
  /// - Duplicate names throw [ArgumentError] (the caller should check with [nameExists] first).
  /// - When marked as active, other files will be automatically deactivated.
  /// - If there is no active file in the library (such as the first one), it will be automatically set to active.
  Future<CryptProfile> addOrUpdate(CryptProfile profile) async {
    final profiles = (await loadProfiles()).toList();
    if (nameExistsIn(profiles, profile.name, exceptId: profile.id)) {
      throw ArgumentError('profile_name_duplicated: ${profile.name}');
    }

    var next = profile.copyWith(name: profile.name.trim());
    final idx = profiles.indexWhere((p) => p.id == next.id);
    final hasActive = profiles.any((p) => p.isActive && p.id != next.id);

    if (idx >= 0) {
      // Edit: Keep the original active state (unless true is explicitly passed in)
      if (!next.isActive && profiles[idx].isActive) {
        next = next.copyWith(isActive: true);
      }
      profiles[idx] = next;
    } else {
      if (!hasActive) next = next.copyWith(isActive: true);
      profiles.add(next);
    }

    if (next.isActive) {
      for (var i = 0; i < profiles.length; i++) {
        if (profiles[i].id != next.id && profiles[i].isActive) {
          profiles[i] = profiles[i].copyWith(isActive: false);
        }
      }
    }

    await saveProfiles(profiles);
    return next;
  }

  Future<CryptProfile?> byId(String id) async {
    for (final p in await loadProfiles()) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// Current default file (if not available, fallback to the first file)
  Future<CryptProfile?> activeProfile() async {
    final profiles = await loadProfiles();
    if (profiles.isEmpty) return null;
    for (final p in profiles) {
      if (p.isActive) return p;
    }
    return profiles.first;
  }

  Future<void> setActive(String id) async {
    final profiles = (await loadProfiles()).toList();
    var found = false;
    for (var i = 0; i < profiles.length; i++) {
      final active = profiles[i].id == id;
      if (active) found = true;
      profiles[i] = profiles[i].copyWith(isActive: active);
    }
    if (found) await saveProfiles(profiles);
  }

  /// Delete the archive and clean up the bindings pointing to it.
  ///
  /// If the current default file is deleted, the first remaining file will be automatically set as
  /// the default.
  Future<void> delete(String id) async {
    final profiles = (await loadProfiles()).toList();
    final wasActive = profiles.any((p) => p.id == id && p.isActive);
    profiles.removeWhere((p) => p.id == id);
    if (wasActive && profiles.isNotEmpty) {
      profiles[0] = profiles[0].copyWith(isActive: true);
    }
    await saveProfiles(profiles);

    final bindings = await loadBindings();
    bindings.removeWhere((_, pid) => pid == id);
    await saveBindings(bindings);
  }

  // ── Path binding table ─────────────────────────────────────────────────

  Future<Map<String, String>> loadBindings() async {
    final raw = await _storage.read(kBindingsKey);
    if (raw == null || raw.isEmpty) return <String, String>{};
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return <String, String>{};
      return map.map(
        (k, v) => MapEntry(CryptMountService.normalizePosix(k.toString()), v.toString()),
      );
    } catch (_) {
      return <String, String>{};
    }
  }

  Future<void> saveBindings(Map<String, String> bindings) async {
    await _storage.write(kBindingsKey, jsonEncode(bindings));
  }

  /// Find the most appropriate profile ID for [path] from the binding table (**longest ancestor
  /// prefix** first).
  ///
  /// Pure function, convenient for unit testing: bind `/a` → hit `/a`, `/a/b`, `/a/b/c.txt`.
  static String? matchBindingId(Map<String, String> bindings, String path) {
    final target = CryptMountService.normalizePosix(path);
    if (target.isEmpty) return null;
    String? bestId;
    var bestLen = -1;
    for (final entry in bindings.entries) {
      final dir = entry.key;
      if (dir.isEmpty) continue;
      if (target == dir || target.startsWith('$dir/')) {
        if (dir.length > bestLen) {
          bestLen = dir.length;
          bestId = entry.value;
        }
      }
    }
    return bestId;
  }

  Future<void> bindPath(String path, String profileId) async {
    final normalized = CryptMountService.normalizePosix(path);
    if (normalized.isEmpty || profileId.isEmpty) return;
    final bindings = await loadBindings();
    bindings[normalized] = profileId;
    await saveBindings(bindings);
  }

  Future<void> unbindPath(String path) async {
    final normalized = CryptMountService.normalizePosix(path);
    final bindings = await loadBindings();
    if (bindings.remove(normalized) != null) {
      await saveBindings(bindings);
    }
  }

  /// To resolve the file that should be used for [path]: first check the binding, then fall back to
  /// the current default file.
  Future<CryptProfile?> resolveFor(String path) async {
    final bindings = await loadBindings();
    final id = matchBindingId(bindings, path);
    if (id != null) {
      final bound = await byId(id);
      if (bound != null) return bound;
    }
    return activeProfile();
  }

  // ── legacy migration ──────────────────────────────────────────────

  /// Migrate the old version of "Single Master Password" (SharedPreferences `crypt_last_*`) to the
  /// first file.
  ///
  /// Idempotent: Executed only once (marked `crypt_profile_migrated_v1`).
  Future<void> ensureMigrated() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kMigratedFlagKey) ?? false) return;

      final password = prefs.getString(kLegacyPasswordKey) ?? '';
      final existing = await _storage.read(kProfilesKey);
      final hasProfiles = existing != null && existing.isNotEmpty;

      if (password.isNotEmpty && !hasProfiles) {
        final salt = prefs.getString(kLegacySaltKey) ?? '';
        final encName = prefs.getString(kLegacyEncKey) ?? '';
        final suffix = prefs.getString(kLegacySuffixKey) ?? '';
        final profile = CryptProfile(
          id: CryptProfile.newId(),
          name: defaultProfileName,
          password: password,
          salt: salt.isEmpty ? null : salt,
          filenameEncryption: FilenameEncryption.standard,
          directoryNameEncryption: true,
          filenameEncoding: FilenameEncoding.values.firstWhere(
            (e) => e.name == encName,
            orElse: () => FilenameEncoding.base32,
          ),
          encryptedSuffix: suffix, // Leave it as is; unsaved empty strings will be filled in by the caller.
          createdAtMs: DateTime.now().millisecondsSinceEpoch,
          isActive: true,
        );
        // When the suffix was not saved in the old version, an empty string was written. Here, the rclone default is restored.
        if (profile.encryptedSuffix.isEmpty &&
            !(prefs.containsKey(kLegacySuffixKey))) {
          await saveProfiles([profile.copyWith(encryptedSuffix: '.bin')]);
        } else {
          await saveProfiles([profile]);
        }
      }

      await prefs.setBool(kMigratedFlagKey, true);
    } catch (_) {}
  }
}
