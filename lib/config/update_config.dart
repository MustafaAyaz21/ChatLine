/// GitHub Releases tabanlı uygulama içi güncelleme ayarları.
class UpdateConfig {
  UpdateConfig._();

  static const String repoOwner = 'MustafaAyaz21';
  static const String repoName = 'ChatLine';

  static const String androidAssetName = 'ChatLine.apk';
  static const String windowsAssetName = 'ChatLine-Setup.exe';

  static const String latestReleaseApiUrl =
      'https://api.github.com/repos/$repoOwner/$repoName/releases/latest';

  static const String releasesListApiUrl =
      'https://api.github.com/repos/$repoOwner/$repoName/releases?per_page=10';

  static const String releasesPageUrl =
      'https://github.com/$repoOwner/$repoName/releases';
}
