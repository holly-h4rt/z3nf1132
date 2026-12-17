/// Rebuild trigger source count (for diagnosis, added on 2026-11-27).
///
/// ## Why is it needed?
///
/// The real machine log can tell us "a certain frame was built for 50ms", but it is unclear who
/// triggered this rebuild. And this is precisely the remaining core question:
///
/// * The frame drop log shows that the new version still has a build segment of 41~106ms (the same magnitude as the old version).
/// It means it **not** comes from the full reconstruction of the homepage (that one has been repaired),
/// Rather, it comes from the reconstruction of the browsing page itself.
/// * However, "browse page reconstruction" is divided into two completely different causes:
/// (A) An insignificant `notifyListeners()` from the provider reruns the entire page;
/// (B) No provider notification, purely caused by scrolling/animation build + layout + paint.
/// (A) To narrow the subscription scope; (B) To reduce rendering costs. **The practices of the two are completely opposite. **
///
/// So here are a few extremely lightweight counters (integer self-increment, nanosecond level
/// overhead), which are incremented at "trigger points" everywhere. The probe also outputs
/// **increment** when printing the frame drop log.
///
/// ## Constraints
///
/// * Must be **independent files**: probe in `services/`, provider in `providers/`,
/// If the probe directly imports provider, it will form a circular dependency of services → providers → services.
/// * Only counts, does not change any behavior; also retained in the official version (overhead is negligible),
/// Consistent with [WebdavDebugLog.logAlways]'s forensic strategy.
library;

class BuildTriggerCounter {
  BuildTriggerCounter._();

  /// The number of calls to [FileManagerProvider.notifyListeners].
  ///
  /// This provider has 185 `notifyListeners()`, and the entire browsing page is wrapped in
  /// `Consumer`. ⇒ Each notification will rerun the build of the entire browsing page.
  static int fileManagerNotifications = 0;

  /// The number of calls to [MediaProvider.notifyListeners].
  static int mediaNotifications = 0;

  /// The number of times the browse page (`DirectoryScreen.build`) was actually constructed.
  static int browsePageBuilds = 0;

  /// The number of times the home page (`HomeScreen.build`) was actually built.
  static int homePageBuilds = 0;

  /// The number of times the category grid (`QuickCategoriesGrid.build`) was actually constructed.
  static int categoryGridBuilds = 0;

  /// The number of page navigation events (push/pop) that occurred.
  ///
  /// ## Why must it be counted separately (2026-11-28 Round 11)
  ///
  /// The probe originally used "whether the three pages of Browse/Homepage/Grid have been rebuilt"
  /// to determine "whether this click generated a business response." However, **opening a new
  /// page** neither rebuilds these three pages nor notifies any provider. ⇒ A click of
  /// "successfully opened the video page" will be judged as "no response within 400ms".
  ///
  /// All 6 clicks on category cards in the real machine logs were caused by this kind of
  /// misjudgment: the callback was obviously executed (`Classification Cards onTap Video` has a log), but was recorded
  /// as "no response", which deflected the investigation direction by a whole round.
  ///
  /// ⇒ Navigation must be counted separately for "responsive" to be true.
  static int navigationEvents = 0;

  /// Take the current snapshot (the probe is used to calculate the increment).
  static List<int> snapshot() => <int>[
        fileManagerNotifications,
        mediaNotifications,
        browsePageBuilds,
        homePageBuilds,
        categoryGridBuilds,
        navigationEvents,
      ];
}
