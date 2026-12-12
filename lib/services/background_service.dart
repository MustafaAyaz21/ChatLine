import 'dart:io' show Platform;

import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

/// Platform bazlı arka plan (Android) ve pencere yönetimi (Windows) yardımcıları.
class BackgroundService {
  BackgroundService._();

  /// Windows masaüstü pencere boyutlarını ve başlığını ayarlar.
  static Future<void> initWindowManager() async {
    if (!Platform.isWindows) return;

    await windowManager.ensureInitialized();

    const options = WindowOptions(
      size: Size(1100, 720),
      minimumSize: Size(420, 640),
      center: true,
      title: 'ChatLine',
      backgroundColor: Color(0xFF1E1F22),
    );

    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }

  /// Android Foreground Service bildirim kanalını hazırlar.
  static void initForegroundTask() {
    if (!Platform.isAndroid) return;

    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'chatline_call_channel',
        channelName: 'ChatLine Aktif Oda',
        channelDescription:
            'Arka planda ve ekran kilitliyken ses bağlantısını açık tutar.',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  /// Android'de odaya girildiğinde ön plan servisini başlatır.
  static Future<void> startCallService(String roomCode) async {
    if (!Platform.isAndroid) return;

    try {
      final perm = await FlutterForegroundTask.checkNotificationPermission();
      if (perm != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }

      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: 'ChatLine · Oda $roomCode',
          notificationText: 'Sesli bağlantı aktif',
        );
        return;
      }

      await FlutterForegroundTask.startService(
        notificationTitle: 'ChatLine · Oda $roomCode',
        notificationText: 'Sesli bağlantı aktif',
      );
    } catch (_) {
      // Bildirim izni reddedilirse oda bağlantısı normal şekilde devam eder.
    }
  }

  /// Odadan çıkıldığında ön plan servisini durdurur.
  static Future<void> stopCallService() async {
    if (!Platform.isAndroid) return;

    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (_) {}
  }
}
