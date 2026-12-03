import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:malikiprayertimes/engine/coordinates.dart';
import 'package:malikiprayertimes/engine/high_latitude.dart';
import 'package:malikiprayertimes/engine/prayer_profile.dart';
import 'package:malikiprayertimes/engine/prayer_times.dart';
import 'package:malikiprayertimes/services/notification_service.dart';
import 'package:malikiprayertimes/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Nouakchott, Mauritania — UTC+0, so wall-clock fields equal UTC instants.
const _nouakchott = Coordinates(18.0858, -15.9785);
const _offset = Duration.zero;

NotificationTexts _texts() => NotificationTexts(
      titleFor: (p) => 'title-${p.name}',
      bodyFor: (p) => 'body-${p.name}',
      reminderTitleFor: (p, m) => 'rem-title-${p.name}-$m',
      reminderBodyFor: (p, m) => 'rem-body-${p.name}-$m',
      dismissActionLabel: 'Close',
    );

/// Expected fire instants (UTC) per notification id, computed straight from
/// the engine through [SettingsService.adjustedTime]: every enabled
/// prayer's occurrence on each of the next [scheduleDaysAhead] civil days
/// whose fire time is still in the future, in per-day id blocks — the
/// contract [NotificationService.rescheduleAll] must honor.
Map<int, DateTime> _expected({
  required SettingsService settings,
  required DateTime nowUtc,
}) {
  final result = <int, DateTime>{};
  final nowWall = nowUtc.add(_offset);
  final todayWall = DateTime.utc(nowWall.year, nowWall.month, nowWall.day);
  final reminder = settings.reminderOffsetMinutes;

  DateTime prayerUtcFor(Prayer p, DateTime date) {
    final times = (calculatePrayerTimes(
      coordinates: _nouakchott,
      date: date,
      timeZoneOffset: _offset,
      profile: PrayerProfiles.defaultProfile,
    ) as PrayerTimesComputed)
        .times;
    return settings.adjustedTime(p, times.timeFor(p)).subtract(_offset);
  }

  for (var d = 0; d < scheduleDaysAhead; d++) {
    final date = todayWall.add(Duration(days: d));
    for (final p in Prayer.values) {
      if (!(settings.notificationToggles[p] ?? false)) continue;
      final fireUtc = prayerUtcFor(p, date);
      if (!fireUtc.isAfter(nowUtc)) continue;
      result[d * atTimeDayStride + p.index] = fireUtc;
      if (reminder > 0) {
        final reminderUtc = fireUtc.subtract(Duration(minutes: reminder));
        if (reminderUtc.isAfter(nowUtc)) {
          result[reminderIdBase + d * reminderDayStride + p.index] =
              reminderUtc;
        }
      }
    }
  }
  return result;
}

void main() {
  group('NotificationService with FakeNotificationScheduler', () {
    test('reschedule computes correct times vs the engine', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      final now = DateTime.utc(2026, 10, 15, 10, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      expect(fake.cancelAllCount, 1);
      final expected = _expected(settings: settings, nowUtc: now);
      expect(expected, isNotEmpty);
      expect(fake.scheduled.map((s) => s.id).toSet(),
          expected.keys.toSet());
      for (final s in fake.scheduled) {
        expect(s.scheduledUtc, expected[s.id], reason: 'id ${s.id}');
        final prayer = Prayer.values[s.id % atTimeDayStride];
        expect(s.title, 'title-${prayer.name}');
        expect(s.body, 'body-${prayer.name}');
        expect(s.exact, isTrue);
      }
    });

    test('a full week of occurrences is armed with unique ids', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      // 00:30 UTC: every prayer today is still ahead, so all
      // scheduleDaysAhead × 6 occurrences must be armed.
      final now = DateTime.utc(2026, 10, 15, 0, 30);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      expect(fake.scheduled.length, scheduleDaysAhead * Prayer.values.length);
      final ids = fake.scheduled.map((s) => s.id).toSet();
      expect(ids.length, fake.scheduled.length, reason: 'ids are unique');
      for (final s in fake.scheduled) {
        expect(s.scheduledUtc.isAfter(now), isTrue);
      }
      expect(await service.pendingScheduledCount(), fake.scheduled.length);
    });

    test('each scheduled date uses its own UTC offset across a DST change',
        () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      // Fake zone: 2026-10-24 runs at UTC+2, clocks fall back to UTC+1
      // overnight into 2026-10-25.
      final queriedDays = <int>{};
      Duration offsetFor(DateTime date) {
        queriedDays.add(date.day);
        return date.day == 25
            ? const Duration(hours: 1)
            : const Duration(hours: 2);
      }

      // 12:00 UTC on Oct 24 = 14:00 wall in the +2 frame: Isha is still
      // upcoming today (+2) while Fajr has rolled to tomorrow (+1).
      final now = DateTime.utc(2026, 10, 24, 12, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: const Duration(hours: 2),
        timeZoneOffsetForDate: offsetFor,
        texts: _texts(),
        now: now,
      );

      // Both civil dates went through the per-date seam: tomorrow is not
      // pinned to today's offset.
      expect(queriedDays, containsAll({24, 25}));

      DateTime prayerUtc(Prayer p, DateTime date, Duration off) {
        final times = (calculatePrayerTimes(
          coordinates: _nouakchott,
          date: date,
          timeZoneOffset: off,
          profile: PrayerProfiles.defaultProfile,
        ) as PrayerTimesComputed)
            .times;
        return settings.adjustedTime(p, times.timeFor(p)).subtract(off);
      }

      DateTime wall(Prayer p, DateTime date, Duration off) {
        final times = (calculatePrayerTimes(
          coordinates: _nouakchott,
          date: date,
          timeZoneOffset: off,
          profile: PrayerProfiles.defaultProfile,
        ) as PrayerTimesComputed)
            .times;
        return settings.adjustedTime(p, times.timeFor(p));
      }

      final byId = {for (final s in fake.scheduled) s.id: s.scheduledUtc};
      final today = DateTime.utc(2026, 10, 24);
      final tomorrow = DateTime.utc(2026, 10, 25);

      // Post-transition date scheduled in its own +1 frame (day-offset 1
      // block)...
      final fajrTomorrow =
          prayerUtc(Prayer.fajr, tomorrow, const Duration(hours: 1));
      expect(byId[atTimeDayStride + Prayer.fajr.index], fajrTomorrow);
      // ...pre-transition date keeps today's +2 frame (day-offset 0 block).
      expect(byId[Prayer.isha.index],
          prayerUtc(Prayer.isha, today, const Duration(hours: 2)));

      // Guard against inconsistent offset application: mixing tomorrow's
      // wall frame with today's offset (or vice versa) would shift the
      // instant by exactly the 1h DST delta.
      final mixedEarly = wall(Prayer.fajr, tomorrow, const Duration(hours: 1))
          .subtract(const Duration(hours: 2));
      final mixedLate = wall(Prayer.fajr, tomorrow, const Duration(hours: 2))
          .subtract(const Duration(hours: 1));
      expect(mixedEarly.difference(fajrTomorrow), const Duration(hours: -1));
      expect(mixedLate.difference(fajrTomorrow), const Duration(hours: 1));
      expect(byId[atTimeDayStride + Prayer.fajr.index], isNot(mixedEarly));
      expect(byId[atTimeDayStride + Prayer.fajr.index], isNot(mixedLate));
    });

    test('past prayer times are skipped, nothing fires immediately', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      // 23:00 UTC: every prayer today is past; the remaining six days of
      // the armed week remain (6 days × 6 prayers).
      final now = DateTime.utc(2026, 10, 15, 23, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      final expected = _expected(settings: settings, nowUtc: now);
      expect(expected.length, (scheduleDaysAhead - 1) * Prayer.values.length);
      expect(fake.scheduled.map((s) => s.id).toSet(),
          expected.keys.toSet());
      for (final s in fake.scheduled) {
        expect(s.scheduledUtc.isAfter(now), isTrue);
      }
    });

    test('disabled prayer toggles are respected', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      await settings.setNotificationEnabled(Prayer.asr, false);
      await settings.setNotificationEnabled(Prayer.sunrise, false);

      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);
      final now = DateTime.utc(2026, 10, 15, 10, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      final ids = fake.scheduled.map((s) => s.id).toSet();
      expect(ids.contains(Prayer.asr.index), isFalse);
      expect(ids.contains(Prayer.sunrise.index), isFalse);
      expect(ids.contains(reminderIdBase + Prayer.asr.index), isFalse);
      // Everything else still scheduled.
      final expected = _expected(settings: settings, nowUtc: now);
      expect(ids, expected.keys.toSet());
    });

    test('reminder offset applied with stable +1000 ids', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      await settings.setReminderOffsetMinutes(10);

      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);
      final now = DateTime.utc(2026, 10, 15, 10, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      final expected = _expected(settings: settings, nowUtc: now);
      expect(fake.scheduled.map((s) => s.id).toSet(),
          expected.keys.toSet());
      for (final s in fake.scheduled) {
        if (s.id >= reminderIdBase) {
          final rem = s.id - reminderIdBase;
          final day = rem ~/ reminderDayStride;
          final prayer = Prayer.values[rem % reminderDayStride];
          final main = expected[day * atTimeDayStride + prayer.index]!;
          expect(s.scheduledUtc, main.subtract(const Duration(minutes: 10)));
          expect(s.title, 'rem-title-${prayer.name}-10');
          expect(s.body, 'rem-body-${prayer.name}-10');
        } else {
          expect(s.scheduledUtc, expected[s.id]);
        }
      }
    });

    test('reminder in the past is skipped, at-time notification kept',
        () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      await settings.setReminderOffsetMinutes(10);

      final times = (calculatePrayerTimes(
        coordinates: _nouakchott,
        date: DateTime.utc(2026, 10, 15),
        timeZoneOffset: _offset,
        profile: PrayerProfiles.defaultProfile,
      ) as PrayerTimesComputed)
          .times;
      final dhuhrUtc =
          settings.adjustedTime(Prayer.dhuhr, times.dhuhr).subtract(_offset);
      // 5 minutes before Dhuhr: its reminder (10 min before) already passed.
      final now = dhuhrUtc.subtract(const Duration(minutes: 5));

      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      final ids = fake.scheduled.map((s) => s.id).toSet();
      expect(ids.contains(Prayer.dhuhr.index), isTrue);
      expect(ids.contains(reminderIdBase + Prayer.dhuhr.index), isFalse);
      // Other prayers' reminders are unaffected.
      expect(ids.contains(reminderIdBase + Prayer.asr.index), isTrue);
    });

    test('inexact scheduling when exact alarms are denied', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler()..exactAlarmsResult = false;
      final service = NotificationService(scheduler: fake);

      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: DateTime.utc(2026, 10, 15, 10, 0),
      );

      expect(fake.scheduled, isNotEmpty);
      for (final s in fake.scheduled) {
        expect(s.exact, isFalse);
      }
    });

    test('reschedule persists a delivery report; errors record and clear',
        () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      expect(await service.lastScheduleReport(), isNull);
      expect(await service.lastScheduleError(), isNull);

      final now = DateTime.utc(2026, 10, 15, 10, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      final report = await service.lastScheduleReport();
      expect(report, isNotNull);
      // The armed count is read back from the scheduler, not intended.
      expect(report!.armedCount, fake.scheduled.length);
      expect(report.exact, isTrue);
      // The next alert is the earliest armed at-time notification.
      final atTime = fake.scheduled.where((s) => s.id < reminderIdBase);
      final earliest =
          atTime.reduce((a, b) => a.scheduledUtc.isBefore(b.scheduledUtc) ? a : b);
      expect(report.nextFireUtc, earliest.scheduledUtc);
      expect(report.nextPrayer,
          Prayer.values[earliest.id % atTimeDayStride]);

      // A recorded failure is visible until the next successful pass.
      await service.recordScheduleError(StateError('boom'));
      final failure = await service.lastScheduleError();
      expect(failure, isNotNull);
      expect(failure!.error, contains('boom'));
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );
      expect(await service.lastScheduleError(), isNull);
    });

    test('channel setup gate: only outdated versions need the recreate pass',
        () {
      expect(PluginNotificationScheduler.channelsNeedSetup(0), isTrue);
      expect(
          PluginNotificationScheduler.channelsNeedSetup(
              PluginNotificationScheduler.channelSetupVersion - 1),
          isTrue);
      expect(
          PluginNotificationScheduler.channelsNeedSetup(
              PluginNotificationScheduler.channelSetupVersion),
          isFalse);
      expect(
          PluginNotificationScheduler.channelsNeedSetup(
              PluginNotificationScheduler.channelSetupVersion + 1),
          isFalse);
    });

    test('cancelAll clears scheduled notifications', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: DateTime.utc(2026, 10, 15, 10, 0),
      );
      expect(fake.scheduled, isNotEmpty);

      await service.cancelAll();
      expect(fake.scheduled, isEmpty);
      expect(fake.cancelAllCount, 2);
    });

    test('init on first run does not reschedule', () async {
      SharedPreferences.setMockInitialValues({});
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.init(texts: _texts());
      expect(fake.initializeCount, 1);
      expect(fake.scheduled, isEmpty);
      expect(fake.cancelAllCount, 0);
    });

    test('timezone change triggers reschedule with stored params', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: DateTime.utc(2026, 10, 15, 10, 0),
      );
      final afterFirst = fake.scheduled.length;
      expect(afterFirst, greaterThan(0));

      // Simulate the device moving to a different timezone.
      await service.syncTimeZoneForTest(
        currentName: 'SOME_OTHER_TZ',
        currentOffset: _offset,
        texts: _texts(),
      );
      expect(fake.cancelAllCount, 2);
      expect(fake.scheduled.length, greaterThan(0));

      // Same timezone again: no reschedule.
      final cancelCount = fake.cancelAllCount;
      final scheduledCount = fake.scheduled.length;
      await service.syncTimeZoneForTest(
        currentName: 'SOME_OTHER_TZ',
        currentOffset: _offset,
        texts: _texts(),
      );
      expect(fake.cancelAllCount, cancelCount);
      expect(fake.scheduled.length, scheduledCount);
    });
  });

  group('SettingsService notification settings', () {
    test('defaults: all toggles true, offset 0', () async {
      SharedPreferences.setMockInitialValues({});
      final s = await SettingsService.load();

      for (final p in Prayer.values) {
        expect(s.notificationToggles[p], isTrue, reason: 'toggle for $p');
      }
      expect(s.reminderOffsetMinutes, 0);
    });

    test('toggles persist and reload', () async {
      SharedPreferences.setMockInitialValues({});
      final s = await SettingsService.load();

      await s.setNotificationEnabled(Prayer.fajr, false);
      await s.setNotificationEnabled(Prayer.sunrise, false);
      expect(s.notificationToggles[Prayer.fajr], isFalse);

      final reloaded = await SettingsService.load();
      expect(reloaded.notificationToggles[Prayer.fajr], isFalse);
      expect(reloaded.notificationToggles[Prayer.sunrise], isFalse);
      expect(reloaded.notificationToggles[Prayer.dhuhr], isTrue);
    });

    test('reminder offset accepts 0/5/10/15, rejects others', () async {
      SharedPreferences.setMockInitialValues({});
      final s = await SettingsService.load();

      for (final m in [5, 10, 15, 0]) {
        await s.setReminderOffsetMinutes(m);
        expect(s.reminderOffsetMinutes, m);
      }
      await s.setReminderOffsetMinutes(7);
      expect(s.reminderOffsetMinutes, 0);
      await s.setReminderOffsetMinutes(-5);
      expect(s.reminderOffsetMinutes, 0);

      await s.setReminderOffsetMinutes(15);
      final reloaded = await SettingsService.load();
      expect(reloaded.reminderOffsetMinutes, 15);
    });

    test('corrupt stored toggles fall back to defaults', () async {
      SharedPreferences.setMockInitialValues(
          {'notification_toggles': 'not-json', 'reminder_offset_minutes': 99});
      final s = await SettingsService.load();

      for (final p in Prayer.values) {
        expect(s.notificationToggles[p], isTrue, reason: 'toggle for $p');
      }
      expect(s.reminderOffsetMinutes, 0);
    });
  });

  group('adhan notification sound', () {
    test('at-time prayer notifications use the adhan; reminders do not',
        () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      // Enable a pre-prayer reminder so both notification kinds are scheduled.
      await settings.setReminderOffsetMinutes(15);
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      final now = DateTime.utc(2026, 10, 15, 10, 0);
      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: now,
      );

      // At-time entries live in per-day blocks below reminderIdBase; the
      // prayer is the id modulo the day stride.
      final atTime = fake.scheduled.where((s) => s.id < reminderIdBase);
      for (final p in Prayer.values) {
        final entries =
            atTime.where((s) => s.id % atTimeDayStride == p.index);
        expect(entries, isNotEmpty, reason: 'at-time for ${p.name}');
        // The adhan announces the five prayers; sunrise is not a salat.
        for (final s in entries) {
          expect(s.adhanSound, p != Prayer.sunrise,
              reason: 'adhanSound for ${p.name}');
        }
      }
      final reminders =
          fake.scheduled.where((s) => s.id >= reminderIdBase);
      expect(reminders, isNotEmpty);
      for (final s in reminders) {
        expect(s.adhanSound, isFalse, reason: 'reminder id ${s.id}');
      }
    });

    test('adhan raw resource is bundled and matches the declared name', () {
      expect(PluginNotificationScheduler.adhanSoundResource, 'tunisi_adhan');
      final file = File(
          'android/app/src/main/res/raw/${PluginNotificationScheduler.adhanSoundResource}.mp3');
      expect(file.existsSync(), isTrue, reason: 'raw resource bundled');
      expect(file.lengthSync(), greaterThan(1000000));
      final header = file.openSync().readSync(4);
      // MP3 magic: ID3 tag or an MPEG frame-sync word (0xFF 0xE0 mask).
      final isId3 =
          header[0] == 0x49 && header[1] == 0x44 && header[2] == 0x33;
      final isFrameSync = header[0] == 0xFF && (header[1] & 0xE0) == 0xE0;
      expect(isId3 || isFrameSync, isTrue, reason: 'valid MP3 audio');
    });

    test('iOS adhan excerpt is bundled, valid, and under the 30 s cap', () {
      // iOS refuses notification sounds of 30 s or more; the excerpt is cut
      // to 29 s. Duration is verified at build time with ffprobe; here we
      // guard the bundle wiring and the file's validity.
      expect(PluginNotificationScheduler.iosAdhanSoundFile,
          'tunisi_adhan_30s.mp3');
      final file = File(
          'ios/Runner/adhan/${PluginNotificationScheduler.iosAdhanSoundFile}');
      expect(file.existsSync(), isTrue, reason: 'iOS excerpt bundled');
      expect(file.lengthSync(), greaterThan(100000),
          reason: 'excerpt is non-trivial audio');
      final header = file.openSync().readSync(4);
      final isId3 =
          header[0] == 0x49 && header[1] == 0x44 && header[2] == 0x33;
      final isFrameSync = header[0] == 0xFF && (header[1] & 0xE0) == 0xE0;
      expect(isId3 || isFrameSync, isTrue, reason: 'valid MP3 audio');
    });

    test('beep raw resource is bundled and is a valid short WAV', () {
      expect(PluginNotificationScheduler.beepSoundResource,
          'notification_beep');
      final file = File(
          'android/app/src/main/res/raw/${PluginNotificationScheduler.beepSoundResource}.wav');
      expect(file.existsSync(), isTrue, reason: 'raw resource bundled');
      expect(file.lengthSync(), greaterThan(10000),
          reason: 'beep is non-trivial audio');
      expect(file.lengthSync(), lessThan(200000),
          reason: 'beep stays a short alert, not a recording');
      final header = file.openSync().readSync(12);
      // RIFF/WAVE header.
      expect(header.sublist(0, 4), [0x52, 0x49, 0x46, 0x46]);
      expect(header.sublist(8, 12), [0x57, 0x41, 0x56, 0x45]);
    });

    test('iOS beep file is bundled and identical to the Android copy', () {
      expect(PluginNotificationScheduler.iosBeepSoundFile,
          'notification_beep.wav');
      final iosFile = File(
          'ios/Runner/adhan/${PluginNotificationScheduler.iosBeepSoundFile}');
      final androidFile = File(
          'android/app/src/main/res/raw/${PluginNotificationScheduler.beepSoundResource}.wav');
      expect(iosFile.existsSync(), isTrue, reason: 'iOS beep bundled');
      expect(iosFile.readAsBytesSync(), androidFile.readAsBytesSync(),
          reason: 'one beep, two platforms — never drifted apart');
    });

    test('beep setting arms at-time prayers with the beep (no Close)', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      await settings.setNotificationSound(NotificationSound.beep);
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: DateTime.utc(2026, 10, 15, 10, 0),
      );

      final atTime = fake.scheduled.where((s) => s.id < reminderIdBase);
      for (final p in Prayer.values) {
        final entries =
            atTime.where((s) => s.id % atTimeDayStride == p.index);
        expect(entries, isNotEmpty, reason: 'at-time for ${p.name}');
        for (final s in entries) {
          // The five prayers beep; sunrise is not a salat and keeps the
          // platform default sound. A beep is tap-to-dismiss with no
          // Close action — only the long adhan needs one.
          expect(s.sound,
              p == Prayer.sunrise ? NotificationSound.none : NotificationSound.beep,
              reason: 'sound for ${p.name}');
          expect(s.ongoing, isFalse, reason: 'ongoing for ${p.name}');
          expect(s.dismissLabel, isNull, reason: 'dismissLabel for ${p.name}');
        }
      }
      for (final s in fake.scheduled.where((s) => s.id >= reminderIdBase)) {
        expect(s.sound, NotificationSound.none, reason: 'reminder id ${s.id}');
      }
    });

    test('sendTestNotification follows the chosen sound', () async {
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.sendTestNotification(
        title: 't',
        body: 'b',
        now: DateTime.utc(2026, 10, 19, 12, 0, 0),
        sound: NotificationSound.beep,
        dismissLabel: 'Close',
      );

      final s = fake.scheduled.single;
      expect(s.sound, NotificationSound.beep);
      expect(s.ongoing, isFalse);
      expect(s.dismissLabel, isNull);
    });

    test('sendTestNotification fires in ~5 s with the adhan sound', () async {
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      final now = DateTime.utc(2026, 10, 19, 12, 0, 0);
      await service.sendTestNotification(
        title: 't',
        body: 'b',
        now: now,
      );

      expect(fake.scheduled, hasLength(1));
      final s = fake.scheduled.single;
      expect(s.id, NotificationService.testNotificationId);
      expect(s.title, 't');
      expect(s.body, 'b');
      expect(s.adhanSound, isTrue);
      expect(s.exact, isTrue);
      expect(s.scheduledUtc,
          now.add(const Duration(seconds: 5)));
    });

    test('sendTestNotification honors a custom delay (locked-phone probe)',
        () async {
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      final now = DateTime.utc(2026, 10, 22, 8, 0, 0);
      await service.sendTestNotification(
        title: 't',
        body: 'b',
        now: now,
        delay: const Duration(minutes: 2),
      );

      final s = fake.scheduled.single;
      expect(s.id, NotificationService.testNotificationId);
      expect(s.scheduledUtc, now.add(const Duration(minutes: 2)));
    });

    test('adhan notifications are ongoing with a Close action; others are not',
        () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await SettingsService.load();
      await settings.setReminderOffsetMinutes(15);
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.rescheduleAll(
        coords: _nouakchott,
        profile: PrayerProfiles.defaultProfile,
        settings: settings,
        timeZoneOffset: _offset,
        texts: _texts(),
        now: DateTime.utc(2026, 10, 15, 10, 0),
      );

      final atTime = fake.scheduled.where((s) => s.id < reminderIdBase);
      for (final p in Prayer.values) {
        final entries =
            atTime.where((s) => s.id % atTimeDayStride == p.index);
        expect(entries, isNotEmpty, reason: 'at-time for ${p.name}');
        for (final s in entries) {
          // Sunrise is not a salat: ordinary tap-to-dismiss, no Close.
          expect(s.ongoing, p != Prayer.sunrise,
              reason: 'ongoing for ${p.name}');
          expect(s.dismissLabel, p == Prayer.sunrise ? isNull : 'Close',
              reason: 'dismissLabel for ${p.name}');
        }
      }
      for (final s in fake.scheduled.where((s) => s.id >= reminderIdBase)) {
        expect(s.ongoing, isFalse, reason: 'reminder id ${s.id}');
        expect(s.dismissLabel, isNull, reason: 'reminder id ${s.id}');
      }
    });

    test('test notification is ongoing with the passed Close label', () async {
      final fake = FakeNotificationScheduler();
      final service = NotificationService(scheduler: fake);

      await service.sendTestNotification(
        title: 't',
        body: 'b',
        now: DateTime.utc(2026, 10, 19, 12, 0, 0),
        dismissLabel: 'Close',
      );

      final s = fake.scheduled.single;
      expect(s.adhanSound, isTrue);
      expect(s.ongoing, isTrue);
      expect(s.dismissLabel, 'Close');
    });

    test('adhan dismiss action id is stable (native + Dart handler agree)',
        () {
      expect(adhanDismissActionId, 'dismiss_adhan');
    });

    test('channel setup version moved so installs recreate the beep channel',
        () {
      // v4 recreates the beep channel with alarm audio attributes
      // (phone-verified 2026-12-03: adhan plays while the beep is
      // silent on silent / Do Not Disturb phones, because the beep
      // was on notification attributes); the gate test above still
      // covers the general rule, this pins the bump.
      expect(PluginNotificationScheduler.channelSetupVersion, 4);
    });

    test('permission rationale flag starts false and persists once marked', () async {
      SharedPreferences.setMockInitialValues({});
      final service = NotificationService(scheduler: FakeNotificationScheduler());
      expect(await service.permissionRationaleShown(), isFalse);
      await service.markPermissionRationaleShown();
      expect(await service.permissionRationaleShown(), isTrue);
      // A second service instance sees the persisted flag.
      final again = NotificationService(scheduler: FakeNotificationScheduler());
      expect(await again.permissionRationaleShown(), isTrue);
    });
  });
}
