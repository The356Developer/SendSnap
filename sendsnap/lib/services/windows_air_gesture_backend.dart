import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hand_detection/hand_detection_native.dart' as hd;
import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'air_gesture_classifier.dart';

typedef RawHandFrameCallback = void Function({
  required bool detected,
  required List<HandLandmark> landmarks,
  required int timestampMs,
});

/// Windows webcam + MediaPipe/LiteRT hand landmark backend for Air Gestures.
///
/// Captures mirrored low-resolution frames from the default webcam via OpenCV
/// (`VideoCaptureAsync`), runs on-device 21-point hand landmark detection on
/// `hand_detection`'s background isolate, and emits normalized `0.0..1.0`
/// coordinates compatible with [AirGestureClassifier].
class WindowsAirGestureBackend {
  static const int _activeIntervalMs = 90;
  static const int _idleIntervalMs = 200;
  static const int _activeGraceMs = 1500;
  static const int _maxConsecutiveFailures = 30;
  static const int _maxCameraIndices = 5;
  static const int _probeFrameAttempts = 10;
  static const int _probeTimeoutMs = 1500;
  static const int _preferredWidth = 320;
  static const int _preferredHeight = 240;

  hd.HandDetector? _detector;
  cv.VideoCapture? _capture;
  Future<void>? _loopFuture;
  Future<bool>? _probeFuture;

  bool? _cachedSupported;
  (int index, int? backend)? _cachedCamera;
  bool _isStarting = false;
  bool _isRunning = false;
  bool _isDisposed = false;
  int _sessionToken = 0;
  String? _lastError;
  String? _activeCameraInfo;
  bool _loggedFirstFrame = false;
  bool _loggedFirstHand = false;

  bool get isRunning => _isRunning;
  String? get lastError => _lastError;
  String? get activeCameraInfo => _activeCameraInfo;

  void _log(String message, {bool reset = false}) {
    debugPrint('[WindowsAirGestureBackend] $message');
    try {
      final logFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}sendsnap_air_gesture.log',
      );
      final line = '${DateTime.now().toIso8601String()} $message\n';
      unawaited(
        logFile
            .writeAsString(
              line,
              mode: reset ? FileMode.write : FileMode.append,
            )
            .catchError((_) => logFile),
      );
    } catch (_) {}
  }

  Future<hd.HandDetector> _createDetector() async {
    const palmPath =
        'packages/hand_detection/assets/models/hand_detection.tflite';
    const landmarkPath =
        'packages/hand_detection/assets/models/hand_landmark_full.tflite';
    final palmData = await rootBundle.load(palmPath);
    final landmarkData = await rootBundle.load(landmarkPath);
    final detector = hd.HandDetector();
    await detector.initializeFromBuffers(
      palmDetectionBytes: palmData.buffer.asUint8List(),
      handLandmarkBytes: landmarkData.buffer.asUint8List(),
      mode: hd.HandMode.boxesAndLandmarks,
      maxDetections: 1,
      detectorConf: 0.4,
      minLandmarkScore: 0.4,
      enableTracking: true,
      performanceConfig: const hd.PerformanceConfig.xnnpack(numThreads: 2),
    );
    return detector;
  }

  Future<bool> isSupported() async {
    if (_isDisposed) return false;
    if (_isRunning || _isStarting || _cachedSupported == true) {
      return true;
    }
    if (_probeFuture != null) {
      return await _probeFuture!;
    }

    final future = _probeCameraAvailability();
    _probeFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_probeFuture, future)) {
        _probeFuture = null;
      }
    }
  }

  Future<bool> _probeCameraAvailability() async {
    cv.VideoCapture? cap;
    try {
      cap = await _openCapture();
      final supported = cap != null && cap.isOpened;
      if (supported) {
        _cachedSupported = true;
      }
      return supported;
    } catch (e) {
      debugPrint('[WindowsAirGestureBackend] isSupported error: $e');
      return false;
    } finally {
      _disposeCapture(cap);
    }
  }

  Future<bool> start({
    required RawHandFrameCallback onFrame,
    void Function(Object error)? onError,
  }) async {
    if (_isDisposed) return false;

    if (_probeFuture != null) {
      try {
        await _probeFuture;
      } catch (_) {}
    }

    await stop();
    if (_isDisposed) return false;

    final token = ++_sessionToken;
    _isStarting = true;
    _lastError = null;
    _activeCameraInfo = null;
    _loggedFirstFrame = false;
    _loggedFirstHand = false;
    _log('Starting desktop Air Gesture session', reset: true);
    cv.VideoCapture? openedCapture;

    try {
      final detector = _detector ??= await _createDetector();
      _log('HandDetector ready');
      if (_isDisposed) {
        _detector = null;
        try {
          await detector.dispose();
        } catch (_) {}
        return false;
      }
      if (token != _sessionToken) return false;

      await detector.resetTracking();
      if (_isDisposed || token != _sessionToken) return false;

      openedCapture = await _openCapture(token: token);
      if (openedCapture == null) {
        // DirectShow/MSMF/V4L2 may still be releasing the device after a recent stop/probe.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (_isDisposed || token != _sessionToken) return false;
        openedCapture = await _openCapture(token: token);
      }
      if (openedCapture == null || !openedCapture.isOpened) {
        _disposeCapture(openedCapture);
        _lastError ??=
            'No working webcam found (check Windows Camera privacy or close other camera apps)';
        _log('Failed to open any webcam: $_lastError');
        return false;
      }
      if (token != _sessionToken) {
        _disposeCapture(openedCapture);
        return false;
      }

      _cachedSupported = true;
      _capture = openedCapture;
      _isRunning = true;
      _lastError = null;
      _log('Webcam capture started ($_activeCameraInfo)');

      _loopFuture = _captureLoop(
        token: token,
        cap: openedCapture,
        detector: detector,
        onFrame: onFrame,
        onError: onError,
      );
      return true;
    } catch (e) {
      _lastError = 'Air Gesture failed: $e';
      _log('start error: $e');
      _disposeCapture(openedCapture);
      if (identical(_capture, openedCapture)) {
        _capture = null;
      }
      _isRunning = false;
      onError?.call(e);
      return false;
    } finally {
      _isStarting = false;
    }
  }

  Future<void> _captureLoop({
    required int token,
    required cv.VideoCapture cap,
    required hd.HandDetector detector,
    required RawHandFrameCallback onFrame,
    void Function(Object error)? onError,
  }) async {
    int consecutiveFailures = 0;
    int lastHandSeenMs = 0;

    while (_isRunning && token == _sessionToken) {
      final frameStartMs = DateTime.now().millisecondsSinceEpoch;
      cv.Mat? frame;
      cv.Mat? bgrFrame;
      cv.Mat? resizedFrame;
      cv.Mat? mirrored;

      try {
        final (ok, readMat) = await cap.readAsync();
        frame = readMat;

        if (!_isRunning || token != _sessionToken) break;

        if (!ok || readMat.isEmpty || readMat.cols <= 0 || readMat.rows <= 0) {
          consecutiveFailures++;
          if (consecutiveFailures >= _maxConsecutiveFailures) {
            _isRunning = false;
            _lastError = 'Webcam stopped delivering frames.';
            _log('Capture stopped: $_lastError');
            onError?.call(StateError('Webcam stopped delivering frames.'));
            break;
          }
          await Future<void>.delayed(
            const Duration(milliseconds: _idleIntervalMs),
          );
          continue;
        }

        consecutiveFailures = 0;
        if (!_loggedFirstFrame) {
          _loggedFirstFrame = true;
          _log(
            'First frame received: ${readMat.cols}x${readMat.rows} ch=${readMat.channels}',
          );
        }

        cv.Mat working = readMat;
        if (working.channels == 4) {
          bgrFrame = await cv.cvtColorAsync(working, cv.COLOR_BGRA2BGR);
          working = bgrFrame;
        } else if (working.channels == 1) {
          bgrFrame = await cv.cvtColorAsync(working, cv.COLOR_GRAY2BGR);
          working = bgrFrame;
        }

        if (!_isRunning || token != _sessionToken) break;

        if (working.cols > _preferredWidth) {
          final scaledHeight =
              (working.rows * _preferredWidth / working.cols).round().clamp(1, 2048);
          resizedFrame = await cv.resizeAsync(
            working,
            (_preferredWidth, scaledHeight),
            interpolation: cv.INTER_LINEAR,
          );
          working = resizedFrame;
        }

        if (!_isRunning || token != _sessionToken) break;

        // Mirror horizontally to match front-facing selfie camera orientation.
        mirrored = await cv.flipAsync(working, 1);
        frame.dispose();
        frame = null;
        bgrFrame?.dispose();
        bgrFrame = null;
        resizedFrame?.dispose();
        resizedFrame = null;

        if (!_isRunning || token != _sessionToken) break;

        final hands = await detector.detectFromMat(mirrored);
        if (!_isRunning || token != _sessionToken) break;

        final hand = hands.firstOrNull;
        final landmarks = _extractNormalizedLandmarks(
          hand,
          fallbackWidth: mirrored.cols,
          fallbackHeight: mirrored.rows,
        );
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final detected = landmarks.length >= 21;
        if (detected) {
          lastHandSeenMs = nowMs;
          if (!_loggedFirstHand) {
            _loggedFirstHand = true;
            _log('Hand landmarks detected! score=${hand?.score}');
          }
        }

        onFrame(
          detected: detected,
          landmarks: landmarks,
          timestampMs: nowMs,
        );
      } catch (e) {
        if (!_isRunning || token != _sessionToken) break;
        debugPrint('[WindowsAirGestureBackend] Capture loop error: $e');
        consecutiveFailures++;
        if (consecutiveFailures >= _maxConsecutiveFailures) {
          _isRunning = false;
          onError?.call(e);
          break;
        }
      } finally {
        frame?.dispose();
        bgrFrame?.dispose();
        resizedFrame?.dispose();
        mirrored?.dispose();
      }

      if (!_isRunning || token != _sessionToken) break;

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final isRecentlyActive =
          lastHandSeenMs > 0 && (nowMs - lastHandSeenMs) <= _activeGraceMs;
      final targetIntervalMs =
          isRecentlyActive ? _activeIntervalMs : _idleIntervalMs;
      final elapsedMs = nowMs - frameStartMs;
      final remainingMs = targetIntervalMs - elapsedMs;
      if (remainingMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: remainingMs));
      }
    }
  }

  List<HandLandmark> _extractNormalizedLandmarks(
    hd.Hand? hand, {
    required int fallbackWidth,
    required int fallbackHeight,
  }) {
    if (hand == null || hand.landmarks.length < 21) {
      return const [];
    }

    final width = (hand.imageWidth > 0 ? hand.imageWidth : fallbackWidth)
        .toDouble();
    final height = (hand.imageHeight > 0 ? hand.imageHeight : fallbackHeight)
        .toDouble();
    if (width <= 0 || height <= 0) {
      return const [];
    }

    // Map by HandLandmarkType index order (0..20) to match MediaPipe topology.
    final byType = <hd.HandLandmarkType, hd.HandLandmark>{
      for (final lm in hand.landmarks) lm.type: lm,
    };

    final normalized = <HandLandmark>[];
    for (final type in hd.HandLandmarkType.values) {
      final lm = byType[type];
      if (lm == null) {
        return const [];
      }
      normalized.add(
        HandLandmark(
          (lm.x / width).clamp(0.0, 1.0),
          (lm.y / height).clamp(0.0, 1.0),
          lm.z / width,
        ),
      );
    }
    return normalized;
  }

  void _configureCaptureResolution(cv.VideoCapture cap) {
    try {
      cap.set(cv.CAP_PROP_FRAME_WIDTH, _preferredWidth.toDouble());
      cap.set(cv.CAP_PROP_FRAME_HEIGHT, _preferredHeight.toDouble());
    } catch (_) {}
  }

  Future<cv.VideoCapture?> _openCapture({int? token}) async {
    // Fast path: reuse the previously verified (index, backend) to avoid a
    // multi-second full device probe on every resume / session restart.
    final cached = _cachedCamera;
    if (cached != null) {
      cv.VideoCapture? cap;
      try {
        cap = cached.$2 != null
            ? await cv.VideoCaptureAsync.fromDeviceAsync(
                cached.$1,
                apiPreference: cached.$2!,
              )
            : await cv.VideoCaptureAsync.fromDeviceAsync(cached.$1);
        if (cap.isOpened) {
          _configureCaptureResolution(cap);
          _activeCameraInfo = 'index=${cached.$1} backend=${cached.$2} (cached)';
          _log('Reopened cached camera $_activeCameraInfo');
          return cap;
        }
        _disposeCapture(cap);
      } catch (e) {
        _disposeCapture(cap);
        _log('Cached camera reopen failed, falling back to full probe: $e');
      }
      _cachedCamera = null;
    }

    final List<int?> backends = Platform.isWindows
        ? <int?>[cv.CAP_DSHOW, cv.CAP_MSMF, null]
        : (Platform.isLinux ? <int?>[cv.CAP_V4L2, null] : <int?>[null]);

    (int index, int? backend)? uniformCandidate;
    (int index, int? backend)? monoCandidate;

    // Probe camera indices and backends, verifying that the device actually
    // delivers frames so IR cameras (Windows Hello) or inactive virtual cams
    // on index 0 do not shadow the real RGB webcam. Avoid holding an open
    // fallback handle while testing other backends on the same physical device.
    for (var index = 0; index < _maxCameraIndices; index++) {
      for (final backend in backends) {
        if (_isDisposed || (token != null && token != _sessionToken)) {
          return null;
        }

        cv.VideoCapture? cap;
        try {
          cap = backend != null
              ? await cv.VideoCaptureAsync.fromDeviceAsync(
                  index,
                  apiPreference: backend,
                )
              : await cv.VideoCaptureAsync.fromDeviceAsync(index);

          if (!cap.isOpened) {
            _disposeCapture(cap);
            continue;
          }

          _configureCaptureResolution(cap);
          final probe = await _probeFirstFrame(cap, token: token);
          if (_isDisposed || (token != null && token != _sessionToken)) {
            _disposeCapture(cap);
            return null;
          }

          if (probe == null) {
            _log(
              'Device $index (backend $backend) opened but delivered no frames.',
            );
            _disposeCapture(cap);
            continue;
          }

          if (probe.channels >= 3 && probe.hasVariance) {
            _cachedCamera = (index, backend);
            _activeCameraInfo = 'index=$index backend=$backend';
            _log(
              'Selected camera index=$index backend=$backend ch=${probe.channels}',
            );
            return cap;
          }

          if (probe.channels >= 3 && uniformCandidate == null) {
            uniformCandidate = (index, backend);
            _log(
              'Recorded uniform 3ch fallback index=$index backend=$backend',
            );
          } else if (probe.channels == 1 && monoCandidate == null) {
            monoCandidate = (index, backend);
            _log('Recorded 1ch fallback index=$index backend=$backend');
          }

          _disposeCapture(cap);
        } catch (e) {
          _disposeCapture(cap);
          _log('Open device $index (backend $backend) failed: $e');
        }
      }
    }

    final fallback = uniformCandidate ?? monoCandidate;
    if (fallback == null) {
      return null;
    }

    try {
      final cap = fallback.$2 != null
          ? await cv.VideoCaptureAsync.fromDeviceAsync(
              fallback.$1,
              apiPreference: fallback.$2!,
            )
          : await cv.VideoCaptureAsync.fromDeviceAsync(fallback.$1);
      if (cap.isOpened) {
        _configureCaptureResolution(cap);
        _cachedCamera = fallback;
        _activeCameraInfo =
            'index=${fallback.$1} backend=${fallback.$2} (fallback)';
        _log('Opened fallback camera $_activeCameraInfo');
        return cap;
      }
      _disposeCapture(cap);
    } catch (e) {
      _log('Reopen fallback camera failed: $e');
    }
    return null;
  }

  Future<({int channels, bool hasVariance})?> _probeFirstFrame(
    cv.VideoCapture cap, {
    int? token,
  }) async {
    ({int channels, bool hasVariance})? lastValid;
    final stopwatch = Stopwatch()..start();
    for (var attempt = 0;
        attempt < _probeFrameAttempts &&
            stopwatch.elapsedMilliseconds < _probeTimeoutMs;
        attempt++) {
      if (_isDisposed || (token != null && token != _sessionToken)) {
        return null;
      }
      cv.Mat? mat;
      try {
        final (ok, readMat) = await cap.readAsync();
        mat = readMat;
        if (ok && !readMat.isEmpty && readMat.cols > 0 && readMat.rows > 0) {
          final result = (
            channels: readMat.channels,
            hasVariance: _hasFrameVariance(readMat),
          );
          if (result.hasVariance) {
            return result;
          }
          lastValid ??= result;
        }
      } catch (_) {
        return lastValid;
      } finally {
        mat?.dispose();
      }
      await Future<void>.delayed(const Duration(milliseconds: 45));
    }
    return lastValid;
  }

  bool _hasFrameVariance(cv.Mat mat) {
    final data = mat.data;
    if (data.isEmpty) return false;
    final step = (data.length ~/ 64).clamp(1, data.length);
    final first = data[0];
    for (var i = step; i < data.length; i += step) {
      if ((data[i] - first).abs() > 3) {
        return true;
      }
    }
    return false;
  }

  void _disposeCapture(cv.VideoCapture? cap) {
    if (cap == null) return;
    try {
      if (cap.isOpened) {
        cap.release();
      }
    } catch (_) {}
    try {
      cap.dispose();
    } catch (_) {}
  }

  Future<void> stop() async {
    _sessionToken++;
    _isRunning = false;

    final loop = _loopFuture;
    _loopFuture = null;
    if (loop != null) {
      try {
        await loop;
      } catch (_) {}
    }

    final cap = _capture;
    _capture = null;
    _disposeCapture(cap);
  }

  Future<void> dispose() async {
    _isDisposed = true;
    await stop();
    final detector = _detector;
    _detector = null;
    if (detector != null) {
      try {
        await detector.dispose();
      } catch (_) {}
    }
  }
}
