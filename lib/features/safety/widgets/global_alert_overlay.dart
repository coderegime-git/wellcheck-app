import 'package:flutter/widgets.dart';

/// Pass-through wrapper kept so `MaterialApp.router`'s builder in main.dart
/// stays unchanged. The full-screen SOS siren dialog is intentionally not
/// shown anymore.
class GlobalAlertOverlay extends StatelessWidget {
  final Widget child;

  const GlobalAlertOverlay({super.key, required this.child});

  @override
  Widget build(BuildContext context) => child;
}
