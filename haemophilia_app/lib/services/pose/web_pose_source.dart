/// Browser pose engine wrapper (contract C5).
///
/// On the web this talks to `window.hemoPose` (web/pose/hemo_pose.js). On every
/// other platform a stub with the identical API is exported, so Android/iOS
/// builds never compile `dart:js_interop`.
library;

export 'web_pose_source_stub.dart'
    if (dart.library.js_interop) 'web_pose_source_web.dart';

/// Raised when the browser pose engine cannot start. [message] is patient
/// facing English text.
///
/// Defined here (not in the stub/web files) so both implementations expose the
/// same type. The stub/web files import this library back; Dart allows that
/// library cycle.
class WebPoseUnavailable implements Exception {
  const WebPoseUnavailable(this.code, this.message);

  /// 'CameraDenied' | 'CameraUnavailable' | 'ModelLoadFailed' | 'Unsupported'
  final String code;
  final String message;

  static const String cameraDeniedMessage =
      'Camera access was blocked. Allow the camera for this site in Safari '
      '(tap aA in the address bar → Website Settings → Camera → Allow), then '
      'try again.';
  static const String cameraUnavailableMessage =
      'No camera was found or it is being used by another app.';
  static const String modelLoadFailedMessage =
      'The exercise tracker could not load. Check your internet connection '
      'and try again.';
  static const String unsupportedMessage =
      "This browser can't run live exercise tracking. Use Safari on iOS 16.4 "
      'or later, or Chrome.';

  /// Maps a JS `Error.name` to an exception; unknown names become 'Unsupported'.
  factory WebPoseUnavailable.fromCode(String code) {
    switch (code) {
      case 'CameraDenied':
        return const WebPoseUnavailable('CameraDenied', cameraDeniedMessage);
      case 'CameraUnavailable':
        return const WebPoseUnavailable(
          'CameraUnavailable',
          cameraUnavailableMessage,
        );
      case 'ModelLoadFailed':
        return const WebPoseUnavailable(
          'ModelLoadFailed',
          modelLoadFailedMessage,
        );
      default:
        return const WebPoseUnavailable('Unsupported', unsupportedMessage);
    }
  }

  @override
  String toString() => 'WebPoseUnavailable($code): $message';
}
