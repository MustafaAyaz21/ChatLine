/// Firebase Realtime Database yapılandırması.
///
/// Kendi Firebase Realtime Database URL'nizi aşağıya yapıştırın.
/// Örnek: `https://proje-adi-default-rtdb.europe-west1.firebasedatabase.app`
class FirebaseConfig {
  FirebaseConfig._();

  /// Sonunda `/` olmadan Realtime Database kök adresi.
  static const String databaseUrl =
      'https://chatline21-default-rtdb.europe-west1.firebasedatabase.app';

  /// Opsiyonel veritabanı auth token (rules açık/test modundaysa null bırakılabilir).
  static const String? authToken = null;

  /// Yer tutucu URL'nin değiştirilip değiştirilmediğini kontrol eder.
  static bool get isConfigured =>
      databaseUrl.startsWith('https://') &&
      !databaseUrl.contains('BURAYA-PROJE-ADINIZI-YAZIN');
}
