import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/core/category_keys.dart';
import 'package:z3nf113/services/preferences_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'migrateCategoryName maps legacy names and leaves English names alone',
    () {
      expect(migrateCategoryName('\u56fe\u7247'), 'Images');
      expect(migrateCategoryName('\u4e0b\u8f7d'), 'Download');
      expect(migrateCategoryName('Images'), 'Images');
      expect(migrateCategoryName('custom-id'), 'custom-id');
    },
  );

  test(
    'PreferencesService migrates legacy category-keyed preferences',
    () async {
      SharedPreferences.setMockInitialValues({
        'cat_count_\u56fe\u7247': 3,
        'media_noise_filter_\u89c6\u9891': false,
        'category_sort_order_\u56fe\u7247': 'newest',
        'cat_sizes': '{"\u56fe\u7247":"123"}',
        'custom_category_paths': '{"\u56fe\u7247":["/custom/images"]}',
        'excluded_default_paths': '{"\u622a\u56fe":["/skip"]}',
        'excluded_folders': '{"\u97f3\u9891":["/music/skip"]}',
        'custom_category_labels': '{"\u56fe\u7247":"Pictures"}',
      });

      await PreferencesService.init();

      expect(PreferencesService.getCategoryCount('Images'), 3);
      expect(PreferencesService.getMediaNoiseFilter('Videos'), isFalse);
      expect(PreferencesService.getCategorySortOrder('Images'), 'newest');
      expect(PreferencesService.getCategorySize('Images'), 123);
      expect(PreferencesService.getCustomCategoryPaths()['Images'], [
        '/custom/images',
      ]);
      expect(PreferencesService.getExcludedDefaultPaths()['Screenshots'], [
        '/skip',
      ]);
      expect(PreferencesService.getExcludedFolders()['Audio'], ['/music/skip']);
      expect(
        PreferencesService.getCustomCategoryLabels()['Images'],
        'Pictures',
      );
    },
  );
}
