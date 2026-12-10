/// Local calendar dates preserve the selected wall-clock time across DST changes.
List<DateTime> scheduledOccurrences({
  required DateTime start,
  required int days,
  required Set<int> weekdays,
  List<int>? timesOfDayMinutes,
}) {
  final times = (timesOfDayMinutes ?? [start.hour * 60 + start.minute]).toList()
    ..sort();
  if (days < 1 ||
      days > 366 ||
      weekdays.isEmpty ||
      weekdays.any((day) => day < 1 || day > 7) ||
      times.isEmpty ||
      times.length > 12 ||
      times.toSet().length != times.length ||
      times.any((minute) => minute < 0 || minute >= 1440)) {
    throw ArgumentError(
      'Select 1–366 days, at least one weekday and unique daily session times.',
    );
  }
  return [
        for (var i = 0; i < days; i++)
          for (final minute in times)
            DateTime(
              start.year,
              start.month,
              start.day + i,
              minute ~/ 60,
              minute % 60,
            ),
      ]
      .where((date) => weekdays.contains(date.weekday) && !date.isBefore(start))
      .toList();
}

const sessionAvailability = Duration(hours: 1);
const sessionStartWindow = Duration(hours: 24);
const flexibleSessionPolicy = 2;
const unfinishedSessionStatuses = {
  'assigned',
  'active',
  'paused',
  'in_progress',
};

DateTime? sessionDate(dynamic value) {
  if (value is DateTime) return value;
  try {
    final date = value?.toDate();
    return date is DateTime ? date : null;
  } catch (_) {
    return null;
  }
}

/// New assignments have a start cutoff and a separate, fixed completion window.
DateTime? sessionExpiry(Map<String, dynamic> data, {DateTime? nextStart}) {
  final flexible = data['sessionPolicy'] == flexibleSessionPolicy;
  final started = sessionDate(data['startedAt']);
  if (flexible && started != null) return started.add(sessionAvailability);
  final start = sessionDate(
    data['scheduledAt'] ?? data['createdAt'] ?? data['startedAt'],
  );
  final stored = sessionDate(data['expiresAt']);
  if (start == null) return stored;
  final limit = start.add(flexible ? sessionStartWindow : sessionAvailability);
  final cutoff = stored != null && stored.isBefore(limit) ? stored : limit;
  return flexible &&
          nextStart != null &&
          nextStart.isAfter(start) &&
          nextStart.isBefore(cutoff)
      ? nextStart
      : cutoff;
}

bool assignmentAvailable(
  Map<String, dynamic> data,
  DateTime now, {
  DateTime? nextStart,
}) {
  if (!unfinishedSessionStatuses.contains(data['status'])) return false;
  final start = sessionDate(data['scheduledAt']);
  final end = sessionExpiry(data, nextStart: nextStart);
  return end != null &&
      (start == null || !now.isBefore(start)) &&
      now.isBefore(end);
}

String assignmentKey(Map<String, dynamic> data) {
  final id =
      data['assignmentId'] ?? data['scheduleId'] ?? data['sourceScheduleId'];
  if (id != null) return id.toString();
  final start = sessionDate(data['scheduledAt'] ?? data['createdAt']);
  if (start != null) return 'legacy_${start.microsecondsSinceEpoch}';
  return (data['sessionId'] ?? 'legacy').toString();
}

bool sessionExpired(
  Map<String, dynamic> data,
  DateTime now, {
  DateTime? nextStart,
}) {
  final expiry = sessionExpiry(data, nextStart: nextStart);
  return data['status'] == 'expired' ||
      data['status'] == 'missed' ||
      (unfinishedSessionStatuses.contains(data['status']) &&
          (expiry == null || !now.isBefore(expiry)));
}

String expiredSessionLabel(Map<String, dynamic> data) =>
    data['startedAt'] != null ||
        (data['sessionId']?.toString() ?? '').isNotEmpty
    ? 'Incomplete'
    : 'Missed';

bool isPublishedSchedule(Map<String, dynamic> data, Set<String> readySeries) {
  if (const [
    'activated',
    'completed',
    'expired',
    'missed',
  ].contains(data['status'])) {
    return true;
  }
  return data['status'] == 'scheduled' &&
      (data['managedSeries'] != true || readySeries.contains(data['seriesId']));
}

class SessionOccurrence {
  const SessionOccurrence(this.id, this.start);

  final String id;
  final DateTime start;
}

/// [occurrences] is sorted by opening time and belongs to one patient/doctor.
SessionOccurrence? nextSessionOccurrence(
  Map<String, dynamic> data,
  List<SessionOccurrence> occurrences,
) {
  if (data['sessionPolicy'] != flexibleSessionPolicy ||
      data['startedAt'] != null) {
    return null;
  }
  final start = sessionDate(data['scheduledAt'] ?? data['createdAt']);
  final cutoff = sessionExpiry(data);
  if (start == null || cutoff == null) return null;
  for (final occurrence in occurrences) {
    if (!occurrence.start.isBefore(cutoff)) break;
    if (occurrence.start.isAfter(start)) return occurrence;
  }
  return null;
}
