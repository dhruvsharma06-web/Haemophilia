import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../../utils/exercise_utils.dart';
import 'web_pose_source.dart' show WebPoseUnavailable;

// ---------------------------------------------------------------------------
// JS interop surface of window.hemoPose (contract C2).
// ---------------------------------------------------------------------------

extension type _InitResult._(JSObject _) implements JSObject {
  external JSNumber get width;
  external JSNumber get height;
  external JSBoolean get front;
}

extension type _HemoPose._(JSObject _) implements JSObject {
  external JSPromise<_InitResult> init(JSObject opts);
  external web.HTMLElement view();
  external void start(
    JSFunction onPose,
    JSNumber minIntervalMs,
    JSFunction onError,
  );
  external void stop();
  external JSPromise<JSUint8Array?> snapshot(JSNumber maxSide);
  external JSPromise<JSUint8Array?> reviewImage();
  external JSPromise<JSAny?> wakeLock(JSBoolean enabled);
  external void reset();
  external void dispose();
}

@JS('hemoPose')
external _HemoPose? get _hemoPoseGlobal;

int _viewCounter = 0;

class WebPoseSource {
  WebPoseSource();

  _HemoPose? _engine;
  bool _front = true;
  Size _frameSize = const Size(640, 480);
  String? _viewType;
  bool _disposed = false;

  bool get isFrontCamera => _front;

  Size get frameSize => _frameSize;

  _HemoPose get _requireEngine {
    final engine = _engine;
    if (engine == null || _disposed) {
      throw StateError('WebPoseSource is not initialised.');
    }
    return engine;
  }

  /// Same exercise -> flags mapping as LocalPoseService.initialize.
  Future<void> initialize(String exercise) async {
    final id = normalizeExerciseId(exercise);
    final worldPose =
        id == kElbowFlexionExtension ||
        id == kShoulderRotation ||
        id == kAssistedElbowFlexionV5;
    final temporalPose =
        id == kShoulderRotation || id == kAssistedElbowFlexionV5;
    final sideways = [
      kHeelSlide,
      kStraightLegRaise,
      kTerminalKneeExtension,
    ].contains(id);

    final engine = _hemoPoseGlobal;
    if (engine == null) {
      throw WebPoseUnavailable.fromCode('Unsupported');
    }

    // Held before init resolves so dispose() during a slow first load (the
    // camera is already open by then) still reaches the engine.
    _engine = engine;
    try {
      final opts = <String, Object?>{
        'worldPose': worldPose,
        'temporalPose': temporalPose,
        'sideways': sideways,
        'assetBase': 'pose/',
      }.jsify()! as JSObject;
      final result = await engine.init(opts).toDart;
      _front = result.front.toDart;
      _frameSize = Size(result.width.toDartDouble, result.height.toDartDouble);
    } catch (error) {
      if (_disposed) return;
      throw WebPoseUnavailable.fromCode(_errorName(error));
    }
    if (_disposed) return;

    final viewType = 'hemo-pose-view-${_viewCounter++}';
    _viewType = viewType;
    ui_web.platformViewRegistry.registerViewFactory(
      viewType,
      (int viewId) => engine.view(),
    );
  }

  Widget preview({required Widget overlay}) {
    final viewType = _viewType;
    if (viewType == null) {
      throw StateError('WebPoseSource is not initialised.');
    }
    final size = _frameSize;
    final ratio = size.height <= 0 ? 4 / 3 : size.width / size.height;
    // Center loosens the parent's tight constraints so the box keeps the
    // frame's aspect ratio; the video and the overlay then share one box and
    // the normalised landmarks line up with the picture.
    return Center(
      child: AspectRatio(
        aspectRatio: ratio,
        child: Stack(
          fit: StackFit.expand,
          children: [HtmlElementView(viewType: viewType), overlay],
        ),
      ),
    );
  }

  /// [onError] receives failures the engine cannot recover from while running
  /// (the camera track ended and could not be reopened, or the model could
  /// not be recreated), so the screen can show its retry UI.
  void start(
    void Function(Map<String, dynamic> pose) onPose, {
    int minIntervalMs = 66,
    void Function(WebPoseUnavailable error)? onError,
  }) {
    final engine = _requireEngine;
    final callback = ((JSString json) {
      if (_disposed) return;
      try {
        final decoded = jsonDecode(json.toDart);
        if (decoded is Map) {
          onPose(_normalizePayload(Map<String, dynamic>.from(decoded)));
        }
      } catch (error) {
        debugPrint('Web pose payload error: $error');
      }
    }).toJS;
    final errorCallback = ((JSString name) {
      if (_disposed) return;
      onError?.call(WebPoseUnavailable.fromCode(_errorName(name.toDart)));
    }).toJS;
    engine.start(callback, minIntervalMs.toDouble().toJS, errorCallback);
  }

  void stop() {
    final engine = _engine;
    if (engine == null || _disposed) return;
    try {
      engine.stop();
    } catch (error) {
      debugPrint('Web pose stop: $error');
    }
  }

  Future<Uint8List?> snapshot({int maxSide = 640}) async {
    final engine = _engine;
    if (engine == null || _disposed) return null;
    try {
      final bytes = await engine.snapshot(maxSide.toDouble().toJS).toDart;
      return bytes?.toDart;
    } catch (error) {
      debugPrint('Web pose snapshot: $error');
      return null;
    }
  }

  Future<Uint8List?> reviewImage() async {
    final engine = _engine;
    if (engine == null || _disposed) return null;
    try {
      final Uint8List? bytes = await (() async {
        final raw = await engine.reviewImage().toDart;
        return raw?.toDart;
      })().timeout(
        const Duration(milliseconds: 300),
        onTimeout: () => null,
      );
      return bytes;
    } catch (error) {
      debugPrint('Web pose review image: $error');
      return null;
    }
  }

  Future<void> keepScreenOn(bool enabled) async {
    final engine = _engine;
    if (engine == null || _disposed) return;
    try {
      await engine.wakeLock(enabled.toJS).toDart;
    } catch (error) {
      debugPrint('Web wake lock: $error');
    }
  }

  void reset() {
    final engine = _engine;
    if (engine == null || _disposed) return;
    try {
      engine.reset();
    } catch (error) {
      debugPrint('Web pose reset: $error');
    }
  }

  void dispose() {
    if (_disposed) return;
    final engine = _engine;
    _disposed = true;
    if (engine == null) return;
    try {
      engine.dispose();
    } catch (error) {
      debugPrint('Web pose dispose: $error');
    }
    _engine = null;
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

const _knownErrorNames = [
  'CameraDenied',
  'CameraUnavailable',
  'ModelLoadFailed',
  'Unsupported',
];

/// Extracts the JS `Error.name` from a caught object; falls back to matching
/// the known names in its string form; otherwise 'Unsupported'.
String _errorName(Object error) {
  if (error is WebPoseUnavailable) return error.code;
  try {
    final name = (error as JSObject).getProperty<JSAny?>('name'.toJS);
    if (name != null) {
      final text = (name as JSString).toDart;
      if (_knownErrorNames.contains(text)) return text;
    }
  } catch (_) {
    // Not a JS object; fall through to the string match.
  }
  final text = error.toString();
  for (final known in _knownErrorNames) {
    if (text.contains(known)) return known;
  }
  return 'Unsupported';
}

double? _asDouble(Object? value) => value is num ? value.toDouble() : null;

List<Map<String, dynamic>> _landmarkList(Object? raw) {
  if (raw is! List) return <Map<String, dynamic>>[];
  return <Map<String, dynamic>>[
    for (final item in raw)
      if (item is Map)
        <String, dynamic>{
          for (final entry in item.entries)
            entry.key.toString(): entry.value is num
                ? (entry.value as num).toDouble()
                : entry.value,
        },
  ];
}

Map<String, dynamic> _normalizePayload(Map<String, dynamic> payload) {
  payload['landmarks'] = _landmarkList(payload['landmarks']);
  if (payload.containsKey('world_landmarks')) {
    payload['world_landmarks'] = _landmarkList(payload['world_landmarks']);
  }
  final quality = _asDouble(payload['trackingQuality']);
  if (quality != null) payload['trackingQuality'] = quality;
  return payload;
}
