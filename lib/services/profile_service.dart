import 'dart:convert';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Yerel kullanıcı profili (ad, ID ve isteğe bağlı base64 profil fotoğrafı).
class UserProfile {
  const UserProfile({
    required this.userId,
    required this.name,
    this.avatarBase64,
  });

  final String userId;
  final String name;
  final String? avatarBase64;

  Uint8List? get avatarBytes {
    final raw = avatarBase64;
    if (raw == null || raw.isEmpty) return null;
    try {
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }
}

/// Profil adını ve Discord tarzı profil fotoğrafını yerelde saklayan servis.
class ProfileService {
  ProfileService._();

  static const String _prefUsernameKey = 'chatline_last_username';
  static const String _prefUserIdKey = 'chatline_saved_user_id';
  static const String _prefAvatarKey = 'chatline_avatar_base64';

  static final ImagePicker _picker = ImagePicker();

  static Future<UserProfile?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_prefUsernameKey)?.trim();
    if (name == null || name.isEmpty) return null;

    var userId = prefs.getString(_prefUserIdKey)?.trim();
    if (userId == null || userId.isEmpty) {
      userId = '${DateTime.now().millisecondsSinceEpoch}_usr';
      await prefs.setString(_prefUserIdKey, userId);
    }

    final avatar = prefs.getString(_prefAvatarKey);
    return UserProfile(
      userId: userId,
      name: name,
      avatarBase64: (avatar != null && avatar.isNotEmpty) ? avatar : null,
    );
  }

  static Future<UserProfile> saveName({
    required String name,
    String? existingUserId,
    String? existingAvatarBase64,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final userId = existingUserId ??
        prefs.getString(_prefUserIdKey) ??
        '${DateTime.now().millisecondsSinceEpoch}_usr';
    final avatar = existingAvatarBase64 ?? prefs.getString(_prefAvatarKey);

    await prefs.setString(_prefUsernameKey, name.trim());
    await prefs.setString(_prefUserIdKey, userId);

    return UserProfile(
      userId: userId,
      name: name.trim(),
      avatarBase64: (avatar != null && avatar.isNotEmpty) ? avatar : null,
    );
  }

  /// Galeriden/bilgisayardan fotoğraf seçip küçük boyutlu base64 olarak kaydeder.
  static Future<String?> pickAndSaveAvatar() async {
    final file = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 256,
      maxHeight: 256,
      imageQuality: 75,
    );
    if (file == null) return null;

    final bytes = await file.readAsBytes();
    final encoded = base64Encode(bytes);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefAvatarKey, encoded);
    return encoded;
  }

  static Future<void> clearAvatar() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefAvatarKey);
  }
}
