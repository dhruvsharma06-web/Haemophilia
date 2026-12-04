import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../utils/admin_account_policy.dart';
import 'auth_service.dart';
import 'local_test_config.dart';

class AdminService {
  final _db = LocalTestConfig.database;
  ({String actor, String email, String uid})? _pendingDoctor;

  Future<void> createDoctor(Map<String, String> details) async {
    final admin = LocalTestConfig.auth.currentUser;
    if (admin == null) throw StateError('Please sign in.');
    final users = _db.collection('users');
    final profile =
        (await users
                .doc(admin.uid)
                .get(const GetOptions(source: Source.server)))
            .data();
    if (profile == null ||
        profile['role'] != 'admin' ||
        !countsAsActiveUser(profile)) {
      throw StateError('Administrator access required.');
    }
    final authTime = await AuthService.authTimeOf(admin);
    final validAfter = profile['sessionValidAfter'];
    if (authTime == null || (validAfter is num && authTime < validAfter)) {
      throw StateError('Your sign-in has expired. Please sign in again.');
    }

    final email = details['email']!.trim().toLowerCase();
    final pending = _pendingDoctor;
    if (pending != null &&
        (pending.email != email || pending.actor != admin.uid)) {
      throw StateError(
        'Finish saving the previous doctor account before creating another.',
      );
    }
    final audit = _db.collection('adminAudit');
    // Account creation signs the new user into this temporary Auth instance.
    // Firestore continues to use the original administrator session.
    final isolatedApp = await Firebase.initializeApp(
      name: 'doctor-registration-${audit.doc().id}',
      options: LocalTestConfig.app.options,
    );
    try {
      final auth = FirebaseAuth.instanceFor(app: isolatedApp);
      if (LocalTestConfig.enabled) {
        await auth.useAuthEmulator(LocalTestConfig.host, 9099);
      }
      if (kIsWeb) await auth.setPersistence(Persistence.NONE);
      final password = details['password']!;
      final credential = pending == null
          ? await auth.createUserWithEmailAndPassword(
              email: email,
              password: password,
            )
          : await auth.signInWithEmailAndPassword(
              email: email,
              password: password,
            );
      final uid = credential.user?.uid;
      if (uid == null || (pending != null && uid != pending.uid)) {
        throw StateError(
          'Could not confirm the doctor account. Please check the initial password.',
        );
      }
      // Keep the UID across retries in this form if Firestore's response is lost.
      _pendingDoctor = (actor: admin.uid, email: email, uid: uid);
      final doctorRef = users.doc(uid);
      final auditRef = audit.doc('create_$uid');
      await _db.runTransaction((transaction) async {
        final doctor = (await transaction.get(doctorRef)).data();
        if (doctor != null) {
          final created = (await transaction.get(auditRef)).data();
          if (created?['actorId'] == admin.uid &&
              doctor['email'] == email &&
              doctor['role'] == 'doctor' &&
              doctor['isApproved'] == true &&
              countsAsActiveUser(doctor)) {
            return;
          }
          throw StateError(
            'An account already exists with this email address.',
          );
        }
        transaction.set(doctorRef, {
          for (final key in [
            'name',
            'phoneNumber',
            'registrationNumber',
            'qualification',
            'specialization',
            'hospital',
          ])
            key: details[key]!.trim(),
          'uid': uid,
          'email': email,
          'role': 'doctor',
          'isApproved': true,
          'accountActive': true,
          'status': 'approved',
          'createdBy': admin.uid,
          'approvedBy': admin.uid,
          'createdAt': FieldValue.serverTimestamp(),
          'approvalUpdatedAt': FieldValue.serverTimestamp(),
        });
        transaction.set(auditRef, {
          'actorId': admin.uid,
          'userId': uid,
          'action': 'create_doctor',
          'createdAt': FieldValue.serverTimestamp(),
        });
      });
      _pendingDoctor = null;
    } on FirebaseAuthException catch (error) {
      if (error.code == 'email-already-in-use') {
        throw StateError('An account already exists with this email address.');
      }
      if (error.code == 'weak-password') {
        throw StateError('Please choose a stronger password.');
      }
      if (pending != null &&
          [
            'invalid-credential',
            'wrong-password',
            'invalid-login-credentials',
          ].contains(error.code)) {
        throw StateError(
          'Could not confirm the doctor account. Please check the initial password.',
        );
      }
      rethrow;
    } on FirebaseException {
      if (_pendingDoctor != null) {
        throw StateError(
          'The login was created, but the profile save could not be confirmed. Keep this form open and retry with the same email and password.',
        );
      }
      rethrow;
    } finally {
      try {
        await isolatedApp.delete();
      } on FirebaseException catch (error) {
        debugPrint(
          'Could not close doctor registration session: ${error.code}',
        );
      }
    }
  }

  Future<void> manageUser({
    required String uid,
    required String role,
    required bool active,
    String? doctorId,
    bool requireUnassigned = false,
  }) async {
    final actor = LocalTestConfig.auth.currentUser?.uid;
    if (actor == null) throw StateError('Please sign in.');
    final userRef = _db.collection('users').doc(uid);
    final assignmentRef = _db.collection('exerciseAssignments').doc(uid);
    await _db.runTransaction((tx) async {
      final actorDoc = await tx.get(_db.collection('users').doc(actor));
      final userDoc = await tx.get(userRef);
      final assignment = await tx.get(assignmentRef);
      if (actorDoc.data()?['role'] != 'admin' ||
          actorDoc.data()?['accountActive'] == false) {
        throw StateError('Administrator access required.');
      }
      if (!userDoc.exists) {
        throw StateError(
          'This record is no longer available. Refresh and try again.',
        );
      }
      if (uid == actor) {
        throw StateError(
          'Your own administrator account cannot be changed here.',
        );
      }
      if (!allowedManagedRoles(userDoc.data()?['role']?.toString() ?? '')
          .contains(role)) {
        throw StateError('Account type cannot be changed.');
      }
      if (doctorId != null) {
        final doctor = await tx.get(_db.collection('users').doc(doctorId));
        final d = doctor.data();
        if (d == null ||
            d['role'] != 'doctor' ||
            d['isApproved'] == false ||
            d['accountActive'] == false) {
          throw StateError('Select an active approved doctor.');
        }
      }
      final oldDoctor = userDoc.data()?['doctorId'];
      if (requireUnassigned &&
          oldDoctor != null &&
          oldDoctor.toString().trim().isNotEmpty) {
        throw StateError(
          'This patient already has a doctor. Refresh the patient list.',
        );
      }
      if (role == 'doctor') {
        for (final field in [
          'registrationNumber',
          'specialization',
          'hospital',
          'qualification',
        ]) {
          if (userDoc.data()?[field]?.toString().trim().isNotEmpty != true) {
            throw StateError(
              'Complete the doctor registration details before approval.',
            );
          }
        }
      }
      final newDoctor = role == 'patient' ? doctorId : null;
      tx.update(userRef, {
        'role': role,
        'accountActive': active,
        'isApproved': role == 'doctor' || role == 'admin',
        'status': !active
            ? 'inactive'
            : role == 'pending_doctor'
            ? 'pending_approval'
            : 'approved',
        'doctorId': newDoctor,
        'approvedBy': actor,
        'approvalUpdatedAt': FieldValue.serverTimestamp(),
        'rejectionReason': FieldValue.delete(),
        'removedAt': FieldValue.delete(),
      });
      if (assignment.exists && oldDoctor != newDoctor) {
        tx.update(assignmentRef, {
          'doctorId': newDoctor,
          'previousDoctorId': oldDoctor,
          'status': newDoctor == null
              ? 'cancelled'
              : assignment.data()?['status'] ?? 'cancelled',
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
      tx.set(_db.collection('adminAudit').doc(), {
        'actorId': actor,
        'userId': uid,
        'action': 'manage_user',
        'previousRole': userDoc.data()?['role'],
        'role': role,
        'previousDoctorId': oldDoctor,
        'doctorId': newDoctor,
        'accountActive': active,
        'createdAt': FieldValue.serverTimestamp(),
      });
      return oldDoctor != newDoctor;
    });
  }

  Future<void> restrictUser({
    required String uid,
    required String action,
    required String reason,
    bool requireUnassigned = false,
  }) async {
    final actor = LocalTestConfig.auth.currentUser?.uid;
    if (actor == null || uid == actor) {
      throw StateError(
        'Your own administrator account cannot be changed here.',
      );
    }
    if (!['rejected', 'removed'].contains(action) || reason.trim().isEmpty) {
      throw StateError('Enter a reason.');
    }
    final ref = _db.collection('users').doc(uid);
    await _db.runTransaction((tx) async {
      final administrator = await tx.get(_db.collection('users').doc(actor));
      final user = await tx.get(ref);
      if (administrator.data()?['role'] != 'admin' ||
          administrator.data()?['accountActive'] == false) {
        throw StateError('Administrator access required.');
      }
      if (!user.exists || user.data()?['role'] == 'admin') {
        throw StateError('This account cannot be removed here.');
      }
      if (requireUnassigned &&
          (user.data()?['role'] != 'patient' ||
              user.data()?['accountActive'] == false ||
              (user.data()?['doctorId']?.toString().trim().isNotEmpty ??
                  false))) {
        throw StateError(
          'This patient application has already been processed.',
        );
      }
      tx.update(ref, {
        'accountActive': false,
        'isApproved': false,
        'status': action,
        'rejectionReason': reason.trim(),
        'approvedBy': actor,
        'approvalUpdatedAt': FieldValue.serverTimestamp(),
        if (action == 'removed') 'removedAt': FieldValue.serverTimestamp(),
      });
      tx.set(_db.collection('adminAudit').doc(), {
        'actorId': actor,
        'userId': uid,
        'action': action,
        'reason': reason.trim(),
        'createdAt': FieldValue.serverTimestamp(),
      });
    });
  }
}
