"""Integration checks against the local demo Firestore emulator only."""
import os
import unittest
from inspect import unwrap
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from uuid import uuid4
from unittest.mock import patch
from google.auth.credentials import AnonymousCredentials
from google.cloud.firestore import Client
import main


@unittest.skipUnless(os.environ.get('FIRESTORE_EMULATOR_HOST') == '127.0.0.1:8089', 'Start the local demo Firestore emulator first.')
class ServerEmulatorTests(unittest.TestCase):
    def setUp(self):
        self.db = Client(project='demo-hemo-workflow', credentials=AnonymousCredentials())
        self.db_patch = patch.object(main, '_db', lambda: self.db)
        self.db_patch.start()
        self.addCleanup(self.db_patch.stop)
        self.now = datetime.now(timezone.utc)
        self.suffix = uuid4().hex
        self.patient = 'P' + self.suffix
        self.doctor = 'D' + self.suffix
        self.patient_ref = self.db.collection('users').document(self.patient)
        self.patient_ref.set({'role':'patient','doctorId':self.doctor,'accountActive':True,'language':'hi','fcmTokens':['test-token']})
        self.db.collection('users').document(self.doctor).set({'role':'doctor','isApproved':True,'accountActive':True})
        self.assignment = self.db.collection('exerciseAssignments').document(self.patient)
        self.schedule = self.db.collection('exerciseSchedules').document(self.suffix)
        self.schedule.set({'patientId':self.patient,'doctorId':self.doctor,'status':'scheduled','seriesId':self.suffix,'scheduledAt':self.now-timedelta(minutes=1),'expiresAt':self.now+timedelta(hours=1),'sessionName':'Demo exercise','exercises':[{'exercise':'assisted_shoulder_flexion','targetCorrectReps':3}], 'exerciseProgress':[{'exercise':'assisted_shoulder_flexion','completedTotalReps':0,'completedCorrectReps':0}]})

    def test_activation_transaction_creates_one_assignment_and_notification(self):
        main._activate(self.db.transaction(),self.schedule,self.now)
        main._activate(self.db.transaction(),self.schedule,self.now)
        self.assertEqual(self.assignment.get().to_dict()['scheduleId'],self.suffix)
        self.assertEqual(self.schedule.get().to_dict()['status'],'activated')
        notices=list(self.patient_ref.collection('notifications').stream())
        self.assertEqual(len(notices),1)
        self.assertIn('सत्र',notices[0].to_dict()['title'])
        notice = notices[0]
        event = SimpleNamespace(data=notice, params={'userId': self.patient, 'notificationId': notice.id})
        result = SimpleNamespace(responses=[SimpleNamespace(success=True)])
        with patch.object(main.messaging, 'send_each_for_multicast', return_value=result) as sender:
            unwrap(main.dispatch_notification)(event)
            sender.assert_called_once()
            self.assertEqual(sender.call_args.args[0].data['type'], 'session_assigned')

    def test_flexible_session_handoff_waits_for_started_recording(self):
        start = self.now - timedelta(hours=4)
        self.schedule.update({'sessionPolicy': 2, 'scheduledAt': start,
                              'expiresAt': start + timedelta(hours=24)})
        next_schedule = self.db.collection('exerciseSchedules').document(self.suffix + '_next')
        next_start = self.now + timedelta(minutes=5)
        next_schedule.set({**self.schedule.get().to_dict(), 'scheduledAt': next_start,
                           'expiresAt': next_start + timedelta(hours=24)})
        main._activate(self.db.transaction(), self.schedule, self.now)
        self.assertEqual(self.assignment.get().to_dict()['nextScheduleId'], next_schedule.id)
        self.assignment.update({'status': 'paused', 'startedAt': self.now, 'totalCompletedReps': 2})
        main._expire_assignment(self.db.transaction(), self.assignment, next_start)
        main._activate(self.db.transaction(), next_schedule, next_start)
        self.assertEqual(self.assignment.get().to_dict()['status'], 'paused')
        self.assertEqual(next_schedule.get().to_dict()['status'], 'scheduled')

        finish = self.now + timedelta(hours=1)
        main._expire_assignment(self.db.transaction(), self.assignment, finish)
        main._activate(self.db.transaction(), next_schedule, finish)
        self.assertEqual(self.assignment.get().to_dict()['scheduleId'], next_schedule.id)
        archive = self.assignment.collection('archive').document(self.schedule.id).get().to_dict()
        self.assertEqual(archive['status'], 'expired')
        self.assertEqual(archive['totalCompletedReps'], 2)

    def test_chat_push_routes_in_both_directions(self):
        doctor_ref = self.db.collection('users').document(self.doctor)
        doctor_ref.update({'fcmTokens': ['doctor-token']})
        result = SimpleNamespace(responses=[SimpleNamespace(success=True)])
        for recipient, sender, token in (
            (self.patient_ref, self.doctor, 'test-token'),
            (doctor_ref, self.patient, 'doctor-token'),
        ):
            notice = recipient.collection('notifications').document('chat-demo')
            notice.set({'senderId': sender, 'read': False, 'data': {
                'type': 'new_message', 'patientId': self.patient, 'doctorId': self.doctor,
            }})
            event = SimpleNamespace(data=notice.get(), params={'userId': recipient.id, 'notificationId': notice.id})
            with patch.object(main.messaging, 'send_each_for_multicast', return_value=result) as transport:
                unwrap(main.dispatch_notification)(event)
                transport.assert_called_once()
                payload = transport.call_args.args[0]
                self.assertEqual(payload.tokens, [token])
                self.assertEqual(payload.data['recipientId'], recipient.id)
                self.assertEqual(payload.notification.title, main.notification_copy('new_message', 'hi' if recipient.id == self.patient else 'en')[0])

    def test_active_assignment_is_not_overwritten(self):
        self.assignment.set({'status':'paused','sessionId':'existing','scheduledAt':self.now,'totalCompletedReps':7})
        main._activate(self.db.transaction(),self.schedule,self.now)
        self.assertEqual(self.assignment.get().to_dict()['totalCompletedReps'],7)
        self.assertEqual(self.schedule.get().to_dict()['status'],'scheduled')

    def test_expiry_reminder_sends_once_with_assignment_deadline(self):
        self.assignment.set({
            'patientId': self.patient, 'doctorId': self.doctor,
            'assignmentId': 'warning-demo', 'status': 'paused',
            'scheduledAt': self.now - timedelta(minutes=45),
            'expiresAt': self.now + timedelta(hours=2),
        })
        main._expire_assignment(self.db.transaction(), self.assignment, self.now - timedelta(seconds=1))
        notices = self.patient_ref.collection('notifications')
        self.assertEqual(list(notices.stream()), [])
        main._expire_assignment(self.db.transaction(), self.assignment, self.now)
        main._expire_assignment(self.db.transaction(), self.assignment, self.now)
        saved = list(notices.stream())
        self.assertEqual(len(saved), 1)
        notice = saved[0]
        self.assertEqual(notice.to_dict()['data']['type'], 'session_expiring')
        self.assertEqual(notice.to_dict()['data']['assignmentKey'], 'warning-demo')
        event = SimpleNamespace(data=notice, params={'userId': self.patient, 'notificationId': notice.id})
        result = SimpleNamespace(responses=[SimpleNamespace(success=True)])
        with patch.object(main.messaging, 'send_each_for_multicast', return_value=result) as sender:
            unwrap(main.dispatch_notification)(event)
            sender.assert_called_once()
            push = sender.call_args.args[0]
            self.assertEqual(push.android.notification.sound, 'default')
            self.assertTrue(timedelta(minutes=14) <= push.android.ttl <= timedelta(minutes=15))

    def test_expiry_reminder_is_suppressed_if_session_finishes(self):
        self.assignment.set({
            'patientId': self.patient, 'doctorId': self.doctor,
            'assignmentId': 'done-demo', 'status': 'in_progress',
            'scheduledAt': self.now - timedelta(minutes=46),
        })
        main._expire_assignment(self.db.transaction(), self.assignment, self.now)
        notice, = self.patient_ref.collection('notifications').stream()
        self.assignment.update({'status': 'completed'})
        event = SimpleNamespace(data=notice, params={'userId': self.patient, 'notificationId': notice.id})
        with patch.object(main.messaging, 'send_each_for_multicast') as sender:
            unwrap(main.dispatch_notification)(event)
            sender.assert_not_called()
        self.assertEqual(notice.reference.get().to_dict()['pushStatus'], 'obsolete')

    def test_expiration_archives_once_and_preserves_recording_before_next_activation(self):
        session = self.db.collection('assessmentSessions').document(self.patient + '_old')
        session.set({'patientId':self.patient,'doctorId':self.doctor,'status':'paused','totalReps':7})
        self.assignment.set({'patientId':self.patient,'doctorId':self.doctor,'assignmentId':'old',
                             'status':'paused','sessionId':session.id,'scheduledAt':self.now-timedelta(hours=1),
                             'expiresAt':self.now+timedelta(days=1),'totalCompletedReps':7})
        main._expire_assignment(self.db.transaction(), self.assignment, self.now)
        main._expire_assignment(self.db.transaction(), self.assignment, self.now)
        archived = list(self.assignment.collection('archive').stream())
        self.assertEqual(len(archived), 1)
        self.assertEqual(archived[0].to_dict()['totalCompletedReps'], 7)
        self.assertEqual(session.get().to_dict()['status'], 'expired')
        main._activate(self.db.transaction(), self.schedule, self.now)
        self.assertEqual(self.assignment.get().to_dict()['status'], 'assigned')
        self.assertEqual(archived[0].reference.get().to_dict()['status'], 'expired')

    def test_transfer_routing_and_old_schedule_cancellation_use_current_profile(self):
        session=self.db.collection('assessmentSessions').document(self.patient+'_session')
        session.set({'patientId':self.patient,'doctorId':self.doctor,'status':'paused','totalReps':7})
        self.patient_ref.update({'doctorId':'replacement'})
        main._route_session(self.db.transaction(),session,self.patient)
        main._cancel_old_schedule(self.db.transaction(),self.schedule,self.patient)
        result=session.get().to_dict()
        self.assertEqual(result['doctorId'],'replacement')
        self.assertEqual(result['originalDoctorId'],self.doctor)
        self.assertEqual(result['totalReps'],7)
        self.assertEqual(self.schedule.get().to_dict()['status'],'cancelled')

    def test_report_transaction_preserves_cumulative_totals_and_does_not_loop(self):
        session_id=self.patient+'_session'
        session=self.db.collection('assessmentSessions').document(session_id)
        session.set({'patientId':self.patient,'doctorId':self.doctor,'status':'paused','totalReps':7,'totalCorrectReps':5})
        for number in range(1,8):
            self.patient_ref.collection('assessments').document(str(number)).set({'sessionId':session_id,'repNumber':number,'form':'correct' if number<=5 else 'incorrect','score':80,'rangeOfMotion':95})
        main._refresh_report(self.db.transaction(),session)
        saved=session.get()
        self.assertEqual(saved.to_dict()['report']['totalReps'],7)
        self.assertEqual(saved.to_dict()['report']['averageScore'],80)
        main._refresh_report(self.db.transaction(),session)
        self.assertEqual(session.get().update_time,saved.update_time)

    def test_retry_notification_does_not_resend_successful_tokens(self):
        notice=self.patient_ref.collection('notifications').document('retry')
        notice.set({'data':{'type':'support','ticketId':'demo'},'pushStatus':'retry','deliveredTokens':['already-sent']})
        self.patient_ref.update({'fcmTokens':['already-sent','retry-token']})
        event=SimpleNamespace(data=notice.get(),params={'userId':self.patient,'notificationId':'retry'})
        result=SimpleNamespace(responses=[SimpleNamespace(success=True)])
        with patch.object(main.messaging,'send_each_for_multicast',return_value=result) as sender:
            main.dispatch_notification.__wrapped__(event)
            self.assertEqual(sender.call_args.args[0].tokens,['retry-token'])
            main.dispatch_notification.__wrapped__(event)
            self.assertEqual(sender.call_count,1)
        self.assertEqual(notice.get().to_dict()['pushStatus'],'sent')

    def test_all_firestore_event_manifests_enable_retries(self):
        for name in ('dispatch_notification','notify_support_reply','synchronize_patient_transfer','generate_session_report','refresh_report_after_rep'):
            self.assertTrue(getattr(main,name).__firebase_endpoint__.eventTrigger['retry'])

    def test_doctor_creation_rejects_non_admin_without_creating_auth_user(self):
        request=SimpleNamespace(auth=SimpleNamespace(uid=self.patient),data={})
        with patch.object(main.auth,'create_user') as create:
            with self.assertRaises(main.https_fn.HttpsError):
                unwrap(main.create_doctor_account)(request)
            create.assert_not_called()

    def test_admin_doctor_creation_is_idempotent_and_stores_no_password(self):
        self.patient_ref.update({'role':'admin'})
        data={'name':'Doctor Example','email':'doctor@example.com','phoneNumber':'9876543210','registrationNumber':'REG-123','qualification':'MPT','specialization':'Physiotherapy','hospital':'Example hospital','password':'River!Cloud72#Quartz','requestId':self.suffix}
        request=SimpleNamespace(auth=SimpleNamespace(uid=self.patient,token={'auth_time':int(self.now.timestamp())}),data=data)
        with patch.object(main.auth,'create_user') as create:
            first=unwrap(main.create_doctor_account)(request)
            second=unwrap(main.create_doctor_account)(request)
            self.assertEqual(first,second)
            self.assertEqual(create.call_count,1)
        profile=self.db.collection('users').document(first['uid']).get().to_dict()
        self.assertNotIn('password',profile)
        self.assertNotIn('consentVersion',profile)
        self.assertEqual(profile['role'],'doctor')


if __name__=='__main__':
    unittest.main()
