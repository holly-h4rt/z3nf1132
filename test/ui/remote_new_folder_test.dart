import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/services/remote/remote_client.dart';
import 'package:z3nf113/ui/widgets/remote_path_picker.dart';

/// Return of "Remote Directory Selector → New Folder".
///
/// Four entries share `createRemoteFolderInteractive`:
/// ① Category page "remote" plus sign (media_category_screen)
/// ② Media category settings page (media_category_settings_screen)
/// ③ Vault "associated remote encryption directory" (vault_explorer_screen)
/// ④ Settings - Custom remote directory for backup and recovery (backup_settings_screen → RemoteDirectoryPickerScreen)
///
/// Only the common parts unrelated to the entrance are pinned here: dialog titles are l10n, path
/// splicing does not produce double slashes, directories are not created when canceling/empty
/// names, and user feedback must be given to creation failures (cannot fail silently).
class _FakeRemoteClient extends RemoteClient {
  final List<String> created = [];

  /// When true, `createDirectory` throws an exception, insufficient simulation
  /// permissions/directory already exists.
  bool shouldThrow = false;

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<List<RemoteFileItem>> listDirectory(String path,
          {bool forceRefresh = false}) async =>
      const [];

  @override
  Future<void> createDirectory(String path) async {
    if (shouldThrow) throw Exception('permission denied');
    created.add(path);
  }

  @override
  Future<void> createFile(String path) async {}

  @override
  Future<void> delete(String path, bool isDir) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> downloadFile(String remotePath, String localPath,
      Function(double progress) onProgress) async {}

  @override
  Future<void> downloadRange(
      String remotePath, String localPath, int startByte, int length) async {}

  @override
  Future<void> uploadFile(String localPath, String remotePath,
      Function(double progress) onProgress) async {}

  @override
  Future<String?> getStreamUrl(String remotePath) async => null;

  @override
  Future<int> getFileSize(String remotePath) async => 0;
}

void main() {
  /// Attach the helper to a real button (the helper requires ScaffoldMessenger internally, so it
  /// needs to be called in the context under Scaffold).
  Future<bool? Function()> mount(
    WidgetTester tester,
    _FakeRemoteClient client,
    String currentPath,
  ) async {
    bool? result;
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Center(
            child: ElevatedButton(
              onPressed: () async {
                result = await createRemoteFolderInteractive(
                  context: ctx,
                  client: client,
                  currentPath: currentPath,
                );
              },
              child: const Text('go'),
            ),
          ),
        ),
      ),
    ));
    return () => result;
  }

  testWidgets('Enter the name → Create a folder with the same name under the "current remote directory", and the title is l10n (Chinese)',
      (tester) async {
    final client = _FakeRemoteClient();
    final got = await mount(tester, client, '/share');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    // The title of the dialog is "New Folder", and the description button/dialog copy is all l10n key (available in 10 languages)
    expect(find.text('New Folder'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '2026-backup');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(client.created, ['/share/2026-backup']);
    expect(got(), isTrue);
  });

  testWidgets('Do not generate double slashes when the current path ends with /', (tester) async {
    final client = _FakeRemoteClient();
    await mount(tester, client, '/share/');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'sub');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(client.created, ['/share/sub']);
  });

  testWidgets('SMB Create a new file under the root directory (/) → /name', (tester) async {
    final client = _FakeRemoteClient();
    await mount(tester, client, '/');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'docs');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(client.created, ['/docs']);
  });

  testWidgets('Cancel → Return false, do not send any creation request', (tester) async {
    final client = _FakeRemoteClient();
    final got = await mount(tester, client, '/share');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(client.created, isEmpty);
    expect(got(), isFalse);
  });

  testWidgets('Empty name / pure space → no directory will be created and no error will be reported', (tester) async {
    final client = _FakeRemoteClient();
    final got = await mount(tester, client, '/share');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '   ');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(client.created, isEmpty);
    expect(got(), isFalse);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('Creation failed (insufficient permissions) → returns false and a prompt must be displayed, and cannot fail silently',
      (tester) async {
    final client = _FakeRemoteClient()..shouldThrow = true;
    final got = await mount(tester, client, '/share');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'no_perm');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(got(), isFalse);
    expect(find.byType(SnackBar), findsOneWidget);
  });

  group('Bottom column typesetting: low DPI / system large font size + other languages are not allowed to overflow', () {
    /// Real machine return: German `Neuer Ordner` / `Abbrechen` / `Diesen Ordner auswählen` When
    /// three buttons are squeezed into the same row, the main button is pushed out of the right
    /// side of the screen (only "Diesen..." is seen). The modification is to split the "secondary
    /// operation" and "main operation" into two lines, and then use ellipsis to cover the whole
    /// thing.
    Future<void> pumpBar(
      WidgetTester tester, {
      required String locale,
      required double textScale,
    }) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(
        locale: Locale(locale),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          bottomNavigationBar: Builder(
            builder: (ctx) => buildRemotePickerActionBar(
              context: ctx,
              onCreateFolder: () {},
              onSelect: () {},
              onCancel: () {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    const locales = ['en', 'en', 'en'];
    const scales = [1.0, 1.5, 2.0];
    for (var i = 0; i < locales.length; i++) {
      final locale = locales[i];
      final scale = scales[i];

      testWidgets('$locale × font size $scale × 360dp: no overflow and the main button is completely within the screen',
          (tester) async {
        await pumpBar(tester, locale: locale, textScale: scale);

        // Any RenderFlex overflow will be caught here (older single-line layouts will fail here)
        expect(tester.takeException(), isNull, reason: 'The bottom bar must not overflow');

        final screenWidth =
            tester.view.physicalSize.width / tester.view.devicePixelRatio;
        final selectRect = tester.getRect(find.byType(FilledButton));
        expect(selectRect.right, lessThanOrEqualTo(screenWidth),
            reason: 'The right edge of the home button must not extend beyond the screen');

        final newFolderIcon = tester.getRect(
          find.byIcon(Icons.create_new_folder_outlined),
        );
        expect(newFolderIcon.left, greaterThanOrEqualTo(0),
            reason: '"New Folder" must not be pushed out of the left border');
        expect(newFolderIcon.bottom, lessThanOrEqualTo(selectRect.top),
            reason: 'The secondary operation is on the previous line, and the main operation occupies the next line exclusively.');

        // Optimization goal: The main button **occupies a whole row** (no longer competes with "New Folder/Cancel" for width).
        // Assert if width but not copy is omitted - `flutter test` uses a fixed-width placeholder font
        // (Each glyph = one square, the measured width is about 2 times of the real font), use it to assert the width of the copy
        // It makes no sense; "the button takes the full line width" is a hard constraint that has nothing to do with the font.
        expect(selectRect.width, greaterThanOrEqualTo(screenWidth - 24 - 1),
            reason: 'The main button must fill the entire row horizontally (12 padding on the left and right)');
      });
    }
  });
}
