import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';

import 'no_network_screen.dart';

/// Shows the offline screen above the app whenever the device has no network
/// connection. Enabled on iOS only.
class NoNetworkGate extends StatefulWidget {
  final Widget child;

  const NoNetworkGate({super.key, required this.child});

  @override
  State<NoNetworkGate> createState() => _NoNetworkGateState();
}

class _NoNetworkGateState extends State<NoNetworkGate> {
  static final bool _enabled = Platform.isIOS;

  bool _offline = false;
  bool _checking = false;
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (!_enabled) return;
    _check();
    _subscription = Connectivity().onConnectivityChanged.listen((_) => _check());
    // Re-check periodically so "connected to Wi-Fi but no internet" (or a
    // missed change event) still opens/closes the screen.
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _check());
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    bool online;
    try {
      final results = await Connectivity().checkConnectivity();
      final hasLink = results.any((r) => r != ConnectivityResult.none);
      online = hasLink && await _hasInternet();
    } catch (_) {
      online = false;
    } finally {
      _checking = false;
    }

    final offline = !online;
    if (!mounted || offline == _offline) return;
    setState(() => _offline = offline);
  }

  Future<bool> _hasInternet() async {
    try {
      final result = await InternetAddress.lookup(
        'google.com',
      ).timeout(const Duration(seconds: 4));
      return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled || !_offline) return widget.child;
    return Stack(
      children: [
        widget.child,
        const Positioned.fill(child: NoInterNetScreen()),
      ],
    );
  }
}
