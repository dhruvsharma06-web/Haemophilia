import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import 'web_pose_source.dart' show WebPoseUnavailable;

/// Non-web stub. Live tracking on Android uses LocalPoseService instead.
class WebPoseSource {
  WebPoseSource();

  static UnsupportedError _unsupported() =>
      UnsupportedError('WebPoseSource is only available on the web.');

  Future<void> initialize(String exercise) async {
    throw WebPoseUnavailable.fromCode('Unsupported');
  }

  bool get isFrontCamera => throw _unsupported();

  Size get frameSize => throw _unsupported();

  Widget preview({required Widget overlay}) => throw _unsupported();

  void start(
    void Function(Map<String, dynamic> pose) onPose, {
    int minIntervalMs = 66,
    void Function(WebPoseUnavailable error)? onError,
  }) => throw _unsupported();

  void stop() => throw _unsupported();

  Future<Uint8List?> snapshot({int maxSide = 640}) => throw _unsupported();

  Future<Uint8List?> reviewImage() => throw _unsupported();

  Future<void> keepScreenOn(bool enabled) => throw _unsupported();

  void reset() => throw _unsupported();

  void dispose() => throw _unsupported();
}
