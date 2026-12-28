import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'air_gesture_classifier.dart';
import 'tray_and_window_service.dart';
import 'windows_air_gesture_backend.dart';

class AirGestureService {
  static const MethodChannel _methodChannel =
      MethodChannel('com.the356company.sendsnap/air_gesture');
  static const EventChannel _eventChannel =
      EventChannel('com.the356company.sendsnap/air_gesture_events');
  static const MethodChannel _desktopAirGrabChannel =
      MethodChannel('com.the356company.sendsnap/desktop_air_grab');

  final AirGestureClassifier _classifier;
  final StreamController<AirGestureFrame> _frameController =
      StreamController<AirGestureFrame>.broadcast();

  StreamSubscription<dynamic>? _nativeSubscription;
  WindowsAirGestureBackend? _windowsBackend;
  bool _isRunning = false;
  bool _desktopBgAirGrabRunning = false;
  bool _isCapturingDesktopScreen = false;
  DateTime? _lastDesktopBgGrabAt;
  Timer? _desktopBgRestartTimer;

  void Function()? onOpenPairing;
  void Function(String filePath)? onBackgroundAirGrabCaptured;
  void Function(bool running)? onBackgroundAirServiceStateChanged;
  bool Function()? shouldSkipExternalScreenCapture;

  AirGestureService({AirGestureClassifier? classifier})
      : _classifier = classifier ??
            AirGestureClassifier(confirmFrames: 2, cooldownMs: 900) {
    if (Platform.isAndroid) {
      _methodChannel.setMethodCallHandler(_handleMethodCall);
    }
  }

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onOpenPairing':
        onOpenPairing?.call();
        return null;
      case 'onBackgroundAirGrabCaptured':
        final path = call.arguments as String?;
        if (path != null && path.isNotEmpty) {
          onBackgroundAirGrabCaptured?.call(path);
        }
        return null;
      case 'onBackgroundAirServiceStateChanged':
        final running = call.arguments as bool? ?? false;
        onBackgroundAirServiceStateChanged?.call(running);
        return null;
      default:
        return null;
    }
  }

  Future<bool> consumeOpenPairing() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('consumeOpenPairing') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isBackgroundAirGrabRunning() async {
    if (Platform.isWindows) {
      return _desktopBgAirGrabRunning && isRunning;
    }
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel
              .invokeMethod<bool>('isBackgroundAirGrabRunning') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> startBackgroundAirGrab() async {
    if (Platform.isWindows) {
      _desktopBgRestartTimer?.cancel();
      _desktopBgAirGrabRunning = true;
      final started = isRunning ? true : await start();
      if (!started) {
        _desktopBgAirGrabRunning = false;
        onBackgroundAirServiceStateChanged?.call(false);
        unawaited(TrayAndWindowService.instance.setViewAndGrabActive(false));
        return false;
      }
      onBackgroundAirServiceStateChanged?.call(true);
      unawaited(TrayAndWindowService.instance.setViewAndGrabActive(true));
      return true;
    }
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('startBackgroundAirGrab') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> stopBackgroundAirGrab() async {
    if (Platform.isWindows) {
      _desktopBgRestartTimer?.cancel();
      _desktopBgAirGrabRunning = false;
      await stop();
      onBackgroundAirServiceStateChanged?.call(false);
      unawaited(TrayAndWindowService.instance.setViewAndGrabActive(false));
      return true;
    }
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('stopBackgroundAirGrab') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestQuickSettingsTile() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel
              .invokeMethod<bool>('requestQuickSettingsTile') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Stream<AirGestureFrame> get frames => _frameController.stream;
  bool get isRunning => _usesDesktopBackend
      ? (_windowsBackend?.isRunning ?? false)
      : _isRunning;
  bool get hasNoDesktopCamera =>
      _usesDesktopBackend && (_windowsBackend?.hasNoCamera ?? false);
  String? get lastDesktopError => _windowsBackend?.lastError;
  String? get activeDesktopCameraInfo => _windowsBackend?.activeCameraInfo;
  bool get _usesDesktopBackend => Platform.isWindows || Platform.isLinux;

  void resetDesktopCameraCache() {
    if (_usesDesktopBackend) {
      _windowsBackend?.resetSupportCache();
    }
  }

  Future<bool> isSupported({bool forceRefresh = false}) async {
    if (Platform.isAndroid) {
      try {
        final supported = await _methodChannel.invokeMethod<bool>('isSupported');
        return supported ?? false;
      } catch (e) {
        debugPrint('[AirGestureService] isSupported error: $e');
        return false;
      }
    }
    if (_usesDesktopBackend) {
      try {
        final backend = _windowsBackend ??= WindowsAirGestureBackend();
        return await backend.isSupported(forceRefresh: forceRefresh);
      } catch (e) {
        debugPrint('[AirGestureService] Desktop isSupported error: $e');
        return false;
      }
    }
    return false;
  }

  Future<bool> start() async {
    if (!Platform.isAndroid && !_usesDesktopBackend) return false;
    await stop();
    _classifier.reset();

    if (_usesDesktopBackend) {
      try {
        final backend = _windowsBackend ??= WindowsAirGestureBackend();
        final started = await backend.start(
          onFrame: ({
            required bool detected,
            required List<HandLandmark> landmarks,
            required int timestampMs,
          }) {
            _emitClassifiedFrame(
              detected: detected,
              landmarks: landmarks,
              timestampMs: timestampMs,
            );
          },
          onError: _emitStreamError,
        );
        _isRunning = started;
        return _isRunning;
      } catch (e) {
        debugPrint('[AirGestureService] Desktop start error: $e');
        _isRunning = false;
        return false;
      }
    }

    try {
      _nativeSubscription = _eventChannel.receiveBroadcastStream().listen(
        (dynamic event) {
          if (event is! Map) return;
          final detected = event['detected'] as bool? ?? false;
          final timestampMs = (event['timestampMs'] as num?)?.toInt() ??
              DateTime.now().millisecondsSinceEpoch;
          final rawLandmarks = event['landmarks'] as List<dynamic>? ?? const [];
          final landmarks = rawLandmarks
              .whereType<Map<dynamic, dynamic>>()
              .map(HandLandmark.fromMap)
              .toList(growable: false);

          _emitClassifiedFrame(
            detected: detected,
            landmarks: landmarks,
            timestampMs: timestampMs,
          );
        },
        onError: _emitStreamError,
      );

      final started = await _methodChannel.invokeMethod<bool>('start');
      _isRunning = started ?? false;
      if (!_isRunning) {
        await _nativeSubscription?.cancel();
        _nativeSubscription = null;
      }
      return _isRunning;
    } catch (e) {
      debugPrint('[AirGestureService] start error: $e');
      await _nativeSubscription?.cancel();
      _nativeSubscription = null;
      _isRunning = false;
      return false;
    }
  }

  void _emitClassifiedFrame({
    required bool detected,
    required List<HandLandmark> landmarks,
    required int timestampMs,
  }) {
    final frame = _classifier.classify(
      detected: detected,
      landmarks: landmarks,
      timestampMs: timestampMs,
    );
    if (!_frameController.isClosed) {
      _frameController.add(frame);
    }

    if (Platform.isWindows &&
        _desktopBgAirGrabRunning &&
        frame.triggeredAction == AirGestureAction.grab) {
      final skipCapture = shouldSkipExternalScreenCapture?.call() ?? false;
      if (!skipCapture && !_isCapturingDesktopScreen) {
        final now = DateTime.now();
        final cooldownElapsed = _lastDesktopBgGrabAt == null ||
            now.difference(_lastDesktopBgGrabAt!).inMilliseconds >= 1600;
        if (cooldownElapsed) {
          _lastDesktopBgGrabAt = now;
          unawaited(_captureWindowsScreenAndEmit());
        }
      }
    }
  }

  Future<void> _captureWindowsScreenAndEmit() async {
    if (_isCapturingDesktopScreen || !Platform.isWindows) return;
    _isCapturingDesktopScreen = true;
    cv.Mat? bgra;
    cv.Mat? bgr;
    try {
      final raw = await _desktopAirGrabChannel
          .invokeMapMethod<String, dynamic>('captureActiveScreen');
      if (raw == null) return;
      final width = (raw['width'] as num?)?.toInt() ?? 0;
      final height = (raw['height'] as num?)?.toInt() ?? 0;
      final bytes = raw['bytes'] as Uint8List?;
      if (width <= 0 || height <= 0 || bytes == null || bytes.isEmpty) return;

      bgra = cv.Mat.create(
        rows: height,
        cols: width,
        type: cv.MatType.CV_8UC4,
      );
      if (bytes.length != bgra.data.length) return;
      bgra.data.setAll(0, bytes);
      bgr = cv.cvtColor(bgra, cv.COLOR_BGRA2BGR);
      final (encodedOk, pngBytes) = await cv.imencodeAsync('.png', bgr);
      if (!encodedOk || pngBytes.isEmpty) return;

      final captureDir = Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}sendsnap_air_grab_captures',
      );
      if (!captureDir.existsSync()) {
        captureDir.createSync(recursive: true);
      }

      final outFile = File(
        '${captureDir.path}${Platform.pathSeparator}air_grab_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await outFile.writeAsBytes(pngBytes, flush: true);

      try {
        final existing = captureDir
            .listSync()
            .whereType<File>()
            .toList()
          ..sort((a, b) => b.path.compareTo(a.path));
        for (final stale in existing.skip(10)) {
          try {
            stale.deleteSync();
          } catch (_) {}
        }
      } catch (_) {}

      try {
        await _desktopAirGrabChannel.invokeMethod<bool>(
          'showGrabFeedback',
          const {
            'message': 'Grabbed! Open your hand at your paired device to drop.',
          },
        );
      } catch (_) {}

      onBackgroundAirGrabCaptured?.call(outFile.path);
    } catch (e) {
      debugPrint('[AirGestureService] Desktop screen capture error: $e');
    } finally {
      bgra?.dispose();
      bgr?.dispose();
      _isCapturingDesktopScreen = false;
    }
  }

  void _emitStreamError(Object error) {
    debugPrint('[AirGestureService] Stream error: $error');
    if (_usesDesktopBackend) {
      _isRunning = _windowsBackend?.isRunning ?? false;
      if (Platform.isWindows && _desktopBgAirGrabRunning && !_isRunning) {
        _desktopBgRestartTimer?.cancel();
        _desktopBgRestartTimer = Timer(const Duration(seconds: 3), () async {
          if (!_desktopBgAirGrabRunning) return;
          final restarted = await start();
          if (!restarted && _desktopBgAirGrabRunning) {
            _desktopBgAirGrabRunning = false;
            onBackgroundAirServiceStateChanged?.call(false);
            unawaited(TrayAndWindowService.instance.setViewAndGrabActive(false));
          }
        });
      }
    }
    if (!_frameController.isClosed) {
      _frameController.addError(error);
    }
  }

  Future<void> stop() async {
    _isRunning = false;
    try {
      await _nativeSubscription?.cancel();
    } catch (_) {}
    _nativeSubscription = null;

    if (Platform.isAndroid) {
      try {
        await _methodChannel.invokeMethod<bool>('stop');
      } catch (_) {}
    } else if (_usesDesktopBackend) {
      try {
        await _windowsBackend?.stop();
      } catch (_) {}
    }
    _classifier.reset();
  }

  Future<void> dispose() async {
    _desktopBgRestartTimer?.cancel();
    _desktopBgAirGrabRunning = false;
    unawaited(TrayAndWindowService.instance.setViewAndGrabActive(false));
    await stop();
    if (_usesDesktopBackend) {
      try {
        await _windowsBackend?.dispose();
      } catch (_) {}
      _windowsBackend = null;
    }
    await _frameController.close();
  }
}
