import '../../services/local_test_config.dart';
import '../../utils/wireframe_style.dart';
import '../../utils/firebase_errors.dart';
import '../../widgets/app_text.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../../widgets/session_safety_dialog.dart';

import '../../services/assessment_history_service.dart';
import '../../services/local_pose_service.dart';
import '../../services/pose/web_pose_source.dart';
import '../../services/exercise_rules.dart';
import '../../services/local_rules_factory.dart';
import '../../services/patient_calibration.dart';
import '../../services/session_snapshot_service.dart';
import '../../widgets/exercise_thresholds.dart';
import '../../services/session_lifecycle_service.dart';
import '../../services/due_session_service.dart';
import '../../utils/schedule_utils.dart';
import '../../widgets/session_deadline.dart';
import '../../services/backend_config.dart';
import '../../services/notification_service.dart';
import '../../utils/app_localizations.dart';
import '../../utils/exercise_utils.dart';
import '../../utils/exercise_skip.dart';
import '../../widgets/skip_exercise_dialog.dart';
import '../../widgets/exercise_demo/exercise_demo_dialog.dart';

export '../../utils/wireframe_style.dart' show LiveLandmark;

/// Exercise to move to after [current] is completed or skipped: the next one
/// that is not already completed or skipped, or null when the session is done.
int? skipAdvanceTarget(List<Map<String, dynamic>> progress, int current) =>
    nextUnfinishedIndex(progress, current + 1);

/// Index a resumed session starts at: [start], moved past finished (completed
/// or skipped) exercises, never beyond the last entry.
int resumeIndex(List<Map<String, dynamic>> progress, int start) {
  var index = start;
  while (index < progress.length - 1 &&
      isExerciseFinished(progress[index]['status'])) {
    index++;
  }
  return index;
}

// ================================================================
// BACKGROUND ISOLATE FRAME CONVERSION (ULTRA-FAST YUV420 -> JPEG)
// ================================================================

class LiveAssessmentScreen extends StatefulWidget {
  final String exerciseName;

  final List<Map<String, dynamic>>? assignedExercises;

  final String? assignedDoctorId;

  final String? sessionName;

  final String? sessionId;

  final int initialExerciseIndex;

  final int initialCorrectReps;

  final int initialTotalReps;

  final int initialRepSequence;

  final List<Map<String, dynamic>>? initialExerciseProgress;

  const LiveAssessmentScreen({
    super.key,
    required this.exerciseName,
    this.assignedExercises,
    this.assignedDoctorId,
    this.sessionName,
    this.sessionId,
    this.initialExerciseIndex = 0,
    this.initialCorrectReps = 0,
    this.initialTotalReps = 0,
    this.initialRepSequence = 0,
    this.initialExerciseProgress,
  });

  bool get isAssignedSession =>
      assignedExercises != null && assignedExercises!.isNotEmpty;

  @override
  State<LiveAssessmentScreen> createState() => _LiveAssessmentScreenState();
}

class _LiveAssessmentScreenState extends State<LiveAssessmentScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  // ============================================================
  // CONFIGURATION
  // ============================================================

  static const Duration frameInterval = Duration(milliseconds: 66);

  // ============================================================
  // CAMERA
  // ============================================================

  CameraController? _controller;
  List<CameraDescription> _cameras = [];

  bool _initializing = true;
  bool _cameraReady = false;
  bool _streaming = false;

  // ============================================================
  // ON-DEVICE TRACKING
  // ============================================================

  final LocalPoseService _poseService = LocalPoseService();

  /// Web only (iPhone Safari / Chrome): browser pose source that replaces the
  /// camera plugin and the Android native bridge. Always null on Android.
  WebPoseSource? _webPose;
  WebPoseSource? _pendingWebPose;
  String? _webPoseExercise;
  ExerciseRulesAssessment? _rules;

  /// Patient-specific targets, loaded once per exercise before tracking starts.
  final Map<String, CalibrationResult> _calibrations = {};

  /// Representative frames for doctor review, chosen after each exercise.
  final SessionSnapshotCollector _snapshots = SessionSnapshotCollector();
  final Stopwatch _assessmentClock = Stopwatch()..start();
  int _poseGeneration = 0;
  double _processingIntervalMs = 66;
  int _processedPoses = 0;
  double _poseTimeTotalMs = 0;
  int _timedFrames = 0, _slowFrames = 0;
  double _worstFrameMs = 0;
  String? _repReviewFrame;
  bool _reviewFrameRequested = false;
  int _consecutiveFrameErrors = 0;

  bool _assessmentStarting = false;
  bool _assessmentReady = false;
  bool _retryingTracking = false;
  late final AnimationController _poseAnimation;
  List<LiveLandmark> _poseFrom = [];
  List<LiveLandmark> _poseTo = [];
  final _wireframe = WireframeTracker();
  Duration? _lastPoseReceived;
  Timer? _wireframeTimeout;
  String? _latestErrorFrame;

  Future<void> _retryConnection() async {
    if (!mounted ||
        !_safetyAccepted ||
        _retryingTracking ||
        _isExitingOrSaving ||
        _completed ||
        _backgroundPaused) {
      return;
    }
    _retryingTracking = true;
    try {
      await _stopLocalAssessment();
      if (!mounted || _terminalSession) return;
      if (!_hasCamera) await _initializeCamera();
      await _startTracking();
    } catch (e) {
      if (mounted) {
        setState(() {
          _assessmentReady = false;
          _connectionError = e is WebPoseUnavailable
              ? _webPoseErrorText(e)
              : firebaseErrorMessage(
                  e,
                  fallback: 'Could not start joint tracking. Please retry.',
                );
        });
      }
    } finally {
      _retryingTracking = false;
    }
  }

  Future<void> _startTracking() async {
    await _initializeLocalAssessment();
    if (!mounted || _terminalSession || !_assessmentReady) return;
    if (!_sessionStarted) await _startActiveSessionInFirestore();
    if (mounted) await _startImageStream();
  }

  String _connectionStatus = 'Starting joint tracking...';
  String? _connectionError;

  // ============================================================
  // FRAME CONTROL & BACKPRESSURE
  // ============================================================

  DateTime _lastPoseDispatched = DateTime.fromMillisecondsSinceEpoch(0);
  bool _processingFrame = false;
  DateTime _lastStatsUpdated = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastMovementStage = '';

  // ============================================================
  // LIVE AI STATE & POSE NOTIFIERS
  // ============================================================

  final ValueNotifier<List<LiveLandmark>> _landmarksNotifier =
      ValueNotifier<List<LiveLandmark>>([]);
  final ValueNotifier<String> _formNotifier = ValueNotifier<String>('Waiting');

  int _repCount = 0;

  String _form = 'Waiting';
  String _errorType = '';
  String _feedback = 'Position yourself in front of the camera.';

  double _score = 0;
  bool _scoreAvailable = false;
  Map<String, dynamic> _movementMetrics = {};
  double _rom = 0;
  String _speed = 'Waiting';
  DateTime _lastActiveSessionSync = DateTime.fromMillisecondsSinceEpoch(0);

  // Last completed rep returned by the backend.
  Map<String, dynamic>? _lastCompletedRep;

  final AssessmentHistoryService _historyService = AssessmentHistoryService();
  String? _lastSavedRepSignature;
  int _sessionRepSequence = 0;

  // Persistent session ID reused across pauses/resumes.
  late final String _sessionId;
  bool _isExitingOrSaving = false;
  List<Map<String, dynamic>> _exerciseProgress = [];
  String _resolvedDoctorId = '';
  String _resolvedPatientName = '';

  // ============================================================
  // ASSIGNED ASSESSMENT
  // ============================================================

  bool _assignedMode = false;
  bool _switchingExercise = false;
  bool _skipDialogOpen = false;
  bool _completed = false;
  bool _safetyAccepted = false;
  bool _sessionStarted = false;
  final List<Future<void>> _pendingRepWrites = [];
  Future<void> _progressWrites = Future<void>.value();
  bool _backgroundPaused = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _assignmentWatch;
  Timer? _deadlineTimer;
  DateTime? _assignmentDeadline;
  String? _assignmentKey;
  bool _terminalSession = false;
  bool _startingSession = false;

  void _watchAssignment() {
    final uid = LocalTestConfig.auth.currentUser?.uid;
    if (!_assignedMode || uid == null) return;
    _assignmentWatch = LocalTestConfig.database
        .collection('exerciseAssignments')
        .doc(uid)
        .snapshots()
        .listen(
          (doc) {
            if (!mounted ||
                _completed ||
                _terminalSession ||
                _startingSession ||
                doc.metadata.hasPendingWrites) {
              return;
            }
            final data = doc.data();
            if (data == null ||
                !assignmentAvailable(data, DateTime.now()) ||
                (_assignmentKey != null &&
                    _assignmentKey != assignmentKey(data))) {
              unawaited(
                _endUnavailableSession(
                  data?['status'] == 'cancelled' ? 'cancelled' : 'expired',
                ),
              );
              return;
            }
            _assignmentKey ??= assignmentKey(data);
            _setDeadline(sessionExpiry(data)!);
          },
          onError: (Object error) {
            debugPrint('Assignment status listener: $error');
          },
        );
  }

  void _setDeadline(DateTime deadline) {
    if (_assignmentDeadline != deadline && mounted) {
      setState(() => _assignmentDeadline = deadline);
    }
    _deadlineTimer?.cancel();
    _deadlineTimer = Timer(deadline.difference(DateTime.now()), () {
      if (!_startingSession) unawaited(_endUnavailableSession('expired'));
    });
  }

  Future<void> _endUnavailableSession(String reason) async {
    if (_terminalSession || _completed) return;
    _terminalSession = true;
    _completed = true;
    _isExitingOrSaving = true;
    _deadlineTimer?.cancel();
    try {
      if (kIsWeb) _webPose?.stop();
      if (_controller?.value.isStreamingImages == true) {
        await _controller!.stopImageStream();
      }
      await _stopLocalAssessment();
    } catch (e) {
      debugPrint('Stopping terminal session: $e');
    }
    final uid = LocalTestConfig.auth.currentUser?.uid;
    if (reason == 'expired' && uid != null) {
      try {
        await SessionLifecycleService().expire(uid);
      } catch (e) {
        debugPrint('Session expiry persistence: $e');
      }
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(
          tr(reason == 'cancelled' ? 'Session cancelled' : 'Session expired'),
        ),
        content: Text(
          tr(
            reason == 'cancelled' ? 'Your doctor cancelled this session.' : 'The session deadline has passed. Your recorded progress remains in history.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('OK')),
          ),
        ],
      ),
    );
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _backgroundPauseWrite = Future<void>.value();

  int _currentAssignedIndex = 0;
  int _currentCorrectReps = 0;
  int _currentTotalReps = 0;

  List<Map<String, dynamic>> _assignedExercises = [];

  // ============================================================
  // UI VIEW MODE (COMPACT / EXPANDED)
  // ============================================================

  bool _isCompactView = true;

  // ============================================================
  // LIFECYCLE
  // ============================================================

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_recordFrameTimings);
    WidgetsBinding.instance.addObserver(this);
    _poseAnimation = AnimationController(vsync: this, duration: frameInterval)
      ..addListener(() {
        if (_poseFrom.length != 33 || _poseTo.length != 33) return;
        final t = _poseAnimation.value;
        _landmarksNotifier.value = List.generate(
          33,
          (i) => LiveLandmark.blend(_poseFrom[i], _poseTo[i], t),
        );
      });

    _resolvedDoctorId = widget.assignedDoctorId ?? '';

    final user = LocalTestConfig.auth.currentUser;
    _sessionId = (widget.sessionId != null && widget.sessionId!.isNotEmpty)
        ? widget.sessionId!
        : (user != null
              ? '${user.uid}_${DateTime.now().millisecondsSinceEpoch}'
              : DateTime.now().microsecondsSinceEpoch.toString());

    if (widget.assignedExercises != null &&
        widget.assignedExercises!.isNotEmpty) {
      _assignedMode = true;

      _assignedExercises = widget.assignedExercises!
          .map((exercise) => Map<String, dynamic>.from(exercise))
          .toList();

      // Defensive sort so the live screen always follows the doctor's
      // intended sequence even if the caller did not pre-sort the list.
      _assignedExercises.sort(
        (a, b) => _toInt(a['order']).compareTo(_toInt(b['order'])),
      );

      final safeIndex = widget.initialExerciseIndex.clamp(
        0,
        _assignedExercises.length - 1,
      );
      _currentAssignedIndex = safeIndex;
      _currentCorrectReps = widget.initialCorrectReps;
      _currentTotalReps = widget.initialTotalReps;
      _sessionRepSequence = widget.initialRepSequence;
      final savedProgress = widget.initialExerciseProgress;
      _exerciseProgress = alignAssignedExerciseProgress(
        _assignedExercises,
        savedProgress,
      );
      if (savedProgress != null && savedProgress.isNotEmpty) {
        _currentAssignedIndex = resumeIndex(
          _exerciseProgress,
          _currentAssignedIndex,
        );
        final progress = _exerciseProgress[_currentAssignedIndex];
        _currentCorrectReps = _toInt(progress['completedCorrectReps']);
        _currentTotalReps = _toInt(progress['completedTotalReps']);
      }
      _repCount = _currentTotalReps;
      final current = _exerciseProgress[_currentAssignedIndex];
      if (!isExerciseFinished(current['status'])) {
        current['status'] = 'in_progress';
        current['completedCorrectReps'] = _currentCorrectReps;
        current['completedTotalReps'] = _currentTotalReps;
      }
    }

    if (!_assignedMode) {
      _currentCorrectReps = widget.initialCorrectReps;
      _currentTotalReps = widget.initialTotalReps;
      _sessionRepSequence = widget.initialRepSequence;
      _repCount = widget.initialTotalReps;
    }
    _watchAssignment();
    _initialize();
  }

  /// Side locked by the doctor for the current assigned exercise (null in
  /// practice mode or when no side was assigned).
  String? get _currentSide => sessionSide(
    assignedMode: _assignedMode,
    entry:
        (_assignedMode &&
            _currentAssignedIndex >= 0 &&
            _currentAssignedIndex < _assignedExercises.length)
        ? _assignedExercises[_currentAssignedIndex]
        : null,
  );

  /// Stage label, with the locked side appended only when one is assigned.
  String _stageText(String stage) {
    final label = ExerciseSide.activeLabel(
      _currentAssignedExercise(),
      _currentSide,
    );
    final base = movementStageLabel(stage);
    return label == null ? base : '$base · ${tr(label)}';
  }

  String _currentAssignedExercise() {
    if (!_assignedMode ||
        _assignedExercises.isEmpty ||
        _currentAssignedIndex >= _assignedExercises.length) {
      return widget.exerciseName;
    }

    return _assignedExercises[_currentAssignedIndex]['exercise']?.toString() ??
        widget.exerciseName;
  }

  int _currentAssignedTarget() {
    if (!_assignedMode ||
        _assignedExercises.isEmpty ||
        _currentAssignedIndex >= _assignedExercises.length) {
      return 0;
    }

    return _toInt(
      _assignedExercises[_currentAssignedIndex]['targetCorrectReps'],
    );
  }

  String _assignedExerciseDisplayName(String exercise) {
    return getExerciseDisplayName(exercise);
  }

  String _currentExerciseDisplayName() {
    if (!_assignedMode) {
      return widget.exerciseName;
    }

    return _assignedExerciseDisplayName(_currentAssignedExercise());
  }

  Future<void> _initialize() async {
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final accepted = await confirmSessionSafety(context);
      if (!mounted) return;
      if (!accepted) {
        await _popAssessment();
        return;
      }
      _safetyAccepted = true;
      await _poseService.keepScreenOn(true);
      if (!mounted || _terminalSession) return;
      await _initializeCamera();
      if (kIsWeb) await _keepScreenOn(true);
      await _startTracking();
    } catch (e) {
      debugPrint('Live assessment initialization error: $e');

      if (!mounted) return;

      setState(() {
        _initializing = false;
        _assessmentReady = false;
        _connectionError = e is WebPoseUnavailable
            ? _webPoseErrorText(e)
            : e is StateError
            ? tr(e.message.toString())
            : firebaseErrorMessage(
                e,
                fallback: 'Could not start joint tracking. Please retry.',
              );
      });
    } finally {
      if (mounted && _initializing) setState(() => _initializing = false);
    }
  }

  Future<void> _startActiveSessionInFirestore() async {
    if (!_assignedMode) {
      _sessionStarted = true;
      return;
    }
    final user = LocalTestConfig.auth.currentUser;
    if (user == null) throw StateError('Please sign in.');
    final patientId = user.uid;
    final db = LocalTestConfig.database;
    final assignmentRef = db.collection('exerciseAssignments').doc(patientId);
    final docRef = db.collection('assessmentSessions').doc(_sessionId);
    _startingSession = true;
    _deadlineTimer?.cancel();
    try {
      final initial = (await assignmentRef.get()).data();
      final next = initial == null
          ? null
          : await DueSessionService().nextOccurrence(patientId, initial);
      final result = await db.runTransaction((tx) async {
        final assignedData = (await tx.get(assignmentRef)).data();
        final now = DateTime.now();
        if (_terminalSession ||
            assignedData == null ||
            (_assignmentKey != null &&
                _assignmentKey != assignmentKey(assignedData)) ||
            (initial != null &&
                assignmentKey(initial) != assignmentKey(assignedData)) ||
            (assignedData['sessionId'] != null &&
                assignedData['sessionId'] != '' &&
                assignedData['sessionId'] != _sessionId)) {
          throw StateError('This session is no longer available.');
        }
        final confirmed = next == null
            ? null
            : await SessionLifecycleService().confirmSuccessor(
                tx,
                assignedData,
                [next],
              );
        if (!assignmentAvailable(
          assignedData,
          now,
          nextStart: confirmed?.start,
        )) {
          throw StateError('This session is no longer available.');
        }
        final userDoc = await tx.get(db.collection('users').doc(patientId));
        final userData = userDoc.data();
        final doctorId = userData?['doctorId']?.toString().trim() ?? '';
        if (doctorId.isEmpty ||
            userData?['accountActive'] == false ||
            assignedData['doctorId'] != doctorId) {
          throw StateError('An active doctor assignment is required.');
        }
        final name = userData?['name']?.toString() ?? user.displayName ?? '';
        final existingDoc = await tx.get(docRef);
        final alreadyExists = existingDoc.data()?['startedAt'] != null;
        final flexible = assignedData['sessionPolicy'] == flexibleSessionPolicy;
        final firstStart = flexible && assignedData['startedAt'] == null;
        final key = assignmentKey(assignedData);
        final deadline = firstStart
            ? now.add(sessionAvailability)
            : sessionExpiry(assignedData)!;

        tx.set(docRef, {
          'sessionId': _sessionId,
          'patientId': patientId,
          'patientName': name.isNotEmpty ? name : 'Patient',
          'doctorId': doctorId,
          'exercise': _currentExerciseDisplayName(),
          'sessionName': widget.sessionName ?? _currentExerciseDisplayName(),
          'status': 'active',
          'practice': !_assignedMode,
          'safetyConfirmedAt': FieldValue.serverTimestamp(),
          'recordingConsentVersion': '2026-10-02-v1',
          'scheduledAt':
              assignedData['scheduledAt'] ?? assignedData['createdAt'],
          'expiresAt': Timestamp.fromDate(deadline),
          'assignmentId': key,
          'currentRepCount': math.max(_repCount, _currentTotalReps),
          'currentScore': _score,
          'currentForm': _form,
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          if (alreadyExists)
            'resumedAt': FieldValue.serverTimestamp()
          else
            'startedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        tx.update(assignmentRef, {
          'status': 'in_progress',
          'sessionId': _sessionId,
          if (firstStart) 'startedAt': FieldValue.serverTimestamp(),
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
        return (key: key, doctorId: doctorId, name: name, deadline: deadline);
      });
      _assignmentKey = result.key;
      _resolvedDoctorId = result.doctorId;
      _resolvedPatientName = result.name;
      _sessionStarted = true;
      _setDeadline(result.deadline);
      // Read the committed server timestamp, including the first start.
      unawaited(
        assignmentRef
            .get()
            .then((doc) {
              final data = doc.data();
              if (mounted &&
                  !_completed &&
                  data != null &&
                  assignmentKey(data) == result.key &&
                  sessionExpiry(data) != null) {
                _setDeadline(sessionExpiry(data)!);
              }
            })
            .catchError((Object error) {
              debugPrint('Refreshing committed session deadline: $error');
            }),
      );
    } catch (e) {
      if (_assignmentDeadline != null && !_completed) {
        _setDeadline(_assignmentDeadline!);
      }
      debugPrint('Error initializing active session in Firestore: $e');
      rethrow;
    } finally {
      _startingSession = false;
    }
  }

  void _syncActiveSessionProgress({bool force = false}) {
    if (!_assignedMode) return;
    if (_completed ||
        _isExitingOrSaving ||
        _backgroundPaused ||
        !_safetyAccepted) {
      return;
    }
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastActiveSessionSync).inMilliseconds < 1500) {
      return;
    }
    _lastActiveSessionSync = now;

    final user = LocalTestConfig.auth.currentUser;
    if (user == null) return;
    final patientId = user.uid;

    final totalCorrect = _assignedMode
        ? _totalCompletedCorrectReps
        : _currentCorrectReps;
    final totalReps = _assignedMode
        ? _totalCompletedReps
        : math.max(_repCount, _currentTotalReps);
    final target = _totalTargetCorrectReps;
    final progressPct = target > 0
        ? (totalCorrect / target).clamp(0.0, 1.0) * 100
        : 0.0;

    final syncData = <String, dynamic>{
      'sessionId': _sessionId,
      'patientId': patientId,
      'exercise': _currentExerciseDisplayName(),
      'status': 'active',
      'currentRepCount': totalReps,
      'totalReps': totalReps,
      'totalCorrectReps': totalCorrect,
      'currentScore': _score,
      'currentForm': _form,
      'lastUpdatedAt': FieldValue.serverTimestamp(),
    };
    if (_resolvedDoctorId.isNotEmpty) {
      syncData['doctorId'] = _resolvedDoctorId;
    }
    if (_resolvedPatientName.isNotEmpty) {
      syncData['patientName'] = _resolvedPatientName;
    }

    final batch = LocalTestConfig.database.batch();
    batch.set(
      LocalTestConfig.database.collection('assessmentSessions').doc(_sessionId),
      syncData,
      SetOptions(merge: true),
    );

    if (_assignedMode) {
      batch.set(
        LocalTestConfig.database
            .collection('exerciseAssignments')
            .doc(patientId),
        {
          'status': 'in_progress',
          'sessionId': _sessionId,
          'currentExerciseIndex': _currentAssignedIndex,
          'currentExercise': _currentAssignedExercise(),
          'completedCorrectReps': totalCorrect,
          'totalCompletedReps': totalReps,
          'progressPercentage': progressPct,
          'exerciseProgress': _exerciseProgress
              .map((entry) => Map<String, dynamic>.from(entry))
              .toList(),
          'lastUpdatedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
    }
    _progressWrites = _progressWrites.then((_) => batch.commit()).catchError((
      Object e,
    ) {
      debugPrint('Could not sync session progress: $e');
    });
  }

  // ============================================================
  // CAMERA INITIALIZATION
  // ============================================================

  bool get _hasCamera => kIsWeb ? _webPose != null : _controller != null;

  Future<Uint8List?> _captureSnapshot({int maxSide = 640}) => kIsWeb
      ? (_webPose?.snapshot(maxSide: maxSide) ?? Future<Uint8List?>.value())
      : _poseService.snapshot(maxSide: maxSide);

  Future<Uint8List?> _captureReviewImage() => kIsWeb
      ? (_webPose?.reviewImage() ?? Future<Uint8List?>.value())
      : _poseService.reviewImage();

  Future<void> _keepScreenOn(bool enabled) async {
    if (kIsWeb) {
      try {
        await _webPose?.keepScreenOn(enabled);
      } catch (e) {
        debugPrint('Screen wake lock unavailable: $e');
      }
      return;
    }
    await _poseService.keepScreenOn(enabled);
  }

  /// WebPoseUnavailable messages already carry the patient-facing guidance,
  /// including how to allow the camera in Safari.
  String _webPoseErrorText(WebPoseUnavailable e) => e.message;

  /// Web: the engine lost the camera or the model mid-session and could not
  /// recover. Drop the source so Retry opens the camera again from scratch.
  void _onWebPoseFailed(WebPoseUnavailable error) {
    debugPrint('Web pose stopped: ${error.code}');
    _streaming = false;
    _webPose?.dispose();
    if (!mounted) {
      _webPose = null;
      return;
    }
    setState(() {
      _webPose = null;
      _webPoseExercise = null;
      _assessmentReady = false;
      _connectionError = _webPoseErrorText(error);
    });
  }

  /// Web: opens the browser camera and loads the pose model for the current
  /// exercise. The preview needs the frame size and lens from this step.
  Future<void> _initializeWebPose(String exercise) async {
    // Release the previous camera first (iOS allows one capture session). The
    // field stays set until the new source is ready so the preview does not
    // flash the error screen.
    _webPose?.dispose();
    final source = WebPoseSource();
    // Tracked while loading so leaving the screen mid-load releases the camera.
    _pendingWebPose = source;
    try {
      await source.initialize(exercise);
    } catch (_) {
      source.dispose();
      if (mounted) setState(() => _webPose = null);
      rethrow;
    } finally {
      if (identical(_pendingWebPose, source)) _pendingWebPose = null;
    }
    if (!mounted) {
      source.dispose();
      return;
    }
    setState(() {
      _webPose = source;
      _webPoseExercise = normalizeExerciseId(exercise);
      _cameraReady = true;
    });
  }

  Future<void> _initializeCamera() async {
    if (kIsWeb) {
      await _initializeWebPose(_currentAssignedExercise());
      return;
    }
    _cameras = await availableCameras();

    if (_cameras.isEmpty) {
      throw Exception('No camera was found.');
    }

    CameraDescription selectedCamera = _cameras.first;

    for (final camera in _cameras) {
      if (camera.lensDirection == CameraLensDirection.front) {
        selectedCamera = camera;
        break;
      }
    }

    final controller = CameraController(
      selectedCamera,
      ResolutionPreset.medium,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.yuv420,
    );

    try {
      await controller.initialize();
    } catch (_) {
      await controller.dispose();
      rethrow;
    }

    if (!mounted) {
      await controller.dispose();
      return;
    }

    setState(() {
      _controller = controller;
      _cameraReady = true;
    });
  }

  // ============================================================
  // ON-DEVICE TRACKING CONNECTION
  // ============================================================

  ExerciseRulesAssessment _createLocalRules(
    String exercise, {
    String hand = 'Left',
  }) {
    return createLocalRules(
      exercise,
      hand: hand,
      calibration: _calibrations[PatientCalibration.docId(
        exercise,
        _currentSide,
      )],
      side: _currentSide,
    );
  }

  /// Practice sessions always use standard targets. Never blocks for long:
  /// PatientCalibration.load times out and falls back to the standard rule.
  Future<void> _ensureCalibration(String exercise) async {
    final id = normalizeExerciseId(exercise);
    final side = _currentSide;
    final key = PatientCalibration.docId(id, side);
    if (!_assignedMode || _calibrations.containsKey(key)) return;
    _calibrations[key] = await PatientCalibration.load(id, side: side);
  }

  /// Uploads the chosen frames for the exercise that just ended, in the
  /// background, after tracking for it has stopped.
  void _storeSnapshots() {
    final exercise = _snapshots.exercise;
    final taken = _snapshots.take();
    if (!_assignedMode || exercise == null || taken.isEmpty) return;
    unawaited(
      SessionSnapshotService.store(
        exercise: exercise,
        sessionId: _sessionId,
        fresh: taken,
      ),
    );
  }

  Future<void> _initializeLocalAssessment() async {
    if (!mounted ||
        _terminalSession ||
        _assessmentStarting ||
        _assessmentReady) {
      return;
    }
    _assessmentStarting = true;
    final generation = _poseGeneration;
    var restartWebStream = false;
    if (mounted) {
      setState(() {
        _connectionStatus = 'Starting joint tracking...';
        _connectionError = null;
      });
    }
    try {
      final exercise = _currentAssignedExercise();
      if (kIsWeb) {
        // The browser source picks its model from the exercise at init time,
        // so reopen it only when the exercise changed.
        if (_webPose == null ||
            _webPoseExercise != normalizeExerciseId(exercise)) {
          // A new source has no callback yet; restart it once tracking is ready.
          restartWebStream = _streaming;
          _streaming = false;
          await _initializeWebPose(exercise);
        }
      } else {
        await _poseService.initialize(exercise);
      }
      await _ensureCalibration(exercise);
      if (!mounted || _terminalSession || generation != _poseGeneration) return;
      _rules = _createLocalRules(
        exercise,
        hand: initialHand(side: _currentSide, correctReps: _currentCorrectReps),
      );
      _poseGeneration++;
      _consecutiveFrameErrors = 0;
      _assessmentReady = true;
      setState(() => _connectionStatus = 'On-device tracking');
      if (restartWebStream) unawaited(_startImageStream());
    } catch (error) {
      _assessmentReady = false;
      if (mounted) {
        setState(
          () => _connectionError = error is WebPoseUnavailable
              ? _webPoseErrorText(error)
              : error is StateError
              ? tr(error.message.toString())
              : tr('Could not start joint tracking. Please retry.'),
        );
      }
    } finally {
      _assessmentStarting = false;
    }
  }

  Future<void> _stopLocalAssessment() async {
    _poseGeneration++;
    _assessmentReady = false;
    _clearWireframe();
    _rules?.resetTracking();
    _repReviewFrame = null;
    _reviewFrameRequested = false;
    if (kIsWeb) {
      _webPose?.reset();
    } else {
      await _poseService.reset();
    }
  }

  // ============================================================
  // ON-DEVICE TRACKING MESSAGE HANDLING
  // ============================================================

  void _handleAssessmentState(Map<String, dynamic> data) {
    if (_terminalSession) return;
    try {
      if (data['type'] == 'error') {
        debugPrint('Assessment error: ${data['message']}');

        if (mounted) {
          setState(() {
            _connectionStatus = 'Tracking error';
            _connectionError =
                data['message']?.toString() ?? 'Joint tracking unavailable';
          });
        }

        return;
      }

      if (data['type'] != 'live_state') {
        return;
      }

      final landmarksData = data['landmarks'];

      final List<LiveLandmark> newLandmarks = [];

      if (landmarksData is List) {
        for (final item in landmarksData) {
          newLandmarks.add(
            item is Map ? LiveLandmark.fromMap(item) : LiveLandmark.hidden,
          );
        }
      }

      final completedRep = data['completed_rep'];
      final bool hasCompletedRep = completedRep is Map;
      var advanceExercise = false;

      // State transition debugging (only emits when state actually changes)
      final String backendState = data['state']?.toString().toUpperCase() ?? '';
      if (backendState.isNotEmpty && backendState != _lastMovementStage) {
        if (backendState == 'RAISING') {
          debugPrint('[REP DEBUG] movement started');
        } else if (backendState == 'TOP') {
          debugPrint('[REP DEBUG] top reached');
        } else if (backendState == 'LOWERING') {
          debugPrint('[REP DEBUG] movement returned');
        }
        _lastMovementStage = backendState;
      }

      if (_isExitingOrSaving || _backgroundPaused || _completed) return;

      // Handle completed rep immediately and synchronously
      if (hasCompletedRep) {
        final form =
            completedRep['form']?.toString().toLowerCase() ??
            completedRep['label']?.toString().toLowerCase() ??
            completedRep['session_record']?['predicted_label']
                ?.toString()
                .toLowerCase() ??
            '';

        final bool correct =
            form == 'correct' ||
            (form.contains('correct') && !form.contains('incorrect'));

        _currentTotalReps++;
        if (correct) {
          _currentCorrectReps++;
        }

        final target = _currentAssignedTarget();

        debugPrint('[REP DEBUG] REP COMPLETED');
        debugPrint('[REP DEBUG] correct=$correct');
        if (kDebugMode) {
          debugPrint(
            'REP_METRICS ${jsonEncode({'exercise': data['exercise'], 'protocol': completedRep['movement_protocol'], 'hand': completedRep['hand'], 'side': ExerciseSide.recordValue(_currentAssignedExercise(), _currentSide), 'form': completedRep['form'], 'errors': completedRep['error_codes'], 'rom': completedRep['range_of_motion'], 'duration': completedRep['duration'], 'target_reached': completedRep['target_reached'], 'support_coverage': completedRep['support_coverage']})}',
          );
        }
        debugPrint('[REP DEBUG] total=$_currentTotalReps');
        debugPrint('[REP DEBUG] correct=$_currentCorrectReps');

        final completedExercise = _currentExerciseDisplayName();
        // Assignment progress is based on completed correct repetitions
        if (_assignedMode && !_switchingExercise && !_completed) {
          if (_currentAssignedIndex < _exerciseProgress.length) {
            _exerciseProgress[_currentAssignedIndex]['completedCorrectReps'] =
                _currentCorrectReps;
            _exerciseProgress[_currentAssignedIndex]['completedTotalReps'] =
                _currentTotalReps;
            if (_currentCorrectReps >= target && target > 0) {
              _exerciseProgress[_currentAssignedIndex]['status'] = 'completed';
            } else {
              _exerciseProgress[_currentAssignedIndex]['status'] =
                  'in_progress';
            }
          }

          if (target > 0 && _currentCorrectReps >= target) {
            advanceExercise = true;
          }
        }

        final rep = Map<String, dynamic>.from(completedRep);
        rep['patient_calibration'] = _rules?.calibration?.toMap();
        _sessionRepSequence++;
        final normalizedRepNumber = _sessionRepSequence;
        rep['rep_number'] = normalizedRepNumber;
        rep['exercise'] = completedExercise;
        final repSide = ExerciseSide.recordValue(
          _currentAssignedExercise(),
          _currentSide,
        );
        if (repSide != null) rep['side'] = repSide;

        final repSignature =
            '${_currentExerciseDisplayName()}_rep_${normalizedRepNumber}_${_sessionId}_${rep['score']}';
        if (repSignature != _lastSavedRepSignature) {
          _lastSavedRepSignature = repSignature;
          final write = _saveCompletedRepToHistory(rep);
          _pendingRepWrites.add(write);
          unawaited(write);
        }

        _lastCompletedRep = rep;
      }

      final errorImage =
          _errorFrameUrl(data) ??
          (hasCompletedRep
              ? _errorFrameUrl(Map<String, dynamic>.from(completedRep))
              : null);
      if (errorImage != null) _latestErrorFrame = errorImage;

      final newForm = data['form']?.toString() ?? _form;
      _formNotifier.value = _wireframe.formForFrame(
        liveForm: newForm,
        stage: backendState,
        tracking: data['tracking_valid'] != false,
        elapsed: _assessmentClock.elapsed,
        completedRepForm: hasCompletedRep
            ? completedRep['form']?.toString()
            : null,
      );
      _updateLandmarksAdaptive(newLandmarks);

      // 2. Extract stats & check if UI rebuild is needed
      final newRepCount = _toInt(data['rep_count'], defaultValue: _repCount);
      final bool repCountChanged = newRepCount != _repCount;
      final now = DateTime.now();
      final bool throttleElapsed =
          now.difference(_lastStatsUpdated).inMilliseconds >= 250;

      _score = _toDouble(data['score']);
      _scoreAvailable = data['score'] is num && (data['score'] as num).isFinite;
      _movementMetrics = {
        for (final key in [
          'angle',
          'duration',
          'smoothness',
          'state',
          'expected_hand',
          'minimum_angle',
          'maximum_angle',
          'return_completion',
          'detection_tolerances',
          'score_kind',
          'threshold_summary',
          'camera_view',
          'required_target',
          'required_left_target',
          'required_right_target',
          'left_range_of_motion',
          'right_range_of_motion',
          'target_reached',
          'target_hold_progress',
          'incorrect_step',
          'left_angle',
          'right_angle',
          'score_components',
          'tracking_metrics',
        ])
          key: data[key],
      };
      _rom = _toDouble(data['range_of_motion']);
      _speed = data['speed']?.toString() ?? 'Waiting';
      _errorType = data['error_type']?.toString() ?? '';
      _feedback =
          data['feedback']?.toString() ??
          'Keep following the exercise instructions.';
      _form = newForm;

      // Rebuild UI immediately when rep completes, rep count changes, or throttle interval elapsed
      if (hasCompletedRep ||
          errorImage != null ||
          repCountChanged ||
          throttleElapsed) {
        _lastStatsUpdated = now;
        if (mounted) {
          setState(() {
            _assessmentReady = true;
            _connectionStatus = 'On-device tracking';
            _repCount = math.max(
              _currentTotalReps,
              math.max(newRepCount, _repCount),
            );
          });
        }
        _syncActiveSessionProgress(force: hasCompletedRep);
      }
      // Record the last rep and queue its writes before switching or completing.
      if (advanceExercise) {
        _switchingExercise = true;
        unawaited(_handleAssignedTargetReached());
      }
    } catch (e) {
      debugPrint('Could not process assessment measurements: $e');
    }
  }

  Future<void> _handleAssignedTargetReached() async {
    final target = skipAdvanceTarget(_exerciseProgress, _currentAssignedIndex);

    if (target == null) {
      await _completeAssignedSession();
    } else {
      await _switchToNextAssignedExercise(target);
    }
  }

  bool get _canSkipExercise =>
      _assignedMode &&
      !_completed &&
      !_isExitingOrSaving &&
      !_switchingExercise &&
      !_skipDialogOpen &&
      _currentAssignedIndex < _exerciseProgress.length &&
      !isExerciseFinished(_exerciseProgress[_currentAssignedIndex]['status']);

  Future<void> _skipCurrentExercise() async {
    if (!_canSkipExercise) return;
    final index = _currentAssignedIndex;
    setState(() => _skipDialogOpen = true);
    SkipDecision? decision;
    try {
      decision = await showSkipExerciseDialog(
        context,
        exerciseName: _currentAssignedExercise(),
      );
    } finally {
      if (mounted) setState(() => _skipDialogOpen = false);
    }
    if (decision == null || !mounted) return;
    // A rep may have finished the exercise (or the session ended) meanwhile.
    if (_completed ||
        _isExitingOrSaving ||
        _switchingExercise ||
        index != _currentAssignedIndex ||
        isExerciseFinished(_exerciseProgress[index]['status'])) {
      return;
    }
    _switchingExercise = true;
    final entry = Map<String, dynamic>.from(_exerciseProgress[index])
      ..['completedCorrectReps'] = _currentCorrectReps
      ..['completedTotalReps'] = _currentTotalReps;
    _exerciseProgress[index] = {
      ...markExerciseSkipped(entry, decision),
      'skippedAt': Timestamp.now(),
    };
    debugPrint(
      'Exercise skipped: index=$index exercise=${_currentAssignedExercise()} reason=${decision.reason}',
    );
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(tr('Exercise skipped.'))));

    final target = skipAdvanceTarget(_exerciseProgress, index);
    if (target == null) {
      await _completeAssignedSession();
    } else {
      await _switchToNextAssignedExercise(target);
    }
  }

  Future<void> _switchToNextAssignedExercise([int? targetIndex]) async {
    final nextIndex = targetIndex ?? _currentAssignedIndex + 1;
    if (nextIndex >= _assignedExercises.length) {
      _switchingExercise = false;
      return;
    }

    final nextExercise = _assignedExercises[nextIndex]['exercise']?.toString();

    if (nextExercise == null || nextExercise.isEmpty) {
      debugPrint(
        'Cannot switch exercise: missing exercise name at index $nextIndex',
      );
      _switchingExercise = false;
      return;
    }

    _storeSnapshots();
    setState(() {
      _assessmentReady = false;
      _currentAssignedIndex = nextIndex;
      _exerciseProgress[nextIndex]['status'] = 'in_progress';

      _currentCorrectReps = 0;
      _currentTotalReps = 0;

      _lastCompletedRep = null;
      _latestErrorFrame = null;

      _repCount = 0;

      _form = 'Waiting';

      _feedback = 'Position yourself in front of the camera.';

      _score = 0;
      _scoreAvailable = false;
      _movementMetrics = {};
      _rom = 0;
      _speed = 'Waiting';
      _errorType = '';
    });
    // Save the next index before starting its detector so that retry and resume
    // use the new exercise even if initialization fails.
    _syncActiveSessionProgress(force: true);
    try {
      await _stopLocalAssessment();
      if (!_backgroundPaused) await _initializeLocalAssessment();
    } catch (e) {
      if (mounted && !_terminalSession) {
        setState(() {
          _connectionError = tr(
            'Could not start joint tracking. Please retry.',
          );
        });
      }
    } finally {
      _switchingExercise = false;
    }
  }

  Future<void> _completeAssignedSession() async {
    if (_completed) return;
    _completed = true;
    _switchingExercise = false;

    debugPrint('All assigned exercises completed. Finalizing session.');

    // 1. Immediately stop the camera stream
    try {
      if (kIsWeb) _webPose?.stop();
      if (_controller != null && _controller!.value.isStreamingImages) {
        await _controller!.stopImageStream();
      }
    } catch (e) {
      debugPrint('Error stopping camera stream: $e');
    }
    _streaming = false;

    // 2. Stop local measurement before finalizing
    await _stopLocalAssessment();
    _storeSnapshots();
    await Future.wait(_pendingRepWrites);
    await _progressWrites;

    final user = LocalTestConfig.auth.currentUser;
    final patientId = user?.uid;
    final sessionName = widget.sessionName ?? 'Physiotherapy Session';

    // 4. Mark session completed in Firestore
    if (patientId != null) {
      try {
        final totalCorrect = _assignedMode
            ? _totalCompletedCorrectReps
            : _currentCorrectReps;
        final totalReps = _assignedMode
            ? _totalCompletedReps
            : math.max(_repCount, _currentTotalReps);
        final finalScoreVal = _score;

        final batch = LocalTestConfig.database.batch();
        // Update exerciseAssignments to completed so patient cannot re-start it
        batch.set(
          LocalTestConfig.database
              .collection('exerciseAssignments')
              .doc(patientId),
          {
            'status': 'completed',
            'completedCorrectReps': totalCorrect,
            'totalCompletedReps': totalReps,
            'progressPercentage': 100.0,
            'exerciseProgress': _exerciseProgress
                .map((entry) => Map<String, dynamic>.from(entry))
                .toList(),
            'completedAt': FieldValue.serverTimestamp(),
            'lastUpdatedAt': FieldValue.serverTimestamp(),
            'updatedAt': FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );

        // Create / update assessmentSessions
        batch.set(
          LocalTestConfig.database
              .collection('assessmentSessions')
              .doc(_sessionId),
          {
            'sessionId': _sessionId,
            'patientId': patientId,
            'patientName': _resolvedPatientName.isNotEmpty
                ? _resolvedPatientName
                : 'Patient',
            'doctorId': _resolvedDoctorId,
            'sessionName': sessionName,
            'status': 'completed',
            'currentRepCount': totalReps,
            'finalRepCount': totalReps,
            'totalReps': totalReps,
            'totalCorrectReps': totalCorrect,
            'currentScore': finalScoreVal,
            'finalScore': finalScoreVal,
            'currentForm': _form,
            'progressPercentage': 100.0,
            'completedAt': FieldValue.serverTimestamp(),
            'endedAt': FieldValue.serverTimestamp(),
            'lastUpdatedAt': FieldValue.serverTimestamp(),
            'updatedAt': FieldValue.serverTimestamp(),
            'exercises': _exerciseProgress.isNotEmpty
                ? _exerciseProgress
                : _assignedExercises
                      .map(
                        (e) => {
                          'exercise': e['exercise'],
                          'name': _assignedExerciseDisplayName(
                            e['exercise']?.toString() ?? '',
                          ),
                          'targetCorrectReps': _toInt(e['targetCorrectReps']),
                          'completedCorrectReps': _toInt(
                            e['targetCorrectReps'],
                          ),
                          'completedTotalReps': _toInt(e['targetCorrectReps']),
                          'status': 'completed',
                        },
                      )
                      .toList(),
          },
          SetOptions(merge: true),
        );
        await batch.commit();

        debugPrint(
          'LiveAssessment: Session completed. sessionId=$_sessionId, finalRepCount=$totalReps, finalScore=$finalScoreVal',
        );

        // Notify doctor if _resolvedDoctorId is present
        if (_resolvedDoctorId.isNotEmpty) {
          final patientDisplayName = _resolvedPatientName.isNotEmpty
              ? _resolvedPatientName
              : 'Patient';

          await NotificationService().sendNotification(
            targetUserId: _resolvedDoctorId,
            title: 'Session Completed',
            body: '$patientDisplayName completed $sessionName.',
            data: {
              'type': 'session_completed',
              'patientId': patientId,
              'doctorId': _resolvedDoctorId,
              'sessionId': _sessionId,
              'sessionName': sessionName,
            },
          );
        }
      } catch (e) {
        debugPrint('Error saving completed session to Firestore: $e');
        if (mounted) {
          final retry = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (dialogContext) => AlertDialog(
              title: Text(tr('Could not save. Please try again.')),
              content: Text(
                tr(
                  'Your progress is still on this screen. Restore your connection, then retry saving.',
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: Text(tr('Save and exit')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: Text(tr('Try Again')),
                ),
              ],
            ),
          );
          _completed = false;
          if (retry == true) {
            await _completeAssignedSession();
          } else {
            await _saveAndExit();
          }
        }
        return;
      }
    }

    if (!mounted) return;

    // 5. Show Session Completed dialog with Done button
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          icon: const Icon(
            Icons.check_circle_outline_rounded,
            color: Colors.green,
            size: 56,
          ),
          title: Text(
            tr('Session Completed!'),
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          content: AppText(
            '${tr('Great job! You have completed all exercises for')} '
            '"$sessionName". ${tr('Your progress has been saved.')}',
            textAlign: TextAlign.center,
          ),
          actionsAlignment: MainAxisAlignment.center,
          actions: [
            FilledButton(
              onPressed: () {
                Navigator.pop(context); // Close dialog
                unawaited(_popAssessment());
              },
              child: Text(tr('Done')),
            ),
          ],
        );
      },
    );
  }

  Future<void> _saveCompletedRepToHistory(Map<String, dynamic> rep) async {
    if (!_assignedMode) return;
    try {
      debugPrint(
        'Saving assessment history for Firebase UID: '
        '${_historyService.currentUserId}',
      );

      await _historyService.saveCompletedRep(
        exercise: rep['exercise']?.toString() ?? _currentExerciseDisplayName(),
        sessionId: _sessionId,
        rep: rep,
        sessionName: widget.sessionName,
        errorFrameUrl: _errorFrameUrl(rep),
      );
    } catch (e, stackTrace) {
      debugPrint('Could not save assessment history: $e');
      debugPrintStack(stackTrace: stackTrace);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              firebaseErrorMessage(
                e,
                fallback: 'Could not save. Please try again.',
              ),
            ),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    }
  }

  void _updateLandmarksAdaptive(List<LiveLandmark> next) {
    if (next.length != 33) {
      _clearWireframe();
      return;
    }
    final received = _assessmentClock.elapsed;
    final previous = _lastPoseReceived ?? received;
    _lastPoseReceived = received;
    _wireframeTimeout?.cancel();
    _wireframeTimeout = Timer(
      const Duration(milliseconds: 900),
      _clearWireframe,
    );
    _poseAnimation.duration = Duration(
      milliseconds: (received - previous).inMilliseconds.clamp(35, 110),
    );
    final smoothed = _wireframe.update(next);
    final current = _landmarksNotifier.value;
    if (current.length != 33) {
      _landmarksNotifier.value = smoothed;
      return;
    }
    _poseFrom = current;
    _poseTo = smoothed;
    _poseAnimation.forward(from: 0);
  }

  void _clearWireframe() {
    _wireframeTimeout?.cancel();
    _poseAnimation.stop();
    _wireframe.clear();
    _lastPoseReceived = null;
    _landmarksNotifier.value = const [];
    _formNotifier.value = 'Waiting';
  }

  Future<void> _showErrorFrame(String url) async {
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.8),
      builder: (dialogContext) => _ErrorFrameViewerDialog(url: url),
    );
  }

  // ============================================================
  // CAMERA IMAGE STREAM
  // ============================================================

  Future<void> _startImageStream() async {
    if (_terminalSession) return;
    if (!_hasCamera) {
      return;
    }

    if (_streaming) {
      return;
    }

    if (!_assessmentReady) {
      debugPrint(
        'Waiting for local tracking before starting the camera stream.',
      );

      return;
    }

    if (kIsWeb) {
      try {
        _webPose!.start(_handlePoseThrottled, onError: _onWebPoseFailed);
        _streaming = true;
      } catch (e) {
        debugPrint('Could not start web pose stream: $e');
        if (mounted) {
          setState(() {
            _assessmentReady = false;
            _connectionError = e is WebPoseUnavailable
                ? _webPoseErrorText(e)
                : tr('Could not start the camera. Please retry.');
          });
        }
      }
      return;
    }

    try {
      await _controller!.startImageStream(_processCameraImage);

      _streaming = true;

      debugPrint('Camera image stream started.');
    } catch (e) {
      debugPrint('Could not start camera image stream: $e');

      if (mounted) {
        setState(() {
          _assessmentReady = false;
          _connectionError = tr('Could not start the camera. Please retry.');
        });
      }
    }
  }

  Future<void> _processCameraImage(CameraImage cameraImage) async {
    if (!mounted ||
        _isExitingOrSaving ||
        _backgroundPaused ||
        _completed ||
        _switchingExercise ||
        !_assessmentReady ||
        _rules == null ||
        _processingFrame) {
      return;
    }
    final now = DateTime.now();
    if (now.difference(_lastPoseDispatched).inMilliseconds <
        _processingIntervalMs) {
      return;
    }
    _processingFrame = true;
    _lastPoseDispatched = now;
    final generation = _poseGeneration;
    final timestamp = _assessmentClock.elapsedMicroseconds / 1000000;
    final timer = Stopwatch()..start();
    try {
      final controller = _controller;
      if (controller == null) return;
      final pose = await _poseService.detect(
        cameraImage,
        controller.description,
        controller.value.deviceOrientation,
      );
      if (pose == null ||
          !mounted ||
          generation != _poseGeneration ||
          _isExitingOrSaving ||
          _backgroundPaused ||
          _completed) {
        return;
      }
      await _handlePose(pose, generation: generation, timestamp: timestamp);
    } catch (error) {
      if (!mounted || generation != _poseGeneration) return;
      debugPrint('On-device pose processing failed: $error');
      _rules?.resetTracking();
      _clearWireframe();
      _repReviewFrame = null;
      _reviewFrameRequested = false;
      if (++_consecutiveFrameErrors < 3) return;
      _assessmentReady = false;
      setState(
        () => _connectionError = tr(
          'Could not process camera frames. Please retry.',
        ),
      );
    } finally {
      _processedPoses++;
      _poseTimeTotalMs += timer.elapsedMicroseconds / 1000;
      if (_processedPoses % 60 == 0) {
        debugPrint(
          'LOCAL_POSE_PERF samples=$_processedPoses avgMs=${(_poseTimeTotalMs / _processedPoses).toStringAsFixed(1)} intervalMs=${_processingIntervalMs.toStringAsFixed(1)} uiFrames=$_timedFrames slowUiFrames=$_slowFrames worstUiMs=${_worstFrameMs.toStringAsFixed(1)}',
        );
      }
      _processingIntervalMs =
          (_processingIntervalMs * .7 + timer.elapsedMilliseconds * 1.2 * .3)
              .clamp(66, 200);
      _processingFrame = false;
    }
  }

  /// Web entry point: same guards and throttle as [_processCameraImage], with
  /// the pose already produced by the browser source (which also throttles).
  Future<void> _handlePoseThrottled(Map<String, dynamic> pose) async {
    if (!mounted ||
        _isExitingOrSaving ||
        _backgroundPaused ||
        _completed ||
        _switchingExercise ||
        !_assessmentReady ||
        _rules == null ||
        _processingFrame) {
      return;
    }
    final now = DateTime.now();
    if (now.difference(_lastPoseDispatched).inMilliseconds <
        _processingIntervalMs) {
      return;
    }
    _processingFrame = true;
    _lastPoseDispatched = now;
    final generation = _poseGeneration;
    final timestamp = _assessmentClock.elapsedMicroseconds / 1000000;
    final timer = Stopwatch()..start();
    try {
      await _handlePose(pose, generation: generation, timestamp: timestamp);
    } catch (error) {
      if (!mounted || generation != _poseGeneration) return;
      debugPrint('Web pose processing failed: $error');
      _rules?.resetTracking();
      _clearWireframe();
      _repReviewFrame = null;
      _reviewFrameRequested = false;
      if (++_consecutiveFrameErrors < 3) return;
      _assessmentReady = false;
      setState(
        () => _connectionError = tr(
          'Could not process camera frames. Please retry.',
        ),
      );
    } finally {
      _processedPoses++;
      _poseTimeTotalMs += timer.elapsedMicroseconds / 1000;
      _processingIntervalMs =
          (_processingIntervalMs * .7 + timer.elapsedMilliseconds * 1.2 * .3)
              .clamp(66, 200);
      _processingFrame = false;
    }
  }

  /// Everything that happens once a pose has been produced, whether by the
  /// Android native bridge or by the web pose source.
  Future<void> _handlePose(
    Map<String, dynamic> pose, {
    required int generation,
    required double timestamp,
  }) async {
    final landmarks = (pose['landmarks'] as List)
        .map((p) => Map<String, dynamic>.from(p as Map))
        .toList();
    final state = _rules!.update(
      landmarks,
      (pose['width'] as num).toDouble(),
      (pose['height'] as num).toDouble(),
      timestamp,
      worldLandmarks: (pose['world_landmarks'] as List?)
          ?.map((point) => Map<String, dynamic>.from(point as Map))
          .toList(),
      angleSource: pose['angle_source'] as String?,
    );
    _consecutiveFrameErrors = 0;
    if (kDebugMode &&
        const bool.fromEnvironment('POSE_DIAGNOSTICS') &&
        _processedPoses < 1800 &&
        [
          kShoulderRotation,
          kAssistedElbowFlexionV5,
        ].contains(_rules!.rule.id)) {
      List<List<Object?>> pack(Object? raw, {bool hands = true}) {
        if (raw is! List) return [];
        return [
          for (final i
              in hands
                  ? [11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24]
                  : [11, 12, 13, 14, 15, 16, 23, 24])
            if (i < raw.length)
              [
                i,
                for (final key in ['x', 'y', 'z', 'visibility'])
                  raw[i][key] is num && (raw[i][key] as num).isFinite
                      ? ((raw[i][key] as num).toDouble() * 10000).round() /
                            10000
                      : null,
              ],
        ];
      }

      debugPrint(
        'POSE_IMAGE ${jsonEncode({'exercise': _rules!.rule.id, 't': timestamp, 'width': pose['width'], 'height': pose['height'], 'source': state['angle_source'], 'model': pose['pose_model'], 'mode': pose['pose_mode'], 'image': pack(pose['landmarks']), 'stage': state['state'], 'hand': state['expected_hand'], 'reps': state['rep_count'], 'form': state['form']})}',
      );
      debugPrint(
        'POSE_WORLD ${jsonEncode({'exercise': _rules!.rule.id, 't': timestamp, 'world': pack(pose['world_landmarks'], hands: false)})}',
      );
    }
    if (kDebugMode &&
        _processedPoses % 30 == 0 &&
        [
          kShoulderRotation,
          kAssistedElbowFlexionV5,
        ].contains(_rules!.rule.id)) {
      debugPrint(
        'EXERCISE_DIAGNOSTIC ${jsonEncode({
          'exercise': _rules!.rule.id,
          'source': state['angle_source'] ?? pose['angle_source'] ?? 'mlkit_image',
          'stage': state['state'],
          'hand': state['expected_hand'],
          'left': state['left_angle'],
          'right': state['right_angle'],
          'reps': state['rep_count'],
          'support_distance_ratio': state['support_distance_ratio'],
          'support_contact_ratio': state['support_contact_ratio'],
          'movement_protocol': state['movement_protocol'],
          'form': state['form'],
          'error': state['error_type'],
          'pose_model': pose['pose_model'],
          'pose_mode': pose['pose_mode'],
          'posture': state['tracking_metrics'],
          'feedback': state['feedback'],
          'visibility': {
            for (final index in [11, 12, 13, 14, 15, 16, 23, 24]) '$index': landmarks.length > index ? landmarks[index]['visibility'] : null,
          },
        })}',
      );
    }
    if (state['state'] == 'READY') {
      _repReviewFrame = null;
      _reviewFrameRequested = false;
      _latestErrorFrame = null;
    }
    if (_assignedMode) {
      _snapshots.observe(
        exercise: _currentAssignedExercise(),
        sessionId: _sessionId,
        state: state,
        landmarks: landmarks,
        capture: _captureSnapshot,
      );
    }
    final rep = state['completed_rep'];
    if (!_reviewFrameRequested &&
        (state['form'] == 'incorrect' ||
            (rep is Map && rep['form'] == 'incorrect'))) {
      _reviewFrameRequested = true;
      final bytes = await _captureReviewImage();
      if (bytes != null && generation == _poseGeneration) {
        _repReviewFrame = 'data:image/jpeg;base64,${base64Encode(bytes)}';
        state['error_frame_url'] = _repReviewFrame;
      }
    }
    if (rep is Map && rep['form'] == 'incorrect' && _repReviewFrame != null) {
      rep['error_frame_url'] = _repReviewFrame;
    }
    if (!mounted ||
        generation != _poseGeneration ||
        _isExitingOrSaving ||
        _backgroundPaused ||
        _completed) {
      return;
    }
    _handleAssessmentState(state);
  }

  // ============================================================
  // PROGRESS GETTERS & LIFECYCLE
  // ============================================================

  int get _totalCompletedCorrectReps {
    int sum = 0;
    for (int i = 0; i < _exerciseProgress.length; i++) {
      if (i == _currentAssignedIndex) {
        sum += _currentCorrectReps;
      } else {
        sum += _toInt(_exerciseProgress[i]['completedCorrectReps']);
      }
    }
    return sum;
  }

  int get _totalCompletedReps {
    int sum = 0;
    for (int i = 0; i < _exerciseProgress.length; i++) {
      if (i == _currentAssignedIndex) {
        sum += _currentTotalReps;
      } else {
        sum += _toInt(_exerciseProgress[i]['completedTotalReps']);
      }
    }
    return sum;
  }

  int get _totalTargetCorrectReps {
    int sum = 0;
    for (final ex in _assignedExercises) {
      sum += _toInt(ex['targetCorrectReps']);
    }
    return sum;
  }

  double get _progressPercentage {
    final target = _totalTargetCorrectReps;
    if (target <= 0) return 0.0;
    return (_totalCompletedCorrectReps / target).clamp(0.0, 1.0) * 100;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      if (_safetyAccepted &&
          !_initializing &&
          !_completed &&
          !_isExitingOrSaving &&
          !_backgroundPaused) {
        _backgroundPauseWrite = _autoPauseStateInBackground();
        unawaited(_backgroundPauseWrite);
      }
    } else if (state == AppLifecycleState.resumed &&
        _backgroundPaused &&
        !_completed &&
        !_isExitingOrSaving) {
      unawaited(_resumeFromBackground());
    }
  }

  Future<void> _resumeFromBackground() async {
    await _backgroundPauseWrite;
    if (!mounted) return;
    final accepted = await confirmSessionSafety(context);
    if (!mounted) return;
    if (!accepted) {
      await _saveAndExit();
      return;
    }
    try {
      if (!_assessmentReady) await _initializeLocalAssessment();
      _backgroundPaused = false;
      if (!_assessmentReady || !mounted || _terminalSession) return;
      await _startActiveSessionInFirestore();
      await _startImageStream();
    } catch (e) {
      if (mounted) setState(() => _connectionError = e.toString());
    }
  }

  Future<void> _autoPauseStateInBackground() async {
    _backgroundPaused = true;
    _poseGeneration++;
    _clearWireframe();
    _rules?.resetTracking();
    try {
      if (kIsWeb) _webPose?.stop();
      if (_controller?.value.isStreamingImages == true) {
        await _controller!.stopImageStream();
      }
    } catch (_) {}
    _streaming = false;
    await _progressWrites;
    await Future.wait(_pendingRepWrites);
    final user = LocalTestConfig.auth.currentUser;
    if (!_assignedMode) return;
    final patientId = user?.uid;
    if (patientId == null) return;

    try {
      final batch = LocalTestConfig.database.batch();
      final progressPct = _progressPercentage;
      final totalCorrect = _assignedMode
          ? _totalCompletedCorrectReps
          : _currentCorrectReps;
      final totalReps = _assignedMode
          ? _totalCompletedReps
          : math.max(_repCount, _currentTotalReps);
      final targetReps = _assignedMode ? _totalTargetCorrectReps : 0;

      if (_assignedMode) {
        batch.set(
          LocalTestConfig.database
              .collection('exerciseAssignments')
              .doc(patientId),
          {
            'status': 'paused',
            'sessionId': _sessionId,
            'currentExerciseIndex': _currentAssignedIndex,
            'currentExercise': _currentAssignedExercise(),
            'completedCorrectReps': totalCorrect,
            'totalCompletedReps': totalReps,
            'progressPercentage': progressPct,
            'exerciseProgress': _exerciseProgress
                .map((entry) => Map<String, dynamic>.from(entry))
                .toList(),
            'lastUpdatedAt': FieldValue.serverTimestamp(),
            'updatedAt': FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );
      }

      batch.set(
        LocalTestConfig.database
            .collection('assessmentSessions')
            .doc(_sessionId),
        {
          'sessionId': _sessionId,
          'assignmentId': _assignmentKey,
          'patientId': patientId,
          'patientName': _resolvedPatientName.isNotEmpty
              ? _resolvedPatientName
              : 'Patient',
          'doctorId': _resolvedDoctorId,
          'sessionName': widget.sessionName ?? _currentExerciseDisplayName(),
          'status': 'paused',
          'currentExerciseIndex': _currentAssignedIndex,
          'currentExercise': _assignedMode
              ? _currentAssignedExercise()
              : widget.exerciseName,
          'exercise': _assignedMode
              ? _assignedExerciseDisplayName(_currentAssignedExercise())
              : _currentExerciseDisplayName(),
          'progressPercentage': progressPct,
          'exercises': _assignedMode
              ? _exerciseProgress
              : [
                  {
                    'exercise': widget.exerciseName,
                    'name': _currentExerciseDisplayName(),
                    'completedCorrectReps': _currentCorrectReps,
                    'completedTotalReps': totalReps,
                    'status': 'paused',
                  },
                ],
          'totalCorrectReps': totalCorrect,
          'totalReps': totalReps,
          'targetCorrectReps': targetReps,
          'currentRepCount': totalReps,
          'currentScore': _score,
          'currentForm': _form,
          'pausedAt': FieldValue.serverTimestamp(),
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
      await batch.commit();
    } catch (e) {
      debugPrint('Error auto-pausing session in background: $e');
    }
  }

  // ============================================================
  // PAUSE / SAVE / RESUME / DISCARD
  // ============================================================

  Future<void> _saveAndExit() async {
    if (!_assignedMode) {
      await _popAssessment();
      return;
    }
    if (!_safetyAccepted || !_sessionStarted) {
      await _popAssessment();
      return;
    }
    if (_isExitingOrSaving) return;
    _isExitingOrSaving = true;

    try {
      if (_controller != null && _controller!.value.isStreamingImages) {
        await _controller!.stopImageStream();
      }
    } catch (_) {}
    _streaming = false;

    await _stopLocalAssessment();
    _storeSnapshots();
    await Future.wait(_pendingRepWrites);
    await _progressWrites;

    final user = LocalTestConfig.auth.currentUser;
    final patientId = user?.uid;
    final sessionName = widget.sessionName ?? _currentExerciseDisplayName();

    if (_assignedMode && _currentAssignedIndex < _exerciseProgress.length) {
      _exerciseProgress[_currentAssignedIndex]['completedCorrectReps'] =
          _currentCorrectReps;
      _exerciseProgress[_currentAssignedIndex]['completedTotalReps'] =
          _currentTotalReps;
      if (_currentCorrectReps >= _currentAssignedTarget() &&
          _currentAssignedTarget() > 0) {
        _exerciseProgress[_currentAssignedIndex]['status'] = 'completed';
      } else {
        _exerciseProgress[_currentAssignedIndex]['status'] = 'in_progress';
      }
    }

    if (patientId != null) {
      try {
        final batch = LocalTestConfig.database.batch();
        final progressPct = _progressPercentage;
        final totalCorrect = _assignedMode
            ? _totalCompletedCorrectReps
            : _currentCorrectReps;
        final totalReps = _assignedMode
            ? _totalCompletedReps
            : math.max(_repCount, _currentTotalReps);
        final targetReps = _assignedMode ? _totalTargetCorrectReps : 0;

        if (_assignedMode) {
          batch.set(
            LocalTestConfig.database
                .collection('exerciseAssignments')
                .doc(patientId),
            {
              'status': 'paused',
              'sessionId': _sessionId,
              'currentExerciseIndex': _currentAssignedIndex,
              'currentExercise': _currentAssignedExercise(),
              'completedCorrectReps': totalCorrect,
              'totalCompletedReps': totalReps,
              'progressPercentage': progressPct,
              'exerciseProgress': _exerciseProgress
                  .map((entry) => Map<String, dynamic>.from(entry))
                  .toList(),
              'lastUpdatedAt': FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
            },
            SetOptions(merge: true),
          );
        }

        batch.set(
          LocalTestConfig.database
              .collection('assessmentSessions')
              .doc(_sessionId),
          {
            'sessionId': _sessionId,
            'assignmentId': _assignmentKey,
            'patientId': patientId,
            'patientName': _resolvedPatientName.isNotEmpty
                ? _resolvedPatientName
                : 'Patient',
            'doctorId': _resolvedDoctorId,
            'sessionName': sessionName,
            'status': 'paused',
            'currentExerciseIndex': _currentAssignedIndex,
            'currentExercise': _assignedMode
                ? _currentAssignedExercise()
                : widget.exerciseName,
            'exercise': _assignedMode
                ? _assignedExerciseDisplayName(_currentAssignedExercise())
                : _currentExerciseDisplayName(),
            'progressPercentage': progressPct,
            'exercises': _assignedMode
                ? _exerciseProgress
                : [
                    {
                      'exercise': widget.exerciseName,
                      'name': _currentExerciseDisplayName(),
                      'completedCorrectReps': _currentCorrectReps,
                      'completedTotalReps': totalReps,
                      'status': 'paused',
                    },
                  ],
            'totalCorrectReps': totalCorrect,
            'totalReps': totalReps,
            'targetCorrectReps': targetReps,
            'currentRepCount': totalReps,
            'currentScore': _score,
            'currentForm': _form,
            'pausedAt': FieldValue.serverTimestamp(),
            'lastUpdatedAt': FieldValue.serverTimestamp(),
            'updatedAt': FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );
        await batch.commit();

        debugPrint('Session $_sessionId saved and paused successfully.');
      } catch (e) {
        debugPrint('Error saving paused session to Firestore: $e');
        if (mounted) {
          setState(() => _isExitingOrSaving = false);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('Could not save. Please try again.'))),
          );
        }
        return;
      }
    }

    await _popAssessment();
  }

  Future<void> _discardAndExit() async {
    if (!_assignedMode) {
      await _popAssessment();
      return;
    }
    if (_isExitingOrSaving) return;

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        icon: const Icon(
          Icons.delete_outline_rounded,
          color: Colors.redAccent,
          size: 48,
        ),
        title: Text(
          tr('Discard Session?'),
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        content: Text(
          tr(
            'Are you sure you want to discard your progress? This session will be marked as discarded and cannot be resumed.',
          ),
          textAlign: TextAlign.center,
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('Discard')),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    _isExitingOrSaving = true;

    try {
      if (_controller != null && _controller!.value.isStreamingImages) {
        await _controller!.stopImageStream();
      }
    } catch (_) {}
    _streaming = false;

    await _stopLocalAssessment();
    await Future.wait(_pendingRepWrites);
    await _progressWrites;

    final user = LocalTestConfig.auth.currentUser;
    final patientId = user?.uid;
    final sessionName = widget.sessionName ?? _currentExerciseDisplayName();

    if (patientId != null) {
      try {
        if (_assignedMode) {
          // Reset ONLY the current unfinished exercise in _exerciseProgress
          if (_currentAssignedIndex < _exerciseProgress.length) {
            final currentEx = _exerciseProgress[_currentAssignedIndex];
            if (currentEx['status'] != 'completed') {
              currentEx['status'] = 'pending';
              currentEx['completedCorrectReps'] = 0;
              currentEx['completedTotalReps'] = 0;
            }
          }

          // Count how many exercises are actually completed
          int completedExercisesCount = 0;
          int accumulatedCorrectReps = 0;
          int accumulatedTotalReps = 0;
          for (final ex in _exerciseProgress) {
            if (ex['status'] == 'completed') {
              completedExercisesCount++;
              accumulatedCorrectReps += _toInt(ex['completedCorrectReps']);
              accumulatedTotalReps += _toInt(ex['completedTotalReps']);
            }
          }

          final bool hasCompletedAny =
              completedExercisesCount > 0 ||
              _exerciseProgress.any((e) => e['status'] == kSkippedStatus);
          final target = _totalTargetCorrectReps;
          final progressPct = target > 0
              ? (accumulatedCorrectReps / target).clamp(0.0, 1.0) * 100
              : 0.0;

          await LocalTestConfig.database
              .collection('exerciseAssignments')
              .doc(patientId)
              .set({
                'status': 'paused',
                'currentExerciseIndex': hasCompletedAny
                    ? _currentAssignedIndex
                    : 0,
                'currentExercise': hasCompletedAny
                    ? _currentAssignedExercise()
                    : (_assignedExercises.isNotEmpty
                          ? _assignedExercises.first['exercise']
                          : ''),
                'completedCorrectReps': accumulatedCorrectReps,
                'totalCompletedReps': accumulatedTotalReps,
                'progressPercentage': progressPct,
                'exerciseProgress': _exerciseProgress
                    .map((entry) => Map<String, dynamic>.from(entry))
                    .toList(),
                'discardedAt': FieldValue.serverTimestamp(),
                'lastUpdatedAt': FieldValue.serverTimestamp(),
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));

          if (hasCompletedAny) {
            await LocalTestConfig.database
                .collection('assessmentSessions')
                .doc(_sessionId)
                .set({
                  'sessionName': sessionName,
                  'status': 'paused',
                  'currentExerciseIndex': _currentAssignedIndex,
                  'currentExercise': _currentAssignedExercise(),
                  'totalCorrectReps': accumulatedCorrectReps,
                  'totalReps': accumulatedTotalReps,
                  'currentRepCount': accumulatedTotalReps,
                  'progressPercentage': progressPct,
                  'exercises': _exerciseProgress,
                  'lastUpdatedAt': FieldValue.serverTimestamp(),
                  'updatedAt': FieldValue.serverTimestamp(),
                }, SetOptions(merge: true));
          } else {
            await LocalTestConfig.database
                .collection('assessmentSessions')
                .doc(_sessionId)
                .set({
                  'sessionName': sessionName,
                  'status': 'abandoned',
                  'abandonedAt': FieldValue.serverTimestamp(),
                  'lastUpdatedAt': FieldValue.serverTimestamp(),
                  'updatedAt': FieldValue.serverTimestamp(),
                }, SetOptions(merge: true));
          }
        } else {
          await LocalTestConfig.database
              .collection('assessmentSessions')
              .doc(_sessionId)
              .set({
                'sessionId': _sessionId,
                'sessionName': sessionName,
                'patientId': patientId,
                'status': 'abandoned',
                'abandonedAt': FieldValue.serverTimestamp(),
                'lastUpdatedAt': FieldValue.serverTimestamp(),
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
        }

        debugPrint('Session $_sessionId unfinished progress discarded.');
      } catch (e) {
        debugPrint('Error marking session as discarded: $e');
      }
    }

    await _popAssessment();
  }

  Future<void> _popAssessment() async {
    if (!mounted) return;
    setState(() => _isExitingOrSaving = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) Navigator.pop(context);
  }

  Future<void> _handleExitAttempt() async {
    if (!_assignedMode) {
      await _popAssessment();
      return;
    }
    if (_completed || _isExitingOrSaving) return;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.grey.shade900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Text(
                  tr('Assessment in progress'),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                AppText(
                  '${tr('You have not completed all exercises for')} "${widget.sessionName ?? tr('this session')}". ${tr('What would you like to do?')}',
                  style: const TextStyle(
                    fontSize: 14,
                    color: Colors.white70,
                    height: 1.35,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.blueAccent,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _saveAndExit();
                  },
                  icon: const Icon(Icons.bookmark_add_outlined),
                  label: Text(
                    tr('Save & Exit'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.redAccent,
                    side: const BorderSide(color: Colors.redAccent),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _discardAndExit();
                  },
                  icon: const Icon(Icons.delete_outline_rounded),
                  label: Text(
                    tr('Discard Progress'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white70,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  onPressed: () {
                    Navigator.pop(sheetContext);
                  },
                  child: Text(
                    tr('Continue Assessment'),
                    style: const TextStyle(fontSize: 15),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ============================================================
  // HELPERS
  // ============================================================

  double _toDouble(dynamic value, {double defaultValue = 0}) {
    if (value is num) {
      return value.toDouble();
    }

    if (value is String) {
      return double.tryParse(value) ?? defaultValue;
    }

    return defaultValue;
  }

  int _toInt(dynamic value, {int defaultValue = 0}) {
    if (value is int) {
      return value;
    }

    if (value is num) {
      return value.toInt();
    }

    if (value is String) {
      return int.tryParse(value) ?? defaultValue;
    }

    return defaultValue;
  }

  String _errorLabel(dynamic raw) {
    final value = raw?.toString() ?? '';

    switch (value) {
      case 'RIGHT_ARM_LOW':
        return tr('RIGHT ARM TOO LOW');
      case 'LEFT_ARM_LOW':
        return tr('LEFT ARM TOO LOW');
      case 'ARM_ASYMMETRY':
        return tr('ARMS NOT SYMMETRIC');
      case 'BODY_TILT':
        return tr('BODY TILT DETECTED');
      case 'ELBOW_FLARE_DETECTED':
      case 'ELBOW_FLARE':
        return tr('ELBOW FLARE DETECTED');
      case 'TORSO_ROTATION_DETECTED':
      case 'TORSO_ROTATION':
        return tr('TORSO ROTATION DETECTED');
      case 'INSUFFICIENT_FLEXION':
        return tr('INSUFFICIENT ELBOW FLEXION');
      case 'INSUFFICIENT_ROM':
        return tr('LIMITED RANGE OF MOTION');
      case 'GENERAL_FORM_ERROR':
        return tr('GENERAL FORM ERROR');
      case 'TARGET_NOT_HELD':
        return tr('Target not held');
      case 'INCOMPLETE_RETURN':
        return tr('Incomplete return');
      case 'TOO_FAST':
        return tr('Movement too fast');
      case 'UPPER_ARM_POSITION':
        return tr('Upper arm position');
      case 'SUPPORT_MISSING':
        return tr('Support missing');
      case 'ELBOW_POSITION':
        return tr('Elbow position');
      case 'ROTATION_DIRECTION':
        return tr('Rotation direction');
      case 'KNEE_BENT':
        return tr('Keep knee straight');
      case 'HIP_LIFT':
        return tr('Hip lifted');
      case 'HEEL_LIFT':
        return tr('Heel lifted');
      case 'KNEE_ALIGNMENT':
        return tr('Knee alignment');
      case 'SQUAT_TOO_DEEP':
        return tr('Squat too deep');
      case 'THIGH_MOVEMENT':
        return tr('Thigh moved');
      default:
        return value.replaceAll('_', ' ').toUpperCase();
    }
  }

  static final String errorFrameBaseUrl = BackendConfig.errorFrameBaseUrl;

  String? _errorFrameUrl(Map<String, dynamic> rep) {
    // Support all versions of the backend payload so the image keeps working
    // even if the backend calls the field error_frame_url, errorFrameUrl,
    // error_frame_path, or errorFramePath.
    dynamic raw =
        rep['error_frame_url'] ??
        rep['errorFrameUrl'] ??
        rep['error_frame_path'] ??
        rep['errorFramePath'];

    // Some backend versions place the artifact information inside
    // session_record.
    if ((raw == null || raw.toString().trim().isEmpty) &&
        rep['session_record'] is Map) {
      final record = Map<String, dynamic>.from(rep['session_record'] as Map);
      raw =
          record['error_frame_url'] ??
          record['errorFrameUrl'] ??
          record['error_frame_path'] ??
          record['errorFramePath'];
    }

    if (raw == null) {
      return null;
    }

    final value = raw.toString().trim();
    if (value.isEmpty) {
      return null;
    }

    // If the backend already supplied a complete URL, use it directly.
    if (value.startsWith('http://') ||
        value.startsWith('https://') ||
        value.startsWith('data:image/jpeg;base64,')) {
      return value;
    }

    // Backend paths are Windows paths on the development machine. Only the
    // filename is needed by the /v1/assets/error-frames/{filename} endpoint.
    final normalized = value.replaceAll(r'\', '/');
    final filename = normalized.split('/').last.trim();

    if (filename.isEmpty) {
      return null;
    }

    return '$errorFrameBaseUrl${Uri.encodeComponent(filename)}';
  }

  double _completedDouble(
    Map<String, dynamic> rep,
    String key, {
    double fallback = 0,
  }) {
    return _toDouble(rep[key], defaultValue: fallback);
  }

  Widget _buildGlassContainer({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(10),
    BorderRadius? borderRadius,
    Color? backgroundColor,
    Border? border,
  }) {
    final radius = borderRadius ?? BorderRadius.circular(14);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: backgroundColor ?? Colors.black.withValues(alpha: 0.65),
        borderRadius: radius,
        border:
            border ??
            Border.all(color: Colors.white.withValues(alpha: 0.18), width: 1.0),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _completedMetric(String title, String value) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.6),
                fontSize: 8.5,
                fontWeight: FontWeight.bold,
                shadows: const [Shadow(color: Colors.black, blurRadius: 3)],
              ),
            ),
            const SizedBox(height: 1),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.bold,
                shadows: [Shadow(color: Colors.black, blurRadius: 4)],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompletedRepPanel() {
    final rep = _lastCompletedRep;

    if (rep == null) {
      return const SizedBox.shrink();
    }

    final form =
        rep['form']?.toString() ?? rep['label']?.toString() ?? 'Unknown';
    final incorrect = form.toLowerCase().contains('incorrect');
    final error =
        rep['error_type']?.toString() ?? rep['error']?.toString() ?? '';
    final feedback = rep['feedback']?.toString() ?? 'Rep completed.';
    final usesLocalRules = rep['assessment_method'] == 'on_device_angle_rules';
    final displayError = usesLocalRules ? tr(feedback) : _errorLabel(error);

    final score = _completedDouble(rep, 'score');
    final rom = _completedDouble(
      rep,
      'range_of_motion',
      fallback: _completedDouble(rep, 'rom'),
    );
    final duration = _completedDouble(rep, 'duration');
    final speed = rep['speed']?.toString() ?? 'Unknown';
    final confidence = _completedDouble(
      rep,
      'confidence',
      fallback: _completedDouble(rep, 'lstm_confidence'),
    );
    final smoothness = _completedDouble(rep, 'smoothness');
    final returnCompletion = _completedDouble(rep, 'return_completion');
    final components = rep['score_components'];
    String component(String key) => components is Map && components[key] is num
        ? '${(components[key] as num).toStringAsFixed(0)}/100'
        : '—';

    final errorFrameUrl = _errorFrameUrl(rep);

    // Compact mode: show a slim single-line summary with a dismiss button
    if (_isCompactView) {
      return _buildGlassContainer(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            Icon(
              incorrect ? Icons.warning_amber_rounded : Icons.check_circle,
              color: incorrect ? Colors.redAccent : Colors.greenAccent,
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: AppText(
                'REP ${rep['rep_number'] ?? _repCount} ${form.toUpperCase()}'
                '${incorrect && error.isNotEmpty ? ' — $displayError' : ' • ROM: ${rom.toStringAsFixed(0)}°'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: incorrect ? Colors.redAccent : Colors.greenAccent,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
                ),
              ),
            ),
            if (incorrect && errorFrameUrl != null) ...[
              const SizedBox(width: 6),
              GestureDetector(
                onTap: () => _showErrorFrame(errorFrameUrl),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.redAccent.withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: Colors.redAccent, width: 0.8),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.image_search_rounded,
                        color: Colors.redAccent,
                        size: 14,
                      ),
                      SizedBox(width: 3),
                      AppText(
                        'View Error',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 10.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            InkWell(
              onTap: () {
                setState(() {
                  _lastCompletedRep = null;
                });
              },
              child: const Padding(
                padding: EdgeInsets.all(4),
                child: Icon(Icons.close, color: Colors.white70, size: 16),
              ),
            ),
          ],
        ),
      );
    }

    // Expanded mode: semi-transparent, compact card with dismiss button
    return _buildGlassContainer(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                incorrect ? Icons.warning_amber_rounded : Icons.check_circle,
                color: incorrect ? Colors.redAccent : Colors.greenAccent,
                size: 18,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: AppText(
                  'REP ${rep['rep_number'] ?? _repCount} — '
                  '${form.toUpperCase()}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                  ),
                ),
              ),
              InkWell(
                onTap: () {
                  setState(() {
                    _lastCompletedRep = null;
                  });
                },
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(Icons.close, color: Colors.white70, size: 16),
                ),
              ),
            ],
          ),

          if (incorrect && error.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              displayError,
              style: const TextStyle(
                color: Colors.redAccent,
                fontSize: 11,
                fontWeight: FontWeight.bold,
                shadows: [Shadow(color: Colors.black, blurRadius: 4)],
              ),
            ),
          ],

          const SizedBox(height: 3),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  tr(feedback),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    height: 1.2,
                    shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                  ),
                ),
              ),
              if (incorrect && errorFrameUrl != null) ...[
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: () {
                    _showErrorFrame(errorFrameUrl);
                  },
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Image(
                      image: _errorImageProvider(errorFrameUrl),
                      width: 84,
                      height: 58,
                      fit: BoxFit.contain,
                      errorBuilder: (context, error, stackTrace) {
                        return Container(
                          width: 84,
                          height: 58,
                          color: Colors.white10,
                          alignment: Alignment.center,
                          child: const Icon(
                            Icons.image_not_supported_outlined,
                            color: Colors.white38,
                            size: 16,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ],
          ),

          const SizedBox(height: 6),

          Row(
            children: [
              _completedMetric(
                usesLocalRules ? tr('MOVEMENT SCORE') : 'SCORE',
                rep['score'] == null ? '—' : '${score.toStringAsFixed(0)}/100',
              ),
              _completedMetric(tr('ROM'), '${rom.toStringAsFixed(1)}°'),
              _completedMetric(tr('SPEED'), tr(speed)),
              _completedMetric(
                tr('Duration'),
                '${duration.toStringAsFixed(1)}s',
              ),
            ],
          ),

          const SizedBox(height: 4),

          if (usesLocalRules && components is Map) ...[
            Row(
              children: [
                _completedMetric(tr('Range score'), component('range')),
                _completedMetric(tr('Posture score'), component('posture')),
                _completedMetric(tr('Pace score'), component('pace')),
              ],
            ),
            const SizedBox(height: 4),
          ],

          Row(
            children: [
              if (usesLocalRules) ...[
                _completedMetric(
                  tr('SMOOTHNESS'),
                  '${smoothness.toStringAsFixed(0)}%',
                ),
                _completedMetric(
                  tr('RETURN'),
                  '${returnCompletion.toStringAsFixed(0)}%',
                ),
              ] else ...[
                _completedMetric(
                  'CONFIDENCE',
                  rep['confidence'] == null
                      ? '—'
                      : '${confidence.toStringAsFixed(0)}%',
                ),
                _completedMetric('SPEED', rep['speed']?.toString() ?? 'Good'),
              ],
            ],
          ),
        ],
      ),
    );
  }

  // ============================================================
  // UI
  // ============================================================

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final isWip = isWorkInProgressExercise(_currentAssignedExercise());

    return PopScope(
      canPop: _completed || _isExitingOrSaving,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleExitAttempt();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _handleExitAttempt,
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.sessionName != null && widget.sessionName!.isNotEmpty)
                Text(
                  widget.sessionName!,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Colors.white70,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      _currentExerciseDisplayName(),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  if (isWip) ...[
                    const SizedBox(width: 8),
                    buildWipBadge(isDark: true, compact: true),
                  ],
                ],
              ),
            ],
          ),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  backgroundColor: const Color(0xFF0284C7)
                      .withValues(alpha: 0.25),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                    side: const BorderSide(
                      color: Color(0xFF38BDF8),
                      width: 1.0,
                    ),
                  ),
                ),
                onPressed: () {
                  showExerciseDemoDialog(
                    context,
                    exerciseName: _currentExerciseDisplayName(),
                    ruleOverride: _rules?.rule,
                    side: _currentSide,
                  );
                },
                icon: const Icon(
                  Icons.play_circle_outline_rounded,
                  size: 16,
                  color: Color(0xFF38BDF8),
                ),
                label: Text(
                  tr('How to perform'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  backgroundColor: Colors.white.withValues(alpha: 0.15),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                    side: BorderSide(
                      color: Colors.white.withValues(alpha: 0.25),
                    ),
                  ),
                ),
                onPressed: () {
                  setState(() {
                    _isCompactView = !_isCompactView;
                  });
                },
                icon: Icon(
                  _isCompactView
                      ? Icons.unfold_more_rounded
                      : Icons.unfold_less_rounded,
                  size: 16,
                  color: Colors.greenAccent,
                ),
                label: Text(
                  _isCompactView ? tr('Expand UI') : tr('Compact UI'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
        body: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (_initializing) {
      return const Center(child: CircularProgressIndicator());
    }

    if (!_cameraReady || !_hasCamera) {
      return _buildErrorScreen(
        _connectionError ?? 'Camera could not be started.',
      );
    }

    final double screenHeight = MediaQuery.sizeOf(context).height;

    return Stack(
      fit: StackFit.expand,
      children: [
        // Preview and skeleton share the exact same viewport and orientation.
        if (kIsWeb)
          _webPose!.preview(
            overlay: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: PosePainter(
                    landmarksNotifier: _landmarksNotifier,
                    formNotifier: _formNotifier,
                    isFrontCamera: _webPose!.isFrontCamera,
                  ),
                ),
              ),
            ),
          )
        else
          CameraPreview(
            _controller!,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: PosePainter(
                    landmarksNotifier: _landmarksNotifier,
                    formNotifier: _formNotifier,
                    isFrontCamera:
                        _controller?.description.lensDirection ==
                        CameraLensDirection.front,
                  ),
                ),
              ),
            ),
          ),

        // Top information panel.
        Positioned(top: 10, left: 10, right: 10, child: _buildTopPanel()),

        // Completed-rep result panel.
        if (_lastCompletedRep != null)
          Positioned(
            left: 10,
            right: 10,
            bottom: 70,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: screenHeight * (_isCompactView ? 0.14 : 0.26),
              ),
              child: SingleChildScrollView(
                physics: const ClampingScrollPhysics(),
                child: _buildCompletedRepPanel(),
              ),
            ),
          )
        else
          Positioned(
            left: 10,
            right: 10,
            bottom: 70,
            child: GestureDetector(
              onTap: _showFeedbackDetails,
              child: _buildFeedbackPanel(),
            ),
          ),

        // Skip the current exercise (assigned sessions only).
        if (_canSkipExercise)
          Positioned(
            left: 20,
            bottom: _isCompactView ? 9 : 14,
            child: IconButton.filled(
              key: const ValueKey('skip-exercise-button'),
              style: IconButton.styleFrom(
                minimumSize: const Size(48, 48),
                backgroundColor: Colors.white.withValues(alpha: 0.22),
                foregroundColor: Colors.white,
              ),
              tooltip: tr('Skip exercise'),
              onPressed: _skipCurrentExercise,
              icon: const Icon(Icons.skip_next_rounded),
            ),
          ),

        // End assessment button.
        Positioned(
          left: _isCompactView ? null : (_canSkipExercise ? 76 : 20),
          right: 20,
          bottom: 14,
          child: SizedBox(
            height: _isCompactView ? 38 : 46,
            child: _isCompactView
                ? FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.redAccent.withValues(alpha: 0.82),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(19),
                      ),
                    ),
                    onPressed: _handleExitAttempt,
                    icon: const Icon(Icons.stop_rounded, size: 18),
                    label: Text(
                      tr('End'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  )
                : FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.redAccent.withValues(alpha: 0.85),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: _handleExitAttempt,
                    icon: const Icon(Icons.stop_rounded, size: 20),
                    label: Text(
                      tr('End Assessment'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopPanel() {
    final bool aiLive = _assessmentReady;
    final bool isWip = isWorkInProgressExercise(_currentAssignedExercise());

    Color statusColor;

    if (aiLive) {
      statusColor = Colors.greenAccent;
    } else if (_assessmentStarting) {
      statusColor = Colors.orangeAccent;
    } else {
      statusColor = Colors.redAccent;
    }

    // Compact mode: ultra-slim single-line header with small exercise name & rep counter
    if (_isCompactView) {
      return _buildGlassContainer(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: statusColor.withValues(alpha: 0.6),
                        blurRadius: 4,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    _currentExerciseDisplayName(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12.5,
                      shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                    ),
                  ),
                ),
                if (isWip) ...[
                  const SizedBox(width: 6),
                  buildWipBadge(isDark: true, compact: true),
                ],
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _assignedMode
                        ? '$_currentCorrectReps/${_currentAssignedTarget()} reps'
                        : 'REP $_repCount',
                    style: const TextStyle(
                      color: Colors.greenAccent,
                      fontWeight: FontWeight.bold,
                      fontSize: 11.5,
                      shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Tooltip(
                  message: 'How to perform',
                  child: InkWell(
                    onTap: () {
                      showExerciseDemoDialog(
                        context,
                        exerciseName: _currentExerciseDisplayName(),
                        ruleOverride: _rules?.rule,
                        side: _currentSide,
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0284C7).withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: const Color(0xFF38BDF8).withValues(alpha: 0.4),
                        ),
                      ),
                      child: const Icon(
                        Icons.play_circle_outline_rounded,
                        color: Color(0xFF38BDF8),
                        size: 15,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Tooltip(
                  message: 'Expand UI',
                  child: InkWell(
                    onTap: () {
                      setState(() {
                        _isCompactView = false;
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Icon(
                        Icons.unfold_more_rounded,
                        color: Colors.white70,
                        size: 15,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                _compactStat(
                  tr('Stage'),
                  _stageText(
                    (_movementMetrics['state'] ?? 'POSITIONING').toString(),
                  ),
                ),
                _compactStat(
                  tr(_rules?.rule.isUpperBody == false ? 'Leg' : 'Arm'),
                  tr((_movementMetrics['expected_hand'] ?? '—').toString()),
                ),
                _compactStat(
                  tr('Angle'),
                  _movementMetrics['angle'] == null
                      ? '—'
                      : '${_toDouble(_movementMetrics['angle']).toStringAsFixed(0)}°',
                ),
                _compactStat(
                  tr('Target held'),
                  _movementMetrics['target_reached'] == true
                      ? tr('Yes')
                      : tr('Not yet'),
                ),
                _compactStat(
                  tr(
                    ExerciseRule.forExercise(_currentAssignedExercise())
                            .isUpperBody
                        ? 'Last score'
                        : 'Camera score',
                  ),
                  _scoreAvailable ? _score.toStringAsFixed(0) : '—',
                ),
              ],
            ),
          ],
        ),
      );
    }

    // Expanded mode: compact translucent glass card with stats strip
    return _buildGlassContainer(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: statusColor.withValues(alpha: 0.6),
                      blurRadius: 4,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Text(
                _connectionStatus,
                style: TextStyle(
                  color: statusColor,
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                  shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
                ),
              ),
              if (isWip) ...[
                const SizedBox(width: 6),
                buildWipBadge(isDark: true, compact: true),
              ],
              if (_assignedMode) ...[
                AppText(
                  '$_currentCorrectReps/${_currentAssignedTarget()} Correct',
                  style: const TextStyle(
                    color: Colors.greenAccent,
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                    shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                  ),
                ),
                const SizedBox(width: 6),
                AppText(
                  '(Ex ${_currentAssignedIndex + 1}/${_assignedExercises.length})',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: AppText(
                  'REP $_repCount',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                    shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 6),

          // Streamlined stats strip: SCORE, ROM, SPEED, FORM
          Wrap(
            alignment: WrapAlignment.spaceAround,
            spacing: 14,
            runSpacing: 6,
            children: [
              _compactStat(
                tr(
                  _movementMetrics['score_kind'] ==
                          'descriptive_movement_control'
                      ? 'CONTROL'
                      : _movementMetrics['score_kind'] ==
                            'rule_heuristic_not_accuracy'
                      ? 'Camera score'
                      : 'Last score',
                ),
                _scoreAvailable ? _score.toStringAsFixed(0) : '—',
              ),
              _compactStat(tr('ROM'), '${_rom.toStringAsFixed(1)}°'),
              _compactStat(tr('SPEED'), tr(_speed)),
              _compactStat(
                tr('FORM'),
                tr(_form),
                valueColor: _form.toLowerCase().contains('incorrect')
                    ? Colors.redAccent
                    : _form.toLowerCase().contains('correct')
                    ? Colors.greenAccent
                    : Colors.white,
              ),
            ],
          ),

          if (!ExerciseRule.forExercise(_currentAssignedExercise()).isUpperBody)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                tr('Camera estimate; confirm form with your clinician.'),
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.76),
                  fontSize: 10,
                ),
              ),
            ),

          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                  title: Text(tr('Movement thresholds')),
                  content: SingleChildScrollView(
                    child: ExerciseThresholds(
                      exercise: _currentAssignedExercise(),
                      ruleOverride: _rules?.rule,
                      side: _currentSide,
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(tr('Close')),
                    ),
                  ],
                ),
              ),
              icon: const Icon(
                Icons.straighten_rounded,
                size: 16,
                color: Colors.white70,
              ),
              label: Text(
                tr('Movement thresholds'),
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ),
          ),
          if (_movementMetrics['state'] != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 14,
              runSpacing: 6,
              children: [
                _compactStat(
                  tr(_rules?.rule.isUpperBody == false ? 'Leg' : 'Arm'),
                  tr(_movementMetrics['expected_hand'].toString()),
                ),
                if (_rules?.rule.id == kShoulderRotation &&
                    _movementMetrics['tracking_metrics'] is Map) ...[
                  _compactStat(
                    tr('Elbow bend'),
                    'L ${_toDouble((_movementMetrics['tracking_metrics'] as Map)['left_elbow_bend']).toStringAsFixed(0)}° / R ${_toDouble((_movementMetrics['tracking_metrics'] as Map)['right_elbow_bend']).toStringAsFixed(0)}°',
                  ),
                  _compactStat(
                    tr('Upper arm position'),
                    'L ${_toDouble((_movementMetrics['tracking_metrics'] as Map)['left_image_upper_arm']).toStringAsFixed(0)}° / R ${_toDouble((_movementMetrics['tracking_metrics'] as Map)['right_image_upper_arm']).toStringAsFixed(0)}°',
                  ),
                ],
                _compactStat(
                  tr('Stage'),
                  _stageText(
                    (_movementMetrics['state'] ?? 'READY').toString(),
                  ),
                ),
                _compactStat(
                  tr('Angle'),
                  _movementMetrics['angle'] == null
                      ? '—'
                      : '${_toDouble(_movementMetrics['angle']).toStringAsFixed(0)}°',
                ),
                _compactStat(
                  tr('Target'),
                  _rules?.rule.id == kElbowFlexionExtension &&
                          _rules?.side != null
                      ? '${_rules?.side == ExerciseSide.right ? 'R' : 'L'} ≤${_toDouble(_movementMetrics['required_target']).toStringAsFixed(2)}°'
                      : _rules?.rule.id == kElbowFlexionExtension
                      ? 'L ≤${_toDouble(_movementMetrics['required_left_target']).toStringAsFixed(2)}° / R ≤${_toDouble(_movementMetrics['required_right_target']).toStringAsFixed(2)}°'
                      : _rules?.rule.id == kShoulderRotation
                      ? '±${_toDouble(_movementMetrics['required_target']).toStringAsFixed(0)}°'
                      : '${_rules?.rule.increasing == true ? '≥' : '≤'}${_rules?.rule.target.toStringAsFixed(0) ?? '—'}°',
                ),
                _compactStat(
                  tr('Target held'),
                  _movementMetrics['target_reached'] == true
                      ? tr('Yes')
                      : tr('Not yet'),
                ),
                if (_rules?.rule.usesBothArms == true &&
                    _rules?.side != ExerciseSide.right) ...[
                  _compactStat(
                    tr('Left angle'),
                    _movementMetrics['left_angle'] == null
                        ? '—'
                        : '${_toDouble(_movementMetrics['left_angle']).toStringAsFixed(0)}°',
                  ),
                ],
                if (_rules?.rule.usesBothArms == true &&
                    _rules?.side != ExerciseSide.left) ...[
                  _compactStat(
                    tr('Right angle'),
                    _movementMetrics['right_angle'] == null
                        ? '—'
                        : '${_toDouble(_movementMetrics['right_angle']).toStringAsFixed(0)}°',
                  ),
                ],
                _compactStat(
                  tr('Duration'),
                  _movementMetrics['duration'] == null
                      ? '—'
                      : '${_toDouble(_movementMetrics['duration']).toStringAsFixed(1)} s',
                ),
                _compactStat(
                  tr('Smoothness'),
                  _movementMetrics['smoothness'] == null
                      ? '—'
                      : '${_toDouble(_movementMetrics['smoothness']).toStringAsFixed(0)}/100',
                ),
                _compactStat(
                  tr('Return'),
                  _movementMetrics['return_completion'] == null
                      ? '—'
                      : '${_toDouble(_movementMetrics['return_completion']).toStringAsFixed(0)}%',
                ),
              ],
            ),
          ],
          if (_assignmentDeadline != null)
            SessionDeadline(deadline: _assignmentDeadline!),
          if (_connectionError != null) ...[
            const SizedBox(height: 4),
            Text(
              _connectionError!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.redAccent,
                fontSize: 10,
                shadows: [Shadow(color: Colors.black, blurRadius: 4)],
              ),
            ),
            if (!_assessmentReady)
              TextButton.icon(
                onPressed: _assessmentStarting
                    ? null
                    : () {
                        unawaited(_retryConnection());
                      },
                icon: const Icon(Icons.refresh, size: 16),
                label: Text(tr('Retry')),
              ),
          ],
        ],
      ),
    );
  }

  Widget _compactStat(String title, String value, {Color? valueColor}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          title,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.65),
            fontSize: 8.5,
            fontWeight: FontWeight.bold,
            letterSpacing: 0.5,
            shadows: const [Shadow(color: Colors.black, blurRadius: 3)],
          ),
        ),
        const SizedBox(height: 1),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: valueColor ?? Colors.white,
            fontSize: 12.5,
            fontWeight: FontWeight.bold,
            shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
          ),
        ),
      ],
    );
  }

  Widget _buildErrorPreview() {
    final url = _latestErrorFrame!;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Tooltip(
        message: tr('View Error'),
        child: InkWell(
          onTap: () => _showErrorFrame(url),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Image(
              image: _errorImageProvider(url),
              width: _isCompactView ? 40 : 64,
              height: _isCompactView ? 32 : 46,
              fit: BoxFit.cover,
              errorBuilder: (_, error, stack) =>
                  const Icon(Icons.image_search_rounded, color: Colors.white),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFeedbackPanel() {
    final bool incorrect = _form.toLowerCase().contains('incorrect');

    if (_isCompactView) {
      return _buildGlassContainer(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            if (_latestErrorFrame != null) _buildErrorPreview(),
            Icon(
              incorrect
                  ? Icons.warning_amber_rounded
                  : Icons.accessibility_new_rounded,
              color: wireframeColor(_form),
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _errorType.isNotEmpty
                    ? '${_errorLabel(_errorType)}: ${tr(_feedback)}'
                    : tr(_feedback),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                ),
              ),
            ),
          ],
        ),
      );
    }

    return _buildGlassContainer(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (_latestErrorFrame != null) _buildErrorPreview(),
          Icon(
            incorrect
                ? Icons.warning_amber_rounded
                : Icons.accessibility_new_rounded,
            color: wireframeColor(_form),
            size: 22,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_errorType.isNotEmpty) ...[
                  Text(
                    _movementMetrics['incorrect_step'] == null
                        ? _errorLabel(_errorType)
                        : '${tr('Incorrect step')}: ${tr(_movementMetrics['incorrect_step'].toString())} · ${_errorLabel(_errorType)}',
                    style: const TextStyle(
                      color: Colors.redAccent,
                      fontWeight: FontWeight.bold,
                      fontSize: 11.5,
                      shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  tr(_feedback),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    height: 1.2,
                    shadows: [Shadow(color: Colors.black, blurRadius: 4)],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showFeedbackDetails() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(
        tr(
          _form.toLowerCase().contains('incorrect')
              ? 'Incorrect movement'
              : 'Movement feedback',
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(tr(_feedback)),
            if (_movementMetrics['incorrect_step'] != null) ...[
              const SizedBox(height: 8),
              Text(
                '${tr('Incorrect step')}: ${tr(_movementMetrics['incorrect_step'].toString())}',
              ),
            ],
            const SizedBox(height: 12),
            ExerciseThresholds(
              exercise: _currentAssignedExercise(),
              ruleOverride: _rules?.rule,
              side: _currentSide,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('Close')),
        ),
      ],
    ),
  );

  Widget _buildErrorScreen(String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.redAccent, size: 64),
            const SizedBox(height: 16),
            const AppText(
              'Live Assessment Error',
              style: TextStyle(
                color: Colors.white,
                fontSize: 21,
                fontWeight: FontWeight.bold,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            Text(
              message,
              style: const TextStyle(color: Colors.white70),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            if (_safetyAccepted)
              TextButton(onPressed: _retryConnection, child: Text(tr('Retry'))),
            FilledButton(
              onPressed: () {
                Navigator.pop(context);
              },
              child: const AppText('Go Back'),
            ),
          ],
        ),
      ),
    );
  }

  // ============================================================
  // DISPOSE
  // ============================================================

  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_recordFrameTimings);
    _assignmentWatch?.cancel();
    _deadlineTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);

    _isExitingOrSaving = true;
    _streaming = false;
    _assessmentReady = false;
    _wireframeTimeout?.cancel();
    _poseAnimation.dispose();

    _landmarksNotifier.dispose();
    _formNotifier.dispose();

    _poseGeneration++;
    if (kIsWeb) {
      final web = _webPose;
      _webPose = null;
      if (web != null) {
        web.stop();
        if (_safetyAccepted) unawaited(web.keepScreenOn(false));
        web.dispose();
      }
      _pendingWebPose?.dispose();
      _pendingWebPose = null;
    } else {
      if (_safetyAccepted) unawaited(_poseService.keepScreenOn(false));
      _poseService.dispose();
    }

    try {
      if (_controller != null && _controller!.value.isStreamingImages) {
        _controller!.stopImageStream();
      }
    } catch (_) {}

    _controller?.dispose();

    super.dispose();
  }

  void _recordFrameTimings(List<FrameTiming> timings) {
    for (final timing in timings) {
      final ms =
          math.max(
            timing.buildDuration.inMicroseconds,
            timing.rasterDuration.inMicroseconds,
          ) /
          1000;
      _timedFrames++;
      if (ms > 16.7) _slowFrames++;
      _worstFrameMs = math.max(_worstFrameMs, ms);
    }
  }
}

// ================================================================
// POSE PAINTER (OPTIMIZED + ISOLATED REPAINT)
// ================================================================

class PosePainter extends CustomPainter {
  final ValueNotifier<List<LiveLandmark>> landmarksNotifier;
  final ValueNotifier<String> formNotifier;
  final bool isFrontCamera;

  PosePainter({
    required this.landmarksNotifier,
    required this.formNotifier,
    this.isFrontCamera = true,
  }) : super(repaint: Listenable.merge([landmarksNotifier, formNotifier]));

  static const List<List<int>> connections = [
    // Face
    [0, 1],
    [1, 2],
    [2, 3],
    [3, 7],
    [0, 4],
    [4, 5],
    [5, 6],
    [6, 8],

    // Torso
    [11, 12],
    [11, 23],
    [12, 24],
    [23, 24],

    // Left arm
    [11, 13],
    [13, 15],

    // Right arm
    [12, 14],
    [14, 16],

    // Left hand
    [15, 17],
    [15, 19],
    [15, 21],

    // Right hand
    [16, 18],
    [16, 20],
    [16, 22],

    // Left leg
    [23, 25],
    [25, 27],
    [27, 29],
    [29, 31],

    // Right leg
    [24, 26],
    [26, 28],
    [28, 30],
    [30, 32],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final landmarks = landmarksNotifier.value;
    final form = formNotifier.value;

    if (landmarks.length != 33) {
      return;
    }

    final Paint linePaint = Paint()
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round
      ..color = wireframeColor(form);

    final Paint pointPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = wireframeColor(form);

    // Precompute all 33 screen offsets once to avoid over 100 allocations per frame
    final points = List<Offset>.filled(33, Offset.zero);
    final double w = size.width;
    final double h = size.height;

    for (int i = 0; i < 33; i++) {
      final lm = landmarks[i];
      // ML Kit returns coordinates in the upright camera image.
      // For front camera, Flutter's CameraPreview mirrors horizontally, so mirror X.
      // For back camera, preview is not mirrored.
      final double x = isFrontCamera
          ? (1.0 - lm.x).clamp(0.0, 1.0)
          : lm.x.clamp(0.0, 1.0);
      final double y = lm.y.clamp(0.0, 1.0);
      points[i] = Offset(x * w, y * h);
    }

    for (final connection in connections) {
      final int first = connection[0];
      final int second = connection[1];

      if (!landmarks[first].drawable || !landmarks[second].drawable) {
        continue;
      }

      canvas.drawLine(points[first], points[second], linePaint);
    }

    for (int i = 0; i < 33; i++) {
      if (!landmarks[i].drawable) {
        continue;
      }

      canvas.drawCircle(points[i], 4, pointPaint);
    }
  }

  @override
  bool shouldRepaint(covariant PosePainter oldDelegate) =>
      oldDelegate.isFrontCamera != isFrontCamera ||
      oldDelegate.landmarksNotifier != landmarksNotifier ||
      oldDelegate.formNotifier != formNotifier;
}

// ================================================================
// ERROR FRAME VIEWER DIALOG (MAXIMIZE / MINIMIZE / ZOOM)
// ================================================================

class _ErrorFrameViewerDialog extends StatefulWidget {
  final String url;

  const _ErrorFrameViewerDialog({required this.url});

  @override
  State<_ErrorFrameViewerDialog> createState() =>
      _ErrorFrameViewerDialogState();
}

class _ErrorFrameViewerDialogState extends State<_ErrorFrameViewerDialog> {
  bool _isFullscreen = false;
  final TransformationController _transformationController =
      TransformationController();

  @override
  void dispose() {
    _transformationController.dispose();
    super.dispose();
  }

  void _resetZoom() {
    _transformationController.value = Matrix4.identity();
  }

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final screenSize = MediaQuery.sizeOf(context);

    if (_isFullscreen) {
      return Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: SafeArea(
          child: Stack(
            children: [
              // Zoomable Image
              Positioned.fill(
                child: InteractiveViewer(
                  transformationController: _transformationController,
                  minScale: 0.8,
                  maxScale: 5.0,
                  child: Center(
                    child: Image(
                      image: _errorImageProvider(widget.url),
                      fit: BoxFit.contain,
                      errorBuilder: (context, error, stackTrace) {
                        return const Center(
                          child: AppText(
                            'Error frame unavailable.',
                            style: TextStyle(color: Colors.white70),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),

              // Fullscreen Top Bar Controls
              Positioned(
                top: 8,
                left: 16,
                right: 16,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.70),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.warning_amber_rounded,
                        color: Colors.redAccent,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: AppText(
                          'WHERE THE FORM WENT WRONG',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: tr('Reset Zoom'),
                        icon: const Icon(
                          Icons.refresh_rounded,
                          color: Colors.white70,
                          size: 20,
                        ),
                        onPressed: _resetZoom,
                      ),
                      IconButton(
                        tooltip: tr('Minimize'),
                        icon: const Icon(
                          Icons.fullscreen_exit_rounded,
                          color: Colors.white,
                          size: 24,
                        ),
                        onPressed: () {
                          setState(() {
                            _isFullscreen = false;
                          });
                        },
                      ),
                      IconButton(
                        tooltip: tr('Close'),
                        icon: const Icon(
                          Icons.close_rounded,
                          color: Colors.white70,
                          size: 22,
                        ),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
              ),

              // Bottom hint
              Positioned(
                bottom: 16,
                left: 0,
                right: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: const AppText(
                      'Pinch or drag to zoom and inspect form error',
                      style: TextStyle(color: Colors.white60, fontSize: 11),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // Normal dialog mode
    return Dialog(
      backgroundColor: Colors.grey.shade900,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.2)),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 600,
          maxHeight: screenSize.height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    color: Colors.redAccent,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: AppText(
                      'WHERE THE FORM WENT WRONG',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr('Maximize to Fullscreen'),
                    icon: const Icon(
                      Icons.fullscreen_rounded,
                      color: Colors.white,
                      size: 24,
                    ),
                    onPressed: () {
                      setState(() {
                        _isFullscreen = true;
                      });
                    },
                  ),
                  IconButton(
                    tooltip: tr('Close'),
                    icon: const Icon(
                      Icons.close_rounded,
                      color: Colors.white70,
                      size: 22,
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Colors.white12),

            // Zoomable Image
            Flexible(
              child: Container(
                color: Colors.black,
                constraints: BoxConstraints(
                  minHeight: 220,
                  maxHeight: screenSize.height * 0.55,
                ),
                child: InteractiveViewer(
                  transformationController: _transformationController,
                  minScale: 0.8,
                  maxScale: 4.0,
                  child: Center(
                    child: Image(
                      image: _errorImageProvider(widget.url),
                      fit: BoxFit.contain,
                      errorBuilder: (context, error, stackTrace) {
                        return const Padding(
                          padding: EdgeInsets.all(32),
                          child: AppText(
                            'Error frame unavailable.',
                            style: TextStyle(color: Colors.white70),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),

            const Divider(height: 1, color: Colors.white12),

            // Footer actions / tips
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  const Icon(
                    Icons.pinch_outlined,
                    color: Colors.white38,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: AppText(
                      'Pinch to zoom • Tap maximize for fullscreen',
                      style: TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white70,
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _resetZoom,
                    child: const AppText(
                      'Reset Zoom',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white12,
                      foregroundColor: Colors.white,
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => Navigator.pop(context),
                    child: const AppText(
                      'Done',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final Map<String, ImageProvider> _errorImageProviders = {};

ImageProvider _errorImageProvider(String value) {
  final existing = _errorImageProviders[value];
  if (existing != null) return existing;
  ImageProvider provider;
  if (value.startsWith('data:image/jpeg;base64,')) {
    try {
      provider = MemoryImage(
        base64Decode(value.substring(value.indexOf(',') + 1)),
      );
    } on FormatException {
      return NetworkImage(
        value,
      ); // The widget's errorBuilder handles invalid images.
    }
  } else {
    provider = NetworkImage(value);
  }
  // Keep the same provider across live-stat rebuilds, avoiding repeated JPEG
  // decoding on the UI thread. Bound camera-image memory across practice reps.
  if (_errorImageProviders.length >= 4) {
    final stale = _errorImageProviders.remove(_errorImageProviders.keys.first);
    if (stale != null) unawaited(stale.evict());
  }
  _errorImageProviders[value] = provider;
  return provider;
}
