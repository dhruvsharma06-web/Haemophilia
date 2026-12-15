import 'dart:async';

import 'package:flutter/material.dart';

import '../utils/app_localizations.dart';

class SessionDeadline extends StatefulWidget {
  final DateTime deadline;
  final bool waitingToStart;
  final VoidCallback? onExpired;
  const SessionDeadline({
    super.key,
    required this.deadline,
    this.waitingToStart = false,
    this.onExpired,
  });
  @override
  State<SessionDeadline> createState() => _SessionDeadlineState();
}

class _SessionDeadlineState extends State<SessionDeadline> {
  Timer? _timer;
  bool _notified = false;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (!_notified && !DateTime.now().isBefore(widget.deadline)) {
        _notified = true;
        widget.onExpired?.call();
      }
      setState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant SessionDeadline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.deadline != oldWidget.deadline) _notified = false;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final remaining = widget.deadline.difference(DateTime.now());
    final seconds = remaining.isNegative
        ? 0
        : (remaining.inMilliseconds + 999) ~/ 1000;
    final minutes = ((seconds ~/ 60) % 60).toString().padLeft(2, '0');
    final secondsText = (seconds % 60).toString().padLeft(2, '0');
    final time = seconds >= 3600
        ? '${seconds ~/ 3600}:$minutes:$secondsText'
        : '$minutes:$secondsText';
    final deadlineTime = TimeOfDay.fromDateTime(widget.deadline)
        .format(context);
    final deadlineDate = MaterialLocalizations.of(context)
        .formatShortDate(widget.deadline);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Text(
        seconds == 0
            ? tr('Session expired')
            : '${tr('Time remaining')}: $time · ${tr(widget.waitingToStart ? 'Start by' : 'Finish by')} $deadlineDate $deadlineTime',
        style: TextStyle(
          fontWeight: FontWeight.w600,
          color: seconds < 300
              ? Theme.of(context).colorScheme.error
              : Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}
