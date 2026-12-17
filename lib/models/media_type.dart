/// Global media category enum, shared by [MediaCategoryScreen], [MediaCategorySettingsScreen]
/// and other places. Extracted into lib/models/ to avoid circular dependencies between files.
enum MediaType {
  images,
  videos,
  audios,
  documents,
  archives,
  downloads,
  apks,
  screenshots,
}
