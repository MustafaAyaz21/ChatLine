import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'screens/join_room_screen.dart';
import 'services/background_service.dart';

/// ChatLine Sinema teması renk sabitleri.
class ChatLineColors {
  ChatLineColors._();

  static const Color bgDarkest = Color(0xFF17131A);
  static const Color bgSecondary = Color(0xFF1D1720);
  static const Color surfaceCard = Color(0xFF241E27);
  static const Color surfaceHover = Color(0xFF2F2733);

  /// Ana sinema vurgu rengi (sıcak turuncu).
  static const Color orange = Color(0xFFFF7A1A);
  static const Color orangeSoft = Color(0xFFFFB36B);

  /// Turuncu buton üzerindeki koyu yazı rengi.
  static const Color onOrange = Color(0xFF1D1107);

  /// Mevcut bileşenlerle uyumluluk için ana vurgu takma adı.
  static const Color blurple = orange;

  static const Color online = Color(0xFF34C77B);
  static const Color danger = Color(0xFFE5484D);
  static const Color warning = Color(0xFFFFB36B);
  static const Color textPrimary = Color(0xFFFFF4EC);
  static const Color textMuted = Color(0xFFB9A8B2);
  static const Color border = Color(0x1AFFF4EC);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  BackgroundService.initForegroundTask();
  await BackgroundService.initWindowManager();
  runApp(const ChatLineApp());
}

class ChatLineApp extends StatelessWidget {
  const ChatLineApp({super.key});

  @override
  Widget build(BuildContext context) {
    final baseTheme = ThemeData.dark(useMaterial3: true);

    return MaterialApp(
      title: 'chatline',
      debugShowCheckedModeBanner: false,
      theme: baseTheme.copyWith(
        scaffoldBackgroundColor: ChatLineColors.bgDarkest,
        colorScheme: const ColorScheme.dark(
          primary: ChatLineColors.orange,
          secondary: ChatLineColors.orangeSoft,
          surface: ChatLineColors.surfaceCard,
          error: ChatLineColors.danger,
          onPrimary: ChatLineColors.onOrange,
          onSecondary: ChatLineColors.onOrange,
          onSurface: ChatLineColors.textPrimary,
          onError: Colors.white,
        ),
        cardColor: ChatLineColors.surfaceCard,
        dividerColor: ChatLineColors.border,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: ChatLineColors.bgDarkest,
          hintStyle: const TextStyle(color: ChatLineColors.textMuted),
          labelStyle: const TextStyle(color: ChatLineColors.textMuted),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: ChatLineColors.border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: ChatLineColors.border),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(
              color: ChatLineColors.orange,
              width: 1.6,
            ),
          ),
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: ChatLineColors.surfaceHover,
          contentTextStyle: const TextStyle(color: ChatLineColors.textPrimary),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(
              color: ChatLineColors.orange.withValues(alpha: 0.45),
            ),
          ),
        ),
      ),
      home: const JoinRoomScreen(),
    );
  }
}
