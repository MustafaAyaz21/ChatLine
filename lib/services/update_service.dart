import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../config/update_config.dart';

/// GitHub Releases üzerinden bulunan yeni sürüm bilgisi.
class UpdateInfo {
  const UpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.tagName,
    required this.releaseNotes,
    required this.htmlUrl,
    this.downloadUrl,
    this.assetName,
  });

  final String currentVersion;
  final String latestVersion;
  final String tagName;
  final String releaseNotes;
  final String htmlUrl;
  final String? downloadUrl;
  final String? assetName;

  bool get canAutoInstall => downloadUrl != null && assetName != null;
}

/// GitHub Releases API tabanlı sürüm kontrol, indirme ve kurulum servisi.
class UpdateService {
  UpdateService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  /// Uygulamanın yüklü sürüm bilgisini döndürür (ör. `1.0.0`).
  Future<String> getCurrentVersion() async {
    final info = await PackageInfo.fromPlatform();
    return info.version;
  }

  /// GitHub Releases üzerinde **bu platformun dosyasını içeren** en son sürümü
  /// kontrol eder. Yeni sürüm varsa [UpdateInfo], yoksa `null` döndürür.
  Future<UpdateInfo?> checkForUpdate() async {
    final currentVersion = await getCurrentVersion();
    final targetAssetName = Platform.isAndroid
        ? UpdateConfig.androidAssetName
        : (Platform.isWindows ? UpdateConfig.windowsAssetName : null);

    if (targetAssetName == null) return null;

    final response = await _client
        .get(
          Uri.parse(UpdateConfig.releasesListApiUrl),
          headers: const {
            'Accept': 'application/vnd.github+json',
            'User-Agent': 'ChatLine-App',
          },
        )
        .timeout(const Duration(seconds: 10));

    if (response.statusCode == 404) return null;

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpdateException(
        'Güncelleme kontrolü başarısız (HTTP ${response.statusCode}).',
      );
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! List || decoded.isEmpty) return null;

    for (final rawRelease in decoded) {
      if (rawRelease is! Map<String, dynamic>) continue;
      if (rawRelease['draft'] == true || rawRelease['prerelease'] == true) {
        continue;
      }

      // Bu sürümde mevcut platformun dosyası (APK / Setup.exe) yoksa atla!
      String? downloadUrl;
      final assets = rawRelease['assets'];
      if (assets is List) {
        for (final asset in assets) {
          if (asset is Map && asset['name'] == targetAssetName) {
            downloadUrl = asset['browser_download_url'] as String?;
            break;
          }
        }
      }
      if (downloadUrl == null) continue;

      final tagName = (rawRelease['tag_name'] as String? ?? '').trim();
      if (tagName.isEmpty) continue;

      final latestVersion = _stripVersionPrefix(tagName);
      if (!isNewerVersion(latestVersion, currentVersion)) {
        return null;
      }

      final releaseNotes = (rawRelease['body'] as String? ?? '').trim();
      final htmlUrl =
          (rawRelease['html_url'] as String? ?? UpdateConfig.releasesPageUrl)
              .trim();

      return UpdateInfo(
        currentVersion: currentVersion,
        latestVersion: latestVersion,
        tagName: tagName,
        releaseNotes: releaseNotes.isEmpty
            ? 'Bu sürüm için not eklenmedi.'
            : releaseNotes,
        htmlUrl: htmlUrl,
        downloadUrl: downloadUrl,
        assetName: targetAssetName,
      );
    }

    return null;
  }

  /// Güncellemeyi indirir ve platforma uygun kurulumu başlatır.
  Future<void> downloadAndInstall(
    UpdateInfo info, {
    void Function(double progress)? onProgress,
  }) async {
    final url = info.downloadUrl;
    final assetName = info.assetName;
    if (url == null || assetName == null) {
      throw const UpdateException(
        'Bu platform için indirme dosyası bu sürümde bulunamadı.',
      );
    }

    final tempDir = await getTemporaryDirectory();
    final targetPath =
        '${tempDir.path}${Platform.pathSeparator}$assetName';
    final targetFile = File(targetPath);
    if (await targetFile.exists()) {
      await targetFile.delete();
    }

    final request = http.Request('GET', Uri.parse(url));
    final streamed = await _client.send(request);
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      throw UpdateException(
        'Güncelleme dosyası indirilemedi (HTTP ${streamed.statusCode}).',
      );
    }

    final totalBytes = streamed.contentLength ?? 0;
    var receivedBytes = 0;
    final sink = targetFile.openWrite();

    try {
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        receivedBytes += chunk.length;
        if (totalBytes > 0 && onProgress != null) {
          onProgress((receivedBytes / totalBytes).clamp(0.0, 1.0));
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    onProgress?.call(1.0);

    if (Platform.isAndroid) {
      final result = await OpenFilex.open(
        targetPath,
        type: 'application/vnd.android.package-archive',
      );
      if (result.type != ResultType.done) {
        throw UpdateException(
          'APK yükleyicisi açılamadı: ${result.message}',
        );
      }
      return;
    }

    if (Platform.isWindows) {
      await _installWindowsSetupAndRestart(targetPath);
      return;
    }

    throw const UpdateException('Bu platformda otomatik kurulum desteklenmiyor.');
  }

  /// Windows'ta `ChatLine-Setup.exe` kurucusunu sessiz modda başlatıp uygulamayı kapatır.
  /// Kurulum tamamlanınca yeni sürümü otomatik yeniden başlatır.
  Future<void> _installWindowsSetupAndRestart(String setupPath) async {
    final exePath = Platform.resolvedExecutable;
    final tempDir = File(setupPath).parent.path;
    final scriptPath = '$tempDir${Platform.pathSeparator}chatline_update.bat';
    final logPath = '$tempDir${Platform.pathSeparator}chatline_update.log';

    final script = '''
@echo off
timeout /t 2 /nobreak >nul
start /wait "" "$setupPath" /SP- /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /FORCECLOSEAPPLICATIONS /LOG="$logPath"
del /f /q "$setupPath" >nul 2>&1
if exist "$exePath" start "" "$exePath"
(goto) 2>nul & del "%~f0"
''';

    await File(scriptPath).writeAsString(script, flush: true);

    await Process.start(
      'cmd.exe',
      ['/c', scriptPath],
      mode: ProcessStartMode.detached,
    );

    await Future<void>.delayed(const Duration(milliseconds: 300));
    exit(0);
  }

  /// `v1.2.3` veya `1.2.3+1` gibi sürümleri karşılaştırır.
  static bool isNewerVersion(String latest, String current) {
    final latestParts = _parseVersionParts(latest);
    final currentParts = _parseVersionParts(current);

    for (var i = 0; i < 3; i++) {
      if (latestParts[i] > currentParts[i]) return true;
      if (latestParts[i] < currentParts[i]) return false;
    }
    return false;
  }

  static String _stripVersionPrefix(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
      return trimmed.substring(1);
    }
    return trimmed;
  }

  static List<int> _parseVersionParts(String version) {
    final clean = _stripVersionPrefix(version).split('+').first.split('-').first;
    final segments = clean.split('.');
    return List.generate(
      3,
      (index) => index < segments.length
          ? (int.tryParse(segments[index]) ?? 0)
          : 0,
    );
  }

  void dispose() {
    _client.close();
  }
}

/// Güncelleme kontrolü veya kurulumunda oluşan hata.
class UpdateException implements Exception {
  const UpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}
