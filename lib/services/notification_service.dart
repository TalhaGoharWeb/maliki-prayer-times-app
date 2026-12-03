import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:malikiprayertimes/engine/coordinates.dart';
import 'package:malikiprayertimes/engine/high_latitude.dart';
import 'package:malikiprayertimes/engine/prayer_profile.dart';
import 'package:malikiprayertimes/engine/prayer_times.dart';
import 'package:malikiprayertimes/services/settings_service.dart';
import 'package:malikiprayertimes/services/timezone_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

/// Stable id base for pre-prayer reminder notifications. Ids are laid out
/// in per-day blocks (see [NotificationService.rescheduleAll]): the at-time
/// notification for day-offset `d` and prayer `p` uses id
/// `d * atTimeDayStride + p.index` (0–65), and its reminder uses
/// `reminderIdBase + d * reminderDayStride + p.index` (1000–1605). The
/// blocks stay clear of the sun–qibla reminder (950), the test
/// notification (999) and the qada reminder (2000).
const int reminderIdBase = 1000;

/// Action id for the "Close" button on an adhan notification. Tapping the
/// notification body itself must NOT dismiss it (see the ongoing flag in
/// [PluginNotificationScheduler.schedule]); only this action — or opening
/// the app, whose bootstrap reschedule cancels posted notifications —
/// clears it.
const String adhanDismissActionId = 'dismiss_adhan';

/// Days of prayer notifications kept armed ahead of time. Scheduling only
/// the single next occurrence per prayer (the pre-1.3.4 model) meant the
/// chain silently ended whenever the user did not open the app (or reboot)
/// on a given day; a week of armed alarms survives ordinary use.
const int scheduleDaysAhead = 7;

/// Per-day id stride for at-time prayer notifications.
const int atTimeDayStride = 10;

/// Per-day id stride inside the reminder block.
const int reminderDayStride = 100;

/// One scheduled notification, as recorded by [FakeNotificationScheduler].
@immutable
class ScheduledNotification {
  final int id;
  final String title;
  final String body;
  final DateTime scheduledUtc;
  final bool exact;

  /// Sound this notification was scheduled with. At-time prayer
  /// notifications carry the user's chosen sound (adhan or beep);
  /// reminders and other alerts use [NotificationSound.none] (the
  /// platform default sound).
  final NotificationSound sound;

  /// True when the notification is ongoing (tap does not dismiss it) and
  /// carries the Close action. Only adhan notifications are ongoing;
  /// beep alerts and reminders keep the ordinary tap-to-dismiss
  /// behaviour (a sub-second beep needs no Close button).
  final bool ongoing;

  /// Label of the Close action, when one is attached.
  final String? dismissLabel;

  const ScheduledNotification({
    required this.id,
    required this.title,
    required this.body,
    required this.scheduledUtc,
    required this.exact,
    this.sound = NotificationSound.none,
    this.ongoing = false,
    this.dismissLabel,
  });

  /// True when this notification was routed to the adhan-sound channel
  /// (at-time prayer notifications with the adhan chosen).
  bool get adhanSound => sound == NotificationSound.adhan;
}

/// Injectable seam between [NotificationService] and the platform
/// notification plugin. The real implementation wraps
/// `flutter_local_notifications`; [FakeNotificationScheduler] records calls
/// for tests so no real notification is ever scheduled in tests.
abstract class NotificationScheduler {
  /// Prepares the plugin (initialization settings, notification channel).
  /// The timezone database must be initialized before scheduling; the real
  /// implementation calls `tz.initializeTimeZones()` here.
  Future<void> initialize();

  /// True when the app may currently post notifications (prompted on first
  /// call where the platform requires it).
  Future<bool> areNotificationsEnabled();

  /// Asks the user for notification permission. Returns true when granted.
  Future<bool> requestPermissions();

  /// Android only: true when the app may schedule exact alarms. Always true
  /// on iOS. When false, notifications are scheduled inexact (they may
  /// arrive late) — the UI must say so honestly.
  Future<bool> canScheduleExactAlarms();

  /// Android only: opens the system screen where the user can grant exact
  /// alarms. No-op elsewhere.
  Future<void> openExactAlarmSettings();

  /// Schedules one notification at the UTC instant [scheduledUtc].
  /// [exact] selects an exact vs inexact Android schedule mode.
  /// [sound] selects the alert sound: [NotificationSound.adhan] plays
  /// the adhan recording, [NotificationSound.beep] the short beep, and
  /// [NotificationSound.none] (the default) the platform default sound
  /// (Android: a separate notification channel per sound, since the
  /// sound belongs to the channel on Android 8+). Adhan notifications
  /// are ongoing with a Close action ([dismissLabel]); beep and default
  /// notifications keep tap-to-dismiss.
  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required DateTime scheduledUtc,
    required bool exact,
    NotificationSound sound = NotificationSound.none,
    String? dismissLabel,
  });

  /// Cancels the notification with [id].
  Future<void> cancel(int id);

  /// Cancels every notification scheduled by this app.
  Future<void> cancelAll();

  /// How many notifications are currently armed with the platform. Shown
  /// in Settings as a delivery diagnostic: after a reschedule it should
  /// be in the dozens (a week of prayers); zero means scheduling itself
  /// is broken, while a healthy count with no delivery points at the
  /// phone's battery manager.
  Future<int> pendingCount();
}

/// Real [NotificationScheduler] backed by `flutter_local_notifications`.
class PluginNotificationScheduler implements NotificationScheduler {
  /// Raw resource name (`res/raw/<name>.mp3`) of the user-supplied Tunisian
  /// adhan recording played for at-time prayer notifications.
  static const adhanSoundResource = 'tunisi_adhan';

  /// iOS bundle file (≤30 s platform cap) of the trimmed adhan excerpt,
  /// wired into the Xcode project under `ios/Runner/adhan/`.
  static const iosAdhanSoundFile = 'tunisi_adhan_30s.mp3';

  /// Raw resource name (`res/raw/<name>.wav`) of the short beep offered
  /// as an alternative to the adhan. Synthesized for this app (two 880 Hz
  /// tones, 0.85 s total) — no third-party audio, no rights to clear.
  static const beepSoundResource = 'notification_beep';

  /// iOS bundle file of the same beep, wired into the Xcode project
  /// under `ios/Runner/adhan/` alongside the adhan excerpt.
  static const iosBeepSoundFile = 'notification_beep.wav';

  static const _adhanSound =
      RawResourceAndroidNotificationSound(adhanSoundResource);
  static const _beepSound =
      RawResourceAndroidNotificationSound(beepSoundResource);

  /// At-time prayer notifications: announced with the adhan. The sound
  /// is tagged as an alarm stream, not an ordinary notification sound:
  /// a 122-second adhan played as a plain notification sound is the
  /// first thing a newly arriving notification's sound replaces, so the
  /// adhan stops the moment anything else pings. Alarm usage is the
  /// strongest mitigation available inside the notification framework —
  /// it is NOT a guarantee (see the v1.3.6 note in schedule()): only a
  /// foreground-service audio player, which the plugin's scheduled
  /// notification cannot start, could promise uninterrupted playback.
  static const _channel = AndroidNotificationChannel(
    'prayer_times',
    'Prayer times',
    description: 'Prayer-time notifications, announced with the adhan.',
    importance: Importance.high,
    sound: _adhanSound,
    audioAttributesUsage: AudioAttributesUsage.alarm,
  );

  /// At-time prayer notifications when the user chose the beep: the
  /// short tone on ALARM audio attributes, like the adhan channel.
  /// It was notification attributes first (a sub-second beep follows
  /// the notification volume and is over before another notification
  /// could cut it) — but phone-verified 2026-12-03: on silent / Do
  /// Not Disturb phones the beep never sounds while the adhan plays,
  /// because notification-usage sounds are silenced and alarm-usage
  /// sounds are not. A prayer alert must be heard, so the beep takes
  /// the same alarm treatment as the adhan; its 0.85 s length is
  /// what keeps it unobtrusive, not the audio stream.
  static const _beepChannel = AndroidNotificationChannel(
    'prayer_times_beep',
    'Prayer times (beep)',
    description: 'Prayer-time notifications, announced with a short beep.',
    importance: Importance.high,
    sound: _beepSound,
    audioAttributesUsage: AudioAttributesUsage.alarm,
  );

  /// Pre-prayer reminders and other alerts: default notification sound.
  /// (On Android 8+ the sound belongs to the channel, so each sound
  /// needs its own channel.)
  static const _reminderChannel = AndroidNotificationChannel(
    'prayer_times_reminders',
    'Prayer reminders',
    description: 'Pre-prayer reminders and other alerts.',
    importance: Importance.high,
  );

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  /// Bumped whenever the channel configuration (ids, sounds) changes in a
  /// way existing installs must pick up. Channels are immutable once
  /// created, so an upgrade deletes and recreates them — but ONLY when
  /// this version moves. Deleting a channel on every app launch (the
  /// pre-1.3.5 behavior) was needless churn in the delivery path: it also
  /// cancels any notification currently posted to the channel.
  /// v3 (1.3.6): the adhan channel's sound moves to alarm audio
  /// attributes. Channels are immutable, so existing installs must run
  /// the delete-and-recreate pass once to pick this up.
  /// v4 (1.3.10): the beep channel moves to alarm audio attributes
  /// too — phone-verified 2026-12-03, adhan plays while the beep is
  /// silent on silent / Do Not Disturb phones, because the beep was
  /// on notification attributes. Same delete-and-recreate pass.
  static const channelSetupVersion = 4;
  static const _channelSetupKey = 'notif_channel_setup_v';

  /// Whether the stored channel-setup version predates
  /// [channelSetupVersion], i.e. the delete-and-recreate pass must run.
  static bool channelsNeedSetup(int storedVersion) =>
      storedVersion < channelSetupVersion;

  @override
  Future<void> initialize() async {
    // The tz database is owned by TimezoneService (bundled latest_10y);
    // this only ensures it is initialized before scheduling.
    TimezoneService.ensureInitialized();
    const settings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(),
    );
    await _plugin.initialize(
      settings: settings,
      // Defensive second path for the Close action: the plugin's native
      // ActionBroadcastReceiver already cancels the notification when
      // cancelNotification is true (even with the app closed), but when
      // the app is running the response also arrives here — cancel
      // explicitly so the action never leaves a stale ongoing alert.
      onDidReceiveNotificationResponse: (response) async {
        final id = response.id;
        if (response.actionId == adhanDismissActionId && id != null) {
          await _plugin.cancel(id: id);
        }
      },
    );
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return;
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getInt(_channelSetupKey) ?? 0;
    if (channelsNeedSetup(stored)) {
      // Channels are immutable once created: delete first so an upgrade
      // from an earlier app version picks up the adhan sound (no-op on
      // fresh installs).
      await android.deleteNotificationChannel(channelId: _channel.id);
      await android.deleteNotificationChannel(channelId: _beepChannel.id);
      await android.deleteNotificationChannel(
          channelId: _reminderChannel.id);
      await prefs.setInt(_channelSetupKey, channelSetupVersion);
    }
    // Creating an existing channel is a no-op (and never resets the
    // user's channel settings), so this simply guarantees existence.
    // The beep channel is new in 1.3.8: no channelSetupVersion bump is
    // needed for it, since creating a channel that does not exist yet
    // is exactly what this pass does on every launch.
    await android.createNotificationChannel(_channel);
    await android.createNotificationChannel(_beepChannel);
    await android.createNotificationChannel(_reminderChannel);
  }

  @override
  Future<bool> areNotificationsEnabled() async {
    if (Platform.isAndroid) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                  AndroidFlutterLocalNotificationsPlugin>()
              ?.areNotificationsEnabled() ??
          true;
    }
    // iOS offers no non-prompting status check; treat a previous grant as
    // the state and let requestPermissions() establish it.
    return true;
  }

  @override
  Future<bool> requestPermissions() async {
    if (Platform.isAndroid) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                  AndroidFlutterLocalNotificationsPlugin>()
              ?.requestNotificationsPermission() ??
          true;
    }
    if (Platform.isIOS) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                  IOSFlutterLocalNotificationsPlugin>()
              ?.requestPermissions(alert: true, badge: true, sound: true) ??
          false;
    }
    return true;
  }

  @override
  Future<bool> canScheduleExactAlarms() async {
    if (!Platform.isAndroid) return true;
    return await _plugin
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.canScheduleExactNotifications() ??
        false;
  }

  @override
  Future<void> openExactAlarmSettings() async {
    if (!Platform.isAndroid) return;
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.requestExactAlarmsPermission();
  }

  @override
  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required DateTime scheduledUtc,
    required bool exact,
    NotificationSound sound = NotificationSound.none,
    String? dismissLabel,
  }) async {
    final when = tz.TZDateTime.from(scheduledUtc.toUtc(), tz.UTC);
    final isAdhan = sound == NotificationSound.adhan;
    final isBeep = sound == NotificationSound.beep;
    final channel = isAdhan
        ? _channel
        : isBeep
            ? _beepChannel
            : _reminderChannel;
    await _plugin.zonedSchedule(
      id: id,
      scheduledDate: when,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channel.id,
          channel.name,
          channelDescription: channel.description,
          importance: Importance.high,
          priority: Priority.high,
          sound: isAdhan
              ? _adhanSound
              : isBeep
                  ? _beepSound
                  : null,
          // Pre-1.3.6 the defaults applied here (autoCancel true,
          // ongoing false, no actions): touching the notification
          // dismissed it, and there was no way to stop it on purpose.
          // An adhan notification is now ongoing — a tap opens the app
          // but leaves the alert in the shade — and carries an explicit
          // Close action, which is the only in-shade way to clear it
          // (opening the app also clears it via the bootstrap
          // reschedule's cancelAll). A beep alert, reminders and sunrise
          // keep the ordinary behaviour: a short ping needs no Close
          // button.
          autoCancel: !isAdhan,
          ongoing: isAdhan,
          category: isAdhan ? AndroidNotificationCategory.alarm : null,
          // Beep takes the alarm stream too (v4): on Android 8+ the
          // channel owns the sound, but pre-O devices honour this
          // per-notification usage — and it must match the channel.
          audioAttributesUsage: isAdhan || isBeep
              ? AudioAttributesUsage.alarm
              : AudioAttributesUsage.notification,
          actions: isAdhan
              ? <AndroidNotificationAction>[
                  AndroidNotificationAction(
                    adhanDismissActionId,
                    dismissLabel ?? 'Close',
                    cancelNotification: true,
                    showsUserInterface: false,
                  ),
                ]
              : null,
        ),
        iOS: DarwinNotificationDetails(
          sound: isAdhan
              ? iosAdhanSoundFile
              : isBeep
                  ? iosBeepSoundFile
                  : null,
        ),
      ),
      androidScheduleMode: exact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      title: title,
      body: body,
    );
  }

  @override
  Future<void> cancel(int id) => _plugin.cancel(id: id);

  @override
  Future<void> cancelAll() => _plugin.cancelAll();

  @override
  Future<int> pendingCount() async =>
      (await _plugin.pendingNotificationRequests()).length;
}

/// Test double for [NotificationScheduler]: records every schedule/cancel
/// call and never touches the platform. Permission and exact-alarm answers
/// are controllable fields.
class FakeNotificationScheduler implements NotificationScheduler {
  final List<ScheduledNotification> scheduled = [];
  final List<int> cancelledIds = [];
  int cancelAllCount = 0;
  int initializeCount = 0;
  int openExactAlarmSettingsCount = 0;

  bool notificationsEnabledResult = true;
  bool permissionResult = true;
  bool exactAlarmsResult = true;

  @override
  Future<void> initialize() async {
    initializeCount++;
  }

  @override
  Future<bool> areNotificationsEnabled() async => notificationsEnabledResult;

  @override
  Future<bool> requestPermissions() async => permissionResult;

  @override
  Future<bool> canScheduleExactAlarms() async => exactAlarmsResult;

  @override
  Future<void> openExactAlarmSettings() async {
    openExactAlarmSettingsCount++;
  }

  @override
  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required DateTime scheduledUtc,
    required bool exact,
    NotificationSound sound = NotificationSound.none,
    String? dismissLabel,
  }) async {
    final isAdhan = sound == NotificationSound.adhan;
    scheduled.add(ScheduledNotification(
      id: id,
      title: title,
      body: body,
      scheduledUtc: scheduledUtc.toUtc(),
      exact: exact,
      sound: sound,
      ongoing: isAdhan,
      dismissLabel: isAdhan ? dismissLabel : null,
    ));
  }

  @override
  Future<void> cancel(int id) async {
    cancelledIds.add(id);
  }

  @override
  Future<void> cancelAll() async {
    cancelAllCount++;
    scheduled.clear();
  }

  @override
  Future<int> pendingCount() async => scheduled.length;
}

/// Localized strings for prayer notifications. The coordinator builds these
/// from the app localizations (which need a [BuildContext]) and hands them
/// to [NotificationService].
@immutable
class NotificationTexts {
  final String Function(Prayer prayer) titleFor;
  final String Function(Prayer prayer) bodyFor;
  final String Function(Prayer prayer, int minutesBefore) reminderTitleFor;
  final String Function(Prayer prayer, int minutesBefore) reminderBodyFor;

  /// Label of the Close action on adhan notifications. Default 'Close'
  /// keeps every existing constructor (tests, boot path) working; the
  /// UI paths pass the localized label.
  final String dismissActionLabel;

  const NotificationTexts({
    required this.titleFor,
    required this.bodyFor,
    required this.reminderTitleFor,
    required this.reminderBodyFor,
    this.dismissActionLabel = 'Close',
  });

  /// Plain English fallback, used only when no localizations are available
  /// (e.g. a timezone-change reschedule fired before the UI builds).
  factory NotificationTexts.fallback() => NotificationTexts(
        titleFor: (p) => '${_englishName(p)} time',
        bodyFor: (p) => 'It is now time for ${_englishName(p)}.',
        reminderTitleFor: (p, m) => '${_englishName(p)} in $m minutes',
        reminderBodyFor: (p, m) =>
            '${_englishName(p)} begins in $m minutes.',
      );

  static String _englishName(Prayer p) => switch (p) {
        Prayer.fajr => 'Fajr',
        Prayer.sunrise => 'Sunrise',
        Prayer.dhuhr => 'Dhuhr',
        Prayer.asr => 'Asr',
        Prayer.maghrib => 'Maghrib',
        Prayer.isha => 'Isha',
      };
}

/// Derives the UTC offset for a local civil [date] from the device
/// timezone. Used as the default [NotificationService.rescheduleAll]
/// per-date offset so a DST transition between today and tomorrow schedules
/// each day in its own frame instead of pinning every date to today's
/// offset.
Duration _deviceOffsetForDate(DateTime date) =>
    DateTime(date.year, date.month, date.day).timeZoneOffset;

/// What the last [NotificationService.rescheduleAll] actually did,
/// persisted so Settings can show it — and so a single screenshot proves
/// it: when it ran, how many notifications ended up armed with the
/// platform, whether exact alarms were used, and the next at-time prayer
/// alert. This exists because the delivery failures of Oct 2026 were
/// invisible from inside the app: scheduling either worked or vanished
/// silently, and support had nothing concrete to look at.
@immutable
class ScheduleReport {
  /// When the scheduling pass completed.
  final DateTime scheduledAtUtc;

  /// Notifications armed with the platform afterwards (read back via
  /// [NotificationScheduler.pendingCount], not just intended).
  final int armedCount;

  /// Whether exact alarms were available and used for the pass.
  final bool exact;

  /// The next at-time prayer alert armed by the pass, if any.
  final Prayer? nextPrayer;
  final DateTime? nextFireUtc;

  const ScheduleReport({
    required this.scheduledAtUtc,
    required this.armedCount,
    required this.exact,
    this.nextPrayer,
    this.nextFireUtc,
  });
}

/// Schedules prayer-time notifications from the calculation engine.
///
/// ## Scheduling model
/// [rescheduleAll] cancels everything, then arms a week of notifications:
/// for each of the next [scheduleDaysAhead] civil days, each enabled
/// prayer's at-time notification (id = day-offset block + [Prayer.index])
/// and, when a reminder offset is set, its pre-prayer reminder (id =
/// [reminderIdBase] + day-offset block + [Prayer.index]). Times come from
/// the same [SettingsService.adjustedTime] logic the UI shows, minus the
/// reminder offset. Times already past are skipped so nothing fires
/// immediately. Arming a week ahead means delivery no longer depends on
/// the user opening the app every day.
///
/// The app is expected to call [rescheduleAll] whenever it starts and
/// whenever the location, profile, adjustments, toggles, or reminder offset
/// change — scheduled notifications do not refresh themselves.
///
/// ## Timezone changes
/// The last known [DateTime.now().timeZoneName] is persisted. On [init], if
/// it differs, the stored location/profile are rescheduled with the new
/// system offset. Delivery itself is best-effort: Android Doze and aggressive
/// battery optimization can delay or drop notifications, and iOS background
/// limits apply — the settings UI says this plainly.
class NotificationService {
  final NotificationScheduler _scheduler;

  static const _lastTimeZoneKey = 'notifications_last_tz_name';
  static const _lastLatKey = 'notifications_last_lat';
  static const _lastLonKey = 'notifications_last_lon';
  static const _lastProfileKey = 'notifications_last_profile_id';
  static const _lastOffsetMinutesKey = 'notifications_last_offset_minutes';
  static const _reportAtKey = 'notif_report_at';
  static const _reportArmedKey = 'notif_report_armed';
  static const _reportExactKey = 'notif_report_exact';
  static const _reportNextPrayerKey = 'notif_report_next_prayer';
  static const _reportNextUtcKey = 'notif_report_next_utc';
  static const _reportErrorKey = 'notif_report_error';
  static const _reportErrorAtKey = 'notif_report_error_at';

  NotificationService({required this._scheduler});

  /// Initializes the plugin, the timezone database, and the notification
  /// channel, then reschedules if the device timezone changed since the last
  /// run. [texts] localizes the notifications scheduled by the
  /// timezone-change path.
  Future<void> init({required NotificationTexts texts}) async {
    await _scheduler.initialize();
    await _syncTimeZone(texts: texts);
  }

  /// True when the app may currently post notifications.
  Future<bool> areNotificationsEnabled() =>
      _scheduler.areNotificationsEnabled();

  /// Asks the user for notification permission. Returns true when granted.
  Future<bool> requestPermissions() => _scheduler.requestPermissions();

  /// Whether the first-launch permission rationale (v2) has been shown.
  /// v1 fired the system dialog directly from initState, which users could
  /// miss or dismiss without noticing; v2 shows an in-app rationale first
  /// and the flag key is bumped so it is offered again.
  static const _permissionRationaleKey = 'notif_permission_asked_v2';

  Future<bool> permissionRationaleShown() async =>
      (await SharedPreferences.getInstance())
          .getBool(_permissionRationaleKey) ??
      false;

  /// Records that the v2 permission rationale was shown (whether the user
  /// proceeded to the system prompt or not), so it is offered exactly once.
  Future<void> markPermissionRationaleShown() async =>
      (await SharedPreferences.getInstance())
          .setBool(_permissionRationaleKey, true);

  /// Android: whether exact alarms are allowed. When false, notifications are
  /// scheduled inexact and may arrive late.
  Future<bool> canScheduleExactAlarms() =>
      _scheduler.canScheduleExactAlarms();

  /// Android: opens the system exact-alarm settings. No-op elsewhere.
  Future<void> openExactAlarmSettings() =>
      _scheduler.openExactAlarmSettings();

  /// Cancels every notification scheduled by this app.
  Future<void> cancelAll() => _scheduler.cancelAll();

  /// How many notifications are currently armed with the platform (the
  /// Settings delivery diagnostic; see [NotificationScheduler.pendingCount]).
  Future<int> pendingScheduledCount() => _scheduler.pendingCount();

  /// One-time notification id reserved for the Qibla sun-alignment reminder.
  /// Kept clear of the at-time prayer blocks (0–65) and the reminder
  /// blocks (1000–1605).
  static const int sunReminderId = 950;
  static const _sunReminderUtcKey = 'sun_reminder_utc';
  static const _sunReminderTitleKey = 'sun_reminder_title';
  static const _sunReminderBodyKey = 'sun_reminder_body';

  /// Schedules a one-time reminder for the sun–qibla alignment moment.
  /// Persisted so [rescheduleAll] (which cancels everything first) restores
  /// it while its fire time is still in the future.
  Future<void> scheduleSunReminder({
    required DateTime scheduledUtc,
    required String title,
    required String body,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _sunReminderUtcKey, scheduledUtc.toIso8601String());
    await prefs.setString(_sunReminderTitleKey, title);
    await prefs.setString(_sunReminderBodyKey, body);
    final exact = await _scheduler.canScheduleExactAlarms();
    await _scheduler.schedule(
      id: sunReminderId,
      title: title,
      body: body,
      scheduledUtc: scheduledUtc,
      exact: exact,
    );
  }

  /// One-time test notification id. Kept clear of the at-time prayer
  /// blocks (0–65), the reminder blocks (1000–1605), the sun–qibla
  /// reminder ([sunReminderId]) and the qada reminder (2000).
  static const int testNotificationId = 999;

  /// Schedules a one-shot test notification in the future that plays the
  /// user's chosen alert sound ([sound], adhan by default), so the user
  /// can verify notifications and the chosen audio end to end without
  /// waiting for a prayer time. The default [delay] is ~5 s (foreground
  /// check); the Settings locked-phone probe passes a longer delay so
  /// the test exercises the same background delivery path as a real
  /// prayer alert (app closed, screen off).
  Future<void> sendTestNotification({
    required String title,
    required String body,
    DateTime? now,
    Duration delay = const Duration(seconds: 5),
    NotificationSound sound = NotificationSound.adhan,
    String? dismissLabel,
  }) async {
    final exact = await _scheduler.canScheduleExactAlarms();
    await _scheduler.schedule(
      id: testNotificationId,
      title: title,
      body: body,
      scheduledUtc: (now ?? DateTime.now()).toUtc().add(delay),
      exact: exact,
      sound: sound,
      dismissLabel: dismissLabel,
    );
  }

  /// Cancels the sun-alignment reminder and clears the persisted record.
  Future<void> cancelSunReminder() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_sunReminderUtcKey);
    await prefs.remove(_sunReminderTitleKey);
    await prefs.remove(_sunReminderBodyKey);
    await _scheduler.cancel(sunReminderId);
  }

  /// Recomputes and reschedules notifications from the engine, using the same
  /// adjusted times the UI shows. A week of occurrences is armed
  /// ([scheduleDaysAhead] days) with per-day id blocks, so delivery does not
  /// depend on the app being opened daily. A reminder whose fire time
  /// already passed is skipped while its at-time notification is still
  /// scheduled.
  ///
  /// [now] is the current instant (UTC or local); it defaults to
  /// [DateTime.now] and exists so tests can use a fixed clock.
  ///
  /// [timeZoneOffsetForDate] derives the UTC offset for each target civil
  /// date. It defaults to the device timezone's offset for that date (so a
  /// DST transition between today and tomorrow is honored per date); tests
  /// inject a fake zone here. [timeZoneOffset] still frames "today" and is
  /// what gets persisted under the last-offset key.
  ///
  /// [elevationMeters] applies the horizon dip correction to sunrise/sunset
  /// (same as the UI path) so scheduled notifications match the timetable.
  Future<void> rescheduleAll({
    required Coordinates coords,
    required PrayerProfile profile,
    required SettingsService settings,
    required Duration timeZoneOffset,
    required NotificationTexts texts,
    Duration Function(DateTime date)? timeZoneOffsetForDate,
    double elevationMeters = 0.0,
    DateTime? now,
  }) async {
    await _scheduler.cancelAll();

    final nowUtc = (now ?? DateTime.now()).toUtc();
    final nowWall = nowUtc.add(timeZoneOffset);
    final todayWall =
        DateTime.utc(nowWall.year, nowWall.month, nowWall.day);
    final reminderMinutes = settings.reminderOffsetMinutes;
    final exact = await _scheduler.canScheduleExactAlarms();
    final offsetForDate = timeZoneOffsetForDate ?? _deviceOffsetForDate;

    DateTime? prayerUtcFor(Prayer prayer, DateTime date) {
      // Each target date is computed in its own offset frame, so a DST
      // transition overnight does not pin tomorrow to today's offset.
      final offset = offsetForDate(date);
      final result = calculatePrayerTimes(
        coordinates: coords,
        date: date,
        timeZoneOffset: offset,
        profile: profile,
        elevationMeters: elevationMeters,
        fallback: settings.highLatitudeFallback,
      );
      // A no-solution day (polar day/night) has nothing to schedule: a
      // calculation failure never produces a plausible-but-unsupported
      // time, so the notification is skipped, not guessed.
      if (result is! PrayerTimesComputed) return null;
      // `adjustedTime` returns a UTC-kind DateTime whose fields are
      // wall-clock values; subtract the date's own offset to recover the
      // true instant.
      return settings.adjustedTime(prayer, result.times.timeFor(prayer)).subtract(
            offset,
          );
    }

    final prefs = await SharedPreferences.getInstance();
    // A persisted sun–qibla alignment reminder: cancelAll() wiped its
    // schedule above, so restore it while its fire time is still ahead.
    final sunUtc =
        DateTime.tryParse(prefs.getString(_sunReminderUtcKey) ?? '');
    final sunTitle = prefs.getString(_sunReminderTitleKey);
    final sunBody = prefs.getString(_sunReminderBodyKey);
    final bool restoreSun = sunUtc != null &&
        sunUtc.isAfter(nowUtc) &&
        sunTitle != null &&
        sunBody != null;
    if (!restoreSun && sunUtc != null) {
      await prefs.remove(_sunReminderUtcKey);
      await prefs.remove(_sunReminderTitleKey);
      await prefs.remove(_sunReminderBodyKey);
    }
    // Arm a full week ahead: every enabled prayer's occurrence on each of
    // the next [scheduleDaysAhead] civil days whose fire time is still in
    // the future. (Pre-1.3.4 only the single next occurrence per prayer
    // was armed, so a day without an app launch or reboot silently ended
    // the chain.) Ids are per-day blocks: at-time
    // `dayOffset * atTimeDayStride + prayer.index`, reminder
    // `reminderIdBase + dayOffset * reminderDayStride + prayer.index`.
    DateTime? nextFireUtc;
    Prayer? nextPrayer;
    for (var dayOffset = 0; dayOffset < scheduleDaysAhead; dayOffset++) {
      final date = todayWall.add(Duration(days: dayOffset));
      for (final prayer in Prayer.values) {
        if (!(settings.notificationToggles[prayer] ?? false)) continue;
        final fireUtc = prayerUtcFor(prayer, date);
        if (fireUtc == null || !fireUtc.isAfter(nowUtc)) continue;
        if (nextFireUtc == null || fireUtc.isBefore(nextFireUtc)) {
          nextFireUtc = fireUtc;
          nextPrayer = prayer;
        }
        // The chosen sound announces the five prayers; sunrise is not a
        // salat, so its notification keeps the default sound.
        await _scheduler.schedule(
          id: dayOffset * atTimeDayStride + prayer.index,
          title: texts.titleFor(prayer),
          body: texts.bodyFor(prayer),
          scheduledUtc: fireUtc,
          exact: exact,
          sound: prayer == Prayer.sunrise
              ? NotificationSound.none
              : settings.notificationSound,
          dismissLabel: texts.dismissActionLabel,
        );
        if (reminderMinutes > 0) {
          final reminderUtc =
              fireUtc.subtract(Duration(minutes: reminderMinutes));
          if (reminderUtc.isAfter(nowUtc)) {
            await _scheduler.schedule(
              id: reminderIdBase +
                  dayOffset * reminderDayStride +
                  prayer.index,
              title: texts.reminderTitleFor(prayer, reminderMinutes),
              body: texts.reminderBodyFor(prayer, reminderMinutes),
              scheduledUtc: reminderUtc,
              exact: exact,
            );
          }
        }
      }
    }

    await prefs.setDouble(_lastLatKey, coords.latitude);
    await prefs.setDouble(_lastLonKey, coords.longitude);
    await prefs.setString(_lastProfileKey, profile.id);
    await prefs.setInt(_lastOffsetMinutesKey, timeZoneOffset.inMinutes);
    await prefs.setString(_lastTimeZoneKey, DateTime.now().timeZoneName);
    if (sunUtc != null &&
        sunUtc.isAfter(nowUtc) &&
        sunTitle != null &&
        sunBody != null) {
      // The null checks above promote these final locals to non-null.
      await _scheduler.schedule(
        id: sunReminderId,
        title: sunTitle,
        body: sunBody,
        scheduledUtc: sunUtc,
        exact: exact,
      );
    }

    // Persist the delivery report AFTER everything is armed, reading the
    // armed count back from the platform rather than trusting intent —
    // Settings shows this verbatim, so what the user sees is what the
    // phone actually holds. A successful pass clears any recorded error.
    final armed = await _scheduler.pendingCount();
    await prefs.setString(
        _reportAtKey, DateTime.now().toUtc().toIso8601String());
    await prefs.setInt(_reportArmedKey, armed);
    await prefs.setBool(_reportExactKey, exact);
    if (nextPrayer != null && nextFireUtc != null) {
      await prefs.setString(_reportNextPrayerKey, nextPrayer.name);
      await prefs.setString(
          _reportNextUtcKey, nextFireUtc.toIso8601String());
    } else {
      await prefs.remove(_reportNextPrayerKey);
      await prefs.remove(_reportNextUtcKey);
    }
    await prefs.remove(_reportErrorKey);
    await prefs.remove(_reportErrorAtKey);
  }

  /// The persisted report of the last successful [rescheduleAll], or null
  /// when no pass has completed on this install.
  Future<ScheduleReport?> lastScheduleReport() async {
    final prefs = await SharedPreferences.getInstance();
    final at = DateTime.tryParse(prefs.getString(_reportAtKey) ?? '');
    if (at == null) return null;
    final nextName = prefs.getString(_reportNextPrayerKey);
    Prayer? nextPrayer;
    for (final p in Prayer.values) {
      if (p.name == nextName) nextPrayer = p;
    }
    return ScheduleReport(
      scheduledAtUtc: at,
      armedCount: prefs.getInt(_reportArmedKey) ?? 0,
      exact: prefs.getBool(_reportExactKey) ?? false,
      nextPrayer: nextPrayer,
      nextFireUtc: DateTime.tryParse(prefs.getString(_reportNextUtcKey) ?? ''),
    );
  }

  /// The last scheduling failure recorded via [recordScheduleError], with
  /// when it happened — or null when the last pass succeeded (a success
  /// clears it) or nothing has been recorded.
  Future<({String error, DateTime atUtc})?> lastScheduleError() async {
    final prefs = await SharedPreferences.getInstance();
    final error = prefs.getString(_reportErrorKey);
    final at = DateTime.tryParse(prefs.getString(_reportErrorAtKey) ?? '');
    if (error == null || at == null) return null;
    return (error: error, atUtc: at);
  }

  /// Records a scheduling failure so Settings can show it instead of the
  /// failure vanishing into an unhandled async error. Callers that drive
  /// [rescheduleAll] (app bootstrap, settings screen, boot path) catch
  /// and record; the next successful pass clears the record.
  Future<void> recordScheduleError(Object error) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_reportErrorKey, error.toString());
    await prefs.setString(
        _reportErrorAtKey, DateTime.now().toUtc().toIso8601String());
  }

  /// Compares the persisted timezone name with the current one and, when it
  /// changed, reschedules with the new system offset using the stored
  /// location and profile. Exposed for tests with injectable values.
  @visibleForTesting
  Future<void> syncTimeZoneForTest({
    required String currentName,
    required Duration currentOffset,
    required NotificationTexts texts,
  }) =>
      _syncTimeZone(
        texts: texts,
        testName: currentName,
        testOffset: currentOffset,
      );

  Future<void> _syncTimeZone({
    required NotificationTexts texts,
    String? testName,
    Duration? testOffset,
  }) async {
    final currentName = testName ?? DateTime.now().timeZoneName;
    final currentOffset = testOffset ?? DateTime.now().timeZoneOffset;
    final prefs = await SharedPreferences.getInstance();
    final lastName = prefs.getString(_lastTimeZoneKey);
    await prefs.setString(_lastTimeZoneKey, currentName);
    if (lastName == null || lastName == currentName) return;

    final lat = prefs.getDouble(_lastLatKey);
    final lon = prefs.getDouble(_lastLonKey);
    final profileId = prefs.getString(_lastProfileKey);
    if (lat == null || lon == null || profileId == null) return;
    final profile = PrayerProfiles.all.firstWhere(
      (p) => p.id == profileId,
      orElse: () => PrayerProfiles.defaultProfile,
    );
    final settings = await SettingsService.load();
    await rescheduleAll(
      coords: Coordinates(lat, lon),
      profile: profile,
      settings: settings,
      timeZoneOffset: currentOffset,
      texts: texts,
    );
    // rescheduleAll persists DateTime.now().timeZoneName; restore the
    // authoritative value for this sync (identical in production, where the
    // test overrides are absent).
    await prefs.setString(_lastTimeZoneKey, currentName);
  }
}
