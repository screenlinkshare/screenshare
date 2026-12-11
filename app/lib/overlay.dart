import 'package:flutter/services.dart';

/// Talks to MainActivity.kt (tool/MainActivity.kt): shows the agent's pointer
/// on top of all apps. Needs the "Display over other apps" permission.
class PointerOverlay {
  static const _ch = MethodChannel('screenlink/overlay');

  static Future<bool> canDraw() async {
    try {
      return await _ch.invokeMethod<bool>('canDraw') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> openSettings() async {
    try {
      await _ch.invokeMethod('openSettings');
    } catch (_) {}
  }

  static double _n(dynamic v) {
    final d = v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
    return d.isFinite ? d.clamp(0.0, 1.0) : 0;
  }

  /// Returns false when the permission is missing.
  static Future<bool> pointer(dynamic x, dynamic y) async {
    try {
      return await _ch.invokeMethod<bool>('pointer', {'x': _n(x), 'y': _n(y)}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> mark(dynamic x, dynamic y) async {
    try {
      return await _ch.invokeMethod<bool>('mark', {'x': _n(x), 'y': _n(y)}) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> hidePointer() async {
    try {
      await _ch.invokeMethod('hidePointer');
    } catch (_) {}
  }

  static Future<void> remove() async {
    try {
      await _ch.invokeMethod('remove');
    } catch (_) {}
  }
}
