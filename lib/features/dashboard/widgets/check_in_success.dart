import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:well_check_v3/core/design/shield_theme.dart';
import 'package:well_check_v3/services/app_rating_service.dart';

/// Shows the big "Check-In Successful" confirmation.
///
/// Kept as a shared helper so every dashboard (student, senior, ...) celebrates
/// a completed check-in with exactly the same screen.
Future<void> showCheckInSuccess(BuildContext context) async {
  // Two check-ins can land back to back (double tap, or a second schedule
  // completing while the first celebration is still up). Stacking two
  // full-screen dialogs made the first one's auto-close dismiss the second, so
  // the screen seemed to flash or never appear at all.
  if (_successScreenVisible) return;
  _successScreenVisible = true;
  try {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      useSafeArea: false,
      builder: (_) => const CheckInSuccessScreen(),
    );
  } finally {
    _successScreenVisible = false;
  }
  // Ask for a rating only after the celebration is gone, so the system sheet
  // never competes with the check-in confirmation.
  await AppRatingService.onSuccessfulCheckIn();
}

/// True while a confirmation is on screen.
bool _successScreenVisible = false;

class CheckInSuccessScreen extends StatefulWidget {
  const CheckInSuccessScreen({super.key});

  @override
  State<CheckInSuccessScreen> createState() => _CheckInSuccessScreenState();
}

class _CheckInSuccessScreenState extends State<CheckInSuccessScreen>
    with SingleTickerProviderStateMixin {
  // Slow enough to read: the ring pops in, then the check mark is drawn on.
  late final AnimationController _controller;
  Timer? _autoClose;

  @override
  void initState() {
    super.initState();
    HapticFeedback.mediumImpact();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    )..forward();
    _controller.addStatusListener((status) {
      if (status != AnimationStatus.completed || !mounted) return;
      HapticFeedback.lightImpact();
      // No DONE button — the celebration closes itself, but only after the tick
      // has actually been drawn. A flat 2 s timer from initState could expire
      // before the first frame on a busy dashboard, so the screen never showed.
      _autoClose?.cancel();
      _autoClose = Timer(const Duration(milliseconds: 2200), _close);
    });
    // Safety net in case the ticker never completes (route covered, tickers
    // muted): never trap the user on this screen.
    _autoClose = Timer(const Duration(seconds: 6), _close);
  }

  void _close() {
    if (!mounted) return;
    // Pop our own route only. If something else was pushed on top, popping
    // blindly would close that and leave this screen stuck, so retry shortly.
    if (ModalRoute.of(context)?.isCurrent != true) {
      _autoClose?.cancel();
      _autoClose = Timer(const Duration(milliseconds: 600), _close);
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _autoClose?.cancel();
    _controller.dispose();
    super.dispose();
  }


  @override
  Widget build(BuildContext context) {
    return Dialog.fullscreen(
      backgroundColor: ShieldColors.backgroundWhite,
      child: SafeArea(
        child: SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight:
                  MediaQuery.sizeOf(context).height -
                  MediaQuery.paddingOf(context).vertical,
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const SizedBox(height: 24),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(22, 30, 22, 24),
                    decoration: BoxDecoration(
                      color: const Color(0xFFE8FAF7),
                      borderRadius: BorderRadius.circular(30),
                    ),
                    child: Column(
                      children: [
                        const Text(
                          'Check-In Successful',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 30,
                            height: 1.15,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF0B2B45),
                          ),
                        ),
                        const SizedBox(height: 28),
                        AnimatedBuilder(
                          animation: _controller,
                          builder: (context, _) {
                            final ring = Curves.easeOutBack.transform(
                              (_controller.value / 0.35).clamp(0.0, 1.0),
                            );
                            final check = Curves.easeInOut.transform(
                              ((_controller.value - 0.32) / 0.6).clamp(
                                0.0,
                                1.0,
                              ),
                            );
                            return Transform.scale(
                              scale: 0.55 + 0.45 * ring,
                              child: Container(
                                width: 210,
                                height: 210,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: Colors.white,
                                  border: Border.all(
                                    color: const Color(0xFF5FD9B7),
                                    width: 10,
                                  ),
                                ),
                                child: CustomPaint(
                                  painter: _CheckMarkPainter(check),
                                  child: const SizedBox.expand(),
                                ),
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 24),
                        const Text(
                          'Great job checking in!',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF0B2B45),
                          ),
                        ),
                        const SizedBox(height: 20),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 18,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFBFF0E0),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: const Text(
                            "You're not alone\n— we're connected.",
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 21,
                              height: 1.3,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF0B2B45),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Draws the green tick stroke by stroke so the confirmation feels deliberate
/// instead of a static icon.
class _CheckMarkPainter extends CustomPainter {
  final double progress;

  const _CheckMarkPainter(this.progress);

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0) return;
    final w = size.width;
    final paint = Paint()
      ..color = const Color(0xFF16A34A)
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.13
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final padding = w * 0.26;
    final start = Offset(padding, size.height * 0.52);
    final mid = Offset(size.width * 0.44, size.height * 0.72);
    final end = Offset(size.width - padding, size.height * 0.31);
    final path = Path()
      ..moveTo(start.dx, start.dy)
      ..lineTo(mid.dx, mid.dy)
      ..lineTo(end.dx, end.dy);
    final metric = path.computeMetrics().first;
    canvas.drawPath(
      metric.extractPath(0, metric.length * progress.clamp(0.0, 1.0)),
      paint,
    );
  }

  @override
  bool shouldRepaint(_CheckMarkPainter oldDelegate) =>
      oldDelegate.progress != progress;
}
