import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of L10n
/// returned by `L10n.of(context)`.
///
/// Applications need to include `L10n.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'generated/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: L10n.localizationsDelegates,
///   supportedLocales: L10n.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the L10n.supportedLocales
/// property.
abstract class L10n {
  L10n(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static L10n of(BuildContext context) {
    return Localizations.of<L10n>(context, L10n)!;
  }

  static const LocalizationsDelegate<L10n> delegate = _L10nDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegates.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        ...GlobalMaterialLocalizations.delegates,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[Locale('en')];

  /// main.dart
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 needs storage permission to seamlessly manage, organize, and display your media files.'**
  String get z3nf113;

  /// No description provided for @e.
  ///
  /// In en, this message translates to:
  /// **'Failed to clear cache directory: {e}'**
  String e(Object e);

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Internal Storage'**
  String get msg21cefa9b;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'LAN/SMB'**
  String get smb;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Items moved successfully'**
  String get msg05d3c93c;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Items copied successfully'**
  String get msgb7e3a1c2;

  /// No description provided for @e1.
  ///
  /// In en, this message translates to:
  /// **'Transfer failed: {e}'**
  String e1(Object e);

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Operation cancelled'**
  String get msga45bac47;

  /// No description provided for @e2.
  ///
  /// In en, this message translates to:
  /// **'Failed to connect to remote server: {e}'**
  String e2(Object e);

  /// No description provided for @e3.
  ///
  /// In en, this message translates to:
  /// **'Error creating folder: {e}'**
  String e3(Object e);

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Compression limit exceeded'**
  String get msg3df5ef6c;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Unknown Artist'**
  String get msg5e32276d;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Local Folders'**
  String get msg497ec49d;

  /// No description provided for @e5.
  ///
  /// In en, this message translates to:
  /// **'Failed to move items: {e}'**
  String e5(Object e);

  /// No description provided for @e6.
  ///
  /// In en, this message translates to:
  /// **'Failed to copy items: {e}'**
  String e6(Object e);

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Archive'**
  String get msgc806d0fa;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'APK'**
  String get msg03070d08;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'FTP Share'**
  String get ftp;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Web Share'**
  String get web;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Device Gallery (Auto)'**
  String get msge86bd662;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Device Audio Library (Auto)'**
  String get msg16166a01;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Internal Storage (Scan All Folders)'**
  String get msgbb34b7ec;

  /// providers\media_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Device Gallery (Screenshots)'**
  String get msg26a1f2d9;

  /// services\apk_installer_service.dart
  ///
  /// In en, this message translates to:
  /// **'No installable APK found in package'**
  String get apk;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Compressing files'**
  String get msg2f0138ad;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Archive created successfully'**
  String get msga2292820;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Extracting archive'**
  String get msg0683ca6b;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Archive extracted successfully'**
  String get msg1f216eda;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Operation failed'**
  String get msg5fa802be;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Extraction successful. Open location?'**
  String get msgc18fb099;

  /// services\background_archive_service.dart
  ///
  /// In en, this message translates to:
  /// **'Compression successful. Open location?'**
  String get msg_compress_open_location;

  /// No description provided for @e7.
  ///
  /// In en, this message translates to:
  /// **'Error reading shared file: {e}'**
  String e7(Object e);

  /// services\remote\saf_client.dart
  ///
  /// In en, this message translates to:
  /// **'New Folder'**
  String get msgf3a485df;

  /// services\remote\saf_client.dart
  ///
  /// In en, this message translates to:
  /// **'New File'**
  String get msge48a7157;

  /// services\settings_backup_service.dart
  ///
  /// In en, this message translates to:
  /// **'Please select a valid .json settings backup file'**
  String get json;

  /// No description provided for @url.
  ///
  /// In en, this message translates to:
  /// **'Cannot open link {url}'**
  String url(Object url);

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'About Z3nF113'**
  String get z3nf1131;

  /// Button label to view changelog on the about screen
  ///
  /// In en, this message translates to:
  /// **'Version updates'**
  String get ui_view_update;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 is a beautiful, smooth, open-source file manager and offline media center built with Flutter. Designed for ultimate performance, clean glassmorphism aesthetics, and seamless user experience.'**
  String get z3nf113flutter;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Blazing Fast'**
  String get msga12ebf50;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Stateless caching & async scanning'**
  String get msgfccb5a01;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Encrypted Secure Workspace'**
  String get msg6d8fbdac;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Supports FTP, LAN, SFTP and WebDAV'**
  String get ftpsftpwebdav;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Beautiful Interface'**
  String get msge8f352b9;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'AMOLED Pure Black & Vibrant Themes'**
  String get amoled;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'View GitHub Source'**
  String get github;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'QQ group number copied to clipboard'**
  String get qq;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Crafted by n1g31'**
  String get bysequel;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Modifications © 2026 Z3nF113. All rights reserved.'**
  String get z3nf1132;

  /// About screen derived-from-NFile attribution
  ///
  /// In en, this message translates to:
  /// **'Based on NFile by Senzme. Original copyright © 2026 NFile.'**
  String get based_on_nfile;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Added full SVG support (thumbnail preview & viewing)'**
  String get svg;

  /// ui\screens\about_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Remote path compatibility fix (Windows platform path separator issue)'**
  String get windows;

  /// No description provided for @e9.
  ///
  /// In en, this message translates to:
  /// **'Save failed: {e}'**
  String e9(Object e);

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Items deleted successfully'**
  String get msg45326802;

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Copied to clipboard'**
  String get msg4fb42e6e;

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Cut to clipboard'**
  String get msge5212c58;

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Rename'**
  String get msgc8ce4b36;

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enter new name'**
  String get msgf139c5cf;

  /// Title of warning dialog when file extension is changed during rename
  ///
  /// In en, this message translates to:
  /// **'Extension Change'**
  String get msg_rename_extension_warning_title;

  /// Content of warning dialog when file extension is changed during rename
  ///
  /// In en, this message translates to:
  /// **'You are changing the file extension, which may prevent the file from opening correctly. Are you sure you want to continue?'**
  String get msg_rename_extension_warning_content;

  /// Confirm button text in extension change warning dialog
  ///
  /// In en, this message translates to:
  /// **'Confirm Change'**
  String get msg_rename_extension_confirm;

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No recent files'**
  String get msg47809e5d;

  /// ui\screens\all_recent_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Newly created or downloaded files will appear here.'**
  String get msg7a7e6c25;

  /// No description provided for @count.
  ///
  /// In en, this message translates to:
  /// **'Pasted {count} items to archive ✓'**
  String count(Object count);

  /// ui\screens\audio_player\audio_artwork_widget.dart
  ///
  /// In en, this message translates to:
  /// **'Lossless Audio'**
  String get msg5bf1fb72;

  /// ui\screens\audio_player\audio_controls_widget.dart
  ///
  /// In en, this message translates to:
  /// **'Sleep Timer'**
  String get msg47cab5ae;

  /// ui\screens\audio_player\audio_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Background playback stopped'**
  String get msg50c1b248;

  /// ui\screens\audio_player\audio_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Background playback enabled'**
  String get msg6d16d396;

  /// ui\screens\audio_player\audio_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Background Playback'**
  String get msg29eed1da;

  /// ui\screens\audio_player\audio_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sound Effects & Equalizer'**
  String get msgb7c87215;

  /// ui\screens\audio_player\audio_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Audio File Info'**
  String get msgfc449780;

  /// ui\screens\backup_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backup & Restore'**
  String get msgb4fbc92c;

  /// ui\screens\backup_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Back up current settings to the selected path'**
  String get z3nf113backupssettings1;

  /// ui\screens\backup_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Select a backup file from the list below to restore'**
  String get json1;

  /// ui\screens\backup_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backup Directory'**
  String get msg534c621a;

  /// ui\screens\backup_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'File Size'**
  String get msg396b7d3f;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No data to export.'**
  String get msg917fd6ef;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'SQLite Database Reader'**
  String get sqlite;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'SQL Console'**
  String get sql;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Failed to open database'**
  String get msge2f0fe67;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No tables found in this database.'**
  String get msg8bb11da4;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Search rows...'**
  String get msg7796aa3e;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No rows found'**
  String get msg15f26697;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Structure details not loaded.'**
  String get msg0eaa935b;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'SQL Editor'**
  String get sql1;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'SELECT Template'**
  String get select;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Export results as CSV'**
  String get csv;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Execute SELECT query to view results.'**
  String get select1;

  /// ui\screens\database_reader_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Error executing query.'**
  String get msgd1ad9002;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete this item?'**
  String get msgee14ee27;

  /// No description provided for @filenamecreatedname.
  ///
  /// In en, this message translates to:
  /// **'\"{fileName}\" already exists, created \"{createdName}\".'**
  String filenamecreatedname(Object createdName, Object fileName);

  /// No description provided for @foldernamecreatedname.
  ///
  /// In en, this message translates to:
  /// **'\"{folderName}\" already exists, created \"{createdName}\".'**
  String foldernamecreatedname(Object createdName, Object folderName);

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'New Archive'**
  String get msg68ac91eb;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'View & Sort Options'**
  String get msg97301f64;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'List View'**
  String get msg829cb1dd;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Size & Spacing Options'**
  String get msg0a4ebb8d;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Icon & Folder Size'**
  String get msg88062f93;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Size & Spacing'**
  String get msga7c781f5;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sort By'**
  String get msga2946a1a;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Name (Z-A)'**
  String get za;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Size (Large)'**
  String get msg2e2a26bb;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'This Folder Only'**
  String get msgf437ace4;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'This directory contains no files or subfolders.'**
  String get msg551f98ba;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Favorites'**
  String get ui_favorites;

  /// ui\widgets\favorites_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Swipe up from the bottom of the screen to open Favorites'**
  String get ui_favorites_swipe_hint;

  /// ui/widgets/nav_bar_settings_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Pin action bar'**
  String get ui_pin_browse_bar;

  /// ui/widgets/nav_bar_settings_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Keep the bottom action bar visible while scrolling instead of auto-collapsing'**
  String get ui_pin_browse_bar_hint;

  /// ui\widgets\favorites_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Long-press an item to drag and reorder'**
  String get ui_favorites_reorder_hint;

  /// ui\screens\network_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Long-press a card to drag and reorder'**
  String get ui_connection_reorder_hint;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Add to Favorites'**
  String get ui_new_favorite;

  /// file_action_dialogs.dart
  ///
  /// In en, this message translates to:
  /// **'Favorite'**
  String get ui_favorite;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Favorited {name}'**
  String msg_favorited(Object name);

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Add to Favorites'**
  String get ui_add_to_favorites;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Group'**
  String get ui_group;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'New Group'**
  String get ui_new_group;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Group Name'**
  String get ui_group_name;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Default'**
  String get ui_default_group;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Add'**
  String get ui_add;

  /// favorites edit
  ///
  /// In en, this message translates to:
  /// **'Edit Favorite'**
  String get ui_edit_favorite;

  /// favorites select group
  ///
  /// In en, this message translates to:
  /// **'Select Group'**
  String get ui_select_group;

  /// favorites save
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get ui_save;

  /// favorites rename group
  ///
  /// In en, this message translates to:
  /// **'Rename Group'**
  String get ui_rename_group;

  /// favorites delete group
  ///
  /// In en, this message translates to:
  /// **'Delete Group'**
  String get ui_delete_group;

  /// favorites delete group confirm
  ///
  /// In en, this message translates to:
  /// **'Deleting group \"{name}\" will also remove all favorites inside it. This cannot be undone.'**
  String msg_delete_group_confirm(Object name);

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Please enter a path'**
  String get msg_please_enter_path;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Please enter a name'**
  String get msg_please_enter_name;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Please enter a group name'**
  String get msg_please_enter_group_name;

  /// z3nf113_end_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'This path is already favorited'**
  String get msg_favorite_exists;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enable custom sort for this folder'**
  String get msg4dfc167a;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Add Shortcut'**
  String get msge4c84f81;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'System Root'**
  String get msgd730e478;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Network Connections'**
  String get msg35546526;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Add Network Connection'**
  String get msg67a6ea5e;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Remove Connection'**
  String get msgcc51d6c2;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Empty Folder'**
  String get msge9691076;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Global Search'**
  String get msg681c0f39;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Documents Only'**
  String get msg0c36f64f;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Audio Only'**
  String get msg26b041dd;

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Archives Only'**
  String get msge632ba85;

  /// No description provided for @label.
  ///
  /// In en, this message translates to:
  /// **'{label} filter activated'**
  String label(Object label);

  /// ui\screens\directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Hidden Folders'**
  String get msg0e77af8a;

  /// No description provided for @e11.
  ///
  /// In en, this message translates to:
  /// **'Load error: {e}'**
  String e11(Object e);

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'(Blank Slide)'**
  String get msg5937f822;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Saved successfully ✓'**
  String get msg360d0b37;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'PDF Display Settings'**
  String get pdf;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Optimize rendering performance for large, complex, or scanned documents.'**
  String get msg09c933bf;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Standard Mode'**
  String get msg701a85d4;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Best for text documents'**
  String get msg2722d1a7;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Suitable for brochures and photos'**
  String get msgb2b08d54;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Page Layout'**
  String get msg8b519c02;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Continuous (vertical scroll list)'**
  String get msg7f2cd152;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Scroll Direction'**
  String get msg151ea324;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Vertical (scroll top to bottom)'**
  String get msg7d45ded6;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enable Text Selection'**
  String get msg176ef589;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Disabling can significantly improve page rendering speed and eliminate scroll lag.'**
  String get msg864f8706;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'New Document'**
  String get msgd28847a2;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'More Options'**
  String get msg3007c452;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Word Wrap'**
  String get msg452dba7c;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show Line Numbers'**
  String get msgc31f9440;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Open with Other App'**
  String get msg1d93c30b;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'(Empty File)'**
  String get msgace80573;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Open with App'**
  String get msg030f48bd;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Share feature coming soon'**
  String get msgfd96af00;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Share'**
  String get ui_share;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Change Port'**
  String get msgfca29cb3;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Invalid port number'**
  String get msg8a0b5bf5;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Set Username'**
  String get msg3bce2199;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Username cannot be empty'**
  String get msg0b62b5ce;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'FTP Server'**
  String get ftp2;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please stop the server before editing settings'**
  String get msg5ab96a6d;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Anonymous Access'**
  String get msg70c53afb;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Inactive'**
  String get msgd70e9bdf;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Network Status'**
  String get msg7ae644e4;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Server Address'**
  String get msg5d57821d;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Home Directory'**
  String get msgfefea1b3;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show Hidden Files'**
  String get msg124d9054;

  /// ui\screens\ftp_server_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Secure FTP connection based on explicit TLS'**
  String get tlsftp;

  /// ui\screens\global_search_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Folder'**
  String get msg1f4c1042;

  /// ui\screens\global_search_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Search in this folder...'**
  String get msgf2ef53c0;

  /// ui\screens\global_search_screen.dart
  ///
  /// In en, this message translates to:
  /// **'More Actions'**
  String get msgfff96ede;

  /// ui\screens\global_search_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Search your storage'**
  String get msg88e45bb8;

  /// No description provided for @query.
  ///
  /// In en, this message translates to:
  /// **'No matches found for \"{_query}\"'**
  String query(Object _query);

  /// ui\screens\home_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Dashboard refreshed successfully'**
  String get msge109d1ea;

  /// ui\screens\home_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Press again to exit app'**
  String get msg05cea075;

  /// ui\screens\home_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Refresh Dashboard'**
  String get msg354c1c9a;

  /// ui\screens\html_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'HTML Preview'**
  String get html;

  /// ui\screens\internal_file_picker_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enter folder name'**
  String get msgfba1f416;

  /// ui\screens\internal_file_picker_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Select folder'**
  String get msg33b0b21c;

  /// ui\screens\internal_file_picker_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clear Selection'**
  String get msgff3200cc;

  /// ui\screens\internal_file_picker_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Folder is empty'**
  String get msg4614630a;

  /// ui\screens\internal_file_picker_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Use this folder'**
  String get msg5dc1fa7b;

  /// ui\screens\internal_file_picker_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Select Storage Drive'**
  String get selectStorageDrive;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'items'**
  String get items;

  /// ui\screens\markdown_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Markdown Preview'**
  String get markdown;

  /// No description provided for @count1.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete {count} selected items?'**
  String count1(Object count);

  /// No description provided for @count2.
  ///
  /// In en, this message translates to:
  /// **'Successfully deleted {count} items'**
  String count2(Object count);

  /// No description provided for @pastedcountdestdir.
  ///
  /// In en, this message translates to:
  /// **'Pasted {pastedCount} items to {destDir}'**
  String pastedcountdestdir(Object destDir, Object pastedCount);

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No files to share.'**
  String get msgfadbb0bc;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No physical files found to rename'**
  String get msg3ad97542;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Modified Time'**
  String get msg1303e638;

  /// Creation time of the file or folder
  ///
  /// In en, this message translates to:
  /// **'Creation Time'**
  String get prop_created;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Items Selected'**
  String get msg880a18f3;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Total Size'**
  String get msgea9ecb93;

  /// No description provided for @name.
  ///
  /// In en, this message translates to:
  /// **'Deleted {name}'**
  String name(Object name);

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show in Location'**
  String get msgcd8264f1;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Open with...'**
  String get msg2a4cfb07;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'File not found or cannot be shared.'**
  String get msg8bf52387;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Paste Here'**
  String get msg419be096;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Newest First'**
  String get msg5093bc80;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'By Date'**
  String get msgbc74b5a8;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Newest First (grouped by month)'**
  String get msgef7ae768;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{month}/{year}'**
  String ui_month_group_header(int year, int month);

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Oldest First (grouped by month)'**
  String get msgb8140039;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Unknown Date'**
  String get msg424a0110;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'All Items'**
  String get msgb19671d6;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Date & Time'**
  String get msg11fea612;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'File Size / Item Count'**
  String get msg12e86877;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'None / Hidden'**
  String get msg7908038f;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Do not show extra info on the right'**
  String get msg9136d4dc;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show last modified date and time'**
  String get msg84986f91;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Files show size, folders show item count'**
  String get msgfc000737;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose trailing info style'**
  String get msg83de16cc;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose what is displayed on the right side of files and folders when the three-dot action button is hidden.'**
  String get msgaa2a18a1;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show Address Bar'**
  String get msg26e4c5d6;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show editable Windows Explorer-style address bar at top of file list'**
  String get windows1;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Hide Android Navigation Bar'**
  String get msga1fbf3c6;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Hide bottom nav bar to maximize screen space (swipe up to show)'**
  String get msg02dddc02;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clear all remembered \'Open With\' associations'**
  String get msg50923c95;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Skip \'Open With\' dialog'**
  String get msg6fdc09ac;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Bypass app selection dialog, open files directly with default viewer'**
  String get msg0a4b0442;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose to start in category or browse page'**
  String get msge1157984;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose single or two-finger swipe to switch pages'**
  String get msgae1854a2;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show action bar in browse page with back, forward, new, duplicate tab, up'**
  String get msg11b1ec65;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show system files and folders starting with dot(.)'**
  String get msg7e7765b6;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show folder and file count headers'**
  String get msg86f3d70f;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show total folder and file count under storage header'**
  String get msg40e9c325;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Toggle between 12-hour (AM/PM) and 24-hour time format in list'**
  String get ampm24;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Hide time and date in list'**
  String get msg25ee6612;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Completely hide modification date and time for files and folders'**
  String get msg337359a6;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Calculate and display total file and folder count in directory'**
  String get msga517863e;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Calculate and display total size of all files in directory (may affect list performance)'**
  String get msg59a24fcb;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show navigation bar at top or bottom'**
  String get msg309e2a28;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Top'**
  String get msge34c23ff;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Bottom'**
  String get msg8c414b06;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show only icons in selection action bar on browse and media pages'**
  String get msg9b7639ac;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Brief flash and scroll to exited folder when going back'**
  String get msgdd69671b;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show actual image and video thumbnails instead of generic file icons'**
  String get msg57736228;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Allow file names to wrap to 3 lines instead of truncating'**
  String get msg1eda8a50;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Long press and drag folders or files to move them to other folders'**
  String get msgad54815d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show options popup when dragging and dropping files (copy, move, compress)'**
  String get msg5dff8f2d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Allow opening multiple folders in separate tabs for quick navigation'**
  String get msg4b0a7063;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Browse two directories side by side and easily transfer files'**
  String get msgf04ac00d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Open last browsed folder when starting app'**
  String get msgd1591ba4;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Move deleted files and folders to hidden recycle bin instead of permanent deletion'**
  String get msg25792550;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Theme Color / Dynamic Theme'**
  String get msg1b9633fe;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Folder Icon Style'**
  String get msg64db4c2d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'AMOLED Pure Black Mode'**
  String get amoled1;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Use pure black background for AMOLED screens in dark mode'**
  String get amoled2;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'App Typography / Font'**
  String get msg5228b59f;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom Shortcuts'**
  String get msge7d18d73;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Rearrange and toggle visibility of quick category items'**
  String get msg036fe6a4;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Search settings...'**
  String get msgead3e5c5;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'General & Behavior'**
  String get msgfdae44c3;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backup or restore all app settings'**
  String get msg9edfaff3;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Try searching other keywords'**
  String get msg99c9cc56;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Default Home Page'**
  String get msga432d127;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Category Page'**
  String get msg226fc6ae;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Swipe to Switch Pages'**
  String get msgd48a082d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Single Finger Swipe'**
  String get msgaac01f32;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Remember Last Opened Folder'**
  String get msg59c7debc;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Hide text labels in bottom bar (Home/Browse) for cleaner, more compact look'**
  String get msgce732d8a;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'File Browser & Navigation'**
  String get msg1cfeaace;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Highlight Exited Folder'**
  String get msgd33e3082;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Media & Default Actions'**
  String get msga4333788;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'All default viewer selections have been reset'**
  String get msg72b1f919;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enable Recycle Bin'**
  String get msge99f4762;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Browse Page'**
  String get msg2c8a394a;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Icon Shape'**
  String get msg2c3c5a35;

  /// No description provided for @days.
  ///
  /// In en, this message translates to:
  /// **'Every {days} days'**
  String days(Object days);

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Auto Clean Cache'**
  String get msgd9f142c4;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clear cached files downloaded from network servers immediately'**
  String get msg5472ef41;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Browse remote server cache file directory'**
  String get msgac7687d9;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show thumbnail previews for images and videos on network servers'**
  String get msg225f6249;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Vibrant Orange'**
  String get msg05cff3ad;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Royal Purple'**
  String get msg5ed35657;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Amber Gold'**
  String get msge74a7283;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Cyber Pink'**
  String get msg3904ba87;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sapphire Blue'**
  String get msgd58d230a;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Lime Green'**
  String get msg508b005e;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sunset Peach'**
  String get msgefdde083;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Default Blue (Signature Blue)'**
  String get msg628e73a9;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Classic Solid'**
  String get msg8244d240;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Modern Rounded'**
  String get msgf08d9b15;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Star Special'**
  String get msge5fba3dd;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Document Fragment'**
  String get msgfe4254dc;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Minimal Outline'**
  String get msg84719fd5;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Broken Line Outline'**
  String get z3nf1134;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'M3 Expressive 3'**
  String get d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom Icon'**
  String get msg7372dc9f;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Default Logo (Natural Zen)'**
  String get msg3004e40a;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Dot Matrix & Sans Serif'**
  String get msgc540e940;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom Imported Font'**
  String get msg9d7001d9;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Signature Default'**
  String get msgc2f5e9e4;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Never (Disable Auto-Delete)'**
  String get msg6a7c758f;

  /// No description provided for @days1.
  ///
  /// In en, this message translates to:
  /// **'After {days} days'**
  String days1(Object days);

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose default page displayed when launching app'**
  String get msgfe76ae54;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show quick category page on startup'**
  String get msg8af2412a;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show file browse page on startup'**
  String get msg245c3258;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose single or two-finger swipe to switch pages'**
  String get msg4439669d;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Single finger swipe to switch category/browse page or open drawer'**
  String get msg46978666;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Two-Finger Swipe'**
  String get msgbc9bf336;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Two-finger swipe to switch category/browse page or open drawer'**
  String get msg563871d3;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose Theme Color'**
  String get msgca71ac0c;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose Folder Icon Style'**
  String get msg732630c1;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose Category Icon Shape'**
  String get msgc337ecfa;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'App Launcher Icon'**
  String get msgf18bc3d9;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose a custom logo for the app launcher icon. Note some launchers may take a few seconds to update.'**
  String get logo;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Classic 2'**
  String get app_icon_classic2;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Classic Gold'**
  String get app_icon_classic3;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Cyberpunk'**
  String get app_icon_cyberpunk;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Glassmorphism'**
  String get app_icon_glassmorphism;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'M3 Expressive'**
  String get app_icon_m3_expressive;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Minimal Flat'**
  String get app_icon_minimal_flat;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Neumorphism'**
  String get app_icon_neumorphism;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Classic 4'**
  String get app_icon_classic4;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'3D Gradient'**
  String get app_icon_3d_gradient;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Glossy Blue'**
  String get app_icon_glossy_blue;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Paper Gray'**
  String get app_icon_paper_gray;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Frosted Metal'**
  String get app_icon_metal_frost;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Blue Folder'**
  String get app_icon_blue_folder;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Deep Blue Gold'**
  String get app_icon_blue_gold;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Blue & White Folder'**
  String get app_icon_blue_folder_white;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Gradient Blue Folder'**
  String get app_icon_blue_folder_gradient;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Deep Blue & Gold Folder'**
  String get app_icon_deep_blue_gold;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sunset Purple'**
  String get app_icon_sunset_zf;

  /// No description provided for @title.
  ///
  /// In en, this message translates to:
  /// **'App icon switched to {title}'**
  String title(Object title);

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please select image file (PNG/JPG/WEBP)'**
  String get pngjpgwebp;

  /// No description provided for @e12.
  ///
  /// In en, this message translates to:
  /// **'Failed to apply custom icon: {e}'**
  String e12(Object e);

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Raw Minimalist Geometric Style'**
  String get msg375c9eb8;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'High-tech Retro Dot Matrix Title + Clean Body'**
  String get msg817e321b;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Your loaded custom font file'**
  String get msg9db40ad6;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose a beautiful font to customize Z3nF113\'s overall visual theme'**
  String get z3nf1135;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Replace Custom Font File'**
  String get msg7372efa5;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Failed to load selected font file.'**
  String get msg3186839b;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please select a valid OpenType (.otf) or TrueType (.ttf) font file.'**
  String get opentypeotftruetypettf;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Remove Custom Font'**
  String get msgcf42dedc;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom font removed.'**
  String get msg2b9abfaa;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'7 Days'**
  String get msgfdef8c23;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'15 Days'**
  String get msg25436ba3;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'30 Days (Recommended)'**
  String get msg85e7f60c;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Never (Manual Clean)'**
  String get msgd61e706f;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Auto-Delete Recycle Bin Duration'**
  String get msgf0ef894a;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Items in recycle bin will be permanently deleted after this duration.'**
  String get msg1200d6b7;

  /// ui\screens\network_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Delete Connection'**
  String get msg432fbb31;

  /// No description provided for @msgdeleteconn.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete \"{name}\"?'**
  String msgdeleteconn(Object name);

  /// ui\screens\network_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Add Connection'**
  String get msg3358aa10;

  /// ui\screens\network_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No remote connections yet'**
  String get msgc9c900d0;

  /// ui\screens\network_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Add FTP, SFTP, WebDav or SMB connection'**
  String get ftpsftpwebdavsmb1;

  /// No description provided for @e13.
  ///
  /// In en, this message translates to:
  /// **'Connection failed: {e}'**
  String e13(Object e);

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Resolving host address...'**
  String get msgb5bc0bf1;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Checking port status...'**
  String get msgc3d4e5f6;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Verifying credentials...'**
  String get msg3005ba4d;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Mounting storage volume...'**
  String get msgab36a8c6;

  /// No description provided for @name1.
  ///
  /// In en, this message translates to:
  /// **'\"{name}\" added successfully!'**
  String name1(Object name);

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'System app disabled'**
  String get msgdf434415;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Your device does not have the default system file/document app (DocumentsUI) enabled,'**
  String get documentsui;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'or enable it to use the SAF directory feature.'**
  String get saf_enable_docs;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'This is required for Android to select and mount directories.\n\n'**
  String get androidnn;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please check if the \'Files\' or \'Documents\' system app is disabled in device settings,'**
  String get msgb2af4e30;

  /// No description provided for @safe.
  ///
  /// In en, this message translates to:
  /// **'Failed to request SAF folder: {e}'**
  String safe(Object e);

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please enter connection name'**
  String get msg65c7ecb6;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please enter server address/hostname'**
  String get msg69e3963c;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Standard File Transfer Protocol'**
  String get msg25557d1f;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'SSH Secure File Transfer Server'**
  String get ssh;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'HTTP Web Distributed Authoring'**
  String get http;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Android Storage Access Framework (SD Card / External Storage)'**
  String get androidsd;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Mount remote server or NAS share as dynamic drive in Z3nF113 storage list.'**
  String get nasz3nf113;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enter connection details to link this network storage volume.'**
  String get msg5c808d9a;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Example: Office NAS, Home Share'**
  String get nas;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Example: 192.168.1.100 or 192.168.1.100/dav'**
  String get dav;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Example: 192.168.1.100 or nas.local'**
  String get naslocal;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Example: /dav or /'**
  String get dav1;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Example: anonymous or admin'**
  String get anonymousadmin;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Password (Optional)'**
  String get msgeec70cd2;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Creating mount point...'**
  String get msgf1fa9d44;

  /// No description provided for @selectedtype1.
  ///
  /// In en, this message translates to:
  /// **'Please wait, we are establishing a reliable connection to the {_selectedType} server.'**
  String selectedtype1(Object _selectedType);

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to permanently delete all items in recycle bin? This action is irreversible.'**
  String get msg62187f1b;

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Empty Recycle Bin'**
  String get msg8cd6bc18;

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Recycle bin emptied successfully'**
  String get msga4dfc0c6;

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Searching deleted files...'**
  String get msg07d80ac5;

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Permanently Delete'**
  String get msg96d2b75f;

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Recycle bin is empty'**
  String get msg0d824a24;

  /// ui\screens\recycle_bin_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Original Location'**
  String get msg4c478216;

  /// ui\screens\remote_explorer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Copying...'**
  String get msg108feeed;

  /// No description provided for @e17.
  ///
  /// In en, this message translates to:
  /// **'Delete failed: {e}'**
  String e17(Object e);

  /// ui\screens\remote_explorer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Folder Name'**
  String get msga98473f2;

  /// ui\screens\remote_explorer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Root Directory'**
  String get msgc2b9f4b9;

  /// ui\screens\storage_analyzer\app_manager_screen.dart
  ///
  /// In en, this message translates to:
  /// **'App Management'**
  String get msg4805c385;

  /// ui\screens\storage_analyzer\app_manager_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Refresh List'**
  String get msg93bc1f09;

  /// ui\screens\storage_analyzer\app_manager_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Search package name or app name...'**
  String get msg8936ded6;

  /// ui\screens\storage_analyzer\app_manager_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sort by Size'**
  String get msgd8b3fc58;

  /// ui\screens\storage_analyzer\app_manager_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sort Alphabetically'**
  String get msgbe1399f0;

  /// ui\screens\storage_analyzer\app_manager_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Sort by Backup Date'**
  String get msg9ad67f11;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Storage Analysis'**
  String get msga22ddaae;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Rescan Storage'**
  String get msgaae779d4;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Scanning device storage'**
  String get msg7ae97495;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Total Storage'**
  String get msga5e5bf71;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Category Breakdown'**
  String get msg652be256;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Initializing...'**
  String get msgb1a2c3d4;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Reading system memory...'**
  String get msgc2d3e4f5;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Analyzing files, categorizing assets, and reading installed apps space...'**
  String get msge4f5a6b7;

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{size} free'**
  String msgf5a6b7c8(Object size);

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{size} used ({percent}%)'**
  String msga6b7c8d9(Object size, Object percent);

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{percent}% of total storage'**
  String msgb7c8d9e0(Object percent);

  /// ui\screens\storage_analyzer\storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'System / Other'**
  String get msgc8d9e0f1;

  /// Drag drop action dialog snackbar
  ///
  /// In en, this message translates to:
  /// **'Archive \"{name}\" created successfully'**
  String ui_drag_archive_created(Object name);

  /// Drag drop action dialog snackbar
  ///
  /// In en, this message translates to:
  /// **'Failed to create archive: {error}'**
  String ui_drag_archive_failed(Object error);

  /// Settings backup service snackbar
  ///
  /// In en, this message translates to:
  /// **'Settings backed up to Z3nF113/Backups/Settings/'**
  String get ui_backup_success;

  /// Settings backup service snackbar
  ///
  /// In en, this message translates to:
  /// **'Backup failed: {error}'**
  String ui_backup_failed(Object error);

  /// Settings restore snackbar
  ///
  /// In en, this message translates to:
  /// **'Please select a valid .json settings backup file'**
  String get ui_restore_invalid_file;

  /// Settings restore snackbar
  ///
  /// In en, this message translates to:
  /// **'Settings restored successfully!'**
  String get ui_restore_success;

  /// Settings restore snackbar
  ///
  /// In en, this message translates to:
  /// **'Restore failed: {error}'**
  String ui_restore_failed(Object error);

  /// ui\screens\storage_analyzer\widgets\app_batch_action_bar.dart
  ///
  /// In en, this message translates to:
  /// **'Uninstall App'**
  String get msgeb3d7d70;

  /// ui\screens\storage_analyzer\widgets\app_options_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Launch App'**
  String get msg753cdb55;

  /// ui\screens\storage_analyzer\widgets\app_options_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Extract APK'**
  String get apk3;

  /// ui\screens\storage_analyzer\widgets\app_options_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Extracting APK…'**
  String get apk4;

  /// ui\screens\storage_analyzer\widgets\app_options_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'APK extraction failed'**
  String get apk5;

  /// No description provided for @copy_package_name.
  ///
  /// In en, this message translates to:
  /// **'Copy package name'**
  String get copy_package_name;

  /// ui\screens\storage_analyzer\widgets\app_options_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Share APK File'**
  String get apk6;

  /// ui\screens\storage_analyzer\widgets\backup_list_tab.dart
  ///
  /// In en, this message translates to:
  /// **'Share Backup File'**
  String get msga0b18169;

  /// ui\screens\storage_analyzer\widgets\backup_list_tab.dart
  ///
  /// In en, this message translates to:
  /// **'Delete Backup File'**
  String get msgb443cd06;

  /// ui/screens/text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'The file is too large or contains binary data and cannot be opened in the text editor. Please open it another way.'**
  String get ui_text_editor_unopenable;

  /// No description provided for @e20.
  ///
  /// In en, this message translates to:
  /// **'Error loading file: {e}'**
  String e20(Object e);

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'File saved successfully'**
  String get msg24c6ab0f;

  /// No description provided for @count3.
  ///
  /// In en, this message translates to:
  /// **'Replaced {count} occurrences'**
  String count3(Object count);

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Plain Text'**
  String get msgffb01e5b;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose Syntax'**
  String get msg7902d9c0;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Find / Replace'**
  String get msgc856a077;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Save File'**
  String get msg7f2c95cd;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Unlock Zoom'**
  String get msg084e9388;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Word Wrap: On'**
  String get msgf387265a;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Word Wrap: Off'**
  String get msg1045ba75;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Edit Lock: On'**
  String get msg96f0ad7d;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Edit Lock: Off'**
  String get msg349ab61d;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Hide Line Numbers'**
  String get msg0cee3cd1;

  /// No description provided for @selectedlanguage.
  ///
  /// In en, this message translates to:
  /// **'Syntax ({_selectedLanguage})'**
  String selectedlanguage(Object _selectedLanguage);

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Replace with...'**
  String get msg0dac421f;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Replace All'**
  String get msg52709ae1;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Tab'**
  String get msg4ecba8f6;

  /// ui\screens\vault_lock_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enter PIN to unlock wallet'**
  String get pin;

  /// ui\screens\vault_lock_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Private Vault'**
  String get msgbb590f19;

  /// ui\screens\video_player\video_controls_overlay.dart
  ///
  /// In en, this message translates to:
  /// **'Playback Speed'**
  String get msgc16eed0e;

  /// ui\screens\video_player\video_controls_overlay.dart
  ///
  /// In en, this message translates to:
  /// **'Repeat Mode'**
  String get msg1f41f25d;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Establishing secure proxy relay...'**
  String get msg2904d894;

  /// ui\widgets\restricted_folder_banner.dart
  ///
  /// In en, this message translates to:
  /// **'Go Back to Parent'**
  String get msga1b2c3d4;

  /// ui\widgets\restricted_folder_banner.dart
  ///
  /// In en, this message translates to:
  /// **'How to Setup Shizuku?'**
  String get msga1b2c3d5;

  /// ui\main.dart
  ///
  /// In en, this message translates to:
  /// **'Storage Permission Required'**
  String get msga1b2c3d6;

  /// ui\main.dart
  ///
  /// In en, this message translates to:
  /// **'Grant Permission'**
  String get msga1b2c3d7;

  /// Title for media-only permission warning
  ///
  /// In en, this message translates to:
  /// **'Media-Only Permission'**
  String get msg_media_only_permission_title;

  /// Description for media-only permission warning
  ///
  /// In en, this message translates to:
  /// **'Only media file access has been granted. The file manager cannot properly use rename, cut, delete, and other features. Please grant \"All files access\" for full functionality.'**
  String get msg_media_only_permission_desc;

  /// Button text to grant full storage permission
  ///
  /// In en, this message translates to:
  /// **'Grant Full Storage Access'**
  String get msg_grant_full_storage_permission;

  /// ui\main.dart
  ///
  /// In en, this message translates to:
  /// **'Open Settings'**
  String get ui_open_settings;

  /// ui\main.dart
  ///
  /// In en, this message translates to:
  /// **'Storage permission has been permanently denied. Please go to system settings to manually grant file management permission.'**
  String get ui_open_settings_desc;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Internet cloud tunnel online! Temporary link activated.'**
  String get msg2c146598;

  /// No description provided for @type.
  ///
  /// In en, this message translates to:
  /// **'Scan with another device to open {type} immediately.'**
  String type(Object type);

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Internet Share Link'**
  String get msg5345cdce;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Allow other devices on the same Wi-Fi to access, view and stream your files via web browser.'**
  String get wifi;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Copy URL'**
  String get url1;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'QR Code'**
  String get msg22b03c02;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Please ensure other devices are on the same Wi-Fi network, then start the server.'**
  String get wifi1;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Start Web Server'**
  String get msg974465c1;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Generate a secure temporary public tunnel link. Share this link with anyone anywhere on the internet to let them download files at high speed, regardless of file size.'**
  String get msg27d5bd3c;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Temporary share link (valid for 24 hours):'**
  String get msg66a09a42;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Copy Link'**
  String get msg879058ce;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Waiting for incoming internet downloads...'**
  String get msgb77e4adf;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Deactivate Cloud Sharing'**
  String get msga3c80551;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Activate Internet Share Link'**
  String get msg6466e61e;

  /// web_sharing_screen.dart internet tunnel activation failure toast
  ///
  /// In en, this message translates to:
  /// **'Failed to activate Internet share link: {error}'**
  String web_share_internet_failed(String error);

  /// file_manager_provider.dart remote (SMB/WebDAV) directory load failure toast
  ///
  /// In en, this message translates to:
  /// **'Failed to load remote directory: {error}'**
  String ui_remote_load_failed(String error);

  /// ui\widgets\background_operation_progress_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Processing...'**
  String get msg67bd9375;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Renaming files...'**
  String get msg3fa72416;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Please wait, updating folder contents'**
  String get msg7dbbef0e;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Original Name (%)'**
  String get msg1a2d9a44;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Sequential Number (#)'**
  String get msgcb029197;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Three-digit Sequential Number (###)'**
  String get msgb6d8a14f;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Filename without extension ({n})'**
  String n(Object n);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Extension with dot ({de})'**
  String de(Object de);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Name Pattern'**
  String get msg0e9dc63a;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Extension'**
  String get msg4a63edba;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Start Number'**
  String get msga420ad79;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Find Text'**
  String get msg9857973d;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Replace With'**
  String get msg1605701e;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Replace Content'**
  String get msgd35f80c8;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Rename Preview'**
  String get msg32c61dab;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Back to Edit'**
  String get msg92642e0e;

  /// ui\widgets\conflict_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Apply to All Remaining Conflicts'**
  String get msge59e35b5;

  /// ui\widgets\conflict_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Keep Both'**
  String get msg27dfaae5;

  /// ui\widgets\conflict_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Rename File'**
  String get msg6cfbf05d;

  /// ui\widgets\create_archive_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Create Archive'**
  String get msg25f747ce;

  /// ui\widgets\create_archive_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Compression Format'**
  String get msged5f808e;

  /// ui\widgets\create_archive_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Split Size (MB, optional)'**
  String get mb;

  /// ui\widgets\create_archive_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Leave empty to create single archive'**
  String get msgac52af6a;

  /// ui\widgets\create_archive_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Create separate archive for each file'**
  String get msgdf2ef7f5;

  /// ui\widgets\directory_tab_bar.dart
  ///
  /// In en, this message translates to:
  /// **'New Tab'**
  String get msgb52d4a73;

  /// ui\widgets\directory_tab_bar.dart
  ///
  /// In en, this message translates to:
  /// **'Duplicate Tab'**
  String get msg4e9c344a;

  /// No description provided for @selectedcount.
  ///
  /// In en, this message translates to:
  /// **'{selectedCount} items'**
  String selectedcount(Object selectedCount);

  /// Extract archive dialog title
  ///
  /// In en, this message translates to:
  /// **'Extract to…'**
  String get msg_extract_to;

  /// ui\widgets\extract_archive_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Password (if encrypted)'**
  String get msgff69affd;

  /// ui\widgets\file_item.dart
  ///
  /// In en, this message translates to:
  /// **'1 item'**
  String get msg32a1bd25;

  /// No description provided for @count4.
  ///
  /// In en, this message translates to:
  /// **'{count} items'**
  String count4(Object count);

  /// ui\widgets\file_operation_progress_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Moving files...'**
  String get msg9d69d7a0;

  /// ui\widgets\file_operation_progress_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'remaining'**
  String get ui_time_remaining;

  /// ui\widgets\open_with_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Just Once'**
  String get msgdb75b769;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'Custom'**
  String get msgf1d4ff50;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'No pinned shortcuts. Tap customize to add.'**
  String get msg490ac572;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'Drag handle (=) to rearrange home page icons.'**
  String get msg445a43cb;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'Add Folder/File Shortcut'**
  String get msg944d5ecd;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'Delete Shortcut'**
  String get msg94733bec;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'Restore Location'**
  String get msg5c29ad2f;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'Custom scan location:'**
  String get msg21de5dd7;

  /// ui\widgets\quick_categories_grid.dart
  ///
  /// In en, this message translates to:
  /// **'No custom paths added.'**
  String get msg4bb81f99;

  /// ui\widgets\recent_files_section.dart
  ///
  /// In en, this message translates to:
  /// **'Recent Files'**
  String get msg54355dd8;

  /// ui\widgets\restricted_folder_banner.dart
  ///
  /// In en, this message translates to:
  /// **'Restricted System Folders'**
  String get msgd5eac3a3;

  /// ui\widgets\restricted_folder_banner.dart
  ///
  /// In en, this message translates to:
  /// **'Android 11+ restricts standard access to Android/data and Android/obb folders to protect app data. To view and modify these files, Z3nF113 needs advanced permissions.'**
  String get android11androiddataandroidobbz3nf113;

  /// ui\widgets\restricted_folder_banner.dart
  ///
  /// In en, this message translates to:
  /// **'Use Root Access (Superuser)'**
  String get root;

  /// ui\widgets\restricted_folder_banner.dart
  ///
  /// In en, this message translates to:
  /// **'Grant Shizuku Access (No Root Required)'**
  String get shizukuroot;

  /// ui\widgets\selection_action_bar.dart
  ///
  /// In en, this message translates to:
  /// **'Unpinned selected items'**
  String get msga9b87614;

  /// ui\widgets\selection_action_bar.dart
  ///
  /// In en, this message translates to:
  /// **'Calculating size...'**
  String get msg3be9abab;

  /// ui\widgets\selection_action_bar.dart
  ///
  /// In en, this message translates to:
  /// **'Selected path:'**
  String get msg7704aa2c;

  /// No description provided for @label1.
  ///
  /// In en, this message translates to:
  /// **'Copied {label} to clipboard'**
  String label1(Object label);

  /// No description provided for @path.
  ///
  /// In en, this message translates to:
  /// **'Path does not exist: {path}'**
  String path(Object path);

  /// ui\widgets\z3nf113_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Remote'**
  String get msgf13fc21c;

  /// ui\widgets\z3nf113_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Add Remote Connection'**
  String get msg41e625d1;

  /// ui\widgets\z3nf113_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Light Mode'**
  String get msg8755e992;

  /// ui\widgets\z3nf113_drawer.dart
  ///
  /// In en, this message translates to:
  /// **'Premium Media Suite'**
  String get msgeef7e30c;

  /// No description provided for @msg30d17f96.
  ///
  /// In en, this message translates to:
  /// **'Key Highlights'**
  String get msg30d17f96;

  /// No description provided for @msgaba638c4.
  ///
  /// In en, this message translates to:
  /// **'Vault Security'**
  String get msgaba638c4;

  /// No description provided for @msgd309e9ea.
  ///
  /// In en, this message translates to:
  /// **'Server Center'**
  String get msgd309e9ea;

  /// No description provided for @msg305734ce.
  ///
  /// In en, this message translates to:
  /// **'Changelog'**
  String get msg305734ce;

  /// No description provided for @cat_images.
  ///
  /// In en, this message translates to:
  /// **'Images'**
  String get cat_images;

  /// No description provided for @cat_videos.
  ///
  /// In en, this message translates to:
  /// **'Videos'**
  String get cat_videos;

  /// No description provided for @cat_audios.
  ///
  /// In en, this message translates to:
  /// **'Audio'**
  String get cat_audios;

  /// No description provided for @cat_documents.
  ///
  /// In en, this message translates to:
  /// **'Documents'**
  String get cat_documents;

  /// No description provided for @cat_downloads.
  ///
  /// In en, this message translates to:
  /// **'Downloads'**
  String get cat_downloads;

  /// No description provided for @cat_screenshots.
  ///
  /// In en, this message translates to:
  /// **'Screenshots'**
  String get cat_screenshots;

  /// No description provided for @cat_recent.
  ///
  /// In en, this message translates to:
  /// **'Recent'**
  String get cat_recent;

  /// No description provided for @cat_network.
  ///
  /// In en, this message translates to:
  /// **'Remote'**
  String get cat_network;

  /// No description provided for @cat_apps.
  ///
  /// In en, this message translates to:
  /// **'Apps'**
  String get cat_apps;

  /// No description provided for @cat_settings.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get cat_settings;

  /// No description provided for @cat_storage.
  ///
  /// In en, this message translates to:
  /// **'Space'**
  String get cat_storage;

  /// No description provided for @cat_manage.
  ///
  /// In en, this message translates to:
  /// **'Manage'**
  String get cat_manage;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clean'**
  String get cat_clean;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Junk Cleaner'**
  String get junk_clean_title;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Scanning junk files…'**
  String get junk_clean_scanning;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{size} can be freed'**
  String junk_clean_scannable(Object size);

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clean'**
  String get junk_clean_button;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clean junk files'**
  String get junk_clean_confirm_title;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'App cache and temporary files will be cleaned, freeing about {size}. Backups, crash reports and received files are kept.'**
  String junk_clean_confirm_body(Object size);

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'App cache (thumbnails, remote cache)'**
  String get junk_clean_cache_item;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Temporary files (download leftovers)'**
  String get junk_clean_temp_item;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Freed {size}'**
  String junk_clean_done(Object size);

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No junk files to clean'**
  String get junk_clean_none;

  /// ui/screens/storage_analyzer/storage_analyzer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clean failed, please try again later'**
  String get junk_clean_failed;

  /// Vault shortcut category label
  ///
  /// In en, this message translates to:
  /// **'Vault'**
  String get cat_vault;

  /// No description provided for @cat_quick_categories.
  ///
  /// In en, this message translates to:
  /// **'Categories'**
  String get cat_quick_categories;

  /// No description provided for @ui_nav.
  ///
  /// In en, this message translates to:
  /// **'Local'**
  String get ui_nav;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Rename failed: {e}'**
  String e25(Object e);

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Failed to open: {e}'**
  String e26(Object e);

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Rename failed'**
  String get rename_failed;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Delete failed'**
  String get delete_failed;

  /// ui\screens\html_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Reload'**
  String get reload_page;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Display settings'**
  String get display_settings;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Empty table'**
  String get empty_table;

  /// ui\screens\text_editor_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Find...'**
  String get find_hint;

  /// ui\screens\video_player\video_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Volume'**
  String get volume;

  /// ui\screens\video_player\video_controls_overlay.dart
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get mute;

  /// ui\screens\video_player\video_controls_overlay.dart
  ///
  /// In en, this message translates to:
  /// **'Unmute'**
  String get unmute;

  /// ui\screens\video_player\video_controls_overlay.dart
  ///
  /// In en, this message translates to:
  /// **'Fullscreen'**
  String get fullscreen;

  /// ui\screens\video_player\video_controls_overlay.dart
  ///
  /// In en, this message translates to:
  /// **'Exit fullscreen'**
  String get exit_fullscreen;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'Cannot access the selected restricted-directory files. Please make sure Android/data access is authorized.'**
  String get restricted_dir_unauthorized;

  /// providers\file_manager_provider.dart
  ///
  /// In en, this message translates to:
  /// **'TAR.ZSTD and TAR.LZ4 are highly memory-intensive and optimized for files under 600MB. Please use ZIP or TAR for larger files.'**
  String get tar_zstd_size_warning;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Port'**
  String get port_label;

  /// ui\screens\web_sharing_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Range: 1024 - 65535'**
  String get port_range_hint;

  /// ui\screens\image_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Image'**
  String get image_fallback_title;

  /// ui\screens\video_player\video_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Video'**
  String get video_fallback_title;

  /// ui\screens\video_player\video_player_screen.dart
  ///
  /// In en, this message translates to:
  /// **'External'**
  String get external_subtitle_track;

  /// android\DesktopLyricService.kt
  ///
  /// In en, this message translates to:
  /// **'Failed to show overlay: {e}'**
  String desktop_lyric_overlay_failed(Object e);

  /// Install package status badge shown under the file icon
  ///
  /// In en, this message translates to:
  /// **'Installed'**
  String get install_status_installed;

  /// Install package status badge shown under the file icon
  ///
  /// In en, this message translates to:
  /// **'Not installed'**
  String get install_status_not_installed;

  /// No description provided for @ui_backup_passphrase_title.
  ///
  /// In en, this message translates to:
  /// **'Backup passphrase'**
  String get ui_backup_passphrase_title;

  /// No description provided for @ui_backup_passphrase_hint.
  ///
  /// In en, this message translates to:
  /// **'Enter a passphrase to encrypt sensitive data in the backup (remote connection passwords, vault passwords, etc.). Leave empty to exclude sensitive data; you will need to reconfigure it after restore.'**
  String get ui_backup_passphrase_hint;

  /// No description provided for @ui_backup_encrypt_option.
  ///
  /// In en, this message translates to:
  /// **'Encrypt this backup (set a passphrase)'**
  String get ui_backup_encrypt_option;

  /// No description provided for @ui_backup_passphrase_empty.
  ///
  /// In en, this message translates to:
  /// **'Passphrase cannot be empty. Please enter one or uncheck encryption.'**
  String get ui_backup_passphrase_empty;

  /// No description provided for @ui_restore_passphrase_title.
  ///
  /// In en, this message translates to:
  /// **'Enter backup passphrase'**
  String get ui_restore_passphrase_title;

  /// No description provided for @ui_restore_passphrase_hint.
  ///
  /// In en, this message translates to:
  /// **'This backup contains encrypted sensitive data. Enter the passphrase to restore it; skipping means you must reconfigure passwords manually after restore.'**
  String get ui_restore_passphrase_hint;

  /// No description provided for @ui_backup_passphrase_wrong.
  ///
  /// In en, this message translates to:
  /// **'Wrong passphrase, try again'**
  String get ui_backup_passphrase_wrong;

  /// No description provided for @ui_restore_passphrase_required.
  ///
  /// In en, this message translates to:
  /// **'Restore cancelled: this backup is encrypted and requires the correct passphrase to restore.'**
  String get ui_restore_passphrase_required;

  /// No description provided for @ui_cut_paste_hint.
  ///
  /// In en, this message translates to:
  /// **'Cut = move; clipboard clears after paste'**
  String get ui_cut_paste_hint;

  /// No description provided for @ui_search_in_settings.
  ///
  /// In en, this message translates to:
  /// **'Search in settings'**
  String get ui_search_in_settings;

  /// No description provided for @ui_search_group_nav.
  ///
  /// In en, this message translates to:
  /// **'Navigation'**
  String get ui_search_group_nav;

  /// No description provided for @ui_recycle_bin.
  ///
  /// In en, this message translates to:
  /// **'Recycle Bin'**
  String get ui_recycle_bin;

  /// No description provided for @ui_dark_mode.
  ///
  /// In en, this message translates to:
  /// **'Dark Mode'**
  String get ui_dark_mode;

  /// No description provided for @ui_personalize_settings.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get ui_personalize_settings;

  /// No description provided for @ui_compress.
  ///
  /// In en, this message translates to:
  /// **'Compress'**
  String get ui_compress;

  /// No description provided for @ui_copy.
  ///
  /// In en, this message translates to:
  /// **'Copy'**
  String get ui_copy;

  /// No description provided for @ui_cut.
  ///
  /// In en, this message translates to:
  /// **'Cut'**
  String get ui_cut;

  /// Drag drop action dialog
  ///
  /// In en, this message translates to:
  /// **'Move'**
  String get ui_move;

  /// Drag drop action dialog confirm button
  ///
  /// In en, this message translates to:
  /// **'Apply'**
  String get ui_apply;

  /// No description provided for @ui_delete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get ui_delete;

  /// Select all items
  ///
  /// In en, this message translates to:
  /// **'Select All'**
  String get ui_select_all;

  /// No description provided for @ui_cancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get ui_cancel;

  /// No description provided for @ui_confirm.
  ///
  /// In en, this message translates to:
  /// **'Confirm'**
  String get ui_confirm;

  /// No description provided for @ui_properties.
  ///
  /// In en, this message translates to:
  /// **'Properties'**
  String get ui_properties;

  /// No description provided for @ui_open.
  ///
  /// In en, this message translates to:
  /// **'Open'**
  String get ui_open;

  /// No description provided for @ui_close.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get ui_close;

  /// No description provided for @ui_more.
  ///
  /// In en, this message translates to:
  /// **'More'**
  String get ui_more;

  /// No description provided for @ui_appearance_theme.
  ///
  /// In en, this message translates to:
  /// **'Appearance & Theme'**
  String get ui_appearance_theme;

  /// No description provided for @ui_list_layout_style.
  ///
  /// In en, this message translates to:
  /// **'List & Layout Style'**
  String get ui_list_layout_style;

  /// No description provided for @ui_no_settings_found.
  ///
  /// In en, this message translates to:
  /// **'No settings found'**
  String get ui_no_settings_found;

  /// No description provided for @ui_show_action_bar.
  ///
  /// In en, this message translates to:
  /// **'Show Action Bar'**
  String get ui_show_action_bar;

  /// No description provided for @ui_show_remote_cloud_badge.
  ///
  /// In en, this message translates to:
  /// **'Show Remote Cloud Badge'**
  String get ui_show_remote_cloud_badge;

  /// No description provided for @msg_remote_cloud_badge.
  ///
  /// In en, this message translates to:
  /// **'Show a cloud icon on remote files and folders in the browser to tell them apart from local ones'**
  String get msg_remote_cloud_badge;

  /// No description provided for @ui_use_24h_format.
  ///
  /// In en, this message translates to:
  /// **'Use 24-Hour Format'**
  String get ui_use_24h_format;

  /// No description provided for @ui_show_folder_contents_count.
  ///
  /// In en, this message translates to:
  /// **'Show Folder Contents Count'**
  String get ui_show_folder_contents_count;

  /// Set current folder as home directory
  ///
  /// In en, this message translates to:
  /// **'Set as Home'**
  String get ui_set_as_home;

  /// No description provided for @ui_show_folder_size.
  ///
  /// In en, this message translates to:
  /// **'Show Folder Size'**
  String get ui_show_folder_size;

  /// No description provided for @ui_show_bottom_action_bar.
  ///
  /// In en, this message translates to:
  /// **'Navigation Bar Position'**
  String get ui_show_bottom_action_bar;

  /// No description provided for @ui_hide_action_text.
  ///
  /// In en, this message translates to:
  /// **'Hide Action Bar Text Labels'**
  String get ui_hide_action_text;

  /// No description provided for @ui_show_media_previews.
  ///
  /// In en, this message translates to:
  /// **'Local Media Thumbnails'**
  String get ui_show_media_previews;

  /// No description provided for @ui_adaptive_multiline_names.
  ///
  /// In en, this message translates to:
  /// **'Adaptive Multi-line File Names'**
  String get ui_adaptive_multiline_names;

  /// No description provided for @ui_show_action_menu_buttons.
  ///
  /// In en, this message translates to:
  /// **'Show Action Menu Buttons'**
  String get ui_show_action_menu_buttons;

  /// No description provided for @ui_action_menu_subtitle.
  ///
  /// In en, this message translates to:
  /// **'Choose display mode for the three-dot menu button. When off, no three-dot button appears beside files and folders.'**
  String get ui_action_menu_subtitle;

  /// No description provided for @ui_action_menu_mode_all.
  ///
  /// In en, this message translates to:
  /// **'Show in All Modes'**
  String get ui_action_menu_mode_all;

  /// No description provided for @ui_action_menu_mode_single.
  ///
  /// In en, this message translates to:
  /// **'Single Window Mode Only'**
  String get ui_action_menu_mode_single;

  /// No description provided for @ui_action_menu_mode_dual.
  ///
  /// In en, this message translates to:
  /// **'Dual Window Mode Only'**
  String get ui_action_menu_mode_dual;

  /// Settings: date & time format
  ///
  /// In en, this message translates to:
  /// **'Date & Time Display'**
  String get ui_time_date_format;

  /// Dialog title: select date & time format
  ///
  /// In en, this message translates to:
  /// **'Select Date & Time Format'**
  String get ui_select_time_date_format;

  /// Picker section: date format
  ///
  /// In en, this message translates to:
  /// **'Date Format'**
  String get ui_date_format;

  /// Picker section: time format
  ///
  /// In en, this message translates to:
  /// **'Time Format'**
  String get ui_time_format;

  /// Date format: day/month/year
  ///
  /// In en, this message translates to:
  /// **'Day/Month/Year'**
  String get ui_date_fmt_dmy;

  /// Date format: month/day/year
  ///
  /// In en, this message translates to:
  /// **'Month/Day/Year'**
  String get ui_date_fmt_mdy;

  /// Date format: year/month/day
  ///
  /// In en, this message translates to:
  /// **'Year/Month/Day'**
  String get ui_date_fmt_ymd;

  /// Time format: 12-hour AM/PM
  ///
  /// In en, this message translates to:
  /// **'12-hour (AM/PM)'**
  String get ui_time_fmt_12h;

  /// Time format: 24-hour
  ///
  /// In en, this message translates to:
  /// **'24-hour'**
  String get ui_time_fmt_24h;

  /// Dialog title: select three-dot button display mode
  ///
  /// In en, this message translates to:
  /// **'Select Display Mode'**
  String get ui_select_action_menu_mode;

  /// No description provided for @ui_enable_drag_drop.
  ///
  /// In en, this message translates to:
  /// **'Enable Drag & Drop'**
  String get ui_enable_drag_drop;

  /// No description provided for @ui_confirm_drag_drop.
  ///
  /// In en, this message translates to:
  /// **'Confirm Drag & Drop'**
  String get ui_confirm_drag_drop;

  /// No description provided for @ui_enable_multi_tabs.
  ///
  /// In en, this message translates to:
  /// **'Enable Multiple Tabs'**
  String get ui_enable_multi_tabs;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Multiple Tabs Scope'**
  String get ui_multi_tab_scope_title;

  /// more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Single Window Only'**
  String get ui_multi_tab_scope_single_only;

  /// more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Dual Window Only'**
  String get ui_multi_tab_scope_split_only;

  /// more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'All Windows'**
  String get ui_multi_tab_scope_all;

  /// more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enable multiple tabs only in dual-window split mode'**
  String get ui_multi_tab_scope_split_only_desc;

  /// more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enable multiple tabs in both single and dual-window modes'**
  String get ui_multi_tab_scope_all_desc;

  /// more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Choose where multiple tabs take effect'**
  String get ui_multi_tab_scope_subtitle;

  /// No description provided for @ui_enable_split_screen.
  ///
  /// In en, this message translates to:
  /// **'Enable Split Screen'**
  String get ui_enable_split_screen;

  /// network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Password Authentication'**
  String get ui_password_auth;

  /// network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'SSH Key Authentication'**
  String get ui_ssh_key_auth;

  /// network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Passphrase'**
  String get ui_passphrase;

  /// network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Optional'**
  String get ui_optional;

  /// network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Only required if the private key is passphrase-protected'**
  String get ui_ssh_key_password_hint;

  /// No description provided for @ui_single_window.
  ///
  /// In en, this message translates to:
  /// **'Single Window'**
  String get ui_single_window;

  /// No description provided for @ui_dual_window.
  ///
  /// In en, this message translates to:
  /// **'Dual Window'**
  String get ui_dual_window;

  /// No description provided for @ui_swap_panes.
  ///
  /// In en, this message translates to:
  /// **'Swap panes'**
  String get ui_swap_panes;

  /// No description provided for @ui_filter_by_category.
  ///
  /// In en, this message translates to:
  /// **'Filter by Category'**
  String get ui_filter_by_category;

  /// No description provided for @ui_all_files.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get ui_all_files;

  /// No description provided for @ui_filter_others.
  ///
  /// In en, this message translates to:
  /// **'Others'**
  String get ui_filter_others;

  /// No description provided for @ui_filter_dot_prefixed_title.
  ///
  /// In en, this message translates to:
  /// **'Exclude dot-prefixed files (trash)'**
  String get ui_filter_dot_prefixed_title;

  /// No description provided for @ui_filter_dot_prefixed_desc.
  ///
  /// In en, this message translates to:
  /// **'Filter files and folders whose names start with a dot (e.g. recycle bins). Turn off to view hidden items as usual.'**
  String get ui_filter_dot_prefixed_desc;

  /// No description provided for @ui_remember_filter.
  ///
  /// In en, this message translates to:
  /// **'Remember filter'**
  String get ui_remember_filter;

  /// No description provided for @msg_remember_filter_desc.
  ///
  /// In en, this message translates to:
  /// **'Effective only for this session when off'**
  String get msg_remember_filter_desc;

  /// No description provided for @ui_app_icon.
  ///
  /// In en, this message translates to:
  /// **'App Icon'**
  String get ui_app_icon;

  /// No description provided for @ui_emerald_green.
  ///
  /// In en, this message translates to:
  /// **'Neon Cyan'**
  String get ui_emerald_green;

  /// No description provided for @ui_deep_red.
  ///
  /// In en, this message translates to:
  /// **'Deep Red'**
  String get ui_deep_red;

  /// No description provided for @ui_square.
  ///
  /// In en, this message translates to:
  /// **'Square'**
  String get ui_square;

  /// No description provided for @ui_circle.
  ///
  /// In en, this message translates to:
  /// **'Circle'**
  String get ui_circle;

  /// No description provided for @ui_1_day_after.
  ///
  /// In en, this message translates to:
  /// **'1 day later'**
  String get ui_1_day_after;

  /// No description provided for @ui_no_auto_clean.
  ///
  /// In en, this message translates to:
  /// **'No auto clean'**
  String get ui_no_auto_clean;

  /// No description provided for @ui_clear_remote_cache.
  ///
  /// In en, this message translates to:
  /// **'Clear Remote Cache'**
  String get ui_clear_remote_cache;

  /// No description provided for @ui_view_cache_dir.
  ///
  /// In en, this message translates to:
  /// **'View Cache Directory'**
  String get ui_view_cache_dir;

  /// No description provided for @ui_remote_media_thumbnail.
  ///
  /// In en, this message translates to:
  /// **'Remote Media Thumbnails'**
  String get ui_remote_media_thumbnail;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom Font ({name})'**
  String ui_custom_font_with_name(Object name);

  /// No description provided for @ui_import_custom_font.
  ///
  /// In en, this message translates to:
  /// **'Import Custom Font File (.ttf/.otf)'**
  String get ui_import_custom_font;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom font \"{name}\" applied successfully!'**
  String ui_custom_font_applied(Object name);

  /// No description provided for @ui_invalid_file_type.
  ///
  /// In en, this message translates to:
  /// **'Invalid File Type'**
  String get ui_invalid_file_type;

  /// No description provided for @ui_language.
  ///
  /// In en, this message translates to:
  /// **'Language'**
  String get ui_language;

  /// No description provided for @ui_follow_system.
  ///
  /// In en, this message translates to:
  /// **'Auto (Follow System)'**
  String get ui_follow_system;

  /// No description provided for @ui_follow_system_font.
  ///
  /// In en, this message translates to:
  /// **'Follow System Font'**
  String get ui_follow_system_font;

  /// No description provided for @ui_follow_system_font_desc.
  ///
  /// In en, this message translates to:
  /// **'Use the font currently shown by the system, including one selected in system settings or the theme.'**
  String get ui_follow_system_font_desc;

  /// No description provided for @ui_hide_nav_labels.
  ///
  /// In en, this message translates to:
  /// **'Hide Nav Bar Labels'**
  String get ui_hide_nav_labels;

  /// No description provided for @ui_reset_default_viewers.
  ///
  /// In en, this message translates to:
  /// **'Reset Default File Viewers'**
  String get ui_reset_default_viewers;

  /// No description provided for @ui_trailing_info_when_hidden.
  ///
  /// In en, this message translates to:
  /// **'Trailing Info When Menu Hidden'**
  String get ui_trailing_info_when_hidden;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Go Up'**
  String get ui_go_up;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{prefix} · {count} items'**
  String ui_cut_copy_items(String prefix, int count);

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Clear'**
  String get ui_clear;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Paste'**
  String get ui_paste;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'File name'**
  String get ui_file_name;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Create'**
  String get ui_create;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Layout Mode'**
  String get ui_layout_mode;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Grid View'**
  String get ui_grid_view;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Name (A-Z)'**
  String get ui_name_asc;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Newest'**
  String get ui_newest;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Oldest'**
  String get ui_oldest;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Size (Small)'**
  String get ui_size_small;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Type'**
  String get ui_type;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Storage Volume'**
  String get ui_storage_volume;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Browse'**
  String get ui_browse;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'New'**
  String get ui_new;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Folders: {count}'**
  String ui_folders_count(int count);

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Files: {count}'**
  String ui_files_count(int count);

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Images Only'**
  String get ui_images_only;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Videos Only'**
  String get ui_videos_only;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show Folders'**
  String get ui_show_folders;

  /// directory_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Files'**
  String get ui_files;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get ui_done;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Name'**
  String get ui_name;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Path'**
  String get ui_path;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Size'**
  String get ui_size;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Permissions'**
  String get ui_permissions;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Contains'**
  String get ui_contains;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Extract'**
  String get ui_extract;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Pin to Top'**
  String get ui_pin_to_top;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Pinned selected items'**
  String get ui_pinned_selected;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Default scan locations:'**
  String get ui_default_scan_locations;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Exclude Location'**
  String get ui_exclude_location;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Add Custom Path'**
  String get ui_add_custom_path;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Added {count} custom paths'**
  String ui_added_custom_paths(int count);

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Close Tab'**
  String get ui_close_tab;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Double-tap to close this tab'**
  String get ui_close_tab_hint;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Close All Tabs'**
  String get ui_close_all_tabs;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Close current tab'**
  String get ui_close_current_tab;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'No {title} found'**
  String ui_not_found_title(String title);

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Oldest First'**
  String get ui_oldest_first;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Sort Options'**
  String get ui_sort_options;

  /// media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show Player Controller'**
  String get ui_show_player_controller;

  /// No description provided for @ui_scanning_category.
  ///
  /// In en, this message translates to:
  /// **'Scanning default folders… Loaded items remain accessible'**
  String get ui_scanning_category;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get ui_refresh;

  /// media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Refresh complete'**
  String get ui_refresh_done;

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'{count} Selected'**
  String ui_selected_count(int count);

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Copied {count} items to clipboard'**
  String ui_copied_count(int count);

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'Cut {count} items to clipboard'**
  String ui_cut_count(int count);

  /// ui widgets
  ///
  /// In en, this message translates to:
  /// **'File'**
  String get ui_file;

  /// No description provided for @ui_backup_settings.
  ///
  /// In en, this message translates to:
  /// **'Start backup'**
  String get ui_backup_settings;

  /// No description provided for @ui_restore_settings.
  ///
  /// In en, this message translates to:
  /// **'Start restore'**
  String get ui_restore_settings;

  /// No description provided for @ui_backup_info.
  ///
  /// In en, this message translates to:
  /// **'Backup Info'**
  String get ui_backup_info;

  /// No description provided for @ui_backup_file.
  ///
  /// In en, this message translates to:
  /// **'Backup File'**
  String get ui_backup_file;

  /// No description provided for @ui_remote_connection.
  ///
  /// In en, this message translates to:
  /// **'Remote Connection'**
  String get ui_remote_connection;

  /// No description provided for @ui_step_n_of_3.
  ///
  /// In en, this message translates to:
  /// **'Step {step} / 3'**
  String ui_step_n_of_3(Object step);

  /// No description provided for @ui_choose_network_service.
  ///
  /// In en, this message translates to:
  /// **'Choose Network Service'**
  String get ui_choose_network_service;

  /// No description provided for @ui_connection_name.
  ///
  /// In en, this message translates to:
  /// **'Connection Name'**
  String get ui_connection_name;

  /// No description provided for @ui_protocol.
  ///
  /// In en, this message translates to:
  /// **'Protocol'**
  String get ui_protocol;

  /// No description provided for @ui_port.
  ///
  /// In en, this message translates to:
  /// **'Port'**
  String get ui_port;

  /// No description provided for @ui_path_label.
  ///
  /// In en, this message translates to:
  /// **'Path'**
  String get ui_path_label;

  /// No description provided for @ui_username_optional.
  ///
  /// In en, this message translates to:
  /// **'Username (Optional)'**
  String get ui_username_optional;

  /// No description provided for @ui_share_name_optional.
  ///
  /// In en, this message translates to:
  /// **'Share Name (Optional)'**
  String get ui_share_name_optional;

  /// No description provided for @ui_share_name_hint.
  ///
  /// In en, this message translates to:
  /// **'e.g., /Public or leave empty to auto-detect'**
  String get ui_share_name_hint;

  /// No description provided for @ui_smb_desc.
  ///
  /// In en, this message translates to:
  /// **'Local Area Network & SMB NAS Share'**
  String get ui_smb_desc;

  /// No description provided for @ui_connection_suffix.
  ///
  /// In en, this message translates to:
  /// **'Connection'**
  String get ui_connection_suffix;

  /// No description provided for @ui_back.
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get ui_back;

  /// No description provided for @ui_web_share.
  ///
  /// In en, this message translates to:
  /// **'Web Share'**
  String get ui_web_share;

  /// No description provided for @ui_network.
  ///
  /// In en, this message translates to:
  /// **'Remote'**
  String get ui_network;

  /// No description provided for @ui_caching.
  ///
  /// In en, this message translates to:
  /// **'Caching, please wait...'**
  String get ui_caching;

  /// No description provided for @ui_username.
  ///
  /// In en, this message translates to:
  /// **'Username'**
  String get ui_username;

  /// No description provided for @ui_anonymous.
  ///
  /// In en, this message translates to:
  /// **'Anonymous'**
  String get ui_anonymous;

  /// No description provided for @ui_start.
  ///
  /// In en, this message translates to:
  /// **'Start'**
  String get ui_start;

  /// No description provided for @ui_stop.
  ///
  /// In en, this message translates to:
  /// **'Stop'**
  String get ui_stop;

  /// No description provided for @ui_connected.
  ///
  /// In en, this message translates to:
  /// **'Connected'**
  String get ui_connected;

  /// No description provided for @ui_activated.
  ///
  /// In en, this message translates to:
  /// **'Activated'**
  String get ui_activated;

  /// No description provided for @ui_web_sharing_center.
  ///
  /// In en, this message translates to:
  /// **'Web Sharing Center'**
  String get ui_web_sharing_center;

  /// No description provided for @ui_local_web_share.
  ///
  /// In en, this message translates to:
  /// **'Local Web Share'**
  String get ui_local_web_share;

  /// No description provided for @ui_http_local_share_server.
  ///
  /// In en, this message translates to:
  /// **'HTTP Local Share Server'**
  String get ui_http_local_share_server;

  /// No description provided for @ui_server_idle.
  ///
  /// In en, this message translates to:
  /// **'Server Idle'**
  String get ui_server_idle;

  /// No description provided for @ui_pick_files_folders.
  ///
  /// In en, this message translates to:
  /// **'Select Files and Folders'**
  String get ui_pick_files_folders;

  /// No description provided for @ui_search_obfuscated.
  ///
  /// In en, this message translates to:
  /// **'Search obfuscated files...'**
  String get ui_search_obfuscated;

  /// No description provided for @ui_global_search.
  ///
  /// In en, this message translates to:
  /// **'Global Search'**
  String get ui_global_search;

  /// No description provided for @ui_all.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get ui_all;

  /// No description provided for @ui_folders.
  ///
  /// In en, this message translates to:
  /// **'Folders'**
  String get ui_folders;

  /// No description provided for @ui_images.
  ///
  /// In en, this message translates to:
  /// **'Images'**
  String get ui_images;

  /// No description provided for @ui_videos.
  ///
  /// In en, this message translates to:
  /// **'Videos'**
  String get ui_videos;

  /// No description provided for @ui_audio.
  ///
  /// In en, this message translates to:
  /// **'Audio'**
  String get ui_audio;

  /// No description provided for @ui_documents.
  ///
  /// In en, this message translates to:
  /// **'Documents'**
  String get ui_documents;

  /// No description provided for @ui_copied_n_items.
  ///
  /// In en, this message translates to:
  /// **'Copied {count} item(s) to clipboard'**
  String ui_copied_n_items(Object count);

  /// No description provided for @ui_cut_n_items.
  ///
  /// In en, this message translates to:
  /// **'Cut {count} item(s) to clipboard'**
  String ui_cut_n_items(Object count);

  /// No description provided for @ui_copy_tooltip.
  ///
  /// In en, this message translates to:
  /// **'Copy'**
  String get ui_copy_tooltip;

  /// No description provided for @ui_cut_tooltip.
  ///
  /// In en, this message translates to:
  /// **'Cut'**
  String get ui_cut_tooltip;

  /// No description provided for @ui_delete_tooltip.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get ui_delete_tooltip;

  /// No description provided for @ui_search_this_folder.
  ///
  /// In en, this message translates to:
  /// **'Search this folder'**
  String get ui_search_this_folder;

  /// No description provided for @ui_search_files_subfolders_in.
  ///
  /// In en, this message translates to:
  /// **'Search files and subfolders in: {path}'**
  String ui_search_files_subfolders_in(Object path);

  /// No description provided for @ui_no_results.
  ///
  /// In en, this message translates to:
  /// **'No results found'**
  String get ui_no_results;

  /// No description provided for @ui_no_match_for.
  ///
  /// In en, this message translates to:
  /// **'No matches found for \"{query}\"'**
  String ui_no_match_for(Object query);

  /// No description provided for @ui_n_selected.
  ///
  /// In en, this message translates to:
  /// **'{count} selected ({size})'**
  String ui_n_selected(Object count, Object size);

  /// No description provided for @ui_select_language_title.
  ///
  /// In en, this message translates to:
  /// **'Select Language'**
  String get ui_select_language_title;

  /// No description provided for @ui_select_language_desc.
  ///
  /// In en, this message translates to:
  /// **'Please select your preferred language'**
  String get ui_select_language_desc;

  /// No description provided for @msgDefaultZoom.
  ///
  /// In en, this message translates to:
  /// **'Default Zoom ({fontSize}pt)'**
  String msgDefaultZoom(Object fontSize);

  /// No description provided for @msgLockZoom.
  ///
  /// In en, this message translates to:
  /// **'Lock Zoom'**
  String get msgLockZoom;

  /// No description provided for @ui_background.
  ///
  /// In en, this message translates to:
  /// **'Background'**
  String get ui_background;

  /// No description provided for @ui_archive_name.
  ///
  /// In en, this message translates to:
  /// **'Archive Name'**
  String get ui_archive_name;

  /// No description provided for @ui_compression_level.
  ///
  /// In en, this message translates to:
  /// **'Compression Level'**
  String get ui_compression_level;

  /// No description provided for @ui_delete_source_after.
  ///
  /// In en, this message translates to:
  /// **'Delete source files after completion'**
  String get ui_delete_source_after;

  /// No description provided for @ui_no_compression.
  ///
  /// In en, this message translates to:
  /// **'None (Store only)'**
  String get ui_no_compression;

  /// No description provided for @ui_fast.
  ///
  /// In en, this message translates to:
  /// **'Fast'**
  String get ui_fast;

  /// No description provided for @ui_standard.
  ///
  /// In en, this message translates to:
  /// **'Standard'**
  String get ui_standard;

  /// No description provided for @ui_maximum.
  ///
  /// In en, this message translates to:
  /// **'Maximum'**
  String get ui_maximum;

  /// No description provided for @ui_new_txt.
  ///
  /// In en, this message translates to:
  /// **'New Text File'**
  String get ui_new_txt;

  /// No description provided for @ui_save_as.
  ///
  /// In en, this message translates to:
  /// **'Save As'**
  String get ui_save_as;

  /// No description provided for @ui_undo.
  ///
  /// In en, this message translates to:
  /// **'Undo'**
  String get ui_undo;

  /// No description provided for @ui_redo.
  ///
  /// In en, this message translates to:
  /// **'Redo'**
  String get ui_redo;

  /// No description provided for @ui_add_selected.
  ///
  /// In en, this message translates to:
  /// **'Add Selected ({count})'**
  String ui_add_selected(Object count);

  /// Button label to confirm use of the selected items with count
  ///
  /// In en, this message translates to:
  /// **'Use Selected ({count})'**
  String ui_pin_selected(Object count);

  /// Title shown when a file conflict is detected
  ///
  /// In en, this message translates to:
  /// **'File Already Exists'**
  String get msg_file_exists;

  /// Description shown when a file conflict is detected
  ///
  /// In en, this message translates to:
  /// **'A file with the same name \"{fileName}\" already exists in the destination folder. How would you like to proceed?'**
  String msg_file_exists_desc(String fileName);

  /// Label for the existing file in conflict dialog
  ///
  /// In en, this message translates to:
  /// **'Existing File'**
  String get msg_existing_file;

  /// Button to cancel paste operation in conflict dialog
  ///
  /// In en, this message translates to:
  /// **'Cancel Paste'**
  String get msg_cancel_paste;

  /// Button to skip file in conflict dialog
  ///
  /// In en, this message translates to:
  /// **'Skip'**
  String get msg_skip_file;

  /// Button to overwrite file in conflict dialog
  ///
  /// In en, this message translates to:
  /// **'Overwrite'**
  String get msg_overwrite_file;

  /// Badge indicating a file is newer in conflict dialog
  ///
  /// In en, this message translates to:
  /// **'Newer'**
  String get msg_newer;

  /// Label for new file name input in rename dialog
  ///
  /// In en, this message translates to:
  /// **'New File Name'**
  String get msg_new_file_name;

  /// Vault restore success message
  ///
  /// In en, this message translates to:
  /// **'Restored \"{name}\" to its original location.'**
  String msg_restored(Object name);

  /// Vault restore failed message
  ///
  /// In en, this message translates to:
  /// **'Failed to restore file: {error}'**
  String msg_restore_failed(Object error);

  /// Vault security details dialog title
  ///
  /// In en, this message translates to:
  /// **'Security Details'**
  String get msg_security_details;

  /// Vault restore menu item
  ///
  /// In en, this message translates to:
  /// **'Restore (Unhide)'**
  String get ui_restore_unhide;

  /// Vault permanent delete confirm title
  ///
  /// In en, this message translates to:
  /// **'Permanently Delete?'**
  String get msg_permanent_delete;

  /// Vault permanent delete confirm content
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to permanently delete \"{name}\"? This action cannot be undone.'**
  String msg_permanent_delete_content(Object name);

  /// Vault file deleted message
  ///
  /// In en, this message translates to:
  /// **'File has been permanently deleted.'**
  String get msg_file_deleted;

  /// Vault delete failed message
  ///
  /// In en, this message translates to:
  /// **'Failed to delete file: {error}'**
  String msg_delete_failed(Object error);

  /// Vault original name label
  ///
  /// In en, this message translates to:
  /// **'Original Name'**
  String get msg_original_name;

  /// Vault original path label
  ///
  /// In en, this message translates to:
  /// **'Original Path'**
  String get msg_original_path;

  /// Vault scrambled path label
  ///
  /// In en, this message translates to:
  /// **'Scrambled Path'**
  String get msg_scrambled_path;

  /// Vault size label
  ///
  /// In en, this message translates to:
  /// **'Size'**
  String get msg_size_label;

  /// Vault locked at label
  ///
  /// In en, this message translates to:
  /// **'Locked At'**
  String get msg_locked_at;

  /// Vault protection mode label
  ///
  /// In en, this message translates to:
  /// **'Protection Mode'**
  String get msg_protection_mode;

  /// Vault isolated move mode
  ///
  /// In en, this message translates to:
  /// **'Isolated Move (Sandbox)'**
  String get msg_isolated_move;

  /// No description provided for @msg_custom_shortcut.
  ///
  /// In en, this message translates to:
  /// **'Custom Icon'**
  String get msg_custom_shortcut;

  /// No description provided for @msg_add_custom_shortcut.
  ///
  /// In en, this message translates to:
  /// **'Add to Home Screen'**
  String get msg_add_custom_shortcut;

  /// No description provided for @msg_shortcut_added.
  ///
  /// In en, this message translates to:
  /// **'Added to home screen'**
  String get msg_shortcut_added;

  /// No description provided for @msg_shortcut_failed.
  ///
  /// In en, this message translates to:
  /// **'Failed to add shortcut'**
  String get msg_shortcut_failed;

  /// No description provided for @ui_lyrics_loaded.
  ///
  /// In en, this message translates to:
  /// **'Lyrics loaded'**
  String get ui_lyrics_loaded;

  /// No description provided for @ui_lyrics_load_failed.
  ///
  /// In en, this message translates to:
  /// **'Cannot parse this lyrics file'**
  String get ui_lyrics_load_failed;

  /// No description provided for @ui_select_lyrics_file.
  ///
  /// In en, this message translates to:
  /// **'Import local lyrics'**
  String get ui_select_lyrics_file;

  /// No description provided for @lyric_animation_style.
  ///
  /// In en, this message translates to:
  /// **'Lyric animation style'**
  String get lyric_animation_style;

  /// No description provided for @lyric_style_classic.
  ///
  /// In en, this message translates to:
  /// **'Classic sweep'**
  String get lyric_style_classic;

  /// No description provided for @lyric_style_classic_desc.
  ///
  /// In en, this message translates to:
  /// **'Word-by-word sweep, neighbors fade by distance'**
  String get lyric_style_classic_desc;

  /// No description provided for @lyric_style_typewriter.
  ///
  /// In en, this message translates to:
  /// **'Typewriter'**
  String get lyric_style_typewriter;

  /// No description provided for @lyric_style_typewriter_desc.
  ///
  /// In en, this message translates to:
  /// **'Words type out one by one with a blinking cursor; no glow, no zoom'**
  String get lyric_style_typewriter_desc;

  /// No description provided for @lyric_style_meteor.
  ///
  /// In en, this message translates to:
  /// **'Meteor fall'**
  String get lyric_style_meteor;

  /// No description provided for @lyric_style_meteor_desc.
  ///
  /// In en, this message translates to:
  /// **'The whole line lights up first, then each sung word drifts down slowly spinning and piles up at the bottom'**
  String get lyric_style_meteor_desc;

  /// No description provided for @ui_no_lyrics_found.
  ///
  /// In en, this message translates to:
  /// **'No lyrics found'**
  String get ui_no_lyrics_found;

  /// No description provided for @ui_lyrics_auto_load_hint.
  ///
  /// In en, this message translates to:
  /// **'Place an .lrc file in the same folder as the audio\n(with the same filename) to auto-load'**
  String get ui_lyrics_auto_load_hint;

  /// No description provided for @ui_pitch_adjustment.
  ///
  /// In en, this message translates to:
  /// **'Pitch adjustment'**
  String get ui_pitch_adjustment;

  /// No description provided for @ui_restore_default.
  ///
  /// In en, this message translates to:
  /// **'Restore default'**
  String get ui_restore_default;

  /// No description provided for @ui_sound_effects.
  ///
  /// In en, this message translates to:
  /// **'Sound effects'**
  String get ui_sound_effects;

  /// Equalizer presets section title
  ///
  /// In en, this message translates to:
  /// **'EQ Presets'**
  String get eq_presets;

  /// EQ preset: flat / original sound
  ///
  /// In en, this message translates to:
  /// **'Flat'**
  String get eq_preset_flat;

  /// EQ preset: HD vocal (boosts 1-4kHz)
  ///
  /// In en, this message translates to:
  /// **'HD Vocal'**
  String get eq_preset_vocal;

  /// EQ preset: bass boost
  ///
  /// In en, this message translates to:
  /// **'Bass'**
  String get eq_preset_bass;

  /// EQ preset: live (slight high freq boost)
  ///
  /// In en, this message translates to:
  /// **'Live'**
  String get eq_preset_live;

  /// EQ preset: jazz (V-shaped curve)
  ///
  /// In en, this message translates to:
  /// **'Jazz'**
  String get eq_preset_jazz;

  /// No description provided for @ui_playback_queue.
  ///
  /// In en, this message translates to:
  /// **'Playback queue'**
  String get ui_playback_queue;

  /// No description provided for @ui_play_mode_sequential.
  ///
  /// In en, this message translates to:
  /// **'Sequential'**
  String get ui_play_mode_sequential;

  /// No description provided for @ui_play_mode_list_loop.
  ///
  /// In en, this message translates to:
  /// **'Loop list'**
  String get ui_play_mode_list_loop;

  /// No description provided for @ui_play_mode_single_loop.
  ///
  /// In en, this message translates to:
  /// **'Loop single'**
  String get ui_play_mode_single_loop;

  /// No description provided for @ui_play_mode_shuffle.
  ///
  /// In en, this message translates to:
  /// **'Shuffle'**
  String get ui_play_mode_shuffle;

  /// No description provided for @ui_lyrics_mode_off.
  ///
  /// In en, this message translates to:
  /// **'Lyrics off'**
  String get ui_lyrics_mode_off;

  /// No description provided for @ui_lyrics_mode_single_line.
  ///
  /// In en, this message translates to:
  /// **'Single-line lyrics'**
  String get ui_lyrics_mode_single_line;

  /// No description provided for @ui_lyrics_mode_multi_line.
  ///
  /// In en, this message translates to:
  /// **'Multi-line lyrics'**
  String get ui_lyrics_mode_multi_line;

  /// No description provided for @ui_lyrics_mode_full_panel.
  ///
  /// In en, this message translates to:
  /// **'Full lyrics panel'**
  String get ui_lyrics_mode_full_panel;

  /// Minutes format for sleep timer options
  ///
  /// In en, this message translates to:
  /// **'{minutes} minutes'**
  String ui_minutes_format(int minutes);

  /// Sleep timer set confirmation
  ///
  /// In en, this message translates to:
  /// **'Sleep timer set for {minutes} minutes.'**
  String ui_sleep_timer_set(int minutes);

  /// No description provided for @ui_enter_minutes.
  ///
  /// In en, this message translates to:
  /// **'Enter minutes'**
  String get ui_enter_minutes;

  /// No description provided for @ui_sleep_timer_end.
  ///
  /// In en, this message translates to:
  /// **'Sleep timer ended, playback paused'**
  String get ui_sleep_timer_end;

  /// No description provided for @ui_resume_playback.
  ///
  /// In en, this message translates to:
  /// **'Resume Playback'**
  String get ui_resume_playback;

  /// No description provided for @ui_single.
  ///
  /// In en, this message translates to:
  /// **'Single'**
  String get ui_single;

  /// No description provided for @ui_add_remote_path.
  ///
  /// In en, this message translates to:
  /// **'Add Remote Path'**
  String get ui_add_remote_path;

  /// No description provided for @ui_select_remote_server.
  ///
  /// In en, this message translates to:
  /// **'Select Remote Server'**
  String get ui_select_remote_server;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'No saved remote connections'**
  String get ui_no_remote_connections;

  /// No description provided for @ui_retry.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get ui_retry;

  /// No description provided for @ui_media_load_failed.
  ///
  /// In en, this message translates to:
  /// **'Failed to load media. Please check storage permission and retry'**
  String get ui_media_load_failed;

  /// No description provided for @ui_no_subfolders.
  ///
  /// In en, this message translates to:
  /// **'No subfolders'**
  String get ui_no_subfolders;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Select This Folder'**
  String get ui_select_this_folder;

  /// No description provided for @ui_downloading_file.
  ///
  /// In en, this message translates to:
  /// **'Downloading: {file}'**
  String ui_downloading_file(String file);

  /// No description provided for @ui_sent.
  ///
  /// In en, this message translates to:
  /// **'Sent: {amount}'**
  String ui_sent(String amount);

  /// Recycle bin restore success message
  ///
  /// In en, this message translates to:
  /// **'Successfully restored {count} item(s)'**
  String ui_recycle_restore_success(int count);

  /// Recycle bin restore failed message
  ///
  /// In en, this message translates to:
  /// **'Error restoring items: {error}'**
  String ui_recycle_restore_failed(String error);

  /// Recycle bin permanent delete confirm dialog title
  ///
  /// In en, this message translates to:
  /// **'Permanently delete?'**
  String get ui_recycle_perm_delete_title;

  /// Recycle bin permanent delete confirm dialog message
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to permanently delete these {count} items? This action cannot be undone.'**
  String ui_recycle_perm_delete_message(int count);

  /// Recycle bin permanent delete success message
  ///
  /// In en, this message translates to:
  /// **'Permanently deleted {count} item(s)'**
  String ui_recycle_perm_delete_success(int count);

  /// Recycle bin permanent delete failed message
  ///
  /// In en, this message translates to:
  /// **'Error deleting items: {error}'**
  String ui_recycle_perm_delete_failed(String error);

  /// Recycle bin empty confirm dialog title
  ///
  /// In en, this message translates to:
  /// **'Empty Recycle Bin?'**
  String get ui_recycle_empty_title;

  /// Recycle bin empty failed message
  ///
  /// In en, this message translates to:
  /// **'Error emptying recycle bin: {error}'**
  String ui_recycle_empty_failed(String error);

  /// Recycle bin selected items count
  ///
  /// In en, this message translates to:
  /// **'{count} Selected'**
  String ui_recycle_selected_count(int count);

  /// Recycle bin item deleted date and size
  ///
  /// In en, this message translates to:
  /// **'Deleted: {date} • {size}'**
  String ui_recycle_deleted_at(String date, String size);

  /// Recycle bin restore action
  ///
  /// In en, this message translates to:
  /// **'Restore'**
  String get ui_recycle_restore;

  /// Recycle bin empty state hint
  ///
  /// In en, this message translates to:
  /// **'Items you delete when Recycle Bin is enabled will appear here. You can restore them or permanently delete them.'**
  String get ui_recycle_empty_hint;

  /// Recycle bin disabled hint
  ///
  /// In en, this message translates to:
  /// **'Recycle Bin is off. When enabled, deleted files and folders are temporarily stored here so you can restore or permanently delete them anytime.'**
  String get ui_recycle_disabled_hint;

  /// Recycle bin deleted date label
  ///
  /// In en, this message translates to:
  /// **'Deleted Date'**
  String get ui_recycle_deleted_date;

  /// Recycle bin item type label
  ///
  /// In en, this message translates to:
  /// **'Type'**
  String get ui_recycle_type;

  /// Recycle bin file type
  ///
  /// In en, this message translates to:
  /// **'File'**
  String get ui_recycle_file;

  /// Database reader browse data tab
  ///
  /// In en, this message translates to:
  /// **'Browse Data'**
  String get ui_db_browse_data;

  /// Database reader table schema tab
  ///
  /// In en, this message translates to:
  /// **'Table Schema'**
  String get ui_db_table_schema;

  /// Database reader SQL console tab
  ///
  /// In en, this message translates to:
  /// **'SQL Console'**
  String get ui_db_sql_console;

  /// Database reader CSV export success message
  ///
  /// In en, this message translates to:
  /// **'Successfully exported to {fileName}'**
  String ui_db_export_success(String fileName);

  /// Database reader CSV export failed message
  ///
  /// In en, this message translates to:
  /// **'Export failed: {error}'**
  String ui_db_export_failed(String error);

  /// Database reader export CSV tooltip
  ///
  /// In en, this message translates to:
  /// **'Export Table to CSV'**
  String get ui_db_export_csv;

  /// Database reader primary key label
  ///
  /// In en, this message translates to:
  /// **'PK'**
  String get ui_db_primary_key;

  /// Database reader not null label
  ///
  /// In en, this message translates to:
  /// **'NOT NULL'**
  String get ui_db_not_null;

  /// Database reader column type label
  ///
  /// In en, this message translates to:
  /// **'Type: {type}'**
  String ui_db_type(String type);

  /// Database reader column default value label
  ///
  /// In en, this message translates to:
  /// **'Default: {value}'**
  String ui_db_default(String value);

  /// Database reader execute query button
  ///
  /// In en, this message translates to:
  /// **'Execute Query'**
  String get ui_db_execute_query;

  /// Database reader SQL query hint text
  ///
  /// In en, this message translates to:
  /// **'Enter SELECT query here...'**
  String get ui_db_enter_query;

  /// Database reader pagination range text
  ///
  /// In en, this message translates to:
  /// **'Showing {start} - {end}'**
  String ui_db_showing_range(int start, int end);

  /// Database reader query result row count
  ///
  /// In en, this message translates to:
  /// **'Query returned {count} rows'**
  String ui_db_query_returned(int count);

  /// App Manager installed user apps tab
  ///
  /// In en, this message translates to:
  /// **'Installed User Apps'**
  String get ui_app_installed_user_apps;

  /// App Manager system packages tab
  ///
  /// In en, this message translates to:
  /// **'System Packages'**
  String get ui_app_system_packages;

  /// App Manager backup APKs tab
  ///
  /// In en, this message translates to:
  /// **'Backed Up APKs'**
  String get ui_app_backup_apk;

  /// App Manager precise storage calculation title
  ///
  /// In en, this message translates to:
  /// **'Precise Storage Calculation'**
  String get ui_app_precise_storage;

  /// App Manager grant usage access button
  ///
  /// In en, this message translates to:
  /// **'Grant Usage Access'**
  String get ui_app_grant_usage_access;

  /// App Manager usage access permission description
  ///
  /// In en, this message translates to:
  /// **'To see exact app storage sizes (APK + data + cache) instead of just the raw installer size, please enable the Usage Access permission for Z3nF113 in System Settings.'**
  String get ui_app_usage_access_description;

  /// Open APK backup folder after backup success
  ///
  /// In en, this message translates to:
  /// **'Open Backup Folder'**
  String get ui_backup_apk_open_folder;

  /// Backup success message showing the file path, asking if user wants to open the folder
  ///
  /// In en, this message translates to:
  /// **'Successfully backed up to {path}. Open the folder?'**
  String ui_backup_apk_success_with_path(String path);

  /// Open button label
  ///
  /// In en, this message translates to:
  /// **'Open'**
  String get ui_backup_apk_open;

  /// Successfully cleared remote cache
  ///
  /// In en, this message translates to:
  /// **'Remote cache cleared.'**
  String get ui_clear_remote_cache_success;

  /// Failed to clear remote cache
  ///
  /// In en, this message translates to:
  /// **'Failed to clear remote cache.'**
  String get ui_clear_remote_cache_failed;

  /// Open app system settings / details page
  ///
  /// In en, this message translates to:
  /// **'System Settings / Details'**
  String get ui_app_system_settings;

  /// Restore / install APK from backup
  ///
  /// In en, this message translates to:
  /// **'Restore / Install App'**
  String get ui_app_restore_install;

  /// Success message after batch APK backup
  ///
  /// In en, this message translates to:
  /// **'Successfully backed up {count} app(s) to Z3nF113/Backups/Apps/'**
  String ui_batch_backup_success(int count);

  /// Error message after batch APK backup
  ///
  /// In en, this message translates to:
  /// **'Some apps failed to back up: {error}'**
  String ui_batch_backup_failed(String error);

  /// App Manager search backup hint
  ///
  /// In en, this message translates to:
  /// **'Search backups...'**
  String get ui_app_search_backup;

  /// App Manager sort by install date option
  ///
  /// In en, this message translates to:
  /// **'Sort by Install Date'**
  String get ui_app_sort_by_install_date;

  /// App Manager no backup found empty state title
  ///
  /// In en, this message translates to:
  /// **'No Backups Found'**
  String get ui_app_no_backup_found;

  /// Backup list empty state subtitle
  ///
  /// In en, this message translates to:
  /// **'A list of your backed up APK and APKS files will show here.'**
  String get ui_app_backup_empty_subtitle;

  /// Backup list search empty state subtitle
  ///
  /// In en, this message translates to:
  /// **'We couldn\'t find any backups matching \"{query}\"'**
  String ui_app_backup_search_not_found(String query);

  /// Backup item size and date label
  ///
  /// In en, this message translates to:
  /// **'Size: {size} • Backup Date: {date}'**
  String ui_app_backup_size_date(String size, String date);

  /// App Manager split APK (APKS) label
  ///
  /// In en, this message translates to:
  /// **'Split APK (APKS)'**
  String get ui_app_split_apk;

  /// App Manager single APK label
  ///
  /// In en, this message translates to:
  /// **'Single APK'**
  String get ui_app_single_apk;

  /// Desktop lyric floating window toggle in audio player more menu
  ///
  /// In en, this message translates to:
  /// **'Desktop Lyric'**
  String get ui_desktop_lyric;

  /// Auto-download lyrics switch in lyric settings page
  ///
  /// In en, this message translates to:
  /// **'Auto-download Lyrics'**
  String get ui_auto_download_lyrics;

  /// Subtitle of the auto-download lyrics switch
  ///
  /// In en, this message translates to:
  /// **'Search online automatically when no local lyrics are found, preferring word-by-word lyrics'**
  String get ui_auto_download_lyrics_desc;

  /// SnackBar shown when lyrics were downloaded automatically
  ///
  /// In en, this message translates to:
  /// **'Lyrics downloaded automatically'**
  String get ui_lyrics_auto_downloaded;

  /// Shown when overlay permission is denied while enabling desktop lyric
  ///
  /// In en, this message translates to:
  /// **'Overlay permission is required to show desktop lyrics. Please grant it in Settings and retry.'**
  String get msg_overlay_permission_required;

  /// Shown when notification permission is denied while enabling background playback
  ///
  /// In en, this message translates to:
  /// **'Notification permission is required to show the playback control panel. Open Settings to grant it?'**
  String get msg_notification_permission_denied;

  /// Action button on the SnackBar to open app settings when notification permission is denied
  ///
  /// In en, this message translates to:
  /// **'Go to settings'**
  String get msg_open_settings;

  /// Shown when notification permission is detected as not granted after enabling background playback
  ///
  /// In en, this message translates to:
  /// **'Notification permission is not granted, so the playback control notification cannot be shown. Please enable notification permission in Settings.'**
  String get msg_notification_not_granted;

  /// Shown when notification fails to appear despite permission being granted, typically due to ROM restrictions
  ///
  /// In en, this message translates to:
  /// **'The notification is not showing. The notification channel may be disabled or battery optimization is restricting background execution. Please check notification permission and battery optimization settings.'**
  String get msg_notification_blocked_hint;

  /// Shown when AudioService.init fails - the background playback service cannot be registered with the OS
  ///
  /// In en, this message translates to:
  /// **'The background playback service failed to initialize, so the notification control buttons cannot be shown. Please try restarting the app; if the issue persists, clear app data in system settings and reopen.'**
  String get msg_audio_service_init_failed;

  /// Shown when the notification channel is disabled by the user or system
  ///
  /// In en, this message translates to:
  /// **'The notification channel is disabled. Go to Settings → App management → Z3nF113 → Notifications, find the \"Z3nF113 Audio Player\" channel and enable it.'**
  String get msg_notification_channel_disabled;

  /// Button label to search lyrics online for the current song
  ///
  /// In en, this message translates to:
  /// **'Search Online for Lyrics'**
  String get ui_search_lyrics_online;

  /// Dialog message shown while searching lyrics online
  ///
  /// In en, this message translates to:
  /// **'Searching for lyrics...'**
  String get ui_lyrics_searching;

  /// SnackBar message when online lyric search returns no results
  ///
  /// In en, this message translates to:
  /// **'No matching lyrics found. Try adjusting the song info and retry.'**
  String get ui_lyrics_not_found_online;

  /// Auto mode: try preferred source first, then fall back to the others in order
  ///
  /// In en, this message translates to:
  /// **'Auto'**
  String get ui_lyric_source_auto;

  /// QQ Music lyric source name
  ///
  /// In en, this message translates to:
  /// **'QQ Music'**
  String get ui_lyric_source_qq;

  /// Kugou lyric source name
  ///
  /// In en, this message translates to:
  /// **'Kugou'**
  String get ui_lyric_source_kugou;

  /// LRCLIB lyric source name
  ///
  /// In en, this message translates to:
  /// **'LRCLIB'**
  String get ui_lyric_source_lrclib;

  /// Badge on a search result whose source provides word-by-word (enhanced) lyrics
  ///
  /// In en, this message translates to:
  /// **'Word'**
  String get ui_lyric_enhanced_tag;

  /// Badge on a search result whose source provides line-by-line (plain) lyrics
  ///
  /// In en, this message translates to:
  /// **'Line'**
  String get ui_lyric_plain_tag;

  /// Shown in the lyric search dialog after every configured source returned no results
  ///
  /// In en, this message translates to:
  /// **'No lyrics found in any source'**
  String get ui_lyric_no_result_all_sources;

  /// Label for song title input field in lyric search dialog
  ///
  /// In en, this message translates to:
  /// **'Song Title'**
  String get ui_lyric_search_song_title;

  /// Label for artist input field in lyric search dialog
  ///
  /// In en, this message translates to:
  /// **'Artist'**
  String get ui_lyric_search_artist;

  /// Rotate video clockwise in video player
  ///
  /// In en, this message translates to:
  /// **'Rotate Video'**
  String get msg_rotate_video;

  /// Video aspect ratio mode: fit to screen
  ///
  /// In en, this message translates to:
  /// **'Original Aspect Ratio'**
  String get msg_aspect_fit;

  /// Video aspect ratio mode: stretch to fill
  ///
  /// In en, this message translates to:
  /// **'Stretch Fill'**
  String get msg_aspect_fill;

  /// Video aspect ratio mode: centered original size
  ///
  /// In en, this message translates to:
  /// **'Center'**
  String get msg_aspect_center;

  /// Video aspect ratio mode: 16:9
  ///
  /// In en, this message translates to:
  /// **'16:9'**
  String get msg_aspect_16_9;

  /// Video aspect ratio mode: 4:3
  ///
  /// In en, this message translates to:
  /// **'4:3'**
  String get msg_aspect_4_3;

  /// Video aspect ratio mode: custom
  ///
  /// In en, this message translates to:
  /// **'Custom'**
  String get msg_aspect_custom;

  /// Video aspect ratio mode: fill screen (crop, no black bars)
  ///
  /// In en, this message translates to:
  /// **'Fill Screen'**
  String get msg_aspect_fill_screen;

  /// Video player menu item for custom aspect ratio
  ///
  /// In en, this message translates to:
  /// **'Custom Aspect Ratio'**
  String get msg_custom_aspect_ratio;

  /// No description provided for @drawer_tools.
  ///
  /// In en, this message translates to:
  /// **'Tools'**
  String get drawer_tools;

  /// No description provided for @open_always.
  ///
  /// In en, this message translates to:
  /// **'Always'**
  String get open_always;

  /// No description provided for @video_reset_zoom.
  ///
  /// In en, this message translates to:
  /// **'Reset Zoom'**
  String get video_reset_zoom;

  /// No description provided for @gesture_settings.
  ///
  /// In en, this message translates to:
  /// **'Gesture Settings'**
  String get gesture_settings;

  /// No description provided for @long_press_speed.
  ///
  /// In en, this message translates to:
  /// **'Long-press Speed'**
  String get long_press_speed;

  /// No description provided for @vertical_sides.
  ///
  /// In en, this message translates to:
  /// **'Vertical Swipe'**
  String get vertical_sides;

  /// No description provided for @brightness_on_left.
  ///
  /// In en, this message translates to:
  /// **'Left: Brightness, Right: Volume'**
  String get brightness_on_left;

  /// No description provided for @volume_on_left.
  ///
  /// In en, this message translates to:
  /// **'Left: Volume, Right: Brightness'**
  String get volume_on_left;

  /// No description provided for @pick_file_type.
  ///
  /// In en, this message translates to:
  /// **'Select file type'**
  String get pick_file_type;

  /// No description provided for @file_type_text.
  ///
  /// In en, this message translates to:
  /// **'Text'**
  String get file_type_text;

  /// No description provided for @file_type_audio.
  ///
  /// In en, this message translates to:
  /// **'Audio'**
  String get file_type_audio;

  /// No description provided for @file_type_video.
  ///
  /// In en, this message translates to:
  /// **'Video'**
  String get file_type_video;

  /// No description provided for @file_type_image.
  ///
  /// In en, this message translates to:
  /// **'Image'**
  String get file_type_image;

  /// No description provided for @file_type_text_desc.
  ///
  /// In en, this message translates to:
  /// **'Open as text'**
  String get file_type_text_desc;

  /// No description provided for @file_type_audio_desc.
  ///
  /// In en, this message translates to:
  /// **'Play as audio'**
  String get file_type_audio_desc;

  /// No description provided for @file_type_video_desc.
  ///
  /// In en, this message translates to:
  /// **'Play as video'**
  String get file_type_video_desc;

  /// No description provided for @file_type_image_desc.
  ///
  /// In en, this message translates to:
  /// **'View as image'**
  String get file_type_image_desc;

  /// No description provided for @drawer_edit_connection.
  ///
  /// In en, this message translates to:
  /// **'Edit'**
  String get drawer_edit_connection;

  /// No description provided for @cat_system.
  ///
  /// In en, this message translates to:
  /// **'System'**
  String get cat_system;

  /// No description provided for @cat_backup_restore.
  ///
  /// In en, this message translates to:
  /// **'Backup / Restore'**
  String get cat_backup_restore;

  /// No description provided for @cat_backup_restore_desc.
  ///
  /// In en, this message translates to:
  /// **'Backup'**
  String get cat_backup_restore_desc;

  /// No description provided for @cat_storage_volume.
  ///
  /// In en, this message translates to:
  /// **'Storage'**
  String get cat_storage_volume;

  /// No description provided for @ui_columns_per_row.
  ///
  /// In en, this message translates to:
  /// **'Columns per row'**
  String get ui_columns_per_row;

  /// No description provided for @ui_category_card_style.
  ///
  /// In en, this message translates to:
  /// **'Category card style'**
  String get ui_category_card_style;

  /// No description provided for @ui_category_card_style_filled.
  ///
  /// In en, this message translates to:
  /// **'Border'**
  String get ui_category_card_style_filled;

  /// No description provided for @ui_category_card_style_minimal.
  ///
  /// In en, this message translates to:
  /// **'Minimal'**
  String get ui_category_card_style_minimal;

  /// No description provided for @ui_category_card_style_list.
  ///
  /// In en, this message translates to:
  /// **'List'**
  String get ui_category_card_style_list;

  /// No description provided for @ui_2columns.
  ///
  /// In en, this message translates to:
  /// **'2 Columns'**
  String get ui_2columns;

  /// No description provided for @ui_3columns.
  ///
  /// In en, this message translates to:
  /// **'3 Columns'**
  String get ui_3columns;

  /// No description provided for @ui_4columns.
  ///
  /// In en, this message translates to:
  /// **'4 Columns'**
  String get ui_4columns;

  /// No description provided for @ui_show_custom_entry.
  ///
  /// In en, this message translates to:
  /// **'Custom'**
  String get ui_show_custom_entry;

  /// No description provided for @prop_read.
  ///
  /// In en, this message translates to:
  /// **'Read'**
  String get prop_read;

  /// No description provided for @prop_write.
  ///
  /// In en, this message translates to:
  /// **'Write'**
  String get prop_write;

  /// No description provided for @prop_folder_directory.
  ///
  /// In en, this message translates to:
  /// **'Folder / Directory'**
  String get prop_folder_directory;

  /// No description provided for @prop_file.
  ///
  /// In en, this message translates to:
  /// **'File'**
  String get prop_file;

  /// No description provided for @prop_contains_format.
  ///
  /// In en, this message translates to:
  /// **'{folderCount} subfolder(s), {fileCount} file(s)'**
  String prop_contains_format(int folderCount, int fileCount);

  /// No description provided for @prop_bytes.
  ///
  /// In en, this message translates to:
  /// **'bytes'**
  String get prop_bytes;

  /// No description provided for @prop_items_selected.
  ///
  /// In en, this message translates to:
  /// **'{count} items selected'**
  String prop_items_selected(int count);

  /// No description provided for @prop_items_summary.
  ///
  /// In en, this message translates to:
  /// **'{count} items ({folderCount} folder(s), {fileCount} file(s))'**
  String prop_items_summary(int count, int folderCount, int fileCount);

  /// MD5 hash label
  ///
  /// In en, this message translates to:
  /// **'MD5'**
  String get prop_md5;

  /// SHA-256 hash label
  ///
  /// In en, this message translates to:
  /// **'SHA-256'**
  String get prop_sha256;

  /// Hash computation in progress
  ///
  /// In en, this message translates to:
  /// **'Computing hash…'**
  String get prop_hashing;

  /// Hash computation failed
  ///
  /// In en, this message translates to:
  /// **'Hash calculation failed'**
  String get prop_hash_failed;

  /// Tab label for checksum/hash verification
  ///
  /// In en, this message translates to:
  /// **'Checksum'**
  String get prop_tab_checksum;

  /// SHA-1 hash label
  ///
  /// In en, this message translates to:
  /// **'SHA-1'**
  String get prop_sha1;

  /// Note that hashes are computed locally on device
  ///
  /// In en, this message translates to:
  /// **'Hashes are computed locally on your device. Nothing is uploaded.'**
  String get prop_checksum_note;

  /// Hint for pasting an official hash to compare
  ///
  /// In en, this message translates to:
  /// **'Paste the official hash to compare'**
  String get prop_verify_hint;

  /// Result when the pasted hash matches the computed hash
  ///
  /// In en, this message translates to:
  /// **'Match — the file is intact'**
  String get prop_verify_match;

  /// Result when the pasted hash does not match the computed hash
  ///
  /// In en, this message translates to:
  /// **'No match — the file may be damaged or altered'**
  String get prop_verify_mismatch;

  /// Result when the pasted text is not a recognized hash format
  ///
  /// In en, this message translates to:
  /// **'Unrecognized hash format (expected 32 / 40 / 64 hex characters)'**
  String get prop_verify_unknown;

  /// Add subtitle option in video player more menu
  ///
  /// In en, this message translates to:
  /// **'Add Subtitle'**
  String get msg_add_subtitle;

  /// Subtitles menu item in video player more menu
  ///
  /// In en, this message translates to:
  /// **'Subtitles'**
  String get msg_subtitle_menu;

  /// Subtitle font size label in subtitle settings
  ///
  /// In en, this message translates to:
  /// **'Subtitle Size'**
  String get msg_subtitle_size;

  /// Subtitle vertical position label in subtitle settings
  ///
  /// In en, this message translates to:
  /// **'Subtitle Position'**
  String get msg_subtitle_position;

  /// Top label for subtitle position slider
  ///
  /// In en, this message translates to:
  /// **'Top'**
  String get msg_subtitle_pos_top;

  /// Bottom label for subtitle position slider
  ///
  /// In en, this message translates to:
  /// **'Bottom'**
  String get msg_subtitle_pos_bottom;

  /// Toggle to remove subtitle background transparent layer
  ///
  /// In en, this message translates to:
  /// **'Remove Subtitle Background'**
  String get msg_subtitle_no_background;

  /// Auto clean cache setting title
  ///
  /// In en, this message translates to:
  /// **'Auto Clean Cache'**
  String get msg_auto_clean_cache;

  /// Hint text for auto clean cache setting
  ///
  /// In en, this message translates to:
  /// **'Tap to set auto clean interval'**
  String get msg_auto_clean_cache_hint;

  /// Hint text in the duration picker bottom sheet
  ///
  /// In en, this message translates to:
  /// **'Slide to select auto clean interval'**
  String get msg_auto_clean_cache_picker_hint;

  /// Day unit label in cache clean duration picker
  ///
  /// In en, this message translates to:
  /// **'Days'**
  String get msg_cache_clean_unit_day;

  /// Hour unit label in cache clean duration picker
  ///
  /// In en, this message translates to:
  /// **'Hours'**
  String get msg_cache_clean_unit_hour;

  /// Minute unit label in cache clean duration picker
  ///
  /// In en, this message translates to:
  /// **'Minutes'**
  String get msg_cache_clean_unit_minute;

  /// Confirm button in cache clean duration picker
  ///
  /// In en, this message translates to:
  /// **'Confirm'**
  String get msg_cache_clean_confirm;

  /// Top title of quick actions page
  ///
  /// In en, this message translates to:
  /// **'Quick Actions'**
  String get msg_quick_actions;

  /// Hardware decoding badge in video player header
  ///
  /// In en, this message translates to:
  /// **'HW'**
  String get msg_hwdec;

  /// Software decoding badge in video player header
  ///
  /// In en, this message translates to:
  /// **'SW'**
  String get msg_swdec;

  /// Tooltip to toggle hardware/software decoding in video player
  ///
  /// In en, this message translates to:
  /// **'Toggle hardware/software decoding'**
  String get msg_toggle_decode;

  /// Tooltip to turn on subtitles in video player
  ///
  /// In en, this message translates to:
  /// **'Turn on subtitles'**
  String get msg_subtitle_on;

  /// Tooltip to turn off subtitles in video player
  ///
  /// In en, this message translates to:
  /// **'Turn off subtitles'**
  String get msg_subtitle_off;

  /// Tooltip when no subtitle is loaded in video player
  ///
  /// In en, this message translates to:
  /// **'No subtitle'**
  String get msg_no_subtitle;

  /// Audio track selection in video player
  ///
  /// In en, this message translates to:
  /// **'Audio Track'**
  String get msg_audio_track;

  /// Embedded subtitle track selection in video player
  ///
  /// In en, this message translates to:
  /// **'Subtitle Track'**
  String get msg_subtitle_track;

  /// Message when no audio tracks available in video player
  ///
  /// In en, this message translates to:
  /// **'No Audio Tracks'**
  String get msg_no_audio_track;

  /// Message when no subtitle tracks available in video player
  ///
  /// In en, this message translates to:
  /// **'No Subtitle Tracks'**
  String get msg_no_subtitle_track;

  /// Playlist button tooltip in video player
  ///
  /// In en, this message translates to:
  /// **'Playlist'**
  String get msg_playlist;

  /// Message when no playlist available in video player
  ///
  /// In en, this message translates to:
  /// **'No playlist'**
  String get msg_no_playlist;

  /// Short unit for seconds in seek indicator (e.g. 10s)
  ///
  /// In en, this message translates to:
  /// **'s'**
  String get msg_seconds_short;

  /// Long press speed badge text in video player
  ///
  /// In en, this message translates to:
  /// **'Speed 2.0x'**
  String get msg_speed_2x;

  /// Button to disable a category in quick categories grid context menu
  ///
  /// In en, this message translates to:
  /// **'Disable Category'**
  String get ui_close_category;

  /// Button to enable a category in quick categories grid context menu
  ///
  /// In en, this message translates to:
  /// **'Enable Category'**
  String get ui_open_category;

  /// No description provided for @notification_web_share_local_title.
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 Local Web Share'**
  String get notification_web_share_local_title;

  /// No description provided for @notification_web_share_internet_title.
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 Internet Web Share'**
  String get notification_web_share_internet_title;

  /// No description provided for @notification_web_share_running.
  ///
  /// In en, this message translates to:
  /// **'Running at {url}'**
  String notification_web_share_running(Object url);

  /// No description provided for @notification_ftp_title.
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 FTP Server'**
  String get notification_ftp_title;

  /// No description provided for @notification_ftp_running.
  ///
  /// In en, this message translates to:
  /// **'Running at ftp://{ip}:{port}'**
  String notification_ftp_running(Object ip, Object port);

  /// No description provided for @msg_editor_lines.
  ///
  /// In en, this message translates to:
  /// **'lines'**
  String get msg_editor_lines;

  /// No description provided for @msg_editor_modified.
  ///
  /// In en, this message translates to:
  /// **'Modified'**
  String get msg_editor_modified;

  /// No description provided for @go_to_path.
  ///
  /// In en, this message translates to:
  /// **'Go to path'**
  String get go_to_path;

  /// Hint shown when a track has no lyrics (instrumental).
  ///
  /// In en, this message translates to:
  /// **'This track has no lyrics, enjoy the music.'**
  String get ui_instrumental_track_hint;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Batch Rename'**
  String get batch_rename_title;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Configuring {count} items'**
  String batch_rename_subtitle(Object count);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'(Empty)'**
  String get batch_rename_empty_preview;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Filename without extension ({n})'**
  String batch_rename_tooltip_basename(Object n);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Extension with dot ({de})'**
  String batch_rename_tooltip_ext_with_dot(Object de);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Extension without dot ({e})'**
  String batch_rename_tooltip_ext_no_dot(Object e);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Full filename with extension ({N})'**
  String batch_rename_tooltip_full_name(Object N);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'e.g.: Image_#'**
  String get batch_rename_hint_pattern;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'txt'**
  String get batch_rename_hint_extension;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Padding'**
  String get batch_rename_label_padding;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'e.g.: 3'**
  String get batch_rename_hint_padding;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'e.g.: 1'**
  String get batch_rename_hint_start;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Search term'**
  String get batch_rename_hint_find;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Fewer options'**
  String get batch_rename_label_fewer_options;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Preview'**
  String get batch_rename_btn_preview;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get batch_rename_btn_cancel;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Confirm'**
  String get batch_rename_btn_confirm;

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Viewing {count} items'**
  String batch_rename_preview_subtitle(Object count);

  /// ui\widgets\batch_rename_dialog.dart
  ///
  /// In en, this message translates to:
  /// **'Apply Changes'**
  String get batch_rename_btn_apply;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Quick Performance Presets'**
  String get msg_pdf_quick_presets;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Smooth Mode'**
  String get msg_pdf_smooth_mode;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Detail Tuning Options'**
  String get msg_pdf_detail_tuning;

  /// No description provided for @msg_pdf_large_render_failed.
  ///
  /// In en, this message translates to:
  /// **'Built-in rendering unavailable, open with another app'**
  String get msg_pdf_large_render_failed;

  /// No description provided for @msg_pdf_large_empty.
  ///
  /// In en, this message translates to:
  /// **'This PDF has no readable pages'**
  String get msg_pdf_large_empty;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Single page (swipe page by page)'**
  String get msg_pdf_single_page_scroll;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Horizontal (swipe left to right)'**
  String get msg_pdf_horizontal_scroll;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Continuous'**
  String get msg_pdf_continuous;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Single'**
  String get msg_pdf_single_page;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Vertical'**
  String get msg_pdf_vertical;

  /// ui\screens\document_viewer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Horizontal'**
  String get msg_pdf_horizontal;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Custom backup path'**
  String get ui_select_backup_path;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Local'**
  String get ui_backup_path_local;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Remote'**
  String get ui_backup_path_remote;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Select Remote Connection'**
  String get ui_select_remote_connection;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'No backup files'**
  String get ui_no_backup_files;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Please select a backup file to restore'**
  String get ui_please_select_backup_file;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Restart Required'**
  String get ui_restore_restart_title;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Some settings require a restart to take effect. Restart the app now?'**
  String get ui_restore_restart_message;

  /// Backup & restore settings screen
  ///
  /// In en, this message translates to:
  /// **'Parent Directory'**
  String get ui_parent_directory;

  /// Global search empty state subtitle
  ///
  /// In en, this message translates to:
  /// **'Search files, apps and settings'**
  String get ui_global_search_hint;

  /// Global search multiple items delete confirmation content
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete {count} selected item(s)? This cannot be undone.'**
  String ui_delete_items_confirm(int count);

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Remote Guard'**
  String get ui_remote_guard;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Set a password to protect remote server access. Enter it after app launch or manual lock.'**
  String get ui_remote_guard_desc;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Set PIN'**
  String get ui_remote_guard_set_pin;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enter PIN'**
  String get ui_remote_guard_enter_pin;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Confirm PIN'**
  String get ui_remote_guard_confirm_pin;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'PINs do not match. Please try again.'**
  String get ui_remote_guard_pin_mismatch;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Incorrect PIN. Please try again.'**
  String get ui_remote_guard_wrong_pin;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Change Password'**
  String get ui_remote_guard_change_pin;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Password (letters, digits or symbols)'**
  String get ui_remote_guard_pin_hint;

  /// ui\screens\vault_explorer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Security'**
  String get ui_security_settings;

  /// ui\screens\vault_explorer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Saved remote servers are protected; PIN is required before access'**
  String get ui_remote_guard_switch_desc;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'App Launch Protection'**
  String get ui_app_lock;

  /// ui\screens\remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Require your password to unlock the app each time it launches'**
  String get ui_app_lock_desc;

  /// ui/screens/remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Enter current PIN'**
  String get ui_remote_guard_enter_current_pin;

  /// ui/screens/remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Re-encrypting hidden files…'**
  String get ui_remote_guard_reencrypting;

  /// ui/screens/remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'PIN changed'**
  String get ui_remote_guard_pin_changed;

  /// ui/screens/remote_guard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Some files failed to re-encrypt, PIN unchanged'**
  String get ui_remote_guard_change_pin_failed;

  /// ui/screens/vault_explorer_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Change the security and vault unlock password. Encrypted files are unaffected'**
  String get ui_change_vault_pin_desc;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Auto Backup'**
  String get ui_auto_backup;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backup'**
  String get ui_backup;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backup Now'**
  String get ui_backup_now;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Local'**
  String get ui_local;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'No custom remote path added'**
  String get ui_no_remote_path;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Remote'**
  String get ui_remote;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backup Complete'**
  String get ui_sync_done;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Backing up...'**
  String get ui_syncing;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Test'**
  String get ui_test;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Test Failed'**
  String get ui_test_failed;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Failure Reason'**
  String get ui_test_failed_reason;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Test Successful'**
  String get ui_test_success;

  /// ui\screens\network_connection_wizard_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Connection successful, server configuration is correct'**
  String get ui_test_success_desc;

  /// ui\screens\media_category_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Show Remote Files'**
  String get ui_show_remote_files;

  /// ui_batch_backup label
  ///
  /// In en, this message translates to:
  /// **'Backup'**
  String get ui_batch_backup;

  /// ui_batch_share label
  ///
  /// In en, this message translates to:
  /// **'Share'**
  String get ui_batch_share;

  /// ui_batch_uninstall label
  ///
  /// In en, this message translates to:
  /// **'Uninstall'**
  String get ui_batch_uninstall;

  /// ui_batch_uninstall_confirm label
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to uninstall the selected {count} apps?'**
  String ui_batch_uninstall_confirm(Object count);

  /// ui_app_open_location label
  ///
  /// In en, this message translates to:
  /// **'Open in Location'**
  String get ui_app_open_location;

  /// Immersive viewer bottom info: image dimensions
  ///
  /// In en, this message translates to:
  /// **'Dimensions'**
  String get img_dimensions;

  /// Editor tab: adjust brightness/contrast/saturation
  ///
  /// In en, this message translates to:
  /// **'Adjust'**
  String get editor_adjust;

  /// Editor tab: filters
  ///
  /// In en, this message translates to:
  /// **'Filters'**
  String get editor_filters;

  /// Editor tab: resize
  ///
  /// In en, this message translates to:
  /// **'Resize'**
  String get editor_resize;

  /// Editor tab: crop
  ///
  /// In en, this message translates to:
  /// **'Crop'**
  String get editor_crop;

  /// Editor tab: draw
  ///
  /// In en, this message translates to:
  /// **'Draw'**
  String get ui_draw;

  /// Edit object
  ///
  /// In en, this message translates to:
  /// **'Edit'**
  String get ui_edit;

  /// Draw tool: text
  ///
  /// In en, this message translates to:
  /// **'Text'**
  String get ui_text;

  /// Draw tool: rectangle
  ///
  /// In en, this message translates to:
  /// **'Rectangle'**
  String get ui_rect;

  /// Draw tool: ellipse
  ///
  /// In en, this message translates to:
  /// **'Ellipse'**
  String get ui_ellipse;

  /// Draw tool: line
  ///
  /// In en, this message translates to:
  /// **'Line'**
  String get ui_line;

  /// Draw tool: mosaic
  ///
  /// In en, this message translates to:
  /// **'Mosaic'**
  String get ui_mosaic;

  /// Draw tool: pen
  ///
  /// In en, this message translates to:
  /// **'Pen'**
  String get ui_pen;

  /// Draw tool: arrow
  ///
  /// In en, this message translates to:
  /// **'Arrow'**
  String get ui_arrow;

  /// Editor tab: rotate & flip
  ///
  /// In en, this message translates to:
  /// **'Rotate & Flip'**
  String get editor_rotate_flip;

  /// Flip button tooltip (horizontal/vertical)
  ///
  /// In en, this message translates to:
  /// **'Flip'**
  String get editor_flip;

  /// Adjust slider label
  ///
  /// In en, this message translates to:
  /// **'Brightness'**
  String get editor_brightness;

  /// Adjust slider label
  ///
  /// In en, this message translates to:
  /// **'Contrast'**
  String get editor_contrast;

  /// Adjust slider label
  ///
  /// In en, this message translates to:
  /// **'Saturation'**
  String get editor_saturation;

  /// Resize section title
  ///
  /// In en, this message translates to:
  /// **'Exact Dimensions'**
  String get editor_exact_dimensions;

  /// Resize lock aspect ratio toggle
  ///
  /// In en, this message translates to:
  /// **'Lock aspect ratio'**
  String get editor_lock_ratio;

  /// Passport photo preset 413x531
  ///
  /// In en, this message translates to:
  /// **'Passport'**
  String get editor_passport_413_531;

  /// Output quality / file size slider
  ///
  /// In en, this message translates to:
  /// **'Quality (file size)'**
  String get editor_quality;

  /// Resize mode: pixel-based input
  ///
  /// In en, this message translates to:
  /// **'Pixel'**
  String get editor_mode_pixel;

  /// Resize mode: physical dimension input with DPI
  ///
  /// In en, this message translates to:
  /// **'Physical size'**
  String get editor_mode_physical;

  /// Section title for physical size to pixel conversion
  ///
  /// In en, this message translates to:
  /// **'Physical Size → Pixels (DPI conversion)'**
  String get editor_physical_title;

  /// Width input label in millimeters
  ///
  /// In en, this message translates to:
  /// **'W (mm)'**
  String get editor_width_mm;

  /// Height input label in millimeters
  ///
  /// In en, this message translates to:
  /// **'H (mm)'**
  String get editor_height_mm;

  /// DPI input label
  ///
  /// In en, this message translates to:
  /// **'DPI'**
  String get editor_dpi;

  /// ID photo preset chip 35x25mm at 200DPI
  ///
  /// In en, this message translates to:
  /// **'ID photo 35×25mm'**
  String get editor_preset_id_photo;

  /// Passport preset chip 35x45mm at 200DPI
  ///
  /// In en, this message translates to:
  /// **'Passport 35×45mm'**
  String get editor_preset_passport;

  /// US visa preset chip 51x51mm at 300DPI
  ///
  /// In en, this message translates to:
  /// **'US Visa 51×51mm'**
  String get editor_preset_us_visa_mm;

  /// Auto-calculated pixel dimensions preview
  ///
  /// In en, this message translates to:
  /// **'→ {w} × {h} px'**
  String editor_pixel_auto(int w, int h);

  /// Label for auto-calculated pixel result
  ///
  /// In en, this message translates to:
  /// **'pixels (auto-calculated)'**
  String get editor_pixel_result;

  /// Width input label in pixels
  ///
  /// In en, this message translates to:
  /// **'Width (px)'**
  String get editor_width_px;

  /// Height input label in pixels
  ///
  /// In en, this message translates to:
  /// **'Height (px)'**
  String get editor_height_px;

  /// Section title for file size limit
  ///
  /// In en, this message translates to:
  /// **'File Size Limit (JPEG)'**
  String get editor_file_size_limit_title;

  /// Label for target file size input
  ///
  /// In en, this message translates to:
  /// **'Target size (KB), empty = unlimited'**
  String get editor_file_size_limit_label;

  /// Toggle to remove EXIF/GPS/ICC metadata
  ///
  /// In en, this message translates to:
  /// **'Remove all metadata (EXIF / GPS / ICC)'**
  String get editor_strip_metadata;

  /// Save menu: save as a new copy
  ///
  /// In en, this message translates to:
  /// **'Save as copy'**
  String get editor_save_as_copy;

  /// Save menu: overwrite original file
  ///
  /// In en, this message translates to:
  /// **'Overwrite original'**
  String get editor_overwrite_original;

  /// Reset all edits
  ///
  /// In en, this message translates to:
  /// **'Reset'**
  String get editor_reset;

  /// Editor: exit confirmation dialog title
  ///
  /// In en, this message translates to:
  /// **'Exit editing?'**
  String get editor_exit_confirm_title;

  /// Editor: exit confirmation dialog message
  ///
  /// In en, this message translates to:
  /// **'Unsaved changes will be lost'**
  String get editor_exit_confirm_message;

  /// Editor: exit confirmation dialog confirm button (discard changes)
  ///
  /// In en, this message translates to:
  /// **'Exit'**
  String get editor_exit_discard;

  /// Filter: original / none
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get editor_filter_original;

  /// Filter: black & white
  ///
  /// In en, this message translates to:
  /// **'B&W'**
  String get editor_filter_bw;

  /// Filter: sepia
  ///
  /// In en, this message translates to:
  /// **'Sepia'**
  String get editor_filter_sepia;

  /// Filter: vintage
  ///
  /// In en, this message translates to:
  /// **'Vintage'**
  String get editor_filter_vintage;

  /// Filter: cool tone
  ///
  /// In en, this message translates to:
  /// **'Cool'**
  String get editor_filter_cool;

  /// Filter: warm tone
  ///
  /// In en, this message translates to:
  /// **'Warm'**
  String get editor_filter_warm;

  /// Action: strip metadata only
  ///
  /// In en, this message translates to:
  /// **'Strip metadata only'**
  String get editor_strip_only;

  /// Toast: image saved
  ///
  /// In en, this message translates to:
  /// **'Image saved'**
  String get editor_saved;

  /// Toast: save failed. {e} is the error
  ///
  /// In en, this message translates to:
  /// **'Save failed: {e}'**
  String editor_save_failed(Object e);

  /// Crop aspect ratio: free
  ///
  /// In en, this message translates to:
  /// **'Free'**
  String get editor_aspect_free;

  /// Crop aspect ratio: square
  ///
  /// In en, this message translates to:
  /// **'Square'**
  String get editor_aspect_square;

  /// Crop aspect ratio 4:3
  ///
  /// In en, this message translates to:
  /// **'4:3'**
  String get editor_aspect_4_3;

  /// Crop aspect ratio 3:4
  ///
  /// In en, this message translates to:
  /// **'3:4'**
  String get editor_aspect_3_4;

  /// Viewer three-dot menu: edit image
  ///
  /// In en, this message translates to:
  /// **'Edit'**
  String get menu_edit_image;

  /// Image viewer: rotate image 90 degrees clockwise
  ///
  /// In en, this message translates to:
  /// **'Rotate'**
  String get img_rotate;

  /// Image viewer info: file format
  ///
  /// In en, this message translates to:
  /// **'Format'**
  String get img_info_format;

  /// Image viewer info: file time
  ///
  /// In en, this message translates to:
  /// **'Time'**
  String get img_info_file_time;

  /// Image viewer info: shoot location
  ///
  /// In en, this message translates to:
  /// **'Shoot Location'**
  String get img_info_shoot_location;

  /// Image viewer info: camera parameters
  ///
  /// In en, this message translates to:
  /// **'Camera Parameters'**
  String get img_info_camera_params;

  /// Editor: downloading remote image
  ///
  /// In en, this message translates to:
  /// **'Downloading image...'**
  String get editor_downloading;

  /// Editor: unsupported image format
  ///
  /// In en, this message translates to:
  /// **'This image format cannot be edited'**
  String get editor_unsupported;

  /// Editor: output size label. {size} is human size
  ///
  /// In en, this message translates to:
  /// **'Output: {size}'**
  String editor_output_size(Object size);

  /// Quick Transfer: quick_transfer
  ///
  /// In en, this message translates to:
  /// **'Quick Transfer'**
  String get quick_transfer;

  /// Wake on LAN: drawer tools entry title
  ///
  /// In en, this message translates to:
  /// **'Wake on LAN'**
  String get wol_title;

  /// WOL: add device sheet title
  ///
  /// In en, this message translates to:
  /// **'Add device'**
  String get wol_add_device;

  /// WOL: edit device sheet title
  ///
  /// In en, this message translates to:
  /// **'Edit device'**
  String get wol_edit_device;

  /// WOL: device name field label
  ///
  /// In en, this message translates to:
  /// **'Device name'**
  String get wol_name;

  /// WOL: device name field hint
  ///
  /// In en, this message translates to:
  /// **'e.g. My PC'**
  String get wol_name_hint;

  /// WOL: MAC address field label
  ///
  /// In en, this message translates to:
  /// **'MAC address'**
  String get wol_mac;

  /// WOL: broadcast address field label
  ///
  /// In en, this message translates to:
  /// **'Broadcast address'**
  String get wol_broadcast;

  /// WOL: port field label
  ///
  /// In en, this message translates to:
  /// **'Port'**
  String get wol_port;

  /// WOL: wake button tooltip
  ///
  /// In en, this message translates to:
  /// **'Wake'**
  String get wol_wake;

  /// WOL: packet sent success message
  ///
  /// In en, this message translates to:
  /// **'Wake packet sent'**
  String get wol_sent;

  /// WOL: send failed message
  ///
  /// In en, this message translates to:
  /// **'Send failed, check network connection'**
  String get wol_send_failed;

  /// WOL: invalid MAC format message
  ///
  /// In en, this message translates to:
  /// **'Invalid MAC address format'**
  String get wol_invalid_mac;

  /// WOL: empty list placeholder
  ///
  /// In en, this message translates to:
  /// **'No devices yet. Tap the button to add one'**
  String get wol_empty;

  /// WOL: delete device confirm dialog. {name} is device name
  ///
  /// In en, this message translates to:
  /// **'Delete device \"{name}\"?'**
  String wol_delete_confirm(Object name);

  /// editor_undo label
  ///
  /// In en, this message translates to:
  /// **'Undo'**
  String get editor_undo;

  /// Placeholder shown inside an empty text region box in image editor draw mode
  ///
  /// In en, this message translates to:
  /// **'Enter text'**
  String get editor_text_hint;

  /// Bold toggle for text tool in image editor
  ///
  /// In en, this message translates to:
  /// **'Bold'**
  String get editor_font_bold;

  /// Italic toggle for text tool in image editor
  ///
  /// In en, this message translates to:
  /// **'Italic'**
  String get editor_font_italic;

  /// Underline toggle for text tool in image editor
  ///
  /// In en, this message translates to:
  /// **'Underline'**
  String get editor_font_underline;

  /// wol_port_hint label
  ///
  /// In en, this message translates to:
  /// **'Optional'**
  String get wol_port_hint;

  /// Quick Transfer P2P: quick_transfer_nearby_devices
  ///
  /// In en, this message translates to:
  /// **'Nearby devices'**
  String get quick_transfer_nearby_devices;

  /// Quick Transfer P2P: quick_transfer_scanning
  ///
  /// In en, this message translates to:
  /// **'Scanning for nearby devices…'**
  String get quick_transfer_scanning;

  /// Quick Transfer P2P: quick_transfer_tap_to_connect
  ///
  /// In en, this message translates to:
  /// **'Tap a device name to connect'**
  String get quick_transfer_tap_to_connect;

  /// Quick Transfer P2P: quick_transfer_select_files
  ///
  /// In en, this message translates to:
  /// **'Select files / folders to send'**
  String get quick_transfer_select_files;

  /// Quick Transfer P2P: quick_transfer_incoming
  ///
  /// In en, this message translates to:
  /// **'Incoming send request from {name}'**
  String quick_transfer_incoming(Object name);

  /// Quick Transfer P2P: quick_transfer_incoming_files
  ///
  /// In en, this message translates to:
  /// **'{count} files, {size}'**
  String quick_transfer_incoming_files(Object count, Object size);

  /// Quick Transfer P2P: quick_transfer_accept
  ///
  /// In en, this message translates to:
  /// **'Accept'**
  String get quick_transfer_accept;

  /// Quick Transfer P2P: quick_transfer_reject
  ///
  /// In en, this message translates to:
  /// **'Reject'**
  String get quick_transfer_reject;

  /// Quick Transfer P2P: quick_transfer_sending
  ///
  /// In en, this message translates to:
  /// **'Sending…'**
  String get quick_transfer_sending;

  /// Quick Transfer P2P: quick_transfer_receiving
  ///
  /// In en, this message translates to:
  /// **'Receiving…'**
  String get quick_transfer_receiving;

  /// Quick Transfer P2P: quick_transfer_complete
  ///
  /// In en, this message translates to:
  /// **'Transfer complete'**
  String get quick_transfer_complete;

  /// Quick Transfer P2P: quick_transfer_waiting_peer
  ///
  /// In en, this message translates to:
  /// **'Waiting for peer to connect…'**
  String get quick_transfer_waiting_peer;

  /// Quick Transfer P2P: quick_transfer_connected_waiting_files
  ///
  /// In en, this message translates to:
  /// **'Connected. Waiting for the sender to send files…'**
  String get quick_transfer_connected_waiting_files;

  /// Quick Transfer P2P: quick_transfer_permission_why
  ///
  /// In en, this message translates to:
  /// **'WiFi Direct scan requires location / nearby devices permission. Your location is not collected.'**
  String get quick_transfer_permission_why;

  /// Quick Transfer P2P: quick_transfer_permission_required
  ///
  /// In en, this message translates to:
  /// **'Quick Transfer needs location / nearby devices permission to discover peers'**
  String get quick_transfer_permission_required;

  /// Quick Transfer P2P: quick_transfer_not_supported
  ///
  /// In en, this message translates to:
  /// **'This device does not support WiFi Direct quick transfer'**
  String get quick_transfer_not_supported;

  /// Quick Transfer P2P: quick_transfer_disconnect
  ///
  /// In en, this message translates to:
  /// **'Disconnect'**
  String get quick_transfer_disconnect;

  /// Quick Transfer P2P: quick_transfer_cancel
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get quick_transfer_cancel;

  /// Quick Transfer P2P: quick_transfer_send_mode
  ///
  /// In en, this message translates to:
  /// **'Send'**
  String get quick_transfer_send_mode;

  /// Quick Transfer P2P: quick_transfer_receive_mode
  ///
  /// In en, this message translates to:
  /// **'Receive'**
  String get quick_transfer_receive_mode;

  /// Quick Transfer P2P: quick_transfer_device_name
  ///
  /// In en, this message translates to:
  /// **'This device'**
  String get quick_transfer_device_name;

  /// Quick Transfer P2P: quick_transfer_retry
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get quick_transfer_retry;

  /// Quick Transfer P2P: quick_transfer_permission_grant
  ///
  /// In en, this message translates to:
  /// **'Grant & Continue'**
  String get quick_transfer_permission_grant;

  /// Quick Transfer P2P: quick_transfer_open_settings
  ///
  /// In en, this message translates to:
  /// **'Open Settings'**
  String get quick_transfer_open_settings;

  /// Quick Transfer P2P: quick_transfer_create_group_failed
  ///
  /// In en, this message translates to:
  /// **'Failed to establish Quick Transfer connection. Please make sure WLAN is on and location/nearby device permission is granted.'**
  String get quick_transfer_create_group_failed;

  /// Quick Transfer P2P: quick_transfer_receive_path
  ///
  /// In en, this message translates to:
  /// **'Receive path'**
  String get quick_transfer_receive_path;

  /// Quick Transfer P2P: quick_transfer_back
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get quick_transfer_back;

  /// Quick Transfer P2P: quick_transfer_send_button
  ///
  /// In en, this message translates to:
  /// **'Send'**
  String get quick_transfer_send_button;

  /// Quick Transfer P2P: quick_transfer_open_location
  ///
  /// In en, this message translates to:
  /// **'Open file location'**
  String get quick_transfer_open_location;

  /// Quick Transfer P2P: quick_transfer_receive_complete
  ///
  /// In en, this message translates to:
  /// **'Receive complete'**
  String get quick_transfer_receive_complete;

  /// Quick Transfer P2P: quick_transfer_files_saved_to
  ///
  /// In en, this message translates to:
  /// **'Files saved to {path}'**
  String quick_transfer_files_saved_to(Object path);

  /// Quick Transfer P2P: quick_transfer_connect_btn
  ///
  /// In en, this message translates to:
  /// **'Connect'**
  String get quick_transfer_connect_btn;

  /// Quick Transfer P2P: quick_transfer_connected_btn
  ///
  /// In en, this message translates to:
  /// **'Connected'**
  String get quick_transfer_connected_btn;

  /// Quick Transfer P2P: quick_transfer_peer_unreachable
  ///
  /// In en, this message translates to:
  /// **'Unable to connect to this device. Please make sure the other party has opened Quick Transfer and is nearby.'**
  String get quick_transfer_peer_unreachable;

  /// Quick Transfer P2P: quick_transfer_selected_count
  ///
  /// In en, this message translates to:
  /// **'Selected {count} item(s)'**
  String quick_transfer_selected_count(Object count);

  /// Message shown when the FTP server is stopped.
  ///
  /// In en, this message translates to:
  /// **'FTP server stopped'**
  String get ftp_server_stopped;

  /// No description provided for @cat_toolbox.
  ///
  /// In en, this message translates to:
  /// **'Toolbox'**
  String get cat_toolbox;

  /// No description provided for @cat_toolbox_desc.
  ///
  /// In en, this message translates to:
  /// **'Tools'**
  String get cat_toolbox_desc;

  /// Quick Transfer P2P: waiting for peer to tap connect
  ///
  /// In en, this message translates to:
  /// **'Waiting for {name} to tap connect…'**
  String quick_transfer_waiting_for_x(Object name);

  /// Quick Transfer P2P: ask peer to tap connect
  ///
  /// In en, this message translates to:
  /// **'Ask the other device to also tap the Connect button for this device in Quick Transfer'**
  String get quick_transfer_ask_peer_connect;

  /// SMB wizard: no share names found on the server
  ///
  /// In en, this message translates to:
  /// **'No shares found'**
  String get ui_no_shares_found;

  /// SMB wizard: anonymous login checkbox label (en)
  ///
  /// In en, this message translates to:
  /// **'Anonymous login'**
  String get ui_anonymous_login;

  /// SMB wizard: share scan failed with error
  ///
  /// In en, this message translates to:
  /// **'Failed to scan shares: {error}'**
  String ui_share_scan_failed(Object error);

  /// SMB wizard: button to scan LAN for SMB devices without entering an IP
  ///
  /// In en, this message translates to:
  /// **'Scan LAN devices'**
  String get ui_scan_lan_devices;

  /// SMB wizard: scanning LAN devices in progress
  ///
  /// In en, this message translates to:
  /// **'Scanning LAN devices…'**
  String get ui_scanning_lan;

  /// SMB wizard: no SMB devices found on the LAN
  ///
  /// In en, this message translates to:
  /// **'No SMB devices found on the LAN'**
  String get ui_lan_no_devices;

  /// SMB wizard: hint to tap a discovered device to fill address and share name
  ///
  /// In en, this message translates to:
  /// **'Tap a device to fill its address and share name'**
  String get ui_lan_scan_hint;

  /// No description provided for @vault_enter_password.
  ///
  /// In en, this message translates to:
  /// **'Enter password to unlock'**
  String get vault_enter_password;

  /// No description provided for @vault_incorrect_password.
  ///
  /// In en, this message translates to:
  /// **'Incorrect password'**
  String get vault_incorrect_password;

  /// No description provided for @vault_next.
  ///
  /// In en, this message translates to:
  /// **'Next'**
  String get vault_next;

  /// No description provided for @vault_unlock.
  ///
  /// In en, this message translates to:
  /// **'Unlock'**
  String get vault_unlock;

  /// No description provided for @vault_fingerprint.
  ///
  /// In en, this message translates to:
  /// **'Unlock with fingerprint'**
  String get vault_fingerprint;

  /// No description provided for @vault_fingerprint_failed.
  ///
  /// In en, this message translates to:
  /// **'Fingerprint authentication failed'**
  String get vault_fingerprint_failed;

  /// No description provided for @vault_min_length.
  ///
  /// In en, this message translates to:
  /// **'Password must be at least 4 characters'**
  String get vault_min_length;

  /// No description provided for @vault_pwd_alphanumeric.
  ///
  /// In en, this message translates to:
  /// **'Password (letters, digits or symbols)'**
  String get vault_pwd_alphanumeric;

  /// No description provided for @vault_enable_fingerprint.
  ///
  /// In en, this message translates to:
  /// **'Enable fingerprint unlock'**
  String get vault_enable_fingerprint;

  /// No description provided for @vault_biometric_desc.
  ///
  /// In en, this message translates to:
  /// **'Use your fingerprint to unlock the vault quickly'**
  String get vault_biometric_desc;

  /// No description provided for @vault_export_backup.
  ///
  /// In en, this message translates to:
  /// **'Export backup'**
  String get vault_export_backup;

  /// No description provided for @vault_export_backup_desc.
  ///
  /// In en, this message translates to:
  /// **'Export an encrypted vault backup (.zip)'**
  String get vault_export_backup_desc;

  /// No description provided for @vault_import_backup.
  ///
  /// In en, this message translates to:
  /// **'Import backup'**
  String get vault_import_backup;

  /// No description provided for @vault_backup_restore.
  ///
  /// In en, this message translates to:
  /// **'Backup / Restore'**
  String get vault_backup_restore;

  /// No description provided for @vault_import_backup_desc.
  ///
  /// In en, this message translates to:
  /// **'Restore vault from a backup (.zip)'**
  String get vault_import_backup_desc;

  /// No description provided for @vault_uninstall_warning.
  ///
  /// In en, this message translates to:
  /// **'Uninstalling the app clears sandbox-encrypted files. Export a backup first.'**
  String get vault_uninstall_warning;

  /// No description provided for @vault_backup_exported.
  ///
  /// In en, this message translates to:
  /// **'Backup exported to'**
  String get vault_backup_exported;

  /// No description provided for @vault_backup_imported.
  ///
  /// In en, this message translates to:
  /// **'Items imported'**
  String get vault_backup_imported;

  /// No description provided for @vault_export_failed.
  ///
  /// In en, this message translates to:
  /// **'Backup export failed'**
  String get vault_export_failed;

  /// No description provided for @vault_import_failed.
  ///
  /// In en, this message translates to:
  /// **'Backup import failed'**
  String get vault_import_failed;

  /// Slider label
  ///
  /// In en, this message translates to:
  /// **'Font'**
  String get ui_font_size;

  /// Slider label
  ///
  /// In en, this message translates to:
  /// **'Line width'**
  String get ui_line_width;

  /// archive_viewer_screen.dart failed to open an item in archive
  ///
  /// In en, this message translates to:
  /// **'Cannot open: {e}'**
  String archive_open_failed_with_reason(String e);

  /// archive_viewer_screen.dart failed to extract an item out of archive
  ///
  /// In en, this message translates to:
  /// **'Extraction failed: {e}'**
  String archive_extract_failed_with_reason(String e);

  /// archive_viewer_screen.dart specific message for empty/unsupported archive entries
  ///
  /// In en, this message translates to:
  /// **'File is empty or cannot be decompressed (it may be too large, corrupted, or use an unsupported compression format)'**
  String get archive_unsupported_format;

  /// vault backup UI string
  ///
  /// In en, this message translates to:
  /// **'The backup file will be saved to the following location:'**
  String get vault_export_backup_confirm;

  /// vault backup UI string
  ///
  /// In en, this message translates to:
  /// **'Only .zip backup files are supported'**
  String get vault_import_only_zip;

  /// vault backup UI string
  ///
  /// In en, this message translates to:
  /// **'Open the folder where the backup is saved?'**
  String get vault_open_backup_location;

  /// No description provided for @open_file.
  ///
  /// In en, this message translates to:
  /// **'Open'**
  String get open_file;

  /// No description provided for @open_in_location.
  ///
  /// In en, this message translates to:
  /// **'Open file location'**
  String get open_in_location;

  /// No description provided for @open_with_title.
  ///
  /// In en, this message translates to:
  /// **'Open with'**
  String get open_with_title;

  /// No description provided for @open_with_no_apps.
  ///
  /// In en, this message translates to:
  /// **'No apps found that can open this file'**
  String get open_with_no_apps;

  /// Title for share permission prompt
  ///
  /// In en, this message translates to:
  /// **'Permission required'**
  String get share_permission_title;

  /// Message for share permission prompt
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 does not have permission to access this file. Please share it again or grant permission and retry.'**
  String get share_permission_message;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Uploading to VirusTotal and waiting for analysis, about 1-2 minutes...'**
  String get vt_uploading;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Scan result: Safe'**
  String get vt_safe_title;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Scan result: Risk detected'**
  String get vt_risk_title;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Scan result: Not in database'**
  String get vt_unknown_title;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Malicious engines: {n}'**
  String vt_malicious_count(Object n);

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Suspicious engines: {n}'**
  String vt_suspicious_count(Object n);

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Harmless engines: {n}'**
  String vt_harmless_count(Object n);

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Undetected engines: {n}'**
  String vt_undetected_count(Object n);

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'This file is not in the VirusTotal database yet. You can upload it for a full scan, or skip and continue installing.'**
  String get vt_not_found_msg;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Scan failed: {error}'**
  String vt_scan_failed(Object error);

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Install anyway'**
  String get vt_continue_install;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Upload for full scan'**
  String get vt_upload_scan;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'View full report'**
  String get vt_open_report;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'VirusTotal API key saved'**
  String get vt_key_saved;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Invalid API key, please check and retry'**
  String get vt_key_invalid;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Scanning APK with VirusTotal...'**
  String get vt_scan_before_install;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get vt_retry;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get vt_cancel;

  /// virustotal scan
  ///
  /// In en, this message translates to:
  /// **'Waiting for VirusTotal analysis...'**
  String get vt_analyzing;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'APK Installation Security Scan'**
  String get vt_settings_title;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Automatically detect malware before installing APK (powered by VirusTotal)'**
  String get vt_settings_subtitle;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'What is this?'**
  String get vt_what_is_title;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'When enabled, files are automatically scanned with VirusTotal for malware before installing an APK. Without an API key, installation works exactly as before and is not affected.'**
  String get vt_what_is_desc;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'API Key'**
  String get vt_api_key_label;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Configured'**
  String get vt_current_key_configured;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Not configured'**
  String get vt_not_configured;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Paste your VirusTotal API key'**
  String get vt_api_key_hint;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Save & verify'**
  String get vt_save_key;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'How to get an API key?'**
  String get vt_how_to_get_title;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'1. Open virustotal.com and sign in (free registration with a Google account)'**
  String get vt_step_1;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'2. Tap your avatar in the top-right corner, then select \"API key\"'**
  String get vt_step_2;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'3. Tap the copy icon to copy your API key'**
  String get vt_step_3;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'4. Return to this page and paste it into the field above'**
  String get vt_step_4;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'5. Tap \"Save & verify\"; an invalid key will be flagged'**
  String get vt_step_5;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Open website'**
  String get vt_open_vt;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Free account limit: 4 requests/minute, enough for everyday installation scans.'**
  String get vt_limit_note;

  /// virustotal settings
  ///
  /// In en, this message translates to:
  /// **'Privacy note: by default only the file hash is uploaded for lookup, not the file itself; files are only uploaded when you actively choose \"Upload for full scan\".'**
  String get vt_privacy_note;

  /// virustotal settings / silent install
  ///
  /// In en, this message translates to:
  /// **'Silent install'**
  String get vt_silent_install;

  /// virustotal settings / silent install
  ///
  /// In en, this message translates to:
  /// **'Root or Shizuku access detected — installations proceed without confirmation'**
  String get vt_silent_install_ready;

  /// virustotal settings / silent install
  ///
  /// In en, this message translates to:
  /// **'Requires Root or Shizuku permission to enable'**
  String get vt_silent_install_requires;

  /// virustotal settings / silent install
  ///
  /// In en, this message translates to:
  /// **'Installation succeeded'**
  String get vt_install_success;

  /// virustotal settings / keep apk
  ///
  /// In en, this message translates to:
  /// **'Keep APK after install'**
  String get vt_keep_apk;

  /// virustotal settings / keep apk
  ///
  /// In en, this message translates to:
  /// **'Copy a temp copy before install to prevent the system installer from deleting the source APK'**
  String get vt_keep_apk_desc;

  /// apk open mode: apk_open_mode_title
  ///
  /// In en, this message translates to:
  /// **'APK open method'**
  String get apk_open_mode_title;

  /// apk open mode: apk_open_mode_desc
  ///
  /// In en, this message translates to:
  /// **'Use the system chooser to open APKs so third-party installers like InstallerX can handle them; off uses the built-in installer.'**
  String get apk_open_mode_desc;

  /// virustotal scan dialog buttons
  ///
  /// In en, this message translates to:
  /// **'Install'**
  String get vt_install;

  /// virustotal scan dialog buttons
  ///
  /// In en, this message translates to:
  /// **'Install directly'**
  String get vt_direct_install;

  /// biometric prompt messages
  ///
  /// In en, this message translates to:
  /// **'Verify your fingerprint to continue'**
  String get biometric_verify_hint;

  /// biometric prompt messages
  ///
  /// In en, this message translates to:
  /// **'Verify fingerprint to unlock the vault'**
  String get biometric_reason_vault;

  /// biometric prompt messages
  ///
  /// In en, this message translates to:
  /// **'Verify fingerprint to pass Remote Guard'**
  String get biometric_reason_remote_guard;

  /// biometric prompt messages
  ///
  /// In en, this message translates to:
  /// **'Verify fingerprint to enter the app'**
  String get biometric_reason_app_lock;

  /// apk install settings page title and subtitle
  ///
  /// In en, this message translates to:
  /// **'APK Install Settings'**
  String get vt_install_settings_title;

  /// category noise filter (ui_noise_filter_images_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide icons & tiny images (<30KB)'**
  String get ui_noise_filter_images_subtitle;

  /// category noise filter (ui_noise_filter_videos_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide short clips & fragments (<1MB)'**
  String get ui_noise_filter_videos_subtitle;

  /// category noise filter (ui_noise_filter_screenshots_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide notification & shortcut icons (<5KB)'**
  String get ui_noise_filter_screenshots_subtitle;

  /// category noise filter (ui_noise_filter_audios_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide sound effects, alerts & recordings (<60s)'**
  String get ui_noise_filter_audios_subtitle;

  /// category noise filter (ui_noise_filter_documents_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide broken/empty documents (0KB)'**
  String get ui_noise_filter_documents_subtitle;

  /// category noise filter (ui_noise_filter_archives_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide broken/empty archives (<100B)'**
  String get ui_noise_filter_archives_subtitle;

  /// category noise filter (ui_noise_filter_downloads_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide broken/empty downloads (0KB)'**
  String get ui_noise_filter_downloads_subtitle;

  /// category noise filter (ui_noise_filter_apks_subtitle)
  ///
  /// In en, this message translates to:
  /// **'Hide broken/tiny APKs (<100KB)'**
  String get ui_noise_filter_apks_subtitle;

  /// media filter screen (ui_media_filter_master_switch)
  ///
  /// In en, this message translates to:
  /// **'Enable Smart Filter'**
  String get ui_media_filter_master_switch;

  /// media filter screen (ui_media_filter_master_hint)
  ///
  /// In en, this message translates to:
  /// **'When enabled, small files, short videos/audios and other noise will be filtered by the rules below'**
  String get ui_media_filter_master_hint;

  /// media filter screen (ui_media_filter_rules)
  ///
  /// In en, this message translates to:
  /// **'Filter Rules'**
  String get ui_media_filter_rules;

  /// media filter screen (ui_media_filter_restore_default)
  ///
  /// In en, this message translates to:
  /// **'Restore Default'**
  String get ui_media_filter_restore_default;

  /// category settings screen (ui_category_settings_title)
  ///
  /// In en, this message translates to:
  /// **'Category settings'**
  String get ui_category_settings_title;

  /// category settings screen description (ui_category_settings_description)
  ///
  /// In en, this message translates to:
  /// **'Manage filter rules and scan locations for this category'**
  String get ui_category_settings_description;

  /// category settings - blocked folders
  ///
  /// In en, this message translates to:
  /// **'Blocked folders'**
  String get ui_excluded_folders_title;

  /// category settings - blocked folders
  ///
  /// In en, this message translates to:
  /// **'No blocked folders yet. After adding, this category will no longer scan files in that folder'**
  String get ui_excluded_folders_empty;

  /// category settings - blocked folders
  ///
  /// In en, this message translates to:
  /// **'Add blocked folder'**
  String get ui_add_excluded_folder;

  /// category settings - blocked folders
  ///
  /// In en, this message translates to:
  /// **'Remove block'**
  String get ui_remove_excluded_folder;

  /// apk bundle install - extracting dialog
  ///
  /// In en, this message translates to:
  /// **'Extracting…'**
  String get vt_extracting;

  /// apk bundle install - no apk found in bundle
  ///
  /// In en, this message translates to:
  /// **'No installable APK found in the bundle'**
  String get vt_no_apk_in_bundle;

  /// apk bundle install - cannot launch split installer
  ///
  /// In en, this message translates to:
  /// **'Unable to launch split APK installer'**
  String get vt_split_installer_launch_failed;

  /// apk bundle install - extract failed prefix
  ///
  /// In en, this message translates to:
  /// **'Failed to extract package: '**
  String get vt_extract_failed;

  /// virus total - cannot open report link
  ///
  /// In en, this message translates to:
  /// **'Unable to open report link'**
  String get vt_open_report_failed;

  /// silent install fallback to system installer notice
  ///
  /// In en, this message translates to:
  /// **'Silent install attempted but lacked permission; using the system installer'**
  String get vt_silent_fallback;

  /// File browser action bar: go back in navigation history
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get ui_nav_back;

  /// File browser action bar: go forward in navigation history
  ///
  /// In en, this message translates to:
  /// **'Forward'**
  String get ui_nav_forward;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Custom'**
  String get ui_custom_theme;

  /// Custom theme color picker: ui_preset_colors
  ///
  /// In en, this message translates to:
  /// **'Preset Colors'**
  String get ui_preset_colors;

  /// crypt: crypt_settings_title
  ///
  /// In en, this message translates to:
  /// **'Password Configuration'**
  String get crypt_settings_title;

  /// No description provided for @vault_config_password.
  ///
  /// In en, this message translates to:
  /// **'Password Configuration'**
  String get vault_config_password;

  /// issue 83 dual route: dual_host_title
  ///
  /// In en, this message translates to:
  /// **'Dual route (remote access)'**
  String get dual_host_title;

  /// issue 83 dual route: dual_host_desc
  ///
  /// In en, this message translates to:
  /// **'The primary address connects directly over the local network (LAN). If it is unreachable within 1.2 s, Z3nF113 switches to the fallback address below.'**
  String get dual_host_desc;

  /// issue 83 dual route: dual_host_fallback_host
  ///
  /// In en, this message translates to:
  /// **'Fallback remote address (e.g. Tailscale IP)'**
  String get dual_host_fallback_host;

  /// issue 83 dual route: dual_host_fallback_port
  ///
  /// In en, this message translates to:
  /// **'Fallback port'**
  String get dual_host_fallback_port;

  /// issue 83 dual route: dual_host_use_proxy
  ///
  /// In en, this message translates to:
  /// **'Use SOCKS5 proxy for the fallback address'**
  String get dual_host_use_proxy;

  /// issue 83 dual route: dual_host_route_indicator
  ///
  /// In en, this message translates to:
  /// **'Show route status indicator'**
  String get dual_host_route_indicator;

  /// issue 83 dual route: dual_host_route_indicator_desc
  ///
  /// In en, this message translates to:
  /// **'Green home = LAN direct, blue tunnel = SOCKS5, yellow sync = probing'**
  String get dual_host_route_indicator_desc;

  /// issue 83 dual route: dual_host_vpn_indicator
  ///
  /// In en, this message translates to:
  /// **'Show VPN badge when a system VPN is active'**
  String get dual_host_vpn_indicator;

  /// issue 83 dual route: dual_host_vpn_indicator_desc
  ///
  /// In en, this message translates to:
  /// **'Compact VPN badge at the top-left of the connection icon'**
  String get dual_host_vpn_indicator_desc;

  /// issue 83 dual route: dual_host_ping_interval
  ///
  /// In en, this message translates to:
  /// **'NAS probe interval'**
  String get dual_host_ping_interval;

  /// issue 83 dual route: dual_host_seconds
  ///
  /// In en, this message translates to:
  /// **'s'**
  String get dual_host_seconds;

  /// issue 83 dual route: remote_shortcut_pin_title
  ///
  /// In en, this message translates to:
  /// **'Add to home screen'**
  String get remote_shortcut_pin_title;

  /// issue 83 dual route: remote_shortcut_pin_sent
  ///
  /// In en, this message translates to:
  /// **'Shortcut request for \"{name}\" sent to the home screen'**
  String remote_shortcut_pin_sent(String name);

  /// issue 83 dual route: remote_intent_dialog_title
  ///
  /// In en, this message translates to:
  /// **'Automation Intent (MacroDroid)'**
  String get remote_intent_dialog_title;

  /// issue 83 dual route: remote_intent_dialog_body_intent
  ///
  /// In en, this message translates to:
  /// **'1. Use a “Send Intent” action:\n• Target: Activity\n• Package and class: leave empty\n• Extras — type “String”:'**
  String get remote_intent_dialog_body_intent;

  /// issue 83 dual route: remote_intent_dialog_body_url
  ///
  /// In en, this message translates to:
  /// **'2. Or via “Open URL”:'**
  String get remote_intent_dialog_body_url;

  /// issue 83 dual route: remote_intent_label_action
  ///
  /// In en, this message translates to:
  /// **'Action'**
  String get remote_intent_label_action;

  /// issue 83 dual route: remote_intent_label_conn_id
  ///
  /// In en, this message translates to:
  /// **'Extra 1: connection_id (name or ID)'**
  String get remote_intent_label_conn_id;

  /// issue 83 dual route: remote_intent_label_remote_path
  ///
  /// In en, this message translates to:
  /// **'Extra 2: remote_path (target folder path)'**
  String get remote_intent_label_remote_path;

  /// issue 83 dual route: remote_intent_label_uri
  ///
  /// In en, this message translates to:
  /// **'URI link'**
  String get remote_intent_label_uri;

  /// issue 83 dual route: remote_shortcut_open_failed
  ///
  /// In en, this message translates to:
  /// **'Failed to open {name}: {error}'**
  String remote_shortcut_open_failed(String name, String error);

  /// issue 83 feedback: transfer_mode_title
  ///
  /// In en, this message translates to:
  /// **'Sequential file transfer'**
  String get transfer_mode_title;

  /// issue 83 feedback: transfer_mode_desc
  ///
  /// In en, this message translates to:
  /// **'When enabled, files are uploaded one by one and each is committed to the server immediately, so files already finished survive a dropped connection (great on mobile data / VPN tunnels); disabled = concurrent uploads for maximum speed'**
  String get transfer_mode_desc;

  /// issue 83 feedback: remote_download_progress
  ///
  /// In en, this message translates to:
  /// **'Downloading to local cache'**
  String get remote_download_progress;

  /// v2.1.3 remote error localization: remote_err_cancelled
  ///
  /// In en, this message translates to:
  /// **'Operation cancelled'**
  String get remote_err_cancelled;

  /// v2.1.3 remote error localization: remote_err_auth
  ///
  /// In en, this message translates to:
  /// **'Login failed: wrong username or password. If using a key, check the private key and its passphrase.'**
  String get remote_err_auth;

  /// v2.1.3 remote error localization: remote_err_not_connected
  ///
  /// In en, this message translates to:
  /// **'Not connected to the server. Connect first and try again.'**
  String get remote_err_not_connected;

  /// v2.1.3 remote error localization: remote_err_not_found
  ///
  /// In en, this message translates to:
  /// **'The file or folder does not exist (it may have been moved or deleted).'**
  String get remote_err_not_found;

  /// v2.1.3 remote error localization: remote_err_timeout
  ///
  /// In en, this message translates to:
  /// **'Connection timed out: the server responded too slowly or the network is unstable. Please try again.'**
  String get remote_err_timeout;

  /// v2.1.3 remote error localization: remote_err_connection
  ///
  /// In en, this message translates to:
  /// **'Could not connect to the server: check the address, port, network, and that the server is running.'**
  String get remote_err_connection;

  /// v2.1.3 remote error localization: remote_err_reconnect
  ///
  /// In en, this message translates to:
  /// **'The connection to the server was lost and is trying to reconnect.'**
  String get remote_err_reconnect;

  /// v2.1.3 remote error localization: remote_err_download
  ///
  /// In en, this message translates to:
  /// **'Download failed. Check the network and try again.'**
  String get remote_err_download;

  /// v2.1.3 remote error localization: remote_err_upload
  ///
  /// In en, this message translates to:
  /// **'Upload failed. Check the network and try again.'**
  String get remote_err_upload;

  /// v2.1.3 remote error localization: remote_err_delete
  ///
  /// In en, this message translates to:
  /// **'Delete failed. Please try again.'**
  String get remote_err_delete;

  /// v2.1.3 remote error localization: remote_err_rename
  ///
  /// In en, this message translates to:
  /// **'Rename failed. Please try again.'**
  String get remote_err_rename;

  /// v2.1.3 remote error localization: remote_err_create_dir
  ///
  /// In en, this message translates to:
  /// **'Failed to create folder. Please try again.'**
  String get remote_err_create_dir;

  /// v2.1.3 remote error localization: remote_err_dir_open
  ///
  /// In en, this message translates to:
  /// **'Cannot open this folder. Make sure you have access.'**
  String get remote_err_dir_open;

  /// v2.1.3 remote error localization: remote_err_server
  ///
  /// In en, this message translates to:
  /// **'The server returned an error (status code {code}). Contact the server admin.'**
  String remote_err_server(Object code);

  /// v2.1.3 remote error localization: remote_err_generic
  ///
  /// In en, this message translates to:
  /// **'Operation failed. Please try again.'**
  String get remote_err_generic;

  /// app icon: app_icon_add_title
  ///
  /// In en, this message translates to:
  /// **'Add to home screen'**
  String get app_icon_add_title;

  /// app icon: app_icon_add_body
  ///
  /// In en, this message translates to:
  /// **'Android does not allow replacing the app icon with an external image. Use one of the options below to place your custom image on the home screen:'**
  String get app_icon_add_body;

  /// app icon: app_icon_add_shortcut
  ///
  /// In en, this message translates to:
  /// **'Shortcut'**
  String get app_icon_add_shortcut;

  /// app icon: app_icon_add_shortcut_desc
  ///
  /// In en, this message translates to:
  /// **'Adds a launch icon using your custom image'**
  String get app_icon_add_shortcut_desc;

  /// app icon: app_icon_add_widget
  ///
  /// In en, this message translates to:
  /// **'Home screen widget'**
  String get app_icon_add_widget;

  /// app icon: app_icon_add_widget_desc
  ///
  /// In en, this message translates to:
  /// **'A 1×1 widget, works with every launcher'**
  String get app_icon_add_widget_desc;

  /// app icon: app_icon_add_change_image
  ///
  /// In en, this message translates to:
  /// **'Change image'**
  String get app_icon_add_change_image;

  /// app icon: app_icon_add_change_image_desc
  ///
  /// In en, this message translates to:
  /// **'Pick another image to use as the icon'**
  String get app_icon_add_change_image_desc;

  /// app icon: app_icon_add_cancelled
  ///
  /// In en, this message translates to:
  /// **'Not added: cancelled'**
  String get app_icon_add_cancelled;

  /// app icon: app_icon_add_unsupported
  ///
  /// In en, this message translates to:
  /// **'Your launcher does not support adding automatically — long-press the home screen to add it manually'**
  String get app_icon_add_unsupported;

  /// vault/crypt: vault_encrypt_done
  ///
  /// In en, this message translates to:
  /// **'Encryption successful'**
  String get vault_encrypt_done;

  /// vault/crypt: vault_decrypt_done
  ///
  /// In en, this message translates to:
  /// **'Decryption successful'**
  String get vault_decrypt_done;

  /// vault/crypt: vault_encrypt_partial
  ///
  /// In en, this message translates to:
  /// **'Encryption finished: {success} succeeded, {failed} failed'**
  String vault_encrypt_partial(Object failed, Object success);

  /// vault/crypt: vault_decrypt_partial
  ///
  /// In en, this message translates to:
  /// **'Decryption finished: {success} succeeded, {failed} failed'**
  String vault_decrypt_partial(Object failed, Object success);

  /// vault/crypt: vault_no_encrypted_selected
  ///
  /// In en, this message translates to:
  /// **'No encrypted items selected'**
  String get vault_no_encrypted_selected;

  /// vault/crypt: vault_decrypt_confirm_multi_desc
  ///
  /// In en, this message translates to:
  /// **'Decrypt {count} selected files? They will be restored to normal files after decryption.'**
  String vault_decrypt_confirm_multi_desc(Object count);

  /// vault/crypt: vault_removed_from_list
  ///
  /// In en, this message translates to:
  /// **'Removed from list'**
  String get vault_removed_from_list;

  /// vault help: vault_help
  ///
  /// In en, this message translates to:
  /// **'Help'**
  String get vault_help;

  /// vault help: vault_help_title
  ///
  /// In en, this message translates to:
  /// **'Vault Help'**
  String get vault_help_title;

  /// vault help: vault_help_intro
  ///
  /// In en, this message translates to:
  /// **'The vault uses the same crypt format as rclone. Encryption and decryption happen entirely on this device, and the key never leaves it.'**
  String get vault_help_intro;

  /// vault help: vault_help_highlights
  ///
  /// In en, this message translates to:
  /// **'Highlights'**
  String get vault_help_highlights;

  /// vault help: vault_help_hl1_title
  ///
  /// In en, this message translates to:
  /// **'Zero-knowledge encryption'**
  String get vault_help_hl1_title;

  /// vault help: vault_help_hl1_desc
  ///
  /// In en, this message translates to:
  /// **'The master password and salt stay on this device only, so no cloud service or third party can decrypt your files.'**
  String get vault_help_hl1_desc;

  /// vault help: vault_help_hl2_title
  ///
  /// In en, this message translates to:
  /// **'Works with rclone and OpenList'**
  String get vault_help_hl2_title;

  /// vault help: vault_help_hl2_desc
  ///
  /// In en, this message translates to:
  /// **'The same crypt format is used, so rclone on a computer can decrypt exactly the same files.'**
  String get vault_help_hl2_desc;

  /// vault help: vault_help_hl3_title
  ///
  /// In en, this message translates to:
  /// **'Multiple passwords, remote reading'**
  String get vault_help_hl3_title;

  /// vault help: vault_help_hl3_desc
  ///
  /// In en, this message translates to:
  /// **'Bind a different password profile to each folder, and browse or stream remote folders without downloading them first.'**
  String get vault_help_hl3_desc;

  /// vault help: vault_help_basics
  ///
  /// In en, this message translates to:
  /// **'Basic operations'**
  String get vault_help_basics;

  /// vault help: vault_help_b1_title
  ///
  /// In en, this message translates to:
  /// **'1. Set the master password first'**
  String get vault_help_b1_title;

  /// vault help: vault_help_b1_desc
  ///
  /// In en, this message translates to:
  /// **'Configure the master password and salt in Password profiles and memorise them; they are independent of the vault unlock password.'**
  String get vault_help_b1_desc;

  /// vault help: vault_help_b2_title
  ///
  /// In en, this message translates to:
  /// **'2. Encrypt files'**
  String get vault_help_b2_title;

  /// vault help: vault_help_b2_desc
  ///
  /// In en, this message translates to:
  /// **'Select files in the browser, tap Encrypt, then choose in-place or sandbox encryption.'**
  String get vault_help_b2_desc;

  /// vault help: vault_help_b3_title
  ///
  /// In en, this message translates to:
  /// **'3. View and open'**
  String get vault_help_b3_title;

  /// vault help: vault_help_b3_desc
  ///
  /// In en, this message translates to:
  /// **'Encrypted items are listed in the vault; tapping one decrypts it temporarily for preview.'**
  String get vault_help_b3_desc;

  /// vault help: vault_help_b4_title
  ///
  /// In en, this message translates to:
  /// **'4. Decrypt'**
  String get vault_help_b4_title;

  /// vault help: vault_help_b4_desc
  ///
  /// In en, this message translates to:
  /// **'Select an item and tap Decrypt to restore it as a normal file in its original place.'**
  String get vault_help_b4_desc;

  /// vault help: vault_help_b5_title
  ///
  /// In en, this message translates to:
  /// **'5. Back up and restore'**
  String get vault_help_b5_title;

  /// vault help: vault_help_b5_desc
  ///
  /// In en, this message translates to:
  /// **'Export a backup containing your encryption profiles from Backup / Restore before uninstalling the app.'**
  String get vault_help_b5_desc;

  /// vault help: vault_help_compat
  ///
  /// In en, this message translates to:
  /// **'Compatibility'**
  String get vault_help_compat;

  /// vault help: vault_help_c1_title
  ///
  /// In en, this message translates to:
  /// **'Encryption format'**
  String get vault_help_c1_title;

  /// vault help: vault_help_c1_desc
  ///
  /// In en, this message translates to:
  /// **'Content uses XSalsa20-Poly1305; names are EME-encrypted and encoded as base32/base64, optionally with a .bin suffix.'**
  String get vault_help_c1_desc;

  /// vault help: vault_help_c2_title
  ///
  /// In en, this message translates to:
  /// **'Cloud drives and sync'**
  String get vault_help_c2_title;

  /// vault help: vault_help_c2_desc
  ///
  /// In en, this message translates to:
  /// **'Ciphertext syncs fine with any drive or sync tool; the server only sees ciphertext and never the real file names.'**
  String get vault_help_c2_desc;

  /// vault help: vault_help_c3_title
  ///
  /// In en, this message translates to:
  /// **'Known limits'**
  String get vault_help_c3_title;

  /// vault help: vault_help_c3_desc
  ///
  /// In en, this message translates to:
  /// **'Encrypted names are much longer, so very long names may fail; rename only inside this app, since editing a ciphertext name makes it undecryptable.'**
  String get vault_help_c3_desc;

  /// vault help: vault_help_inplace
  ///
  /// In en, this message translates to:
  /// **'In-place encryption'**
  String get vault_help_inplace;

  /// vault help: vault_help_inplace_intro
  ///
  /// In en, this message translates to:
  /// **'In-place encryption encrypts files where they are: content and name are replaced by ciphertext, and the file stays in its original folder instead of moving into the private vault directory.'**
  String get vault_help_inplace_intro;

  /// vault help: vault_help_ip1_title
  ///
  /// In en, this message translates to:
  /// **'Relation to the original folder'**
  String get vault_help_ip1_title;

  /// vault help: vault_help_ip1_desc
  ///
  /// In en, this message translates to:
  /// **'Location and folder structure stay unchanged; encrypted files get a lock badge in the browser.'**
  String get vault_help_ip1_desc;

  /// vault help: vault_help_ip2_title
  ///
  /// In en, this message translates to:
  /// **'What other apps see'**
  String get vault_help_ip2_title;

  /// vault help: vault_help_ip2_desc
  ///
  /// In en, this message translates to:
  /// **'Other file managers and players only see meaningless ciphertext names and cannot open them, which is exactly the protection.'**
  String get vault_help_ip2_desc;

  /// vault help: vault_help_ip3_title
  ///
  /// In en, this message translates to:
  /// **'When to use it'**
  String get vault_help_ip3_title;

  /// vault help: vault_help_ip3_desc
  ///
  /// In en, this message translates to:
  /// **'When you want to keep the folder structure and let third-party cloud apps keep syncing those files.'**
  String get vault_help_ip3_desc;

  /// vault help: vault_help_ip4_title
  ///
  /// In en, this message translates to:
  /// **'Risks and advice'**
  String get vault_help_ip4_title;

  /// vault help: vault_help_ip4_desc
  ///
  /// In en, this message translates to:
  /// **'Encryption replaces the original file directly, so an interruption may leave partial files. Back up first and make sure the target folder is writable when decrypting.'**
  String get vault_help_ip4_desc;

  /// vault help: vault_help_notice
  ///
  /// In en, this message translates to:
  /// **'Notes'**
  String get vault_help_notice;

  /// vault help: vault_help_n1
  ///
  /// In en, this message translates to:
  /// **'The password and salt already used for encrypted files cannot be changed; create a new profile if you need a different one.'**
  String get vault_help_n1;

  /// vault help: vault_help_n2
  ///
  /// In en, this message translates to:
  /// **'Sandbox-encrypted files live in the private app directory and are removed when the app is uninstalled.'**
  String get vault_help_n2;

  /// vault help: vault_help_n3
  ///
  /// In en, this message translates to:
  /// **'If the master password is forgotten, no encrypted file can be recovered, so always export a backup and keep it safe.'**
  String get vault_help_n3;

  /// crypt: vault_remote_encrypt
  ///
  /// In en, this message translates to:
  /// **'Remote Encryption'**
  String get vault_remote_encrypt;

  /// crypt: vault_encrypt_uploading
  ///
  /// In en, this message translates to:
  /// **'Encrypting and uploading...'**
  String get vault_encrypt_uploading;

  /// crypt: vault_encrypt_upload_done
  ///
  /// In en, this message translates to:
  /// **'Encrypted upload complete'**
  String get vault_encrypt_upload_done;

  /// crypt: vault_encrypt_upload_failed
  ///
  /// In en, this message translates to:
  /// **'Encrypted upload failed'**
  String get vault_encrypt_upload_failed;

  /// crypt: crypt_remote_upload
  ///
  /// In en, this message translates to:
  /// **'Encrypt and upload'**
  String get crypt_remote_upload;

  /// crypt: crypt_remote_download_done
  ///
  /// In en, this message translates to:
  /// **'Decrypted download complete'**
  String get crypt_remote_download_done;

  /// crypt: crypt_remote_download_failed
  ///
  /// In en, this message translates to:
  /// **'Decrypted download failed'**
  String get crypt_remote_download_failed;

  /// crypt: vault_remote_crypt_open_failed
  ///
  /// In en, this message translates to:
  /// **'Failed to open remote encrypted file'**
  String get vault_remote_crypt_open_failed;

  /// crypt: vault_remote_crypt_unsupported
  ///
  /// In en, this message translates to:
  /// **'This file type is not supported for remote encrypted streaming'**
  String get vault_remote_crypt_unsupported;

  /// crypt: vault_link_remote_crypt
  ///
  /// In en, this message translates to:
  /// **'Link remote encrypted folder'**
  String get vault_link_remote_crypt;

  /// crypt: vault_link_remote_crypt_success
  ///
  /// In en, this message translates to:
  /// **'Remote encrypted folder linked'**
  String get vault_link_remote_crypt_success;

  /// crypt: vault_unlink_remote_crypt
  ///
  /// In en, this message translates to:
  /// **'Unlink'**
  String get vault_unlink_remote_crypt;

  /// vault/crypt: vault_exporting
  ///
  /// In en, this message translates to:
  /// **'Exporting...'**
  String get vault_exporting;

  /// vault/crypt: vault_importing
  ///
  /// In en, this message translates to:
  /// **'Importing...'**
  String get vault_importing;

  /// vault/crypt: vault_importing_backup
  ///
  /// In en, this message translates to:
  /// **'Importing backup...'**
  String get vault_importing_backup;

  /// vault/crypt: vault_restoring
  ///
  /// In en, this message translates to:
  /// **'Restoring...'**
  String get vault_restoring;

  /// vault/crypt: vault_decrypting
  ///
  /// In en, this message translates to:
  /// **'Decrypting...'**
  String get vault_decrypting;

  /// vault/crypt: vault_decrypt_open_progress
  ///
  /// In en, this message translates to:
  /// **'Decrypting and opening...'**
  String get vault_decrypt_open_progress;

  /// crash forensics: crash_report_saved
  ///
  /// In en, this message translates to:
  /// **'Previous abnormal exit detected. Diagnostic report saved to Z3nF113/crash'**
  String get crash_report_saved;

  /// vault/crypt: vault_import_backup_confirm
  ///
  /// In en, this message translates to:
  /// **'Importing will overwrite the current vault sandbox and encryption config with the backup contents (unlock password is not affected). Continue?'**
  String get vault_import_backup_confirm;

  /// vault/crypt: vault_load_error
  ///
  /// In en, this message translates to:
  /// **'Failed to load vault: {error}'**
  String vault_load_error(Object error);

  /// vault/crypt: vault_decrypt_open_failed
  ///
  /// In en, this message translates to:
  /// **'Failed to decrypt and open: {error}'**
  String vault_decrypt_open_failed(Object error);

  /// vault/crypt: vault_badge_inplace
  ///
  /// In en, this message translates to:
  /// **'In-place'**
  String get vault_badge_inplace;

  /// vault/crypt: vault_badge_sandbox
  ///
  /// In en, this message translates to:
  /// **'Sandbox'**
  String get vault_badge_sandbox;

  /// vault/crypt: vault_item_folder
  ///
  /// In en, this message translates to:
  /// **'Folder'**
  String get vault_item_folder;

  /// vault/crypt: crypt_need_master_title
  ///
  /// In en, this message translates to:
  /// **'Encryption master password not set'**
  String get crypt_need_master_title;

  /// vault/crypt: crypt_need_master_body
  ///
  /// In en, this message translates to:
  /// **'In-place and sandbox encryption both use the master password from Encryption settings. Please set it up first.'**
  String get crypt_need_master_body;

  /// vault/crypt: crypt_master_banner
  ///
  /// In en, this message translates to:
  /// **'The master password and salt configured here are used for in-place and sandbox encryption. Keep them safe; they are independent of the vault unlock password.'**
  String get crypt_master_banner;

  /// crypt: crypt_profile_name
  ///
  /// In en, this message translates to:
  /// **'Encryption name'**
  String get crypt_profile_name;

  /// crypt: crypt_profile_name_hint
  ///
  /// In en, this message translates to:
  /// **'e.g. Work / Personal'**
  String get crypt_profile_name_hint;

  /// crypt: crypt_profile_name_required
  ///
  /// In en, this message translates to:
  /// **'Please enter an encryption name'**
  String get crypt_profile_name_required;

  /// crypt: crypt_profile_name_duplicate
  ///
  /// In en, this message translates to:
  /// **'This name already exists'**
  String get crypt_profile_name_duplicate;

  /// crypt: crypt_profile_title_new
  ///
  /// In en, this message translates to:
  /// **'New encryption profile'**
  String get crypt_profile_title_new;

  /// crypt: crypt_profile_title_edit
  ///
  /// In en, this message translates to:
  /// **'Edit encryption profile'**
  String get crypt_profile_title_edit;

  /// crypt: crypt_profile_section
  ///
  /// In en, this message translates to:
  /// **'Password Configuration'**
  String get crypt_profile_section;

  /// crypt: crypt_profile_add
  ///
  /// In en, this message translates to:
  /// **'New profile'**
  String get crypt_profile_add;

  /// crypt: crypt_profile_default
  ///
  /// In en, this message translates to:
  /// **'Default'**
  String get crypt_profile_default;

  /// crypt: crypt_profile_set_default
  ///
  /// In en, this message translates to:
  /// **'Set as default'**
  String get crypt_profile_set_default;

  /// crypt: crypt_profile_set_default_desc
  ///
  /// In en, this message translates to:
  /// **'Files without a bound profile use this one'**
  String get crypt_profile_set_default_desc;

  /// crypt: crypt_profile_default_done
  ///
  /// In en, this message translates to:
  /// **'Default profile updated'**
  String get crypt_profile_default_done;

  /// crypt: crypt_profile_delete_message
  ///
  /// In en, this message translates to:
  /// **'Deleting this profile makes files encrypted with it undecryptable.'**
  String get crypt_profile_delete_message;

  /// crypt: crypt_profile_empty
  ///
  /// In en, this message translates to:
  /// **'No encryption profile yet'**
  String get crypt_profile_empty;

  /// crypt: crypt_profile_action_config
  ///
  /// In en, this message translates to:
  /// **'Profile'**
  String get crypt_profile_action_config;

  /// crypt: crypt_profile_select_title
  ///
  /// In en, this message translates to:
  /// **'Select encryption profile'**
  String get crypt_profile_select_title;

  /// crypt: crypt_profile_bound_done
  ///
  /// In en, this message translates to:
  /// **'Profile bound'**
  String get crypt_profile_bound_done;

  /// crypt: crypt_profile_credential_locked
  ///
  /// In en, this message translates to:
  /// **'Locked'**
  String get crypt_profile_credential_locked;

  /// crypt: crypt_profile_credential_locked_desc
  ///
  /// In en, this message translates to:
  /// **'Password and salt define the key. Changing them makes existing files undecryptable - create a new profile instead.'**
  String get crypt_profile_credential_locked_desc;

  /// crypt: crypt_profile_suffix_none
  ///
  /// In en, this message translates to:
  /// **'no suffix'**
  String get crypt_profile_suffix_none;

  /// crypt: crypt_profile_sandbox_title
  ///
  /// In en, this message translates to:
  /// **'Switch sandbox profile'**
  String get crypt_profile_sandbox_title;

  /// crypt: crypt_profile_sandbox_message
  ///
  /// In en, this message translates to:
  /// **'The sandbox uses one profile as a whole. Other sandbox files may show as ciphertext after switching. Continue?'**
  String get crypt_profile_sandbox_message;

  /// crypt: crypt_field_password
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get crypt_field_password;

  /// crypt: crypt_field_confirm_password
  ///
  /// In en, this message translates to:
  /// **'Confirm Password'**
  String get crypt_field_confirm_password;

  /// crypt: crypt_error_password_required
  ///
  /// In en, this message translates to:
  /// **'Please enter a password'**
  String get crypt_error_password_required;

  /// crypt: crypt_error_password_short
  ///
  /// In en, this message translates to:
  /// **'Password must be at least 4 characters'**
  String get crypt_error_password_short;

  /// crypt: crypt_error_password_mismatch
  ///
  /// In en, this message translates to:
  /// **'Passwords do not match'**
  String get crypt_error_password_mismatch;

  /// crypt: crypt_mode_inplace
  ///
  /// In en, this message translates to:
  /// **'In-place Encryption'**
  String get crypt_mode_inplace;

  /// crypt: crypt_mode_inplace_desc
  ///
  /// In en, this message translates to:
  /// **'Files stay in place, names and content are encrypted'**
  String get crypt_mode_inplace_desc;

  /// crypt: crypt_mode_sandbox
  ///
  /// In en, this message translates to:
  /// **'Sandbox Encryption'**
  String get crypt_mode_sandbox;

  /// crypt: crypt_mode_sandbox_desc
  ///
  /// In en, this message translates to:
  /// **'Files moved to sandbox, more secure but slightly slower'**
  String get crypt_mode_sandbox_desc;

  /// crypt: crypt_field_filename_enc
  ///
  /// In en, this message translates to:
  /// **'Filename Encryption'**
  String get crypt_field_filename_enc;

  /// crypt: crypt_field_dirname_enc
  ///
  /// In en, this message translates to:
  /// **'Encrypt Directory Names'**
  String get crypt_field_dirname_enc;

  /// crypt: crypt_field_filename_encoding
  ///
  /// In en, this message translates to:
  /// **'Filename Encoding'**
  String get crypt_field_filename_encoding;

  /// crypt: crypt_field_suffix
  ///
  /// In en, this message translates to:
  /// **'Encrypted Suffix'**
  String get crypt_field_suffix;

  /// crypt: crypt_field_salt
  ///
  /// In en, this message translates to:
  /// **'Salt (optional)'**
  String get crypt_field_salt;

  /// crypt: crypt_field_salt_hint
  ///
  /// In en, this message translates to:
  /// **'Auto-generated if empty'**
  String get crypt_field_salt_hint;

  /// crypt: crypt_action_browse
  ///
  /// In en, this message translates to:
  /// **'Browse'**
  String get crypt_action_browse;

  /// crypt: crypt_filename_enc
  ///
  /// In en, this message translates to:
  /// **'Filename Enc'**
  String get crypt_filename_enc;

  /// crypt: crypt_action_decrypt
  ///
  /// In en, this message translates to:
  /// **'Decrypt'**
  String get crypt_action_decrypt;

  /// crypt: crypt_encrypt_failed
  ///
  /// In en, this message translates to:
  /// **'Encryption failed: {error}'**
  String crypt_encrypt_failed(Object error);

  /// crypt: crypt_filename_enc_off
  ///
  /// In en, this message translates to:
  /// **'Off'**
  String get crypt_filename_enc_off;

  /// crypt: crypt_filename_enc_standard
  ///
  /// In en, this message translates to:
  /// **'Standard'**
  String get crypt_filename_enc_standard;

  /// crypt: crypt_filename_enc_obfuscate
  ///
  /// In en, this message translates to:
  /// **'Obfuscate'**
  String get crypt_filename_enc_obfuscate;

  /// crypt: crypt_filename_enc_base64
  ///
  /// In en, this message translates to:
  /// **'Base64'**
  String get crypt_filename_enc_base64;

  /// crypt: crypt_filename_enc_base32
  ///
  /// In en, this message translates to:
  /// **'Base32'**
  String get crypt_filename_enc_base32;

  /// crypt: crypt_filename_enc_base32768
  ///
  /// In en, this message translates to:
  /// **'Base32768'**
  String get crypt_filename_enc_base32768;

  /// crypt: crypt_dirname_enc_yes
  ///
  /// In en, this message translates to:
  /// **'Yes'**
  String get crypt_dirname_enc_yes;

  /// crypt: crypt_dirname_enc_no
  ///
  /// In en, this message translates to:
  /// **'No'**
  String get crypt_dirname_enc_no;

  /// vault/crypt: crypt_params_locked_hint
  ///
  /// In en, this message translates to:
  /// **'Encryption parameters are locked after creation. Changing them makes existing encrypted files unreadable, because the on-disk encrypted names were generated with these settings. Create a new profile if you need different parameters.'**
  String get crypt_params_locked_hint;

  /// vault/crypt: vault_encrypt_new_files
  ///
  /// In en, this message translates to:
  /// **'Encrypt New Files'**
  String get vault_encrypt_new_files;

  /// vault/crypt: vault_encrypt_new_files_none
  ///
  /// In en, this message translates to:
  /// **'No new files to encrypt'**
  String get vault_encrypt_new_files_none;

  /// vault/crypt: vault_encrypt_new_files_done
  ///
  /// In en, this message translates to:
  /// **'New files encrypted and merged into this folder'**
  String get vault_encrypt_new_files_done;

  /// vault/crypt: vault_select_encryption_method
  ///
  /// In en, this message translates to:
  /// **'Select Encryption Method'**
  String get vault_select_encryption_method;

  /// vault/crypt: vault_inplace_encrypt
  ///
  /// In en, this message translates to:
  /// **'In-place Encryption'**
  String get vault_inplace_encrypt;

  /// vault/crypt: vault_inplace_encrypt_desc
  ///
  /// In en, this message translates to:
  /// **'Files stay in original directory, filenames become encrypted after encryption, 🔐 badge shown in browser'**
  String get vault_inplace_encrypt_desc;

  /// vault/crypt: vault_sandbox_encrypt
  ///
  /// In en, this message translates to:
  /// **'Sandbox Encryption'**
  String get vault_sandbox_encrypt;

  /// vault/crypt: vault_sandbox_encrypt_desc
  ///
  /// In en, this message translates to:
  /// **'Files moved to vault private directory, filenames hidden, only visible in vault page'**
  String get vault_sandbox_encrypt_desc;

  /// vault/crypt: vault_need_set_password
  ///
  /// In en, this message translates to:
  /// **'Need to Set Master Password First'**
  String get vault_need_set_password;

  /// vault/crypt: vault_need_set_password_desc
  ///
  /// In en, this message translates to:
  /// **'Please configure encryption master password and salt in encryption settings first, then you can perform in-place encryption.'**
  String get vault_need_set_password_desc;

  /// vault/crypt: vault_go_set_password
  ///
  /// In en, this message translates to:
  /// **'Set Password'**
  String get vault_go_set_password;

  /// vault/crypt: vault_encrypting
  ///
  /// In en, this message translates to:
  /// **'Encrypting...'**
  String get vault_encrypting;

  /// vault/crypt: vault_encrypt_failed
  ///
  /// In en, this message translates to:
  /// **'Encryption failed: {error}'**
  String vault_encrypt_failed(Object error);

  /// vault/crypt: vault_decrypt_action
  ///
  /// In en, this message translates to:
  /// **'Decrypt'**
  String get vault_decrypt_action;

  /// vault/crypt: vault_decrypt_confirm_title
  ///
  /// In en, this message translates to:
  /// **'Decrypt File'**
  String get vault_decrypt_confirm_title;

  /// vault/crypt: vault_decrypt_confirm_desc
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to decrypt \"{name}\"? The file will be restored to normal after decryption.'**
  String vault_decrypt_confirm_desc(Object name);

  /// vault/crypt: vault_decrypt_success
  ///
  /// In en, this message translates to:
  /// **'Decryption successful'**
  String get vault_decrypt_success;

  /// vault/crypt: vault_decrypt_failed
  ///
  /// In en, this message translates to:
  /// **'Decryption failed: {error}'**
  String vault_decrypt_failed(Object error);

  /// vault/crypt: crypt_set_master_password
  ///
  /// In en, this message translates to:
  /// **'Set Encryption Master Password'**
  String get crypt_set_master_password;

  /// vault: vault_import_files
  ///
  /// In en, this message translates to:
  /// **'Import files/folders'**
  String get vault_import_files;

  /// vault: vault_action_encrypt
  ///
  /// In en, this message translates to:
  /// **'Encrypt'**
  String get vault_action_encrypt;

  /// vault: vault_import_done
  ///
  /// In en, this message translates to:
  /// **'Imported: {plain} unencrypted, {enc} encrypted'**
  String vault_import_done(Object enc, Object plain);

  /// vault: vault_import_partial
  ///
  /// In en, this message translates to:
  /// **'Imported: {plain} unencrypted, {enc} encrypted, {failed} failed'**
  String vault_import_partial(Object enc, Object failed, Object plain);

  /// vault: vault_import_failed_detail
  ///
  /// In en, this message translates to:
  /// **'Import failed: {error}'**
  String vault_import_failed_detail(Object error);

  /// vault: vault_no_files
  ///
  /// In en, this message translates to:
  /// **'No files'**
  String get vault_no_files;

  /// vault: vault_decrypt_password_mismatch
  ///
  /// In en, this message translates to:
  /// **'The configured password or salt cannot decrypt this file. Please enter the correct master password and salt.'**
  String get vault_decrypt_password_mismatch;

  /// vault: vault_remove_from_list
  ///
  /// In en, this message translates to:
  /// **'Remove'**
  String get vault_remove_from_list;

  /// security settings
  ///
  /// In en, this message translates to:
  /// **'Enable the private vault feature'**
  String get security_vault_switch_desc;

  /// security settings
  ///
  /// In en, this message translates to:
  /// **'Enter your password to open Security Settings'**
  String get security_verify_password_desc;

  /// security settings
  ///
  /// In en, this message translates to:
  /// **'Verify Password'**
  String get vault_verify_password_title;

  /// security settings
  ///
  /// In en, this message translates to:
  /// **'Enter your security password'**
  String get vault_verify_password_hint;

  /// security settings
  ///
  /// In en, this message translates to:
  /// **'Go to Security Settings'**
  String get vault_go_security_settings;

  /// security settings
  ///
  /// In en, this message translates to:
  /// **'Vault, Remote Guard, app protection and fingerprint unlock'**
  String get security_settings_subtitle;

  /// vault: vault_disabled_hint
  ///
  /// In en, this message translates to:
  /// **'The vault is disabled. Enable it in Settings → Security Settings'**
  String get vault_disabled_hint;

  /// security settings: security_set_password_desc
  ///
  /// In en, this message translates to:
  /// **'Set a security password for accessing Security Settings and unlocking the vault'**
  String get security_set_password_desc;

  /// security settings: security_confirm_password
  ///
  /// In en, this message translates to:
  /// **'Enter the password again to confirm'**
  String get security_confirm_password;

  /// biometric: biometric_reason_security_settings
  ///
  /// In en, this message translates to:
  /// **'Verify fingerprint to access Security Settings'**
  String get biometric_reason_security_settings;

  /// scan: toolbox_scan
  ///
  /// In en, this message translates to:
  /// **'Scan'**
  String get toolbox_scan;

  /// scan: scan_result_title
  ///
  /// In en, this message translates to:
  /// **'Scan Result'**
  String get scan_result_title;

  /// scan: scan_copy
  ///
  /// In en, this message translates to:
  /// **'Copy'**
  String get scan_copy;

  /// scan: scan_copied
  ///
  /// In en, this message translates to:
  /// **'Copied to clipboard'**
  String get scan_copied;

  /// scan: scan_open_link
  ///
  /// In en, this message translates to:
  /// **'Open Link'**
  String get scan_open_link;

  /// scan: scan_continue
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get scan_continue;

  /// scan: scan_torch
  ///
  /// In en, this message translates to:
  /// **'Flashlight'**
  String get scan_torch;

  /// scan: scan_switch_camera
  ///
  /// In en, this message translates to:
  /// **'Switch Camera'**
  String get scan_switch_camera;

  /// scan: scan_camera_error
  ///
  /// In en, this message translates to:
  /// **'Cannot access camera. Please check camera permission.'**
  String get scan_camera_error;

  /// scan: scan_hint
  ///
  /// In en, this message translates to:
  /// **'Place QR code/barcode inside the frame to scan automatically'**
  String get scan_hint;

  /// scan: scan_from_gallery
  ///
  /// In en, this message translates to:
  /// **'From Gallery'**
  String get scan_from_gallery;

  /// scan: scan_no_barcode
  ///
  /// In en, this message translates to:
  /// **'No QR code or barcode detected in the image'**
  String get scan_no_barcode;

  /// No description provided for @ui_backup_confirm_title.
  ///
  /// In en, this message translates to:
  /// **'Confirm Backup'**
  String get ui_backup_confirm_title;

  /// No description provided for @ui_backup_confirm_message.
  ///
  /// In en, this message translates to:
  /// **'Will backup to the following path:\n{path}\n\nContinue?'**
  String ui_backup_confirm_message(String path);

  /// No description provided for @ui_cancel_set_as_home.
  ///
  /// In en, this message translates to:
  /// **'Unset as Home'**
  String get ui_cancel_set_as_home;

  /// No description provided for @ui_unpin.
  ///
  /// In en, this message translates to:
  /// **'Unpin'**
  String get ui_unpin;

  /// No description provided for @msg_background_play.
  ///
  /// In en, this message translates to:
  /// **'Background Play'**
  String get msg_background_play;

  /// No description provided for @msg_sleep_timer.
  ///
  /// In en, this message translates to:
  /// **'Sleep Timer'**
  String get msg_sleep_timer;

  /// No description provided for @msg_background_play_active.
  ///
  /// In en, this message translates to:
  /// **'Playing in background, control from the notification'**
  String get msg_background_play_active;

  /// No description provided for @ui_delete_confirm_enabled.
  ///
  /// In en, this message translates to:
  /// **'Delete Confirmation'**
  String get ui_delete_confirm_enabled;

  /// No description provided for @ui_delete_confirm_subtitle.
  ///
  /// In en, this message translates to:
  /// **'Show a confirmation dialog before deleting files. Turn off to delete directly.'**
  String get ui_delete_confirm_subtitle;

  /// Trailing row of the delete confirmation preview: number of items hidden because they exceed the preview limit
  ///
  /// In en, this message translates to:
  /// **'and {count} more'**
  String ui_delete_more_items(int count);

  /// No description provided for @ui_delete_confirm_dont_ask.
  ///
  /// In en, this message translates to:
  /// **'Don\'t ask again'**
  String get ui_delete_confirm_dont_ask;

  /// No description provided for @ui_delete_confirm_dont_ask_title.
  ///
  /// In en, this message translates to:
  /// **'Turn off delete confirmation?'**
  String get ui_delete_confirm_dont_ask_title;

  /// No description provided for @ui_delete_confirm_dont_ask_hint.
  ///
  /// In en, this message translates to:
  /// **'Files will be deleted without asking again. You can turn it back on in General → Media & Default Actions → Delete Confirmation.'**
  String get ui_delete_confirm_dont_ask_hint;

  /// The "Move to Recycle Bin" checkbox in the deletion confirmation dialog: After checking, this deletion will be moved to the Recycle Bin instead of directly deleting it; when the Recycle Bin is not opened, checking and confirming will automatically open the Recycle Bin.
  ///
  /// In en, this message translates to:
  /// **'Move to recycle bin'**
  String get ui_move_to_recycle_bin;

  /// No description provided for @video_auto_fallback_soft.
  ///
  /// In en, this message translates to:
  /// **'Hardware decoding issue detected. Switched to software decoding automatically.'**
  String get video_auto_fallback_soft;

  /// No description provided for @video_vo_compat.
  ///
  /// In en, this message translates to:
  /// **'Video rendering issue detected. Switched to compatibility rendering mode.'**
  String get video_vo_compat;

  /// audio_player_screen.dart OpenSL ES output switch
  ///
  /// In en, this message translates to:
  /// **'Audio Output (AO) Mode'**
  String get audio_opensles_title;

  /// audio_player_screen.dart OpenSL ES output switch subtitle
  ///
  /// In en, this message translates to:
  /// **'Audio effect apps (e.g. RootlessJamesDSP) can only attach to AudioTrack modes; OpenSL ES uses a system-assigned session that they cannot attach to. Switching takes effect immediately.'**
  String get audio_opensles_desc;

  /// No description provided for @ui_transfers.
  ///
  /// In en, this message translates to:
  /// **'Connections'**
  String get ui_transfers;

  /// toolbox: text editor entry
  ///
  /// In en, this message translates to:
  /// **'Text Editor'**
  String get toolbox_text_editor;

  /// media settings: ui_video_progress_always_show
  ///
  /// In en, this message translates to:
  /// **'Always show progress bar'**
  String get ui_video_progress_always_show;

  /// video player: menu item showing measurable playback diagnostics
  ///
  /// In en, this message translates to:
  /// **'Playback info'**
  String get video_playback_info;

  /// media settings: ui_image_fit_width
  ///
  /// In en, this message translates to:
  /// **'Fit width'**
  String get ui_image_fit_width;

  /// media settings: ui_image_fit_height
  ///
  /// In en, this message translates to:
  /// **'Fit height'**
  String get ui_image_fit_height;

  /// media settings: ui_image_fit_original
  ///
  /// In en, this message translates to:
  /// **'Original size'**
  String get ui_image_fit_original;

  /// media settings: ui_image_fit_mode
  ///
  /// In en, this message translates to:
  /// **'Fit mode'**
  String get ui_image_fit_mode;

  /// text editor: new blank text file (plus button menu)
  ///
  /// In en, this message translates to:
  /// **'New text file'**
  String get ui_text_editor_new_file;

  /// text editor: import text file
  ///
  /// In en, this message translates to:
  /// **'Import text file'**
  String get ui_text_editor_import;

  /// Navigation bar settings (entry title in General & behavior)
  ///
  /// In en, this message translates to:
  /// **'Navigation Bar Settings'**
  String get ui_nav_bar_settings;

  /// Show navigation bar (switch title)
  ///
  /// In en, this message translates to:
  /// **'Show Navigation Bar'**
  String get ui_show_nav_bar;

  /// Navigation bar opacity (slider label)
  ///
  /// In en, this message translates to:
  /// **'Navigation Bar Opacity'**
  String get ui_nav_bar_opacity;

  /// Navigation bar opacity slider hint
  ///
  /// In en, this message translates to:
  /// **'Lower is more transparent; highest is fully opaque'**
  String get ui_nav_bar_opacity_hint;

  /// Reset navigation bar opacity to theme default
  ///
  /// In en, this message translates to:
  /// **'Reset to Default'**
  String get ui_nav_bar_opacity_reset;

  /// Category page settings (section divider label)
  ///
  /// In en, this message translates to:
  /// **'Category Page Settings'**
  String get ui_category_settings;

  /// No description provided for @ui_persistent_tab_bar.
  ///
  /// In en, this message translates to:
  /// **'Keep Nav Bar on Other Pages'**
  String get ui_persistent_tab_bar;

  /// Choose bottom entry
  ///
  /// In en, this message translates to:
  /// **'Customize entries'**
  String get ui_pick_bottom_tab;

  /// Long press to change
  ///
  /// In en, this message translates to:
  /// **'Long press to change'**
  String get ui_long_press_switch;

  /// Slot {index}
  ///
  /// In en, this message translates to:
  /// **'Slot {index}'**
  String ui_bottom_tab_slot(Object index);

  /// Bottom entries can be replaced with any shortcut
  ///
  /// In en, this message translates to:
  /// **'Bottom entries can be replaced with any shortcut'**
  String get ui_bottom_tab_custom_hint;

  /// Classic app icon
  ///
  /// In en, this message translates to:
  /// **'Classic Icon'**
  String get app_icon_original;

  /// ui\widgets\cut_destination_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Cut to clipboard'**
  String get cut_to_clipboard;

  /// ui\widgets\cut_destination_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Cut to other window'**
  String get cut_to_other_window;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Auto-open created folders'**
  String get auto_open_created_folder;

  /// ui\screens\more_settings_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Automatically enter the folder after creating it'**
  String get auto_open_created_folder_desc;

  /// ui\widgets\clipboard_menu_sheet.dart
  ///
  /// In en, this message translates to:
  /// **'Keep clipboard after paste'**
  String get paste_keep_clipboard;

  /// Share mode: share original files as-is
  ///
  /// In en, this message translates to:
  /// **'Normal share'**
  String get share_normal_share;

  /// Share mode hint: original file is not modified
  ///
  /// In en, this message translates to:
  /// **'Share the original file without any modification'**
  String get share_normal_share_hint;

  /// Share mode: strip metadata (EXIF/GPS) before sharing
  ///
  /// In en, this message translates to:
  /// **'Safe share'**
  String get share_safe_share;

  /// Safe share hint: strips location/camera privacy data, original unchanged
  ///
  /// In en, this message translates to:
  /// **'Removes location, camera and document metadata; the original file stays untouched'**
  String get share_safe_share_hint;

  /// Share: no shareable items found
  ///
  /// In en, this message translates to:
  /// **'No shareable items found.'**
  String get share_nothing_found;

  /// Share: error while preparing files (with error text)
  ///
  /// In en, this message translates to:
  /// **'Error preparing files for sharing: {error}'**
  String share_prepare_error(Object error);

  /// Share: loading dialog title while preparing files
  ///
  /// In en, this message translates to:
  /// **'Preparing to share…'**
  String get share_preparing_title;

  /// Share: loading dialog body while preparing files
  ///
  /// In en, this message translates to:
  /// **'Processing files, please wait'**
  String get share_preparing_body;

  /// Safe share: files that could not be stripped were shared as-is
  ///
  /// In en, this message translates to:
  /// **'{count} file(s) could not be stripped of metadata (possibly encrypted) and were shared as-is'**
  String share_safe_unsupported(Object count);

  /// Security setting: ui_ftp_password
  ///
  /// In en, this message translates to:
  /// **'FTP password'**
  String get ui_ftp_password;

  /// Security setting: ui_ftp_password_required
  ///
  /// In en, this message translates to:
  /// **'Please set a password, otherwise the FTP server will reject all clients'**
  String get ui_ftp_password_required;

  /// Security setting: ui_web_share_password
  ///
  /// In en, this message translates to:
  /// **'Access password'**
  String get ui_web_share_password;

  /// Security setting: ui_web_share_password_hint
  ///
  /// In en, this message translates to:
  /// **'Leave empty to disable authentication (trusted LAN only)'**
  String get ui_web_share_password_hint;

  /// Security setting: ui_web_share_password_generated
  ///
  /// In en, this message translates to:
  /// **'Auto-generated password for internet access: {password}'**
  String ui_web_share_password_generated(Object password);

  /// Auto-encrypt new files feature: crypt_auto_encrypt_section
  ///
  /// In en, this message translates to:
  /// **'Auto associate'**
  String get crypt_auto_encrypt_section;

  /// Auto-encrypt new files feature: crypt_auto_encrypt_title
  ///
  /// In en, this message translates to:
  /// **'Auto-associate local encrypted files'**
  String get crypt_auto_encrypt_title;

  /// Auto-encrypt new files feature: crypt_auto_encrypt_desc
  ///
  /// In en, this message translates to:
  /// **'When on, browsing a local folder detects ciphertext, registers it in the vault \"In-place encryption\" list and shows plaintext names right away; when off, the browser shows files exactly as they are on disk (encrypted files appear under their ciphertext names, but still open and decrypt normally); off by default'**
  String get crypt_auto_encrypt_desc;

  /// Auto-associate remote encrypted files: crypt_auto_remote_title
  ///
  /// In en, this message translates to:
  /// **'Auto-associate remote encrypted files'**
  String get crypt_auto_remote_title;

  /// Auto-associate remote encrypted files: crypt_auto_remote_desc
  ///
  /// In en, this message translates to:
  /// **'When on, browsing a remote folder detects encrypted files, registers them and immediately switches the current folder to plaintext names; they can also be opened and decrypted from the vault later. When off, only manually linked remote encrypted folders apply; off by default'**
  String get crypt_auto_remote_desc;

  /// Auto-associate performance note: crypt_auto_assoc_note
  ///
  /// In en, this message translates to:
  /// **'Note: both switches decide from the directory listing that is already loaded (no extra network requests on the remote side), so the performance impact is negligible. Only \"standard\" filename encryption can be detected reliably; obfuscate mode leaves names almost plain and cannot be identified from names.'**
  String get crypt_auto_assoc_note;

  /// Warning dialog title shown when a user-entered file/folder name is invalid
  ///
  /// In en, this message translates to:
  /// **'Invalid name'**
  String get msg_name_invalid_title;

  /// Warning shown when a name contains path separators such as / or backslash
  ///
  /// In en, this message translates to:
  /// **'The name cannot contain path separators such as / or \\'**
  String get msg_name_invalid_separator;

  /// Warning shown when a name is . or .. (path traversal segment)
  ///
  /// In en, this message translates to:
  /// **'The name cannot be . or ..'**
  String get msg_name_invalid_dot;

  /// Warning shown when a name contains control characters or ends with a dot
  ///
  /// In en, this message translates to:
  /// **'The name contains invalid characters (control characters or a trailing dot)'**
  String get msg_name_invalid_chars;

  /// Notice shown when a download target collides with an existing file/folder and the item is skipped
  ///
  /// In en, this message translates to:
  /// **'A file or folder with the same name already exists at the destination; skipped'**
  String get msg_transfer_target_conflict;

  /// Prompt shown when the archive is encrypted and no password was entered
  ///
  /// In en, this message translates to:
  /// **'This archive is encrypted. Please enter the password'**
  String get msg_archive_password_required;

  /// Error shown when the archive password is wrong; the user is asked to retry
  ///
  /// In en, this message translates to:
  /// **'Incorrect password. Please try again'**
  String get msg_archive_password_invalid;

  /// Error shown when archive entries cannot be read (corrupted archive or wrong password)
  ///
  /// In en, this message translates to:
  /// **'Unable to read the archive contents. It may be corrupted or the password may be wrong'**
  String get msg_archive_content_unavailable;

  /// Snackbar title shown when creating an archive fails
  ///
  /// In en, this message translates to:
  /// **'Compression failed'**
  String get msg_archive_compress_failed;

  /// Snackbar title shown when extracting an archive fails
  ///
  /// In en, this message translates to:
  /// **'Extraction failed'**
  String get msg_archive_extract_failed;

  /// Label above the destination folder path in the extract archive dialog
  ///
  /// In en, this message translates to:
  /// **'Extract to folder'**
  String get msg_extract_target_folder;

  /// No description provided for @lyric_display.
  ///
  /// In en, this message translates to:
  /// **'Lyrics'**
  String get lyric_display;

  /// No description provided for @lyric_mode_off.
  ///
  /// In en, this message translates to:
  /// **'Off'**
  String get lyric_mode_off;

  /// No description provided for @lyric_mode_single.
  ///
  /// In en, this message translates to:
  /// **'Single line'**
  String get lyric_mode_single;

  /// No description provided for @lyric_mode_half.
  ///
  /// In en, this message translates to:
  /// **'Half screen'**
  String get lyric_mode_half;

  /// No description provided for @lyric_mode_full.
  ///
  /// In en, this message translates to:
  /// **'Full screen'**
  String get lyric_mode_full;

  /// No description provided for @lyric_settings.
  ///
  /// In en, this message translates to:
  /// **'Lyric settings'**
  String get lyric_settings;

  /// No description provided for @lyric_style_pv.
  ///
  /// In en, this message translates to:
  /// **'Text PV'**
  String get lyric_style_pv;

  /// No description provided for @lyric_style_pv_desc.
  ///
  /// In en, this message translates to:
  /// **'Giant single line with flying glyphs, particle trails and sparkles'**
  String get lyric_style_pv_desc;

  /// No description provided for @lyric_style_echo.
  ///
  /// In en, this message translates to:
  /// **'Echo fragments'**
  String get lyric_style_echo;

  /// No description provided for @lyric_style_echo_desc.
  ///
  /// In en, this message translates to:
  /// **'Sung words burst into hollow fragments that drift away'**
  String get lyric_style_echo_desc;

  /// No description provided for @lyric_style_drop.
  ///
  /// In en, this message translates to:
  /// **'Falling drop'**
  String get lyric_style_drop;

  /// No description provided for @lyric_style_drop_desc.
  ///
  /// In en, this message translates to:
  /// **'Sung characters drop from above and slam into place with a ring of sparks; unsung ones hang waiting'**
  String get lyric_style_drop_desc;

  /// No description provided for @lyric_style_burst.
  ///
  /// In en, this message translates to:
  /// **'Side burst'**
  String get lyric_style_burst;

  /// No description provided for @lyric_style_burst_desc.
  ///
  /// In en, this message translates to:
  /// **'Characters shoot in from alternating sides with trails and overshoot; the sung one fires radiating rays'**
  String get lyric_style_burst_desc;

  /// No description provided for @lyric_style_cube.
  ///
  /// In en, this message translates to:
  /// **'3D spin-in'**
  String get lyric_style_cube;

  /// No description provided for @lyric_style_cube_desc.
  ///
  /// In en, this message translates to:
  /// **'Characters spin in on their vertical axis with real thickness and shadow; the sung one keeps turning'**
  String get lyric_style_cube_desc;

  /// No description provided for @lyric_style_punch.
  ///
  /// In en, this message translates to:
  /// **'Impact burst'**
  String get lyric_style_punch;

  /// No description provided for @lyric_style_punch_desc.
  ///
  /// In en, this message translates to:
  /// **'The sung character snaps from double size into place, blasting shockwave rings and speed lines'**
  String get lyric_style_punch_desc;

  /// No description provided for @lyric_style_wave.
  ///
  /// In en, this message translates to:
  /// **'Floating wave'**
  String get lyric_style_wave;

  /// No description provided for @lyric_style_wave_desc.
  ///
  /// In en, this message translates to:
  /// **'Characters ripple up and down with a mirrored reflection fading below'**
  String get lyric_style_wave_desc;

  /// No description provided for @lyric_style_mixed.
  ///
  /// In en, this message translates to:
  /// **'Mixed'**
  String get lyric_style_mixed;

  /// No description provided for @lyric_style_mixed_desc.
  ///
  /// In en, this message translates to:
  /// **'Only the line being sung is shown; each line randomly gets one complete style out of ten, changing line by line'**
  String get lyric_style_mixed_desc;

  /// No description provided for @lyric_color_settings.
  ///
  /// In en, this message translates to:
  /// **'Lyric colors'**
  String get lyric_color_settings;

  /// No description provided for @lyric_color_unplayed.
  ///
  /// In en, this message translates to:
  /// **'Not played'**
  String get lyric_color_unplayed;

  /// No description provided for @lyric_color_unplayed_desc.
  ///
  /// In en, this message translates to:
  /// **'Lyrics not yet sung'**
  String get lyric_color_unplayed_desc;

  /// No description provided for @lyric_color_current.
  ///
  /// In en, this message translates to:
  /// **'Now playing'**
  String get lyric_color_current;

  /// No description provided for @lyric_color_current_desc.
  ///
  /// In en, this message translates to:
  /// **'The word being sung'**
  String get lyric_color_current_desc;

  /// No description provided for @lyric_color_played.
  ///
  /// In en, this message translates to:
  /// **'Played'**
  String get lyric_color_played;

  /// No description provided for @lyric_color_played_desc.
  ///
  /// In en, this message translates to:
  /// **'Lyrics already sung'**
  String get lyric_color_played_desc;

  /// No description provided for @lyric_color_reset.
  ///
  /// In en, this message translates to:
  /// **'Reset to default'**
  String get lyric_color_reset;

  /// No description provided for @lyric_offset.
  ///
  /// In en, this message translates to:
  /// **'Lyric offset'**
  String get lyric_offset;

  /// No description provided for @lyric_offset_desc.
  ///
  /// In en, this message translates to:
  /// **'Shift the timing of all lyrics: negative = earlier, positive = later'**
  String get lyric_offset_desc;

  /// No description provided for @lyric_offset_scope_current.
  ///
  /// In en, this message translates to:
  /// **'Current song'**
  String get lyric_offset_scope_current;

  /// No description provided for @lyric_offset_scope_global.
  ///
  /// In en, this message translates to:
  /// **'Global'**
  String get lyric_offset_scope_global;

  /// No description provided for @lyric_offset_effective.
  ///
  /// In en, this message translates to:
  /// **'Effective'**
  String get lyric_offset_effective;

  /// No description provided for @lyric_offset_reset.
  ///
  /// In en, this message translates to:
  /// **'Reset'**
  String get lyric_offset_reset;

  /// No description provided for @lyric_offset_clear_current.
  ///
  /// In en, this message translates to:
  /// **'Clear song offset'**
  String get lyric_offset_clear_current;

  /// No description provided for @lyric_offset_input_title.
  ///
  /// In en, this message translates to:
  /// **'Enter offset'**
  String get lyric_offset_input_title;

  /// No description provided for @lyric_offset_input_hint.
  ///
  /// In en, this message translates to:
  /// **'Offset (seconds)'**
  String get lyric_offset_input_hint;

  /// quick_categories_grid.dart: Status text on the configuration line after the bottom navigation slot is "closed"
  ///
  /// In en, this message translates to:
  /// **'Hidden'**
  String get ui_bottom_tab_slot_disabled;

  /// more_settings_screen.dart: "General Settings" card title in the main list of the settings page (newly added in v2.2 settings page reorganization)
  ///
  /// In en, this message translates to:
  /// **'General'**
  String get ui_settings_general;

  /// "General Settings" card subtitle
  ///
  /// In en, this message translates to:
  /// **'Language, appearance, date & time and media defaults'**
  String get ui_settings_general_desc;

  /// Set the card title of the "Category Page Settings" card in the main list of the page (new subpage in v2.2)
  ///
  /// In en, this message translates to:
  /// **'Category page'**
  String get ui_settings_category_page;

  /// "Category Page Settings" card subtitle
  ///
  /// In en, this message translates to:
  /// **'Home screen layout and shortcuts'**
  String get ui_settings_category_page_desc;

  /// Settings page main list "Browse Page Settings" card title (new subpage in v2.2)
  ///
  /// In en, this message translates to:
  /// **'Browse page'**
  String get ui_settings_browse_page;

  /// "Browse Page Settings" card subtitle
  ///
  /// In en, this message translates to:
  /// **'Address bar, tabs, drag & drop and list layout'**
  String get ui_settings_browse_page_desc;

  /// Set the "Navigation Bar Settings" title of the top entry in the main list of the page, click to open NavBarSettingsSheet (new in v2.2)
  ///
  /// In en, this message translates to:
  /// **'Navigation Bar Settings'**
  String get ui_settings_nav_and_bar;

  /// "General Settings → Appearance and Theme" entry card subtitle (new in v2.3 group subpage)
  ///
  /// In en, this message translates to:
  /// **'Accent color, icons, font and AMOLED mode'**
  String get ui_settings_appearance_desc;

  /// "General Settings → General and Behavior" entry card subtitle (new in v2.3 group subpage)
  ///
  /// In en, this message translates to:
  /// **'Default home, swipe mode and time format'**
  String get ui_settings_behavior_desc;

  /// "General Settings → Media and Default Operations" entry card subtitle (new in v2.3 group subpage)
  ///
  /// In en, this message translates to:
  /// **'Thumbnails, open-with and viewer cache'**
  String get ui_settings_media_ops_desc;

  /// "General Settings → APK Installation Settings" entry card subtitle (new in v2.3 group subpage)
  ///
  /// In en, this message translates to:
  /// **'Silent install, APK retention and security scan'**
  String get ui_settings_apk_install_desc;

  /// "Browse Page Settings → File Browser and Navigation" entry card subtitle (new in v2.3 group subpage)
  ///
  /// In en, this message translates to:
  /// **'Address bar, tabs, split screen and drag & drop'**
  String get ui_settings_browser_nav_desc;

  /// "Browse Page Settings → List and Layout Style" entry card subtitle (new in v2.3 group subpage)
  ///
  /// In en, this message translates to:
  /// **'Counts, sizes and menu buttons'**
  String get ui_settings_list_layout_desc;

  /// Clone app function title (Toolbox/Drawer/Management Page AppBar)
  ///
  /// In en, this message translates to:
  /// **'Clone apps'**
  String get ui_clone_feature_title;

  /// app_clone_manager_screen.dart: Clone application function description
  ///
  /// In en, this message translates to:
  /// **'Repackages an APK under a different package name so the clone can be installed alongside the original and run in parallel. Clone packages are saved to Backups/Apps for manual installation.'**
  String get ui_clone_feature_desc;

  /// APK/Installed application long press menu: Clone application action item
  ///
  /// In en, this message translates to:
  /// **'Clone app'**
  String get ui_clone_menu;

  /// app_clone_manager_screen.dart: Description of cloning limitations (signature verification applications are not available)
  ///
  /// In en, this message translates to:
  /// **'Clone packages are signed with a built-in key different from the original; apps with strict signature checks (banking, payment) may not work after cloning.'**
  String get ui_clone_limit_note;

  /// app_clone_manager_screen.dart: title of the clone number selection dialog box
  ///
  /// In en, this message translates to:
  /// **'Number of clones'**
  String get ui_clone_count_title;

  /// app_clone_manager_screen.dart: Description of clone copies (n = number of copies)
  ///
  /// In en, this message translates to:
  /// **'Generates {n} installer(s) with distinct package names, saved to Backups/Apps. Each can be installed alongside the original app.'**
  String ui_clone_count_desc(int n);

  /// app_clone_manager_screen.dart: Generate clone package progress copy
  ///
  /// In en, this message translates to:
  /// **'Generating clone package…'**
  String get ui_clone_working;

  /// app_clone_manager_screen.dart: Multiple cloning progress (done completed / total total)
  ///
  /// In en, this message translates to:
  /// **'Generating clone packages ({done}/{total})…'**
  String ui_clone_count_progress(int done, int total);

  /// app_clone_manager_screen.dart: single clone success prompt
  ///
  /// In en, this message translates to:
  /// **'Clone package generated'**
  String get ui_clone_done_one;

  /// app_clone_manager_screen.dart: Prompt for successful cloning of multiple copies (n = number of copies generated)
  ///
  /// In en, this message translates to:
  /// **'Generated {n} clone packages'**
  String ui_clone_done_many(int n);

  /// app_clone_manager_screen.dart: Splitting APK (App Bundle) does not support cloning prompts
  ///
  /// In en, this message translates to:
  /// **'This app is a split APK (App Bundle) and cannot be cloned yet.'**
  String get ui_clone_split_unsupported;

  /// app_clone_manager_screen.dart: Source APK read/parse failure prompt
  ///
  /// In en, this message translates to:
  /// **'Cannot read this APK; the file may be corrupted.'**
  String get ui_clone_read_failed;

  /// app_clone_manager_screen.dart: General cloning failure prompt (e = error message)
  ///
  /// In en, this message translates to:
  /// **'Clone failed: {e}'**
  String ui_clone_failed(String e);

  /// app_clone_manager_screen.dart: Clone package list block title
  ///
  /// In en, this message translates to:
  /// **'Generated clone packages'**
  String get ui_clone_list_title;

  /// app_clone_manager_screen.dart: empty title of clone package list
  ///
  /// In en, this message translates to:
  /// **'No clone packages yet'**
  String get ui_clone_list_empty_title;

  /// app_clone_manager_screen.dart: Empty description of clone package list
  ///
  /// In en, this message translates to:
  /// **'Generate from the \"Clone app\" menu of an APK file or an installed app'**
  String get ui_clone_list_empty_desc;

  /// app_clone_manager_screen.dart: Install clone package action
  ///
  /// In en, this message translates to:
  /// **'Install'**
  String get ui_clone_install;

  /// app_clone_manager_screen.dart: Share clone package action
  ///
  /// In en, this message translates to:
  /// **'Share'**
  String get ui_clone_share;

  /// app_clone_manager_screen.dart: Delete clone package action
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get ui_clone_delete;

  /// app_clone_manager_screen.dart: Delete clone package confirmation (name = file name)
  ///
  /// In en, this message translates to:
  /// **'Delete \"{name}\"?'**
  String ui_clone_delete_confirm(String name);

  /// app_clone_manager_screen.dart: Deletion success prompt
  ///
  /// In en, this message translates to:
  /// **'Deleted'**
  String get ui_clone_deleted;

  /// app_clone_manager_screen.dart: Clone package installation failed prompt
  ///
  /// In en, this message translates to:
  /// **'Install failed, please install manually'**
  String get ui_clone_install_failed;

  /// Clone count dropdown item: generate N clones
  ///
  /// In en, this message translates to:
  /// **'Generate {n}'**
  String ui_clone_count_item(int n);

  /// Clone saved to path, ask to open location
  ///
  /// In en, this message translates to:
  /// **'Saved to {path}. Open the location?'**
  String ui_clone_saved_ask(String path);

  /// After clone install, ask to open the app
  ///
  /// In en, this message translates to:
  /// **'Open this app?'**
  String get ui_clone_open_ask;

  /// app_clone_manager_screen.dart: Hardened/packed application clone warning title
  ///
  /// In en, this message translates to:
  /// **'App hardening / packing detected'**
  String get ui_clone_hardened_title;

  /// app_clone_manager_screen.dart: Hardened/packed application clone warning text
  ///
  /// In en, this message translates to:
  /// **'This app is protected by code hardening (a runtime-decrypted shell). Its package name and provider authorities are embedded in protected code or native libraries. Cloning only rewrites the manifest and resources, so the clone may install side-by-side but will likely crash or malfunction at runtime.'**
  String get ui_clone_hardened_warn;

  /// app_clone_manager_screen.dart: Still want to clone the button
  ///
  /// In en, this message translates to:
  /// **'Clone anyway'**
  String get ui_clone_hardened_continue;

  /// network_connection_wizard_screen.dart: Proxy sets segmented control title
  ///
  /// In en, this message translates to:
  /// **'Proxy'**
  String get ui_proxy_settings;

  /// Proxy segmented control "Direct connection (without proxy)" option
  ///
  /// In en, this message translates to:
  /// **'Direct'**
  String get ui_proxy_direct;

  /// Proxy server address input box
  ///
  /// In en, this message translates to:
  /// **'Proxy host'**
  String get ui_proxy_host;

  /// Proxy server port input box
  ///
  /// In en, this message translates to:
  /// **'Proxy port'**
  String get ui_proxy_port;

  /// Agent authentication username (optional)
  ///
  /// In en, this message translates to:
  /// **'Proxy username'**
  String get ui_proxy_username;

  /// Agent authentication password (optional)
  ///
  /// In en, this message translates to:
  /// **'Proxy password'**
  String get ui_proxy_password;

  /// SOCKS5 Agent description text
  ///
  /// In en, this message translates to:
  /// **'Connections are tunneled through the SOCKS5 proxy, so servers inside a virtual intranet can be reached.'**
  String get ui_proxy_hint;

  /// No description provided for @ui_privacy_policy_title.
  ///
  /// In en, this message translates to:
  /// **'Privacy Policy'**
  String get ui_privacy_policy_title;

  /// No description provided for @privacy_intro.
  ///
  /// In en, this message translates to:
  /// **'Last updated: 2026-10-30\n\nZ3nF113 (\"the app\") is provided by developer l930203811. We process information on a minimal-necessary basis: the app contains no advertising or tracking SDK, all file operations happen locally on your device, and we never upload, sell, or share your file contents with any third party. Please read this policy carefully before use:'**
  String get privacy_intro;

  /// No description provided for @privacy_perm_storage.
  ///
  /// In en, this message translates to:
  /// **'Storage permission (manage all files / media): used to browse, organize, transfer, and classify local files and your audio/video library. File data stays on your device only.'**
  String get privacy_perm_storage;

  /// No description provided for @privacy_perm_location.
  ///
  /// In en, this message translates to:
  /// **'Location permission (precise location on Android 12 or below; nearby devices on Android 13+): used only for Quick Transfer to discover nearby devices on the local network. The app never tracks your GPS location.'**
  String get privacy_perm_location;

  /// No description provided for @privacy_perm_others.
  ///
  /// In en, this message translates to:
  /// **'Notifications: background playback controls and transfer progress; Display over other apps: desktop lyrics; Install/uninstall packages: app management; Query all apps and usage access: app management and storage analysis; Photo location: only used to organize your media library by place taken.'**
  String get privacy_perm_others;

  /// No description provided for @privacy_logs.
  ///
  /// In en, this message translates to:
  /// **'Crash and diagnostic logs: when the app exits abnormally (crash or not responding), a crash report (stack trace, device model, system and app version) is saved locally to Z3nF113/crash on your device. The app never uploads these reports; you can share or delete them yourself at any time.'**
  String get privacy_logs;

  /// No description provided for @privacy_local_third.
  ///
  /// In en, this message translates to:
  /// **'Data storage: all of the above data is stored locally on your device (app-private directory). The app contains no crash-reporting, analytics or tracking SDK and does not send this data to any server. Network requests are only made by features you use (remote connections, lyrics search, VirusTotal lookup, update check).'**
  String get privacy_local_third;

  /// No description provided for @privacy_rights.
  ///
  /// In en, this message translates to:
  /// **'Your rights: revoke any permission anytime in system settings; clearing app data deletes all local records. For questions about this policy, contact us via GitHub Issues (github.com/l930203811/ZenFile/issues) or the channels under \"Contact & Share\" in the app.\n\nThis policy is updated along with app releases; for material changes, the app will ask for your consent again at next launch.'**
  String get privacy_rights;

  /// No description provided for @ui_privacy_agree.
  ///
  /// In en, this message translates to:
  /// **'Agree and continue'**
  String get ui_privacy_agree;

  /// No description provided for @ui_privacy_disagree.
  ///
  /// In en, this message translates to:
  /// **'Disagree'**
  String get ui_privacy_disagree;

  /// No description provided for @ui_privacy_read.
  ///
  /// In en, this message translates to:
  /// **'Got it'**
  String get ui_privacy_read;

  /// No description provided for @ui_privacy_exit_title.
  ///
  /// In en, this message translates to:
  /// **'Privacy policy not accepted'**
  String get ui_privacy_exit_title;

  /// No description provided for @ui_privacy_exit_body.
  ///
  /// In en, this message translates to:
  /// **'You must agree to the Privacy Policy to use this app.'**
  String get ui_privacy_exit_body;

  /// No description provided for @ui_privacy_exit_yes.
  ///
  /// In en, this message translates to:
  /// **'Exit app'**
  String get ui_privacy_exit_yes;

  /// No description provided for @ui_privacy_exit_no.
  ///
  /// In en, this message translates to:
  /// **'Review again'**
  String get ui_privacy_exit_no;

  /// No description provided for @ui_special_thanks_title.
  ///
  /// In en, this message translates to:
  /// **'Special Thanks'**
  String get ui_special_thanks_title;

  /// No description provided for @thanks_donors_section.
  ///
  /// In en, this message translates to:
  /// **'Donors'**
  String get thanks_donors_section;

  /// No description provided for @thanks_donors_note.
  ///
  /// In en, this message translates to:
  /// **'Thanks to the following friends for their support and trust — your generosity is the biggest motivation for Z3nF113\'s continued development:'**
  String get thanks_donors_note;

  /// No description provided for @thanks_author_section.
  ///
  /// In en, this message translates to:
  /// **'Original Author'**
  String get thanks_author_section;

  /// No description provided for @thanks_author_note.
  ///
  /// In en, this message translates to:
  /// **'This project is developed based on NFile, the open-source project by Senzme. Thanks for the excellent foundation:'**
  String get thanks_author_note;

  /// No description provided for @thanks_icon_section.
  ///
  /// In en, this message translates to:
  /// **'Icon Design'**
  String get thanks_icon_section;

  /// No description provided for @thanks_icon_note.
  ///
  /// In en, this message translates to:
  /// **'Thanks to the user who designed the app icon — it is the first impression Z3nF113 gives:'**
  String get thanks_icon_note;

  /// No description provided for @thanks_opensource_section.
  ///
  /// In en, this message translates to:
  /// **'Open Source'**
  String get thanks_opensource_section;

  /// No description provided for @thanks_opensource_note.
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 stands on the shoulders of these excellent open-source components (in no particular order):'**
  String get thanks_opensource_note;

  /// No description provided for @thanks_feedback_section.
  ///
  /// In en, this message translates to:
  /// **'Suggestions & Feedback'**
  String get thanks_feedback_section;

  /// No description provided for @thanks_feedback_note.
  ///
  /// In en, this message translates to:
  /// **'Thanks to the following users for their valuable suggestions and bug reports that made Z3nF113 better:'**
  String get thanks_feedback_note;

  /// No description provided for @dup_files_title.
  ///
  /// In en, this message translates to:
  /// **'Duplicate files'**
  String get dup_files_title;

  /// No description provided for @dup_files_desc.
  ///
  /// In en, this message translates to:
  /// **'Find files with identical content and pre-select the older copies to clean up'**
  String get dup_files_desc;

  /// No description provided for @dup_scan_button.
  ///
  /// In en, this message translates to:
  /// **'Scan'**
  String get dup_scan_button;

  /// No description provided for @dup_scanning.
  ///
  /// In en, this message translates to:
  /// **'Scanning for duplicate files…'**
  String get dup_scanning;

  /// No description provided for @dup_none.
  ///
  /// In en, this message translates to:
  /// **'No duplicate files found'**
  String get dup_none;

  /// ui/screens/storage_analyzer/duplicate_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Found {count} groups of duplicates, {size} reclaimable'**
  String dup_found(int count, String size);

  /// No description provided for @dup_auto_hint.
  ///
  /// In en, this message translates to:
  /// **'The older copies are pre-selected and the newest file in each group is kept — adjust before cleaning'**
  String get dup_auto_hint;

  /// ui/screens/storage_analyzer/duplicate_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{count} identical files'**
  String dup_group_count(int count);

  /// ui/screens/storage_analyzer/duplicate_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{size} reclaimable'**
  String dup_reclaimable(String size);

  /// No description provided for @dup_keep_label.
  ///
  /// In en, this message translates to:
  /// **'Keep'**
  String get dup_keep_label;

  /// ui/screens/storage_analyzer/duplicate_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{count} files selected'**
  String dup_selected(int count);

  /// No description provided for @dup_clean_button.
  ///
  /// In en, this message translates to:
  /// **'Clean'**
  String get dup_clean_button;

  /// No description provided for @dup_clean_confirm_title.
  ///
  /// In en, this message translates to:
  /// **'Clean up duplicate files?'**
  String get dup_clean_confirm_title;

  /// ui/screens/storage_analyzer/duplicate_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'{count} files will be removed, freeing {size}. This can be undone while the recycle bin is on, otherwise it is permanent.'**
  String dup_clean_confirm_body(int count, String size);

  /// ui/screens/storage_analyzer/duplicate_files_screen.dart
  ///
  /// In en, this message translates to:
  /// **'Cleaned {count} files and freed {size}'**
  String dup_clean_done(int count, String size);

  /// No description provided for @dup_failed.
  ///
  /// In en, this message translates to:
  /// **'Cleanup failed, please check permissions and try again'**
  String get dup_failed;

  /// Settings section header for diagnostic tools
  ///
  /// In en, this message translates to:
  /// **'Diagnostics'**
  String get ui_settings_diagnostics;

  /// Title of the in-app log viewer screen
  ///
  /// In en, this message translates to:
  /// **'Debug logs'**
  String get ui_debug_logs;

  /// Subtitle of the debug logs settings entry
  ///
  /// In en, this message translates to:
  /// **'View app output and Android logcat'**
  String get ui_debug_logs_desc;

  /// Label of the debug logging switch
  ///
  /// In en, this message translates to:
  /// **'Debug logging'**
  String get ui_debug_logging;

  /// Subtitle of the debug logging switch
  ///
  /// In en, this message translates to:
  /// **'Write verbose diagnostics to Z3nF113/webdav_debug.log'**
  String get ui_debug_logging_desc;

  /// Tab label for captured Dart and Flutter output
  ///
  /// In en, this message translates to:
  /// **'App'**
  String get debug_logs_app_tab;

  /// Tab label for Android logcat output
  ///
  /// In en, this message translates to:
  /// **'Logcat'**
  String get debug_logs_logcat_tab;

  /// Hint text of the debug log filter field
  ///
  /// In en, this message translates to:
  /// **'Filter logs'**
  String get debug_logs_filter_hint;

  /// Label of the auto-refresh switch in the debug log screen
  ///
  /// In en, this message translates to:
  /// **'Auto refresh'**
  String get debug_logs_auto_refresh;

  /// Warning shown at the top of the debug log screen
  ///
  /// In en, this message translates to:
  /// **'Logs can contain file paths and other sensitive data. Review before sharing.'**
  String get debug_logs_warning;

  /// Empty state of the debug log screen
  ///
  /// In en, this message translates to:
  /// **'No log entries yet.'**
  String get debug_logs_empty;

  /// Snackbar shown after copying debug logs
  ///
  /// In en, this message translates to:
  /// **'Logs copied to clipboard.'**
  String get debug_logs_copied;

  /// Subject line when sharing debug logs
  ///
  /// In en, this message translates to:
  /// **'Z3nF113 debug logs'**
  String get debug_logs_share_subject;

  /// Snackbar shown when exporting debug logs fails
  ///
  /// In en, this message translates to:
  /// **'Could not export logs: {error}'**
  String debug_logs_export_failed(String error);

  /// Snackbar shown after clearing the displayed logs
  ///
  /// In en, this message translates to:
  /// **'Logs cleared.'**
  String get debug_logs_cleared;
}

class _L10nDelegate extends LocalizationsDelegate<L10n> {
  const _L10nDelegate();

  @override
  Future<L10n> load(Locale locale) {
    return SynchronousFuture<L10n>(lookupL10n(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en'].contains(locale.languageCode);

  @override
  bool shouldReload(_L10nDelegate old) => false;
}

L10n lookupL10n(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return L10nEn();
  }

  throw FlutterError(
    'L10n.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
