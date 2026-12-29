import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// Top-level entry point required by `flutter_foreground_task` when running a
/// persistent Android Foreground Service (`dataSync`).
@pragma('vm:entry-point')
void khmerDubForegroundCallback() {
  FlutterForegroundTask.setTaskHandler(_KhmerDubForegroundTaskHandler());
}

class _KhmerDubForegroundTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationPressed() {
    FlutterForegroundTask.launchApp();
  }
}

/// Manages Android Foreground Service (`dataSync`) + CPU/Screen Wakelock so
/// Transcribe, Gemini Translate, Parallel Edge TTS, and FFmpeg Export keep
/// running safely when the user switches apps, presses Home, or locks screen.
class BackgroundTaskService {
  bool _initialized = false;
  int _activeJobs = 0;
  DateTime _lastNotificationUpdate = DateTime.fromMillisecondsSinceEpoch(0);

  bool get isSupportedPlatform => !kIsWeb && Platform.isAndroid;

  Future<void> initialize() async {
    if (_initialized || !isSupportedPlatform) return;
    try {
      FlutterForegroundTask.initCommunicationPort();
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'khmerdub_ai_processing',
          channelName: 'KhmerDub AI Background Processing',
          channelDescription:
              'បង្ហាញដំណើរការបកប្រែ បង្កើតសំឡេង និង Export វីដេអូក្នុងផ្ទៃខាងក្រោយ',
          channelImportance: NotificationChannelImportance.LOW,
          priority: NotificationPriority.LOW,
          onlyAlertOnce: true,
          showWhen: true,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: false,
          playSound: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          autoRunOnBoot: false,
          autoRunOnMyPackageReplaced: false,
          allowWakeLock: true,
          allowWifiLock: true,
          allowAutoRestart: false,
        ),
      );
      _initialized = true;
    } catch (_) {
      // Safe fallback in test / non-Android environments.
    }
  }

  /// Starts the persistent notification + wake lock for a long-running job.
  Future<void> beginJob({
    required String title,
    required String text,
  }) async {
    _activeJobs++;
    if (!isSupportedPlatform) return;

    try {
      await initialize();
      await WakelockPlus.enable();

      final perm = await FlutterForegroundTask.checkNotificationPermission();
      if (perm != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }

      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: title,
          notificationText: text,
        );
      } else {
        await FlutterForegroundTask.startService(
          serviceId: 9012,
          serviceTypes: const [ForegroundServiceTypes.dataSync],
          notificationTitle: title,
          notificationText: text,
          callback: khmerDubForegroundCallback,
        );
      }
      _lastNotificationUpdate = DateTime.now();
    } catch (_) {
      // Never abort media/AI jobs if notification permission was denied.
    }
  }

  /// Throttled update of the persistent status bar notification.
  Future<void> updateJob({
    required String title,
    required String text,
    bool force = false,
  }) async {
    if (!isSupportedPlatform || _activeJobs <= 0) return;
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastNotificationUpdate) <
            const Duration(milliseconds: 600)) {
      return;
    }
    _lastNotificationUpdate = now;

    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: title,
          notificationText: text,
        );
      }
    } catch (_) {}
  }

  /// Stops the foreground service and releases wakelock once all jobs finish.
  Future<void> endJob() async {
    if (_activeJobs > 0) _activeJobs--;
    if (_activeJobs > 0 || !isSupportedPlatform) return;

    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (_) {}

    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }
}
