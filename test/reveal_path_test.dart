import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Pfs.iosRevealUri', () {
    test('normalizes /var container path to /private/var with trailing slash', () {
      final uri = Pfs.iosRevealUri(
        '/var/mobile/Containers/Data/Application/UUID-1/Documents',
        isDirectory: true,
      );
      expect(
        uri.toString(),
        'shareddocuments:///private/var/mobile/Containers/Data/Application/UUID-1/Documents/',
      );
    });

    test('does not double trailing slash and encodes special/UTF-8 characters', () {
      final uri = Pfs.iosRevealUri(
        '/private/var/mobile/Containers/Data/Application/UUID-1/Documents/my folder/文档 %20?a#1/',
        isDirectory: true,
      );
      expect(
        uri.toString(),
        'shareddocuments:///private/var/mobile/Containers/Data/Application/UUID-1/Documents/'
        'my%20folder/%E6%96%87%E6%A1%A3%20%2520%3Fa%231/',
      );
    });

    test('resolves files (including root-level files) to their parent directory URI', () {
      expect(
        Pfs.iosRevealUri(
          '/var/mobile/Containers/Data/Application/UUID-1/Documents/sub/note.txt',
          isDirectory: false,
        ).toString(),
        'shareddocuments:///private/var/mobile/Containers/Data/Application/UUID-1/Documents/sub/',
      );
      expect(
        Pfs.iosRevealUri('/file.txt', isDirectory: false).toString(),
        'shareddocuments:///',
      );
      expect(
        Pfs.iosRevealUri('/', isDirectory: true).toString(),
        'shareddocuments:///',
      );
    });

    test('returns null for empty or relative paths', () {
      expect(Pfs.iosRevealUri('', isDirectory: true), isNull);
      expect(Pfs.iosRevealUri('', isDirectory: false), isNull);
      expect(Pfs.iosRevealUri('sub/dir', isDirectory: true), isNull);
    });
  });

  group('Pfs.macosRevealArgs', () {
    test('opens ordinary directories directly with -- and reveals files with -R', () {
      expect(Pfs.macosRevealArgs('/Users/a/docs', isDirectory: true), [
        '--',
        '/Users/a/docs',
      ]);
      expect(Pfs.macosRevealArgs('-weird-dir', isDirectory: true), [
        '--',
        '-weird-dir',
      ]);
      expect(Pfs.macosRevealArgs('/Users/a/docs/run.sh', isDirectory: false), [
        '-R',
        '--',
        '/Users/a/docs/run.sh',
      ]);
    });

    test('reveals macOS bundle/package directories instead of launching them', () {
      for (final pkg in [
        '/Applications/Demo.app',
        '/Users/a/MyAction.workflow/',
        '/Users/a/Script.SCPTD',
        '/Users/a/App.xcodeproj',
      ]) {
        expect(
          Pfs.macosRevealArgs(pkg, isDirectory: true),
          ['-R', '--', pkg],
          reason: pkg,
        );
      }
    });
  });

  group('Pfs.windowsRevealCommand', () {
    void expectCmd(
      String path, {
      required bool isDirectory,
      required String executable,
      required List<String> args,
    }) {
      final cmd = Pfs.windowsRevealCommand(path, isDirectory: isDirectory);
      expect(cmd?.executable, executable, reason: path);
      expect(cmd?.args, args, reason: path);
    }

    test('opens directories directly via explorer when comma-free', () {
      expectCmd(
        'C:/Users/a/my docs',
        isDirectory: true,
        executable: 'explorer',
        args: [r'C:\Users\a\my docs'],
      );
      expectCmd(
        r'C:\',
        isDirectory: true,
        executable: 'explorer',
        args: [r'C:\'],
      );
    });

    test('uses rundll32 FileProtocolHandler for directories containing commas', () {
      expectCmd(
        'C:/Users/a/foo,bar',
        isDirectory: true,
        executable: 'rundll32.exe',
        args: ['url.dll,FileProtocolHandler', r'C:\Users\a\foo,bar'],
      );
    });

    test('selects regular files as two separate arguments', () {
      expectCmd(
        'C:/Users/a/my docs/a.txt',
        isDirectory: false,
        executable: 'explorer',
        args: ['/select,', r'C:\Users\a\my docs\a.txt'],
      );
      expectCmd(
        r'\\server\share\sub\a.txt',
        isDirectory: false,
        executable: 'explorer',
        args: ['/select,', r'\\server\share\sub\a.txt'],
      );
    });

    test('falls back to parent directory when file or parent path contains a comma', () {
      expectCmd(
        'C:/Users/a/dir/a,b.txt',
        isDirectory: false,
        executable: 'explorer',
        args: [r'C:\Users\a\dir'],
      );
      expectCmd(
        'C:/a,b.txt',
        isDirectory: false,
        executable: 'explorer',
        args: [r'C:\'],
      );
      expectCmd(
        'C:/Users/a/foo,bar/a.txt',
        isDirectory: false,
        executable: 'rundll32.exe',
        args: ['url.dll,FileProtocolHandler', r'C:\Users\a\foo,bar'],
      );
      expectCmd(
        r'\\server\share\a,b.txt',
        isDirectory: false,
        executable: 'explorer',
        args: [r'\\server\share'],
      );
    });

    test('rejects empty, relative, and malformed UNC paths', () {
      expect(Pfs.windowsRevealCommand('', isDirectory: true), isNull);
      expect(Pfs.windowsRevealCommand('a,b.bat', isDirectory: false), isNull);
      expect(Pfs.windowsRevealCommand('C:a,b.bat', isDirectory: false), isNull);
      expect(Pfs.windowsRevealCommand(r'\\onlyhost', isDirectory: true), isNull);
    });
  });

  group('Pfs.linuxShowItemsArgs', () {
    test('builds ShowItems args with reply timeout and percent-encoded special chars', () {
      final args = Pfs.linuxShowItemsArgs('/home/alice/my dir/a,b %2C?#文档.sh');
      expect(args, contains('--reply-timeout=2000'));
      expect(args, contains('--dest=org.freedesktop.FileManager1'));
      expect(
        args,
        contains(
          'array:string:file:///home/alice/my%20dir/'
          'a%2Cb%20%252C%3F%23%E6%96%87%E6%A1%A3.sh',
        ),
      );
    });
  });
}
