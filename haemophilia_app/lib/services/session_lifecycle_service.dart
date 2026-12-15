import 'package:cloud_firestore/cloud_firestore.dart';

import 'local_test_config.dart';
import '../utils/schedule_utils.dart';

/// Atomic terminal transitions prevent cancellation/expiry from being undone
/// by queued recording writes or by a newly assigned occurrence.
class SessionLifecycleService {
  final _db = LocalTestConfig.database;

  Future<void> expire(
    String patientId, {
    List<SessionOccurrence> occurrences = const [],
  }) => _finish(patientId, 'expired', occurrences: occurrences);

  Future<void> cancel(String patientId, {required String expectedKey}) =>
      _finish(patientId, 'cancelled', expectedKey: expectedKey);

  /// A concurrent cancellation must not make the previous session missed.
  Future<SessionOccurrence?> confirmSuccessor(
    Transaction tx,
    Map<String, dynamic> data,
    List<SessionOccurrence> occurrences,
  ) async {
    final next = nextSessionOccurrence(data, occurrences);
    if (next == null) return null;
    final doc = await tx.get(_db.collection('exerciseSchedules').doc(next.id));
    final candidate = doc.data();
    if (candidate == null ||
        candidate['patientId'] != data['patientId'] ||
        candidate['doctorId'] != data['doctorId'] ||
        sessionDate(candidate['scheduledAt']) != next.start) {
      return null;
    }
    final ready = <String>{};
    if (candidate['status'] == 'scheduled' &&
        candidate['managedSeries'] == true) {
      final series = await tx.get(
        _db
            .collection('exerciseScheduleSeries')
            .doc(candidate['seriesId'].toString()),
      );
      if (series.data()?['status'] == 'ready') {
        ready.add(series.id);
      }
    }
    return isPublishedSchedule(candidate, ready) ? next : null;
  }

  Future<void> _finish(
    String patientId,
    String status, {
    String? expectedKey,
    List<SessionOccurrence> occurrences = const [],
  }) async {
    final ref = _db.collection('exerciseAssignments').doc(patientId);
    await _db.runTransaction((tx) async {
      final current = await tx.get(ref);
      final data = current.data();
      if (data == null || !unfinishedSessionStatuses.contains(data['status'])) {
        return;
      }
      if (expectedKey != null && assignmentKey(data) != expectedKey) {
        throw StateError('The session changed. Refresh and try again.');
      }
      final now = DateTime.now();
      final next = status == 'expired'
          ? await confirmSuccessor(tx, data, occurrences)
          : null;
      if (status == 'expired' &&
          !sessionExpired(data, now, nextStart: next?.start)) {
        return;
      }
      final supersededBy = next != null && !next.start.isAfter(now)
          ? next.id
          : null;
      final key = assignmentKey(data);
      final archive = ref.collection('archive').doc(key);
      final archived = await tx.get(archive);
      final sessionId = data['sessionId']?.toString();
      final session = sessionId == null || sessionId.isEmpty
          ? null
          : await tx.get(_db.collection('assessmentSessions').doc(sessionId));
      final scheduleId = (data['scheduleId'] ?? data['sourceScheduleId'])
          ?.toString();
      final schedule = scheduleId == null || scheduleId.isEmpty
          ? null
          : await tx.get(_db.collection('exerciseSchedules').doc(scheduleId));
      final terminal = <String, dynamic>{
        'status': status,
        'updatedAt': FieldValue.serverTimestamp(),
        if (status == 'expired') 'expiredAt': FieldValue.serverTimestamp(),
        if (status == 'cancelled') ...{
          'cancelledAt': FieldValue.serverTimestamp(),
          'cancelledBy': LocalTestConfig.auth.currentUser!.uid,
        },
      };
      if (!archived.exists) {
        tx.set(archive, {
          ...data,
          ...terminal,
          'supersededByScheduleId': ?supersededBy,
          'patientId': patientId,
          'archiveId': key,
          'archivedAt': FieldValue.serverTimestamp(),
        });
      }
      tx.update(ref, {...terminal, 'supersededByScheduleId': ?supersededBy});
      if (session != null &&
          session.exists &&
          unfinishedSessionStatuses.contains(session.data()?['status'])) {
        tx.update(session.reference, {
          ...terminal,
          'lastUpdatedAt': FieldValue.serverTimestamp(),
        });
      }
      if (schedule != null &&
          schedule.exists &&
          ['scheduled', 'activated'].contains(schedule.data()?['status'])) {
        tx.update(schedule.reference, {
          'status': status,
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
    });
  }
}
