import 'package:flutter_test/flutter_test.dart';
import 'package:tek/src/services/update_service.dart';

void main() {
  test('compareVersions handles semver, build numbers, and prereleases', () {
    expect(UpdateService.compareVersions('1.3.0', '1.2.1'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2.10', '1.2.2'), greaterThan(0));
    expect(UpdateService.compareVersions('2.0.0', '1.9.9'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2.1+11', '1.2.1'), 0);
    expect(UpdateService.compareVersions('v1.2.1', '1.2.1'), 0);
    expect(UpdateService.compareVersions('1.3.0', '1.3.0-rc.1'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2.0', '1.3.0'), lessThan(0));
  });

  test('parseMirrorRelease resolves relative URLs and picks right platform', () {
    final json = {
      'version': '1.3.0',
      'published_at': '2026-12-17T12:00:00Z',
      'mirrored': true,
      'files': {
        'windows_setup': {
          'name': 'Tek-1.3.0-windows-x64-setup.exe',
          'url': '/download/files/1.3.0/Tek-1.3.0-windows-x64-setup.exe',
          'size': 20000000,
          'sha256': 'a' * 64,
        },
        'windows_portable': {
          'name': 'Tek-1.3.0-windows-x64-portable.zip',
          'url': '/download/files/1.3.0/Tek-1.3.0-windows-x64-portable.zip',
          'size': 25000000,
          'sha256': 'b' * 64,
        },
        'macos': {
          'name': 'Tek-1.3.0-macos.dmg',
          'url': '/download/files/1.3.0/Tek-1.3.0-macos.dmg',
          'size': 48000000,
          'sha256': 'c' * 64,
        },
      },
    };

    final winSetup = UpdateService.parseMirrorRelease(
      json,
      baseUrl: 'https://tekvpn.com',
      keys: UpdateService.platformKeys(isWindows: true, isMacOS: false, isAndroid: false, isPortableWindows: false),
    );
    expect(winSetup, isNotNull);
    expect(winSetup!.version, '1.3.0');
    expect(winSetup.platformKey, 'windows_setup');
    expect(winSetup.downloadUrl.toString(), 'https://tekvpn.com/download/files/1.3.0/Tek-1.3.0-windows-x64-setup.exe');
    expect(winSetup.sha256, 'a' * 64);

    final winPortable = UpdateService.parseMirrorRelease(
      json,
      baseUrl: 'https://tekvpn.com',
      keys: UpdateService.platformKeys(isWindows: true, isMacOS: false, isAndroid: false, isPortableWindows: true),
    );
    expect(winPortable!.platformKey, 'windows_portable');

    final mac = UpdateService.parseMirrorRelease(
      json,
      baseUrl: 'https://tekvpn.com',
      keys: UpdateService.platformKeys(isWindows: false, isMacOS: true, isAndroid: false),
    );
    expect(mac!.fileName, 'Tek-1.3.0-macos.dmg');
  });

  test('parseGitHubRelease parses tag_name and sha256 digest', () {
    final json = {
      'tag_name': 'v1.3.0',
      'published_at': '2026-12-17T12:00:00Z',
      'assets': [
        {
          'name': 'Tek-1.3.0-macos.dmg',
          'size': 48000000,
          'digest': 'sha256:${'d' * 64}',
          'browser_download_url': 'https://github.com/Jojoky7/tek-vpn/releases/download/v1.3.0/Tek-1.3.0-macos.dmg',
        },
      ],
    };
    final mac = UpdateService.parseGitHubRelease(json, keys: const ['macos']);
    expect(mac, isNotNull);
    expect(mac!.version, '1.3.0');
    expect(mac.sha256, 'd' * 64);
  });

  test('macAppBundlePath extracts .app path from executable', () {
    expect(
      UpdateService.macAppBundlePath('/Applications/Tek.app/Contents/MacOS/Tek'),
      '/Applications/Tek.app',
    );
    expect(UpdateService.macAppBundlePath('/usr/local/bin/tek'), isNull);
  });
}
