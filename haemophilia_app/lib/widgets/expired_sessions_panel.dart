import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import '../services/local_test_config.dart';
import '../utils/app_localizations.dart';
import '../utils/firebase_errors.dart';
import '../utils/schedule_utils.dart';

/// Terminal assignments remain discoverable after the next occurrence replaces
/// the patient's single current-assignment document.
class ExpiredSessionsPanel extends StatelessWidget {
  final String patientId;
  final List<SessionOccurrence> occurrences;
  const ExpiredSessionsPanel({
    super.key,
    required this.patientId,
    this.occurrences = const [],
  });
  @override
  Widget build(BuildContext context) {
    final db = LocalTestConfig.database;
    final ref = db.collection('exerciseAssignments').doc(patientId);
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: ref.collection('archive').snapshots(),
      builder: (context, archived) =>
          StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: ref.snapshots(),
            builder: (context, current) =>
                StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                  stream: db
                      .collection('exerciseSchedules')
                      .where('patientId', isEqualTo: patientId)
                      .snapshots(),
                  builder: (context, scheduled) {
                    final error =
                        archived.error ?? current.error ?? scheduled.error;
                    if (error != null) return Text(firebaseErrorMessage(error));
                    final records = <String, Map<String, dynamic>>{};
                    final now = DateTime.now();
                    final published = occurrences
                        .map((item) => item.id)
                        .toSet();
                    for (final doc
                        in scheduled.data?.docs ??
                            <QueryDocumentSnapshot<Map<String, dynamic>>>[]) {
                      final d = doc.data();
                      if (d['status'] == 'missed' ||
                          d['status'] == 'expired' ||
                          d['status'] == 'cancelled' ||
                          (d['status'] == 'scheduled' &&
                              (d['managedSeries'] != true ||
                                  published.contains(doc.id)) &&
                              sessionExpiry(
                                    d,
                                    nextStart: nextSessionOccurrence(
                                      d,
                                      occurrences,
                                    )?.start,
                                  )?.isAfter(now) ==
                                  false)) {
                        records[doc.id] = {
                          ...d,
                          'status': d['status'] == 'cancelled'
                              ? 'cancelled'
                              : 'missed',
                        };
                      }
                    }
                    for (final doc
                        in archived.data?.docs ??
                            <QueryDocumentSnapshot<Map<String, dynamic>>>[]) {
                      records[doc.id] = doc.data();
                    }
                    final active = current.data?.data();
                    if (active != null &&
                        (sessionExpired(
                              active,
                              now,
                              nextStart: nextSessionOccurrence(
                                active,
                                occurrences,
                              )?.start,
                            ) ||
                            active['status'] == 'cancelled')) {
                      records[assignmentKey(active)] = {
                        ...active,
                        'status': active['status'] == 'cancelled'
                            ? 'cancelled'
                            : 'expired',
                      };
                    }
                    Widget group(String status, String title) {
                      final rows =
                          records.values
                              .where(
                                (d) =>
                                    (d['status'] == 'cancelled'
                                        ? 'Cancelled'
                                        : expiredSessionLabel(d)) ==
                                    status,
                              )
                              .toList()
                            ..sort(
                              (a, b) => (sessionExpiry(b) ?? DateTime(1970))
                                  .compareTo(
                                    sessionExpiry(a) ?? DateTime(1970),
                                  ),
                            );
                      if (rows.isEmpty) return const SizedBox.shrink();
                      return Card(
                        child: ExpansionTile(
                          title: Text(tr(title)),
                          children: rows.take(50).map((d) {
                            final date = sessionDate(
                              d['scheduledAt'] ?? d['createdAt'],
                            );
                            return ListTile(
                              leading: Icon(
                                status != 'Cancelled'
                                    ? Icons.event_busy
                                    : Icons.cancel_outlined,
                              ),
                              title: Text(
                                d['sessionName']?.toString() ??
                                    tr('Physiotherapy Session'),
                              ),
                              subtitle: Text(
                                '${date == null ? '' : '${date.day}/${date.month}/${date.year} · ${TimeOfDay.fromDateTime(date).format(context)}\n'}${tr(status)}',
                              ),
                            );
                          }).toList(),
                        ),
                      );
                    }

                    return Column(
                      children: [
                        group('Missed', 'Missed sessions'),
                        group('Incomplete', 'Incomplete sessions'),
                        group('Cancelled', 'Cancelled sessions'),
                      ],
                    );
                  },
                ),
          ),
    );
  }
}
