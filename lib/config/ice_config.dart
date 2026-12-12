/// Google STUN ve Cloudflare Realtime TURN yapılandırması.
///
/// İki seçenekten birini doldurabilirsiniz:
/// 1. Önerilen (API anahtarını istemcide tutmamak için): [cloudflareWorkerUrl]
/// 2. Doğrudan test/özel kullanım: [cloudflareTurnKeyId] + [cloudflareTurnApiToken]
///
/// İkisi de yer tutucu olarak bırakılırsa uygulama yalnızca Google STUN ile çalışır.
class IceConfig {
  IceConfig._();

  /// Ücretsiz Google STUN sunucuları.
  static const List<String> googleStunUrls = [
    'stun:stun.l.google.com:19302',
    'stun:stun1.l.google.com:19302',
  ];

  /// İsteğe bağlı: Cloudflare API anahtarını gizleyen Cloudflare Worker adresi.
  /// Örnek: `https://chatline-turn.kullanici.workers.dev`
  static const String cloudflareWorkerUrl =
      'https://chatline-turn.xreasayaz21.workers.dev';

  /// Cloudflare Dashboard -> Realtime -> TURN üzerinden alınan Key ID.
  /// Worker kullanıldığı için burada tutulmaz.
  static const String cloudflareTurnKeyId = '';

  /// Cloudflare Dashboard -> Realtime -> TURN üzerinden alınan API Token.
  /// Worker kullanıldığı için burada tutulmaz.
  static const String cloudflareTurnApiToken = '';

  /// Üretilen geçici TURN kimlik bilgilerinin geçerlilik süresi (saniye).
  static const int turnCredentialTtlSeconds = 86400; // 24 saat

  static bool get usesWorker => cloudflareWorkerUrl.startsWith('https://');

  static bool get hasDirectCloudflareCredentials =>
      cloudflareTurnKeyId.isNotEmpty &&
      cloudflareTurnApiToken.isNotEmpty &&
      !cloudflareTurnKeyId.contains('BURAYA-TURN-KEY-ID') &&
      !cloudflareTurnApiToken.contains('BURAYA-TURN-API-TOKEN');

  static bool get isCloudflareConfigured =>
      usesWorker || hasDirectCloudflareCredentials;
}
