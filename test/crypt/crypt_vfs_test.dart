/// CryptVFS encrypted virtual file system - unit test
///
/// Test coverage:
/// 1. Mount point management
/// 2. Path mapping
/// 3. Random reading and writing of encrypted files
/// 4. Encrypted directory enumeration
/// 5. In-place encryption/decryption operations
/// 6. CryptVFS integration testing
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt.dart';

void main() {
  late Directory tempDir;
  late RcloneCryptConfig config;
  late RcloneCrypt crypt;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('crypt_vfs_test_');
    config = RcloneCryptConfig(
      password: 'testpassword123',
      salt: 'testsalt456',
      filenameEncryption: FilenameEncryption.standard,
      directoryNameEncryption: true,
      filenameEncoding: FilenameEncoding.base32,
      encryptedSuffix: '.bin',
    );
    crypt = RcloneCrypt(config: config);
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Mount point management', () {
    test('Mount and unmount', () {
      final manager = CryptMountManager();
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      expect(manager.mountPoints, isEmpty);

      manager.mount(mount);
      expect(manager.mountPoints.length, equals(1));
      expect(manager.mountPoints.first.physicalPath, equals(tempDir.path));

      final result = manager.unmount(tempDir.path);
      expect(result, isTrue);
      expect(manager.mountPoints, isEmpty);
    });

    test('Repeated mount throws exception', () {
      final manager = CryptMountManager();
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      manager.mount(mount);
      expect(() => manager.mount(mount), throwsStateError);
    });

    test('Find the mount point containing the path', () {
      final manager = CryptMountManager();
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );
      manager.mount(mount);

      // Mount point root directory
      expect(manager.findMountPointForPath(tempDir.path), isNotNull);

      // subpath within mount point
      final subPath = p.join(tempDir.path, 'subdir', 'file.txt');
      expect(manager.findMountPointForPath(subPath), isNotNull);

      // Path outside mount point
      expect(manager.findMountPointForPath('/other/path'), isNull);
    });

    test('Determine whether the path is encrypted', () {
      final manager = CryptMountManager();
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );
      manager.mount(mount);

      expect(manager.isEncryptedPath(tempDir.path), isTrue);
      expect(manager.isEncryptedPath(p.join(tempDir.path, 'file.txt')), isTrue);
      expect(manager.isEncryptedPath('/other/path'), isFalse);
    });

    test('Longest matching mount point', () {
      final manager = CryptMountManager();
      final parentDir = Directory(p.join(tempDir.path, 'parent'));
      final childDir = Directory(p.join(parentDir.path, 'child'));
      parentDir.createSync(recursive: true);
      childDir.createSync(recursive: true);

      final parentMount = CryptMountPoint(
        physicalPath: parentDir.path,
        config: config,
        name: 'parent',
      );
      final childMount = CryptMountPoint(
        physicalPath: childDir.path,
        config: config,
        name: 'child',
      );

      manager.mount(parentMount);
      manager.mount(childMount);

      // Paths within subdirectories should match the submount point
      final filePath = p.join(childDir.path, 'file.txt');
      final found = manager.findMountPointForPath(filePath);
      expect(found, isNotNull);
      expect(found!.name, equals('child'));
    });
  });

  group('path mapping', () {
    late CryptMountPoint mount;

    setUp(() {
      mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );
    });

    test('Convert virtual path to physical path (file name encryption)', () {
      final virtualPath = p.join(tempDir.path, 'document.txt');
      final physicalPath = mount.virtualToPhysical(virtualPath);

      expect(physicalPath, isNot(equals(virtualPath)));
      expect(physicalPath.endsWith('.bin'), isTrue);
    });

    test('Convert virtual path to physical path (directory name encryption)', () {
      final virtualPath = p.join(tempDir.path, 'MyFolder', 'file.txt');
      final physicalPath = mount.virtualToPhysical(virtualPath);

      expect(physicalPath, isNot(equals(virtualPath)));
      // Directory names should not contain the.bin suffix
      final segments = p.split(physicalPath);
      final dirSegment = segments[segments.length - 2];
      expect(dirSegment.endsWith('.bin'), isFalse);
    });

    test('Physical path to virtual path (consistent round trip)', () {
      final virtualPath = p.join(tempDir.path, 'test file.mp4');
      final physicalPath = mount.virtualToPhysical(virtualPath);
      final recoveredVirtualPath = mount.physicalToVirtual(physicalPath);

      expect(recoveredVirtualPath, equals(virtualPath));
    });

    test('Mount point root directory path mapping', () {
      expect(mount.virtualToPhysical(tempDir.path), equals(tempDir.path));
      expect(mount.physicalToVirtual(tempDir.path), equals(tempDir.path));
    });

    test('Chinese file name path mapping', () {
      final virtualPath = p.join(tempDir.path, 'café file.txt');
      final physicalPath = mount.virtualToPhysical(virtualPath);
      final recoveredVirtualPath = mount.physicalToVirtual(physicalPath);

      expect(recoveredVirtualPath, equals(virtualPath));
    });
  });

  group('Random reading and writing of encrypted files', () {
    test('Writing and reading small files', () async {
      final encryptedPath = p.join(tempDir.path, 'test.bin');
      final plainData = Uint8List.fromList('Hello, CryptVFS!'.codeUnits);

      // write
      final writeFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.write,
      );
      await writeFile.write(0, plainData);
      await writeFile.close();

      // read
      final readFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.read,
      );
      expect(readFile.length, equals(plainData.length));
      final readData = await readFile.read(0);
      await readFile.close();

      expect(readData, equals(plainData));
    });

    test('Writing and reading large files (multiple blocks)', () async {
      final encryptedPath = p.join(tempDir.path, 'large.bin');
      // Generates 200KB of data (over 64KB block size)
      final plainData = Uint8List(200 * 1024);
      for (var i = 0; i < plainData.length; i++) {
        plainData[i] = (i * 7 + 3) % 256;
      }

      // write
      final writeFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.write,
      );
      await writeFile.write(0, plainData);
      await writeFile.close();

      // Read all
      final readFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.read,
      );
      expect(readFile.length, equals(plainData.length));
      final readData = await readFile.read(0);
      await readFile.close();

      expect(readData.length, equals(plainData.length));
      expect(readData, equals(plainData));
    });

    test('Random read (read from middle offset)', () async {
      final encryptedPath = p.join(tempDir.path, 'random.bin');
      final plainData = Uint8List(100 * 1024);
      for (var i = 0; i < plainData.length; i++) {
        plainData[i] = i % 256;
      }

      // write
      final writeFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.write,
      );
      await writeFile.write(0, plainData);
      await writeFile.close();

      // Read 10KB from offset 50KB
      final readFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.read,
      );
      final offset = 50 * 1024;
      final length = 10 * 1024;
      final readData = await readFile.read(offset, length);
      await readFile.close();

      expect(readData.length, equals(length));
      expect(readData, equals(plainData.sublist(offset, offset + length)));
    });

    test('empty file', () async {
      final encryptedPath = p.join(tempDir.path, 'empty.bin');

      // Write to empty file
      final writeFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.write,
      );
      await writeFile.write(0, Uint8List(0));
      await writeFile.close();

      // Read empty file
      final readFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.read,
      );
      expect(readFile.length, equals(0));
      final readData = await readFile.read(0);
      await readFile.close();

      expect(readData, isEmpty);
    });

    test('append write', () async {
      final encryptedPath = p.join(tempDir.path, 'append.bin');
      final data1 = Uint8List.fromList('First part. '.codeUnits);
      final data2 = Uint8List.fromList('Second part.'.codeUnits);

      // write part one
      final writeFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.write,
      );
      await writeFile.write(0, data1);
      await writeFile.close();

      // Add second part
      final appendFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.append,
      );
      await appendFile.write(appendFile.length, data2);
      await appendFile.close();

      // Read all
      final readFile = await CryptFile.open(
        encryptedPath,
        crypt,
        mode: CryptFileMode.read,
      );
      final readData = await readFile.read(0);
      await readFile.close();

      final expected = <int>[...data1, ...data2];
      expect(readData, equals(expected));
    });
  });

  group('Encrypted directory enumeration', () {
    test('Enumerate encrypted directories', () async {
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      // Create some test files (write real encrypted format content)
      final file1 = File(p.join(tempDir.path, crypt.encryptFileName('document.txt')));
      final encrypter1 = RcloneStreamEncrypter(dataKey: crypt.derivedKeys.dataKey);
      final encrypted1 = <int>[
        ...encrypter1.process('Document content'.codeUnits),
        ...encrypter1.finish(),
      ];
      await file1.writeAsBytes(encrypted1);

      final file2 = File(p.join(tempDir.path, crypt.encryptFileName('image.jpg')));
      final encrypter2 = RcloneStreamEncrypter(dataKey: crypt.derivedKeys.dataKey);
      final encrypted2 = <int>[
        ...encrypter2.process(Uint8List(1024)),
        ...encrypter2.finish(),
      ];
      await file2.writeAsBytes(encrypted2);

      final subDir = Directory(p.join(tempDir.path, crypt.encryptDirName('MyFolder')));
      await subDir.create();

      // Enumerate directories
      final lister = CryptDirectoryLister(mount);
      final entries = await lister.listDirectory(tempDir.path);

      expect(entries.length, equals(3));
      expect(entries.any((e) => e.name == 'document.txt'), isTrue);
      expect(entries.any((e) => e.name == 'image.jpg'), isTrue);
      expect(entries.any((e) => e.name == 'MyFolder'), isTrue);

      // Verify directory tag
      final folderEntry = entries.firstWhere((e) => e.name == 'MyFolder');
      expect(folderEntry.isDirectory, isTrue);

      final fileEntry = entries.firstWhere((e) => e.name == 'document.txt');
      expect(fileEntry.isDirectory, isFalse);
      expect(fileEntry.size, greaterThan(0));
    });

    test('Hidden file filtering', () async {
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      // Create normal files and hidden files (write real encrypted format content)
      final visibleFile = File(p.join(tempDir.path, crypt.encryptFileName('visible.txt')));
      final encrypterV = RcloneStreamEncrypter(dataKey: crypt.derivedKeys.dataKey);
      await visibleFile.writeAsBytes([
        ...encrypterV.process([1, 2, 3]),
        ...encrypterV.finish(),
      ]);

      final hiddenFile = File(p.join(tempDir.path, crypt.encryptFileName('.hidden.txt')));
      final encrypterH = RcloneStreamEncrypter(dataKey: crypt.derivedKeys.dataKey);
      await hiddenFile.writeAsBytes([
        ...encrypterH.process([4, 5, 6]),
        ...encrypterH.finish(),
      ]);

      final lister = CryptDirectoryLister(mount);

      // Do not show hidden files
      final entriesWithoutHidden = await lister.listDirectory(tempDir.path, showHidden: false);
      expect(entriesWithoutHidden.length, equals(1));
      expect(entriesWithoutHidden.first.name, equals('visible.txt'));

      // Show hidden files
      final entriesWithHidden = await lister.listDirectory(tempDir.path, showHidden: true);
      expect(entriesWithHidden.length, equals(2));
    });
  });

  group('In-place encryption/decryption operations', () {
    test('Encrypt a single file', () async {
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      // Create a normal file
      final sourceFile = File(p.join(tempDir.path, 'test.txt'));
      final sourceContent = 'This is a test file for encryption.';
      await sourceFile.writeAsString(sourceContent);

      // encryption
      final operations = CryptOperations(mount);
      final encryptedPath = await operations.encryptFile(sourceFile.path);

      // Verify that the source file has been deleted
      expect(await sourceFile.exists(), isFalse);

      // Verify encrypted file exists
      expect(await File(encryptedPath).exists(), isTrue);
      expect(encryptedPath.endsWith('.bin'), isTrue);

      // Verify that the content of the encrypted file is not clear text
      final encryptedContent = await File(encryptedPath).readAsBytes();
      expect(encryptedContent, isNot(contains(sourceContent.codeUnits)));

      // Decryption verification
      final decryptedPath = await operations.decryptFile(encryptedPath);
      final decryptedContent = await File(decryptedPath).readAsString();
      expect(decryptedContent, equals(sourceContent));
    });

    test('Decrypt a single file', () async {
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      // Create encrypted files
      final plainContent = 'Secret content here.';
      final encryptedFileName = crypt.encryptFileName('secret.txt');
      final encryptedFile = File(p.join(tempDir.path, encryptedFileName));

      final encrypter = RcloneStreamEncrypter(dataKey: crypt.derivedKeys.dataKey);
      final encryptedData = <int>[
        ...encrypter.process(plainContent.codeUnits),
        ...encrypter.finish(),
      ];
      await encryptedFile.writeAsBytes(encryptedData);

      // Decrypt
      final operations = CryptOperations(mount);
      final decryptedPath = await operations.decryptFile(encryptedFile.path);

      expect(await encryptedFile.exists(), isFalse);
      expect(await File(decryptedPath).exists(), isTrue);
      expect(p.basename(decryptedPath), equals('secret.txt'));

      final decryptedContent = await File(decryptedPath).readAsString();
      expect(decryptedContent, equals(plainContent));
    });

    test('Encrypt folder (recursively)', () async {
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );

      // Create test folder structure
      final testDir = Directory(p.join(tempDir.path, 'TestFolder'));
      await testDir.create();
      await File(p.join(testDir.path, 'file1.txt')).writeAsString('File 1');
      await File(p.join(testDir.path, 'file2.txt')).writeAsString('File 2');

      final subDir = Directory(p.join(testDir.path, 'SubFolder'));
      await subDir.create();
      await File(p.join(subDir.path, 'file3.txt')).writeAsString('File 3');

      // Encrypted folder
      final operations = CryptOperations(mount);
      await operations.encryptDirectory(testDir.path);

      // Verify that the original folder name has been encrypted
      expect(await testDir.exists(), isFalse);
      final entities = await tempDir.list().toList();
      expect(entities.length, equals(1));
      expect(entities.first is Directory, isTrue);

      // Decrypt folder
      final encryptedDirPath = entities.first.path;
      await operations.decryptDirectory(encryptedDirPath);

      // Verify recovery
      final decryptedDir = Directory(p.join(tempDir.path, 'TestFolder'));
      expect(await decryptedDir.exists(), isTrue);
      expect(await File(p.join(decryptedDir.path, 'file1.txt')).exists(), isTrue);
      expect(await File(p.join(decryptedDir.path, 'file2.txt')).exists(), isTrue);
      expect(await File(p.join(decryptedDir.path, 'SubFolder', 'file3.txt')).exists(), isTrue);
    });
  });

  group('CryptVFS integration testing', () {
    test('Complete process: Mount -> Enumeration -> Read and write -> Uninstall', () async {
      final vfs = CryptVFS();

      // mount
      final mount = CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      );
      vfs.mount(mount);

      expect(vfs.isEncryptedPath(tempDir.path), isTrue);
      expect(vfs.mountPoints.length, equals(1));

      // Create encrypted files
      final testFile = File(p.join(tempDir.path, crypt.encryptFileName('hello.txt')));
      final encrypter = RcloneStreamEncrypter(dataKey: crypt.derivedKeys.dataKey);
      final encryptedData = <int>[
        ...encrypter.process('Hello World!'.codeUnits),
        ...encrypter.finish(),
      ];
      await testFile.writeAsBytes(encryptedData);

      // Enumerate directories
      final entries = await vfs.listDirectory(tempDir.path);
      expect(entries.length, equals(1));
      expect(entries.first.name, equals('hello.txt'));

      // read file
      final file = await vfs.openFile(
        p.join(tempDir.path, 'hello.txt'),
        mode: CryptFileMode.read,
      );
      final content = await file.read(0);
      await file.close();
      expect(String.fromCharCodes(content), equals('Hello World!'));

      // uninstall
      vfs.unmount(tempDir.path);
      expect(vfs.mountPoints, isEmpty);
      expect(vfs.isEncryptedPath(tempDir.path), isFalse);
    });

    test('Path mapping integration', () async {
      final vfs = CryptVFS();
      vfs.mount(CryptMountPoint(
        physicalPath: tempDir.path,
        config: config,
      ));

      final virtualPath = p.join(tempDir.path, 'test', 'file.mp4');
      final physicalPath = vfs.virtualToPhysical(virtualPath);
      final recoveredPath = vfs.physicalToVirtual(physicalPath);

      expect(recoveredPath, equals(virtualPath));

      // Non-mount point paths do not change
      expect(vfs.virtualToPhysical('/other/path'), equals('/other/path'));
      expect(vfs.physicalToVirtual('/other/path'), equals('/other/path'));
    });
  });
}
