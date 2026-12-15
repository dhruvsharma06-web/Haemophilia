import 'package:flutter/material.dart';

Color wireframeColor(String form) {
  final status = form.trim().toLowerCase();
  if (status.contains('incorrect')) return Colors.redAccent;
  if (status == 'correct') return Colors.greenAccent;
  if (status == 'adjusting') return Colors.amberAccent;
  return Colors.blueGrey.shade300;
}

class LiveLandmark {
  final double x;
  final double y;
  final double z;
  final double visibility;

  const LiveLandmark({
    required this.x,
    required this.y,
    required this.z,
    required this.visibility,
  });

  factory LiveLandmark.fromMap(Map point) {
    double read(String field, [double fallback = double.nan]) {
      final value = point[field];
      return value is num ? value.toDouble() : fallback;
    }

    final visibility = read('visibility', 0);
    final presence = read('presence', 1);
    return LiveLandmark(
      x: read('x'),
      y: read('y'),
      z: read('z', 0),
      visibility: visibility.isFinite && presence.isFinite
          ? (visibility < presence ? visibility : presence)
          : 0,
    );
  }

  static const hidden = LiveLandmark(x: 0, y: 0, z: 0, visibility: 0);

  bool get inFrame =>
      x.isFinite &&
      y.isFinite &&
      z.isFinite &&
      visibility.isFinite &&
      x >= 0 &&
      x <= 1 &&
      y >= 0 &&
      y <= 1;

  bool get drawable => inFrame && visibility >= .5;

  double distanceTo(LiveLandmark other) =>
      (Offset(x, y) - Offset(other.x, other.y)).distance;

  static LiveLandmark blend(LiveLandmark from, LiveLandmark to, double t) {
    // Hide lost joints immediately and never animate a reacquired joint from
    // the origin or across a tracking discontinuity.
    if (!from.drawable || !to.drawable || from.distanceTo(to) > .12) return to;
    return LiveLandmark(
      x: from.x + (to.x - from.x) * t,
      y: from.y + (to.y - from.y) * t,
      z: from.z + (to.z - from.z) * t,
      visibility: to.visibility,
    );
  }
}

/// Filters the camera overlay only. Rep rules use the original measurements.
class WireframeTracker {
  List<LiveLandmark> _previous = const [];
  List<LiveLandmark> _filtered = const [];
  String? _repForm;
  Duration _repFormUntil = Duration.zero;

  void clear() {
    _previous = const [];
    _filtered = const [];
    _repForm = null;
  }

  String formForFrame({
    required String liveForm,
    required String stage,
    required bool tracking,
    required Duration elapsed,
    String? completedRepForm,
  }) {
    if (!tracking) {
      _repForm = null;
      return 'Waiting';
    }
    if (completedRepForm != null) {
      _repForm = completedRepForm;
      _repFormUntil = elapsed + const Duration(milliseconds: 850);
    } else if (stage != 'READY' && stage != 'POSITIONING') {
      _repForm = null;
    }
    if (elapsed < _repFormUntil) return _repForm ?? liveForm;
    return liveForm;
  }

  List<LiveLandmark> update(List<LiveLandmark> points) {
    if (points.length != 33) {
      clear();
      return const [];
    }
    final filtered = List<LiveLandmark>.generate(33, (index) {
      final sample = points[index];
      if (!sample.drawable) return LiveLandmark.hidden;
      final old = _filtered.isEmpty ? LiveLandmark.hidden : _filtered[index];
      final previous = _previous.isEmpty
          ? LiveLandmark.hidden
          : _previous[index];
      final confirmed = previous.drawable && sample.distanceTo(previous) <= .08;
      if (!old.drawable) {
        return confirmed && sample.visibility >= .6
            ? sample
            : LiveLandmark.hidden;
      }
      final distance = sample.distanceTo(old);
      if (distance > .12) return confirmed ? sample : old;
      // Damp stationary jitter and follow deliberate movement promptly.
      return LiveLandmark.blend(
        old,
        sample,
        (.33 + distance * 12).clamp(.33, 1),
      );
    }, growable: false);
    _previous = points;
    _filtered = filtered;
    return filtered;
  }
}
