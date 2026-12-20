import 'dart:async';

import 'package:fl_lib/src/res/l10n.dart';
import 'package:material_ui/material_ui.dart';

final class CountDownBtn extends StatefulWidget {
  final int seconds;
  final String? text;
  final Color? afterColor;
  final VoidCallback onTap;

  const CountDownBtn({
    super.key,
    required this.onTap,
    this.seconds = 3,
    this.text,
    this.afterColor,
  });

  @override
  State<CountDownBtn> createState() => _CountDownBtnState();
}

final class _CountDownBtnState extends State<CountDownBtn> {
  late int _seconds = widget.seconds;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (isCounting) _startCountDown();
  }

  @override
  void didUpdateWidget(covariant CountDownBtn oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.seconds != widget.seconds) {
      _cancelTimer();
      _seconds = widget.seconds;
      if (isCounting) _startCountDown();
    }
  }

  @override
  void dispose() {
    _cancelTimer();
    super.dispose();
  }

  bool get isCounting => _seconds > 0;

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _startCountDown() {
    _cancelTimer();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || !isCounting) {
        _cancelTimer();
        return;
      }
      setState(() {
        _seconds--;
      });
      if (!isCounting) {
        _cancelTimer();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: isCounting ? null : widget.onTap,
      child: Text(
        isCounting ? '$_seconds s' : widget.text ?? l10n.ok,
        style: !isCounting && widget.afterColor != null
            ? TextStyle(color: widget.afterColor)
            : null,
      ),
    );
  }
}
