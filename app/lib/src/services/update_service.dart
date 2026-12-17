import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:url_launcher/url_launcher.dart';

import '../xray/config_builder.dart';
import 'net.dart';

/// Describes a downloadable update artifact for the current platform.
class AppUpdate {
  const AppUpdate({
    required this.version,
    required this.fileName,
    required this.downloadUrl,
    required this.size,
    required this.sha256,
    required this.platformKey,
    this.publishedAt,
  });

  final String version;
  final String fileName;
  final Uri downloadUrl;
  final int size;
  final String sha256;
  final String platformKey;
  final DateTime? publishedAt;
}

class UpdateException implements Exception {
  UpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Checks for new Tek releases on tekvpn.com (with GitHub Releases fallback),
/// downloads the artifact with SHA-256 verification and launches the
/// platform-appropriate installer.
class UpdateService {
  UpdateService({
    required this.currentVersion,
    this.baseUrl = 'https://tekvpn.com',
    this.githubLatestUrl = 'https://api.github.com/repos/Jojoky7/tek-vpn/releases/latest',
  });

  final String currentVersion;
  final String baseUrl;
  final String githubLatestUrl;

  /// Compares two semantic version strings (e.g. "1.3.0" vs "1.2.1+11").
  /// Returns > 0 if [a] > [b], < 0 if [a] < [b], 0 if equal.
  static int compareVersions(String a, String b) {
    final pa = _parseVersion(a);
    final pb = _parseVersion(b);
    for (var i = 0; i < 3; i++) {
      final diff = pa.core[i].compareTo(pb.core[i]);
      if (diff != 0) return diff;
    }
    if (pa.pre.isEmpty && pb.pre.isNotEmpty) return 1;
    if (pa.pre.isNotEmpty && pb.pre.isEmpty) return -1;
    return pa.pre.compareTo(pb.pre);
  }

  static ({List<int> core, String pre}) _parseVersion(String raw) {
    var s = raw.trim();
    if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
    final plus = s.indexOf('+');
    if (plus >= 0) s = s.substring(0, plus);
    var pre = '';
    final dash = s.indexOf('-');
    if (dash >= 0) {
      pre = s.substring(dash + 1);
      s = s.substring(0, dash);
    }
    final parts = s.split('.');
    final core = [
      for (var i = 0; i < 3; i++)
        i < parts.length ? (int.tryParse(parts[i]) ?? 0) : 0,
    ];
    return (core: core, pre: pre);
  }

  /// Picks the right release file key for the current OS and install type.
  static List<String> platformKeys({bool? isWindows, bool? isMacOS, bool? isAndroid, bool? isPortableWindows}) {
    final win = isWindows ?? Platform.isWindows;
    final mac = isMacOS ?? Platform.isMacOS;
    final and = isAndroid ?? Platform.isAndroid;
    if (win) {
      final portable = isPortableWindows ?? _isPortableWindowsInstall();
      return portable
          ? const ['windows_portable', 'windows_setup']
          : const ['windows_setup', 'windows_portable'];
    }
    if (mac) return const ['macos'];
    if (and) return const ['android'];
    return const [];
  }

  static bool _isPortableWindowsInstall() {
    if (!Platform.isWindows) return false;
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      // Inno Setup creates unins000.exe next to Tek.exe.
      final hasUninstaller = Directory(exeDir)
          .listSync()
          .any((e) => e is File && e.path.toLowerCase().endsWith('.exe') &&
              e.uri.pathSegments.last.toLowerCase().startsWith('unins'));
      if (hasUninstaller) return false;
      final lower = exeDir.toLowerCase();
      if (lower.contains(r'\appdata\local\programs\tek')) return false;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Parses the JSON returned by GET /api/v1/apps/latest on tekvpn.com.
  static AppUpdate? parseMirrorRelease(
    Map<String, dynamic> json, {
    required String baseUrl,
    required List<String> keys,
  }) {
    final version = (json['version'] ?? '').toString().trim();
    if (version.isEmpty) return null;
    final files = json['files'];
    if (files is! Map) return null;
    for (final key in keys) {
      final raw = files[key];
      if (raw is! Map) continue;
      final name = (raw['name'] ?? '').toString().trim();
      final urlStr = (raw['url'] ?? '').toString().trim();
      if (name.isEmpty || urlStr.isEmpty) continue;
      final uri = urlStr.startsWith('http://') || urlStr.startsWith('https://')
          ? Uri.parse(urlStr)
          : Uri.parse(baseUrl).resolve(urlStr);
      return AppUpdate(
        version: version,
        fileName: name,
        downloadUrl: uri,
        size: (raw['size'] as num?)?.toInt() ?? 0,
        sha256: (raw['sha256'] ?? '').toString().trim().toLowerCase(),
        platformKey: key,
        publishedAt: DateTime.tryParse((json['published_at'] ?? '').toString()),
      );
    }
    return null;
  }

  static const _ghSuffixes = {
    'android': '-android.apk',
    'windows_setup': '-windows-x64-setup.exe',
    'windows_portable': '-windows-x64-portable.zip',
    'macos': '-macos.dmg',
  };

  /// Parses the JSON returned by GitHub Releases API as a fallback.
  static AppUpdate? parseGitHubRelease(
    Map<String, dynamic> json, {
    required List<String> keys,
  }) {
    var version = (json['tag_name'] ?? '').toString().trim();
    if (version.startsWith('v') || version.startsWith('V')) {
      version = version.substring(1);
    }
    if (version.isEmpty) return null;
    final assets = json['assets'];
    if (assets is! List) return null;
    for (final key in keys) {
      final suffix = _ghSuffixes[key];
      if (suffix == null) continue;
      for (final item in assets) {
        if (item is! Map) continue;
        final name = (item['name'] ?? '').toString();
        final urlStr = (item['browser_download_url'] ?? '').toString();
        if (!name.endsWith(suffix) || urlStr.isEmpty) continue;
        var digest = (item['digest'] ?? '').toString().trim().toLowerCase();
        if (digest.startsWith('sha256:')) digest = digest.substring(7);
        return AppUpdate(
          version: version,
          fileName: name,
          downloadUrl: Uri.parse(urlStr),
          size: (item['size'] as num?)?.toInt() ?? 0,
          sha256: digest,
          platformKey: key,
          publishedAt: DateTime.tryParse((json['published_at'] ?? '').toString()),
        );
      }
    }
    return null;
  }

  /// Checks whether a newer release is available. Returns null if already up to date.
  Future<AppUpdate?> check({ApiProxy? via}) async {
    final keys = platformKeys();
    if (keys.isEmpty) return null;

    AppUpdate? candidate;
    Object? lastError;

    // 1. Primary: tekvpn.com mirror (fast and reachable in Russia without VPN).
    try {
      final resp = await httpRequest(
        'GET',
        Uri.parse('$baseUrl/api/v1/apps/latest'),
        headers: {'User-Agent': 'Tek/$currentVersion'},
        via: via,
        timeout: const Duration(seconds: 15),
      );
      if (resp.status == 200) {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map<String, dynamic>) {
          candidate = parseMirrorRelease(decoded, baseUrl: baseUrl, keys: keys);
        }
      } else {
        lastError = UpdateException('HTTP ${resp.status}');
      }
    } catch (e) {
      lastError = e;
    }

    // 2. Fallback: GitHub Releases API.
    if (candidate == null) {
      try {
        final resp = await httpRequest(
          'GET',
          Uri.parse(githubLatestUrl),
          headers: {
            'Accept': 'application/vnd.github+json',
            'User-Agent': 'Tek/$currentVersion',
          },
          via: via,
          timeout: const Duration(seconds: 15),
        );
        if (resp.status == 200) {
          final decoded = jsonDecode(resp.body);
          if (decoded is Map<String, dynamic>) {
            candidate = parseGitHubRelease(decoded, keys: keys);
          }
        }
      } catch (e) {
        lastError ??= e;
      }
    }

    if (candidate == null) {
      if (lastError != null) throw UpdateException(lastError.toString());
      return null;
    }
    if (compareVersions(candidate.version, currentVersion) <= 0) {
      return null;
    }
    return candidate;
  }

  /// Downloads [update] into [dir], reporting progress and verifying SHA-256.
  Future<File> download(
    AppUpdate update,
    Directory dir, {
    ApiProxy? via,
    void Function(int received, int total)? onProgress,
  }) async {
    await dir.create(recursive: true);
    final safeName = update.fileName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final target = File('${dir.path}${Platform.pathSeparator}$safeName');
    final part = File('${target.path}.part');

    // Reuse an already verified download if the user retries installation.
    if (target.existsSync() && await _verifyFile(target, update)) {
      onProgress?.call(update.size, update.size);
      return target;
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = 'Tek/$currentVersion'
      ..findProxy = (_) => via == null
          ? 'DIRECT'
          : 'PROXY ${via.user}:${via.pass}@127.0.0.1:${via.port}';

    IOSink? sink;
    try {
      final req = await client.getUrl(update.downloadUrl).timeout(const Duration(seconds: 20));
      req.followRedirects = true;
      req.maxRedirects = 5;
      final resp = await req.close().timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw UpdateException('HTTP ${resp.statusCode}');
      }
      final total = resp.contentLength > 0 ? resp.contentLength : update.size;
      sink = part.openWrite();
      final digestSink = _DigestSink();
      final hasher = sha256.startChunkedConversion(digestSink);
      var received = 0;

      await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        hasher.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      hasher.close();

      if (update.size > 0 && received != update.size) {
        throw UpdateException('size mismatch: got $received, expected ${update.size}');
      }
      if (update.sha256.isNotEmpty) {
        final got = digestSink.digest.toString().toLowerCase();
        if (got != update.sha256) {
          throw UpdateException('checksum mismatch');
        }
      }
      if (target.existsSync()) {
        await target.delete();
      }
      return await part.rename(target.path);
    } catch (e) {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (part.existsSync()) {
        try {
          await part.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _verifyFile(File file, AppUpdate update) async {
    try {
      final stat = await file.stat();
      if (update.size > 0 && stat.size != update.size) return false;
      if (update.sha256.isEmpty) return true;
      final digestSink = _DigestSink();
      final hasher = sha256.startChunkedConversion(digestSink);
      await for (final chunk in file.openRead()) {
        hasher.add(chunk);
      }
      hasher.close();
      return digestSink.digest.toString().toLowerCase() == update.sha256;
    } catch (_) {
      return false;
    }
  }

  /// Launches installation of [downloadedFile] (on desktop) or opens the
  /// download link (on Android). Returns true if the app should exit now so
  /// the installer/script can replace the running binary.
  Future<bool> apply(AppUpdate update, File? downloadedFile) async {
    if (Platform.isAndroid) {
      await launchUrl(update.downloadUrl, mode: LaunchMode.externalApplication);
      return false;
    }
    if (downloadedFile == null || !downloadedFile.existsSync()) {
      throw UpdateException('update file missing');
    }
    if (Platform.isWindows) {
      if (update.platformKey == 'windows_portable' ||
          downloadedFile.path.toLowerCase().endsWith('.zip')) {
        await _applyWindowsPortable(downloadedFile);
      } else {
        await _applyWindowsInstaller(downloadedFile);
      }
      return true;
    }
    if (Platform.isMacOS) {
      await _applyMacDmg(downloadedFile);
      return true;
    }
    await launchUrl(update.downloadUrl, mode: LaunchMode.externalApplication);
    return false;
  }

  static Future<void> _applyWindowsInstaller(File installer) async {
    await Process.start(
      installer.path,
      const ['/SILENT', '/SP-', '/CLOSEAPPLICATIONS', '/NORESTART'],
      mode: ProcessStartMode.detached,
    );
  }

  static Future<void> _applyWindowsPortable(File zipFile) async {
    final exePath = Platform.resolvedExecutable;
    final appDir = File(exePath).parent.path;
    final tmpDir = Directory.systemTemp;
    final script = File('${tmpDir.path}\\tek-update-$pid.ps1');
    final extractDir = '${tmpDir.path}\\tek-extract-$pid';
    String psQuote(String s) => "'${s.replaceAll("'", "''")}'";

    await script.writeAsString('''
\$ErrorActionPreference = 'Stop'
\$pidToWait = $pid
for (\$i = 0; \$i -lt 60; \$i++) {
  if (-not (Get-Process -Id \$pidToWait -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 250
}
Start-Sleep -Milliseconds 500
Remove-Item -Recurse -Force ${psQuote(extractDir)} -ErrorAction SilentlyContinue
Expand-Archive -Path ${psQuote(zipFile.path)} -DestinationPath ${psQuote(extractDir)} -Force
Copy-Item -Path (Join-Path ${psQuote(extractDir)} '*') -Destination ${psQuote(appDir)} -Recurse -Force
Start-Process -FilePath ${psQuote(exePath)}
Remove-Item -Recurse -Force ${psQuote(extractDir)} -ErrorAction SilentlyContinue
Remove-Item -Force ${psQuote(zipFile.path)} -ErrorAction SilentlyContinue
Remove-Item -Force \$MyInvocation.MyCommand.Path -ErrorAction SilentlyContinue
''');

    await Process.start(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        script.path,
      ],
      mode: ProcessStartMode.detached,
    );
  }

  static Future<void> _applyMacDmg(File dmgFile) async {
    final appBundle = macAppBundlePath(Platform.resolvedExecutable);
    if (appBundle == null) {
      // Running outside a .app bundle (e.g. dev build): open the DMG in Finder.
      await Process.start('/usr/bin/open', [dmgFile.path], mode: ProcessStartMode.detached);
      return;
    }

    final script = File('${Directory.systemTemp.path}/tek-update-$pid.sh');
    String shQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";

    await script.writeAsString('''#!/bin/sh
set -u
APP_PID=$pid
DMG=${shQuote(dmgFile.path)}
TARGET=${shQuote(appBundle)}
PARENT="\$(dirname "\$TARGET")"
MNT="/tmp/tek-update-mnt-\$APP_PID"

i=0
while [ \$i -lt 60 ]; do
  if ! kill -0 "\$APP_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
  i=\$((i + 1))
done
sleep 0.4

mkdir -p "\$MNT"
if ! /usr/bin/hdiutil attach -nobrowse -readonly -mountpoint "\$MNT" "\$DMG" >/dev/null 2>&1; then
  /usr/bin/open "\$DMG"
  rmdir "\$MNT" 2>/dev/null || true
  rm -f "\$0"
  exit 0
fi

SRC="\$MNT/Tek.app"
if [ -d "\$SRC" ]; then
  if [ -w "\$PARENT" ] && [ -w "\$TARGET" ]; then
    rm -rf "\$TARGET.old"
    if mv "\$TARGET" "\$TARGET.old" && /usr/bin/ditto "\$SRC" "\$TARGET"; then
      /usr/bin/xattr -cr "\$TARGET" 2>/dev/null || true
      rm -rf "\$TARGET.old"
    else
      rm -rf "\$TARGET" 2>/dev/null || true
      mv "\$TARGET.old" "\$TARGET" 2>/dev/null || true
    fi
  else
    /usr/bin/osascript -e "do shell script \\"rm -rf '\$TARGET.old' && mv '\$TARGET' '\$TARGET.old' && /usr/bin/ditto '\$SRC' '\$TARGET' && (/usr/bin/xattr -cr '\$TARGET' || true) && rm -rf '\$TARGET.old'\\" with administrator privileges with prompt \\"Tek обновляется до новой версии.\\"" >/dev/null 2>&1 || true
  fi
fi

/usr/bin/hdiutil detach "\$MNT" -force >/dev/null 2>&1 || true
rmdir "\$MNT" 2>/dev/null || true
rm -f "\$DMG"
/usr/bin/open -n "\$TARGET" >/dev/null 2>&1 || true
rm -f "\$0"
''');
    await Process.run('/bin/chmod', ['+x', script.path]);
    await Process.start('/bin/sh', [script.path], mode: ProcessStartMode.detached);
  }

  /// Extracts ".../Tek.app" from ".../Tek.app/Contents/MacOS/Tek".
  static String? macAppBundlePath(String executablePath) {
    const marker = '.app/Contents/MacOS/';
    final idx = executablePath.indexOf(marker);
    if (idx < 0) return null;
    return executablePath.substring(0, idx + 4);
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}
