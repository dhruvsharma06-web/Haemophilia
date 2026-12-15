"""Server-owned schedule activation and device-token notification dispatch.

Deployment is separate from editing this source. No service credentials belong
in the mobile app. Cloud Functions supplies the server identity.
"""
from datetime import datetime, timezone, timedelta
from uuid import uuid4
import logging
import hashlib
import re
from functools import lru_cache
from retrying_trigger import retrying_firestore_trigger

from firebase_admin import initialize_app, firestore, messaging, auth
from firebase_functions import firestore_fn, scheduler_fn, https_fn
from google.cloud.firestore_v1.base_query import FieldFilter
from workflow import activation_decision, notification_copy, build_session_report, notification_is_current, session_expiry, assignment_key, password_problem, reminder_due, reminder_is_current, assignment_expiring, OPEN_ASSIGNMENT_STATUSES, REMINDER_LEAD

try:
    # The VM worker initializes the same SDK first with its attached identity.
    from firebase_admin import get_app
    get_app()
except ValueError:
    initialize_app()
@lru_cache(maxsize=1)
def _db():
    return firestore.client()


@https_fn.on_call()
def create_doctor_account(request: https_fn.CallableRequest) -> dict:
    if request.auth is None:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.UNAUTHENTICATED, 'Please sign in.')
    actor = request.auth.uid
    administrator = _db().collection('users').document(actor).get().to_dict() or {}
    if administrator.get('role') != 'admin' or administrator.get('accountActive') is False:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.PERMISSION_DENIED, 'Administrator access required.')
    # Same single-active-device rule as firestore.rules.
    if int(request.auth.token.get('auth_time', 0)) < int(administrator.get('sessionValidAfter', 0) or 0):
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.UNAUTHENTICATED, 'Your account signed in on another device. Please sign in again.')
    data = request.data if isinstance(request.data, dict) else {}
    fields = ('name', 'email', 'phoneNumber', 'registrationNumber', 'qualification', 'specialization', 'hospital')
    if any(not isinstance(data.get(key), str) or not data[key].strip() or len(data[key]) > 200 for key in fields):
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.INVALID_ARGUMENT, 'Complete all professional details.')
    email = data['email'].strip().lower()
    password = data.get('password')
    request_id = data.get('requestId', '')
    phone = re.sub(r'[\s()-]', '', data['phoneNumber'])
    valid_phone = bool(re.fullmatch(r'\+91[6-9][0-9]{9}', phone)) if phone.startswith('+91') else bool(re.fullmatch(r'[6-9][0-9]{9}|\+[1-9][0-9]{7,14}', phone))
    if not valid_phone or not re.fullmatch(r'[^\s@]+@[^\s@]+\.[^\s@]+', email) or not isinstance(request_id, str) or not re.fullmatch(r'[A-Za-z0-9]{16,64}', request_id):
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.INVALID_ARGUMENT, 'Enter a valid email and mobile number.')
    problem = password_problem(password, email=email, name=data['name'])
    if problem:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.INVALID_ARGUMENT, problem)
    # Deterministic UID makes retries after a lost response safe; passwords are
    # passed only to Firebase Auth and are never stored in Firestore or logged.
    uid = 'D' + hashlib.sha256((actor + ':' + request_id).encode()).hexdigest()[:31]
    ref = _db().collection('users').document(uid)
    existing = ref.get().to_dict()
    if existing:
        if existing.get('email') != email or existing.get('createdBy') != actor:
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.ALREADY_EXISTS, 'Start a new doctor request.')
        return {'uid': uid}
    try:
        auth.create_user(uid=uid, email=email, password=password, display_name=data['name'].strip())
    except auth.UidAlreadyExistsError:
        if auth.get_user(uid).email != email:
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.ALREADY_EXISTS, 'Account already exists.')
    except auth.EmailAlreadyExistsError:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.ALREADY_EXISTS, 'An account already exists with this email address.')
    profile = {key: data[key].strip() for key in fields}
    profile.update({'email': email, 'uid': uid, 'role': 'doctor', 'isApproved': True, 'accountActive': True,
                    'status': 'approved', 'createdBy': actor, 'approvedBy': actor,
                    'createdAt': firestore.SERVER_TIMESTAMP, 'approvalUpdatedAt': firestore.SERVER_TIMESTAMP})
    batch = _db().batch()
    batch.set(ref, profile)
    batch.set(_db().collection('adminAudit').document('create_' + uid), {'actorId': actor, 'userId': uid, 'action': 'create_doctor', 'createdAt': firestore.SERVER_TIMESTAMP})
    batch.commit()
    return {'uid': uid}


@scheduler_fn.on_schedule(schedule='every 1 minutes', retry_count=3)
def activate_scheduled_sessions(event: scheduler_fn.ScheduledEvent) -> None:
    now = datetime.now(timezone.utc)
    current = _db().collection('exerciseAssignments').where(filter=FieldFilter('status', 'in', list(OPEN_ASSIGNMENT_STATUSES))).stream()
    for snapshot in current:
        _expire_assignment(_db().transaction(), snapshot.reference, now)
    # Stream all due occurrences: paused patients must not starve later patients.
    due = _db().collection('exerciseSchedules').where(filter=FieldFilter('status', '==', 'scheduled')).where(filter=FieldFilter('scheduledAt', '<=', now)).order_by('scheduledAt').stream()
    for snapshot in due:
        _activate(_db().transaction(), snapshot.reference, now)


@scheduler_fn.on_schedule(schedule='every 5 minutes', retry_count=3)
def send_session_reminders(event: scheduler_fn.ScheduledEvent) -> None:
    """Remind patients shortly before a scheduled session opens."""
    now = datetime.now(timezone.utc)
    upcoming = _db().collection('exerciseSchedules').where(filter=FieldFilter('status', '==', 'scheduled')) \
        .where(filter=FieldFilter('scheduledAt', '>', now)).where(filter=FieldFilter('scheduledAt', '<=', now + REMINDER_LEAD)) \
        .order_by('scheduledAt').stream()
    for snapshot in upcoming:
        _remind(_db().transaction(), snapshot.reference, now)


@firestore.transactional
def _remind(transaction, ref, now):
    schedule = ref.get(transaction=transaction).to_dict()
    if not schedule:
        return
    patient_ref = _db().collection('users').document(schedule.get('patientId', '-'))
    patient = patient_ref.get(transaction=transaction).to_dict()
    doctor_id = schedule.get('doctorId')
    doctor = _db().collection('users').document(doctor_id).get(transaction=transaction).to_dict() if doctor_id else None
    if schedule.get('managedSeries'):
        series = _db().collection('exerciseScheduleSeries').document(schedule.get('seriesId', '-')).get(transaction=transaction).to_dict()
        if not series or series.get('status') != 'ready':
            return
    if not reminder_due(schedule, patient, doctor, now):
        return
    notification_ref = patient_ref.collection('notifications').document('reminder_' + ref.id)
    already_sent = notification_ref.get(transaction=transaction).exists
    title, body = notification_copy('session_reminder', patient.get('language', 'en'))
    if not already_sent:
        transaction.set(notification_ref, {
            'title': title, 'body': body, 'read': False, 'senderId': doctor_id,
            'createdAt': firestore.SERVER_TIMESTAMP,
            'data': {'type': 'session_reminder', 'patientId': schedule['patientId'],
                     'doctorId': doctor_id, 'scheduleId': ref.id},
        })
    transaction.update(ref, {'reminderSentAt': firestore.SERVER_TIMESTAMP})


@firestore.transactional
def _expire_assignment(transaction, ref, now):
    assignment = ref.get(transaction=transaction).to_dict()
    if not assignment or assignment.get('status') not in OPEN_ASSIGNMENT_STATUSES:
        return
    next_schedule = _next_schedule(transaction, assignment)
    expiry = session_expiry(assignment, next_schedule[0] if next_schedule else None)
    if expiry is not None and expiry > now:
        if assignment_expiring(assignment, now):
            _queue_expiry_reminder(transaction, ref.id, assignment, now)
        return
    key = assignment_key(assignment)
    archive_ref = ref.collection('archive').document(key)
    archived = archive_ref.get(transaction=transaction)
    session_ref = _db().collection('assessmentSessions').document(assignment['sessionId']) if assignment.get('sessionId') else None
    session = session_ref.get(transaction=transaction).to_dict() if session_ref else None
    schedule_id = assignment.get('scheduleId') or assignment.get('sourceScheduleId')
    schedule_ref = _db().collection('exerciseSchedules').document(schedule_id) if schedule_id else None
    schedule = schedule_ref.get(transaction=transaction).to_dict() if schedule_ref else None
    terminal = {'status': 'expired', 'expiredAt': firestore.SERVER_TIMESTAMP, 'updatedAt': firestore.SERVER_TIMESTAMP}
    if not archived.exists:
        transaction.set(archive_ref, {**assignment, **terminal, 'archiveId': key, 'archivedAt': firestore.SERVER_TIMESTAMP})
    transaction.update(ref, terminal)
    if session and session.get('status') in ('active', 'in_progress', 'paused'):
        transaction.update(session_ref, {**terminal, 'lastUpdatedAt': firestore.SERVER_TIMESTAMP})
    if schedule and schedule.get('status') in ('scheduled', 'activated'):
        transaction.update(schedule_ref, {'status': 'expired', 'updatedAt': firestore.SERVER_TIMESTAMP})


def _next_schedule(transaction, data):
    if data.get('sessionPolicy') != 2 or data.get('startedAt') is not None:
        return None
    start = data.get('scheduledAt') or data.get('createdAt')
    cutoff = session_expiry(data)
    if not start or not cutoff or not data.get('doctorId') or not data.get('patientId'):
        return None
    query = _db().collection('exerciseSchedules') \
        .where(filter=FieldFilter('patientId', '==', data['patientId'])) \
        .where(filter=FieldFilter('doctorId', '==', data['doctorId']))
    candidates = []
    for snapshot in query.stream(transaction=transaction):
        candidate = snapshot.to_dict()
        opening = candidate.get('scheduledAt')
        if opening is not None and start < opening < cutoff:
            candidates.append((opening, snapshot.id, candidate))
    for opening, schedule_id, candidate in sorted(candidates):
        if candidate.get('status') in ('activated', 'completed', 'expired', 'missed'):
            return opening, schedule_id
        if candidate.get('status') == 'scheduled':
            if not candidate.get('managedSeries'):
                return opening, schedule_id
            series = _db().collection('exerciseScheduleSeries').document(candidate['seriesId']).get(transaction=transaction).to_dict()
            if series and series.get('status') == 'ready':
                return opening, schedule_id
    return None


def _queue_expiry_reminder(transaction, patient_id, assignment, now):
    doctor_id = assignment.get('doctorId')
    if not doctor_id or assignment.get('patientId', patient_id) != patient_id:
        return
    key = assignment_key(assignment)
    patient_ref = _db().collection('users').document(patient_id)
    reminder_id = 'expiry_' + hashlib.sha256(key.encode()).hexdigest()
    notification_ref = patient_ref.collection('notifications').document(reminder_id)
    if notification_ref.get(transaction=transaction).exists:
        return
    patient = patient_ref.get(transaction=transaction).to_dict()
    doctor = _db().collection('users').document(doctor_id).get(transaction=transaction).to_dict()
    data = {'type': 'session_expiring', 'patientId': patient_id,
            'doctorId': doctor_id, 'assignmentKey': key}
    if not notification_is_current(data, patient_id, patient, doctor, assignment, now):
        return
    title, body = notification_copy('session_expiring', patient.get('language', 'en'))
    transaction.create(notification_ref, {
        'title': title, 'body': body, 'read': False, 'senderId': doctor_id,
        'createdAt': firestore.SERVER_TIMESTAMP, 'data': data,
    })


@firestore.transactional
def _activate(transaction, ref, now):
    schedule = ref.get(transaction=transaction).to_dict()
    if not schedule or schedule.get('status') != 'scheduled':
        return
    patient_id, doctor_id = schedule['patientId'], schedule['doctorId']
    patient_ref = _db().collection('users').document(patient_id)
    patient = patient_ref.get(transaction=transaction).to_dict()
    doctor = _db().collection('users').document(doctor_id).get(transaction=transaction).to_dict()
    assignment_ref = _db().collection('exerciseAssignments').document(patient_id)
    assignment = assignment_ref.get(transaction=transaction).to_dict()
    if schedule.get('managedSeries'):
        series = _db().collection('exerciseScheduleSeries').document(schedule['seriesId']).get(transaction=transaction).to_dict()
        if not series or series.get('status') == 'cancelled':
            transaction.update(ref, {'status': 'cancelled', 'updatedAt': firestore.SERVER_TIMESTAMP})
            return
        if series.get('status') != 'ready':
            return
    next_schedule = _next_schedule(transaction, schedule)
    assignment_next = _next_schedule(transaction, assignment) if assignment else None
    decision = activation_decision(schedule, patient, doctor, assignment, now,
                                   next_start=next_schedule[0] if next_schedule else None,
                                   assignment_next_start=assignment_next[0] if assignment_next else None)
    if decision in ('ignore', 'wait'):
        return
    if decision != 'activate':
        transaction.update(ref, {'status': decision, 'updatedAt': firestore.SERVER_TIMESTAMP})
        return
    if assignment and assignment.get('status') in ('assigned', 'active', 'in_progress', 'paused'):
        # An assignment that crossed its deadline during this pass must first
        # be archived by _expire_assignment on the next pass.
        return
    exercises = schedule['exercises']
    transaction.set(assignment_ref, {
        'patientId': patient_id, 'doctorId': doctor_id, 'scheduleId': ref.id,
        'sessionName': schedule['sessionName'], 'exercises': exercises,
        'exerciseProgress': schedule['exerciseProgress'], 'status': 'assigned',
        'scheduledAt': schedule['scheduledAt'], 'expiresAt': session_expiry(schedule),
        **({'sessionPolicy': 2} if schedule.get('sessionPolicy') == 2 else {}),
        **({'nextScheduleId': next_schedule[1]} if next_schedule else {}),
        'currentExerciseIndex': 0, 'currentExercise': exercises[0]['exercise'],
        'completedCorrectReps': 0, 'totalCompletedReps': 0, 'progressPercentage': 0.0,
        'createdAt': firestore.SERVER_TIMESTAMP, 'lastUpdatedAt': firestore.SERVER_TIMESTAMP,
        'updatedAt': firestore.SERVER_TIMESTAMP,
    })
    transaction.update(ref, {'status': 'activated', 'activatedAt': firestore.SERVER_TIMESTAMP})
    title, body = notification_copy('session_assigned', patient.get('language', 'en'))
    transaction.set(patient_ref.collection('notifications').document('schedule_' + ref.id), {
        'title': title, 'body': body, 'read': False, 'senderId': doctor_id,
        'createdAt': firestore.SERVER_TIMESTAMP,
        'data': {'type': 'session_assigned', 'patientId': patient_id, 'doctorId': doctor_id, 'scheduleId': ref.id},
    })


@retrying_firestore_trigger(firestore_fn.on_document_created(document='users/{userId}/notifications/{notificationId}'))
def dispatch_notification(event: firestore_fn.Event[firestore_fn.DocumentSnapshot | None]) -> None:
    if event.data is None:
        return
    uid = event.params['userId']
    notification_ref = event.data.reference
    lease = uuid4().hex
    now = datetime.now(timezone.utc)
    if not _claim(_db().transaction(), notification_ref, lease, now):
        return
    try:
        user = _db().collection('users').document(uid).get().to_dict() or {}
        if user.get('accountActive') is False:
            notification_ref.update({'pushStatus': 'inactive'})
            return
        # fcmTokens is authoritative. Do not fall back to a stale legacy token on logout.
        current = notification_ref.get().to_dict() or {}
        delivered = set(current.get('deliveredTokens', []))
        tokens = list(dict.fromkeys(t for t in user.get('fcmTokens', []) if t and t not in delivered))
        if not tokens:
            notification_ref.update({'pushStatus': 'sent' if delivered else 'no_devices'})
            return
        if current.get('read') is True:
            notification_ref.update({'pushStatus': 'read'})
            return
        payload = current
        data = payload.get('data') or {}
        if data.get('type') == 'new_patient':
            patient_id = data.get('patientId')
            patient = _db().collection('users').document(patient_id).get().to_dict() if patient_id else None
            if user.get('role') != 'admin' or not patient or patient.get('role') != 'patient' or patient.get('doctorId') or patient.get('accountActive') is False:
                notification_ref.update({'pushStatus': 'obsolete', 'read': True})
                return
        if data.get('type') in ('new_message', 'session_assigned', 'session_expiring', 'session_completed'):
            patient_id, doctor_id = data.get('patientId'), data.get('doctorId')
            patient = _db().collection('users').document(patient_id).get().to_dict() if patient_id else None
            doctor = _db().collection('users').document(doctor_id).get().to_dict() if doctor_id else None
            assignment = _db().collection('exerciseAssignments').document(patient_id).get().to_dict() if patient_id else None
            if not notification_is_current(data, uid, patient, doctor, assignment, now):
                notification_ref.update({'pushStatus': 'obsolete', 'read': True})
                return
        if data.get('type') == 'session_reminder':
            schedule_id = data.get('scheduleId')
            schedule = _db().collection('exerciseSchedules').document(schedule_id).get().to_dict() if schedule_id else None
            patient = _db().collection('users').document(uid).get().to_dict()
            doctor_id = data.get('doctorId')
            doctor = _db().collection('users').document(doctor_id).get().to_dict() if doctor_id else None
            if not reminder_is_current(data, uid, patient, doctor, schedule, now):
                notification_ref.update({'pushStatus': 'obsolete', 'read': True})
                return
        title, body = notification_copy(data.get('type'), user.get('language', 'en'))
        ttl = timedelta(days=1)
        if data.get('type') == 'session_reminder':
            ttl = max(timedelta(seconds=1), schedule['scheduledAt'] - now)
        if data.get('type') in ('session_assigned', 'session_expiring'):
            ttl = max(timedelta(seconds=1), session_expiry(assignment) - now)
        failures = False
        invalid_tokens = []
        for offset in range(0, len(tokens), 500):
            batch_tokens = tokens[offset:offset+500]
            result = messaging.send_each_for_multicast(messaging.MulticastMessage(
                tokens=batch_tokens, notification=messaging.Notification(title=title, body=body),
                data={**{str(k): str(v) for k, v in data.items()}, 'notificationId': notification_ref.id, 'recipientId': uid},
                android=messaging.AndroidConfig(priority='high', ttl=ttl, notification=messaging.AndroidNotification(
                    tag=notification_ref.id, channel_id='haemophilia_notifications', sound='default')),
                apns=messaging.APNSConfig(headers={'apns-collapse-id': hashlib.sha256(notification_ref.id.encode()).hexdigest(), 'apns-priority': '10',
                    'apns-expiration': str(int((now + ttl).timestamp()))}, payload=messaging.APNSPayload(messaging.Aps(sound='default'))),
            ))
            for token, response in zip(batch_tokens, result.responses):
                if response.success:
                    delivered.add(token)
                    continue
                if isinstance(response.exception, messaging.UnregisteredError):
                    invalid_tokens.append(token)
                else:
                    failures = True
            notification_ref.update({'deliveredTokens': list(delivered)})
        if invalid_tokens:
            _db().collection('users').document(uid).update({'fcmTokens': firestore.ArrayRemove(invalid_tokens)})
        if failures:
            raise RuntimeError('Some notification deliveries failed; retry required.')
        notification_ref.update({'pushStatus': 'sent', 'pushSentAt': firestore.SERVER_TIMESTAMP})
    except Exception:
        notification_ref.update({'pushStatus': 'retry'})
        logging.exception('Push delivery failed for notification %s', notification_ref.id)
        raise


@firestore.transactional
def _claim(transaction, ref, lease, now):
    data = ref.get(transaction=transaction).to_dict() or {}
    if data.get('read') is True or data.get('pushStatus') in ('sent', 'no_devices', 'inactive', 'obsolete', 'read'):
        return False
    if data.get('pushStatus') == 'sending' and data.get('pushLeaseAt', now) > now - timedelta(minutes=2):
        raise RuntimeError('Notification delivery is in progress; retry later.')
    transaction.update(ref, {'pushStatus': 'sending', 'pushLease': lease, 'pushLeaseAt': now})
    return True


@retrying_firestore_trigger(firestore_fn.on_document_created(document='supportTickets/{ticketId}/messages/{messageId}'))
def notify_support_reply(event: firestore_fn.Event[firestore_fn.DocumentSnapshot | None]) -> None:
    if event.data is None:
        return
    ticket = _db().collection('supportTickets').document(event.params['ticketId']).get().to_dict() or {}
    message = event.data.to_dict() or {}
    owner = ticket.get('userId')
    if not owner:
        return
    sender = message.get('senderId')
    profile = _db().collection('users').document(sender).get().to_dict() if sender else None
    owner_profile = _db().collection('users').document(owner).get().to_dict() or {}
    if not profile or profile.get('accountActive') is False or owner_profile.get('accountActive') is False:
        return
    if sender != owner and profile.get('role') != 'admin':
        return
    if message.get('senderId') == owner:
        recipients = [doc.id for doc in _db().collection('users').where(filter=FieldFilter('role', '==', 'admin')).stream()]
    else:
        recipients = [owner]
    for uid in recipients:
        ref = _db().collection('users').document(uid).collection('notifications').document('support_' + event.params['ticketId'] + '_' + event.params['messageId'])
        if ref.get().exists:
            continue
        _create_notification_once(_db().transaction(), ref, {'senderId': message.get('senderId'), 'read': False, 'title': 'Support message', 'body': 'Open the app to read a help message.', 'createdAt': firestore.SERVER_TIMESTAMP,
                 'data': {'type': 'support', 'ticketId': event.params['ticketId']}})


@retrying_firestore_trigger(firestore_fn.on_document_created(document='users/{userId}'))
def notify_admins_new_patient(event: firestore_fn.Event[firestore_fn.DocumentSnapshot | None]) -> None:
    if event.data is None:
        return
    patient = event.data.to_dict() or {}
    if patient.get('role') != 'patient' or patient.get('accountActive') is False:
        return
    patient_id = event.params['userId']
    for admin in _db().collection('users').where(filter=FieldFilter('role', '==', 'admin')).stream():
        if (admin.to_dict() or {}).get('accountActive') is False:
            continue
        ref = admin.reference.collection('notifications').document('new_patient_' + patient_id)
        _create_notification_once(_db().transaction(), ref, {
            'senderId': patient_id, 'read': False,
            'title': 'New patient registered',
            'body': 'Open the app to review the new patient.',
            'createdAt': firestore.SERVER_TIMESTAMP,
            'data': {'type': 'new_patient', 'patientId': patient_id},
        })


@firestore.transactional
def _create_notification_once(transaction, ref, payload):
    if not ref.get(transaction=transaction).exists:
        transaction.set(ref, payload)


@retrying_firestore_trigger(firestore_fn.on_document_updated(document='users/{userId}'))
def synchronize_patient_transfer(event: firestore_fn.Event[firestore_fn.Change[firestore_fn.DocumentSnapshot]]) -> None:
    before, after = event.data.before.to_dict() or {}, event.data.after.to_dict() or {}
    if before.get('doctorId') == after.get('doctorId'):
        return
    uid = event.params['userId']
    # Use current ownership, so an older retry cannot undo a newer transfer.
    for session in _db().collection('assessmentSessions').where(filter=FieldFilter('patientId', '==', uid)).stream():
        _route_session(_db().transaction(), session.reference, uid)
    for schedule in _db().collection('exerciseSchedules').where(filter=FieldFilter('patientId', '==', uid)).where(filter=FieldFilter('status', '==', 'scheduled')).stream():
        _cancel_old_schedule(_db().transaction(), schedule.reference, uid)


@firestore.transactional
def _route_session(transaction, ref, patient_id):
    patient = _db().collection('users').document(patient_id).get(transaction=transaction).to_dict() or {}
    session = ref.get(transaction=transaction).to_dict()
    if session and session.get('doctorId') != patient.get('doctorId'):
        transaction.update(ref, {'originalDoctorId': session.get('originalDoctorId', session.get('doctorId')), 'doctorId': patient.get('doctorId')})


@firestore.transactional
def _cancel_old_schedule(transaction, ref, patient_id):
    patient = _db().collection('users').document(patient_id).get(transaction=transaction).to_dict() or {}
    schedule = ref.get(transaction=transaction).to_dict() or {}
    if schedule.get('status') == 'scheduled' and schedule.get('doctorId') != patient.get('doctorId'):
        transaction.update(ref, {'status': 'cancelled', 'updatedAt': firestore.SERVER_TIMESTAMP})


@retrying_firestore_trigger(firestore_fn.on_document_written(document='assessmentSessions/{sessionId}'))
def generate_session_report(event: firestore_fn.Event[firestore_fn.Change[firestore_fn.DocumentSnapshot | None]]) -> None:
    after = event.data.after
    if after is None or not after.exists or after.to_dict().get('status') not in ('paused', 'completed'):
        return
    _refresh_report(_db().transaction(), after.reference)


@retrying_firestore_trigger(firestore_fn.on_document_created(document='users/{patientId}/assessments/{repId}'))
def refresh_report_after_rep(event: firestore_fn.Event[firestore_fn.DocumentSnapshot | None]) -> None:
    if event.data is None:
        return
    session_id = (event.data.to_dict() or {}).get('sessionId')
    if session_id:
        _refresh_report(_db().transaction(), _db().collection('assessmentSessions').document(session_id))


@firestore.transactional
def _refresh_report(transaction, ref):
    session = ref.get(transaction=transaction).to_dict() or {}
    if session.get('status') not in ('paused', 'completed') or not session.get('patientId'):
        return
    rows = [rep.to_dict() for rep in _db().collection('users').document(session['patientId']).collection('assessments').where(filter=FieldFilter('sessionId', '==', ref.id)).stream(transaction=transaction)]
    report = build_session_report(session, rows)
    # This equality guard prevents the report write from triggering a loop.
    if session.get('report') != report:
        transaction.update(ref, {'report': report, 'reportGeneratedAt': firestore.SERVER_TIMESTAMP})


@retrying_firestore_trigger(firestore_fn.on_document_created(document='conversations/{conversationId}/messages/{messageId}'))
def notify_chat_message(event: firestore_fn.Event[firestore_fn.DocumentSnapshot | None]) -> None:
    if event.data is None:
        return
    message = event.data.to_dict() or {}
    # Legacy migration records are already read by both participants.
    if message.get('readByPatient') is True and message.get('readByDoctor') is True:
        return
    patient_id, doctor_id = message.get('patientId'), message.get('doctorId')
    sender, recipient = message.get('senderId'), message.get('receiverId')
    if not patient_id or not doctor_id or sender not in (patient_id, doctor_id) or recipient not in (patient_id, doctor_id) or sender == recipient:
        return
    patient = _db().collection('users').document(patient_id).get().to_dict()
    doctor = _db().collection('users').document(doctor_id).get().to_dict()
    data = {'type': 'new_message', 'patientId': patient_id, 'doctorId': doctor_id, 'conversationId': event.params['conversationId']}
    if not notification_is_current(data, recipient, patient, doctor, None, datetime.now(timezone.utc)):
        return
    ref = _db().collection('users').document(recipient).collection('notifications').document('message_' + event.params['conversationId'] + '_' + event.params['messageId'])
    title, body = notification_copy('new_message', (patient if recipient == patient_id else doctor).get('language', 'en'))
    _create_notification_once(_db().transaction(), ref, {'senderId': sender, 'read': False, 'title': title, 'body': body,
        'createdAt': firestore.SERVER_TIMESTAMP, 'data': data})


@retrying_firestore_trigger(firestore_fn.on_document_written(document='exerciseAssignments/{patientId}'))
def notify_immediate_assignment(event: firestore_fn.Event[firestore_fn.Change[firestore_fn.DocumentSnapshot | None]]) -> None:
    after = event.data.after
    if after is None or not after.exists:
        return
    assignment = after.to_dict() or {}
    assignment_id = assignment.get('assignmentId')
    # Scheduled occurrences already have a deterministic schedule notification.
    if not assignment_id or assignment.get('scheduleId') or assignment.get('status') != 'assigned':
        return
    patient_id, doctor_id = event.params['patientId'], assignment.get('doctorId')
    patient = _db().collection('users').document(patient_id).get().to_dict()
    doctor = _db().collection('users').document(doctor_id).get().to_dict() if doctor_id else None
    data = {'type': 'session_assigned', 'patientId': patient_id, 'doctorId': doctor_id, 'assignmentId': assignment_id}
    now = datetime.now(timezone.utc)
    current = after.reference.get().to_dict() or {}
    if current.get('assignmentId') != assignment_id or not notification_is_current(data, patient_id, patient, doctor, current, now):
        return
    start = current.get('scheduledAt')
    if start is not None and start > now:
        return
    ref = _db().collection('users').document(patient_id).collection('notifications').document('assignment_' + assignment_id)
    title, body = notification_copy('session_assigned', patient.get('language', 'en'))
    _create_notification_once(_db().transaction(), ref, {'senderId': doctor_id, 'read': False, 'title': title, 'body': body,
        'createdAt': firestore.SERVER_TIMESTAMP, 'data': data})


@retrying_firestore_trigger(firestore_fn.on_document_updated(document='users/{userId}'))
def dismiss_processed_patient_alerts(event: firestore_fn.Event[firestore_fn.Change[firestore_fn.DocumentSnapshot]]) -> None:
    before, after = event.data.before.to_dict() or {}, event.data.after.to_dict() or {}
    if after.get('role') != 'patient' or (before.get('doctorId') == after.get('doctorId') and before.get('accountActive') == after.get('accountActive')):
        return
    current = event.data.after.reference.get().to_dict() or {}
    if current.get('accountActive') is not False and not current.get('doctorId'):
        return
    for admin in _db().collection('users').where(filter=FieldFilter('role', '==', 'admin')).stream():
        ref = admin.reference.collection('notifications').document('new_patient_' + event.params['userId'])
        if ref.get().exists:
            ref.update({'read': True, 'pushStatus': 'obsolete'})
