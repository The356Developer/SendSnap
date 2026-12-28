import 'dart:async';
import 'dart:io';
import 'dart:isolate';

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

/// Windows/Linux webcam + MediaPipe/LiteRT hand landmark backend for Air Gestures.
///
/// Runs ALL OpenCV webcam probing, frame capture (`VideoCapture.read`), color
/// conversion, resizing, and horizontal flipping inside a dedicated background
/// [Isolate] because `opencv_dart`'s `*Async` FFI wrappers invoke OpenCV C++
/// synchronously on the calling isolate and would otherwise block the Flutter
/// UI thread.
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
  Isolate? _captureIsolate;
  ReceivePort? _receivePort;
  SendPort? _workerSendPort;
  StreamSubscription<dynamic>? _portSub;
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
  bool get hasNoCamera => _cachedSupported == false;
  String? get lastError => _lastError;
  String? get activeCameraInfo => _activeCameraInfo;

  /// Clears the cached camera availability result so the next check or start
  /// probes devices again (e.g. after the user plugs in a webcam).
  void resetSupportCache() {
    _cachedSupported = null;
    _cachedCamera = null;
  }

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

  Future<bool> isSupported({bool forceRefresh = false}) async {
    if (_isDisposed) return false;
    if (_isRunning || _isStarting) {
      return true;
    }
    if (forceRefresh) {
      _cachedSupported = null;
      _cachedCamera = null;
    } else if (_cachedSupported != null) {
      return _cachedSupported!;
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
    try {
      final cached = _cachedCamera;
      final isWindows = Platform.isWindows;
      final isLinux = Platform.isLinux;
      final result = await Isolate.run(
        () => _probeCameraInIsolate(
          isWindows: isWindows,
          isLinux: isLinux,
          cachedIndex: cached?.$1,
          cachedBackend: cached?.$2,
        ),
      );
      if (result != null) {
        _cachedCamera = (result.$1, result.$2);
        _cachedSupported = true;
        _lastError = null;
        return true;
      }
      _cachedSupported = false;
      _lastError =
          'No webcam detected on this device';
      return false;
    } catch (e) {
      debugPrint('[WindowsAirGestureBackend] isSupported error: $e');
      return false;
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

    // Check camera availability BEFORE loading the TFLite HandDetector models
    // so PCs without a webcam never spin up XNNPACK or repeatedly probe OS APIs.
    if (_cachedSupported == false) {
      _lastError ??= 'No webcam detected on this device';
      return false;
    }
    if (_cachedSupported == null) {
      final supported = await isSupported();
      if (!supported || _isDisposed) {
        return false;
      }
    }

    await stop();
    if (_isDisposed) return false;

    final token = ++_sessionToken;
    _isStarting = true;
    _lastError = null;
    _activeCameraInfo = null;
    _loggedFirstFrame = false;
    _loggedFirstHand = false;
    _log('Starting desktop Air Gesture session (background capture isolate)',
        reset: true);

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

      final receivePort = ReceivePort();
      _receivePort = receivePort;

      final readyCompleter = Completer<bool>();
      int lastHandSeenMs = 0;
      bool processingFrame = false;

      _portSub = receivePort.listen((dynamic message) {
        if (token != _sessionToken || _isDisposed) return;
        if (message is! Map) return;
        final type = message['type'] as String?;

        switch (type) {
          case 'started':
            _workerSendPort = message['sendPort'] as SendPort?;
            final camIndex = message['index'] as int?;
            final camBackend = message['backend'] as int?;
            final info = message['info'] as String?;
            if (camIndex != null) {
              _cachedCamera = (camIndex, camBackend);
            }
            _activeCameraInfo = info;
            _cachedSupported = true;
            _isRunning = true;
            _lastError = null;
            _log('Webcam capture started ($info)');
            if (!readyCompleter.isCompleted) {
              readyCompleter.complete(true);
            }
            // Request the first frame.
            _workerSendPort?.send({'type': 'next', 'delayMs': 0});
            break;

          case 'failed':
            final err = message['error'] as String? ??
                'No working webcam found (check Windows Camera privacy or close other camera apps)';
            _lastError = err;
            _isRunning = false;
            _log('Capture isolate failed: $err');
            if (!readyCompleter.isCompleted) {
              readyCompleter.complete(false);
            } else {
              onError?.call(StateError(err));
            }
            break;

          case 'log':
            final msg = message['message'] as String?;
            if (msg != null) _log(msg);
            break;

          case 'frame':
            if (processingFrame || !_isRunning || token != _sessionToken) {
              return;
            }
            processingFrame = true;
            final frameStartMs = DateTime.now().millisecondsSinceEpoch;
            final ttd = message['bytes'] as TransferableTypedData;
            final width = message['width'] as int;
            final height = message['height'] as int;
            final matType = message['matType'] as int;

            if (!_loggedFirstFrame) {
              _loggedFirstFrame = true;
              _log('First frame received: ${width}x$height');
            }

            unawaited(
              _processFrameBytes(
                token: token,
                detector: detector,
                bytes: ttd.materialize().asUint8List(),
                width: width,
                height: height,
                matType: matType,
                onFrame: onFrame,
              ).then((detected) {
                processingFrame = false;
                if (!_isRunning || token != _sessionToken || _isDisposed) {
                  return;
                }
                final nowMs = DateTime.now().millisecondsSinceEpoch;
                if (detected) {
                  lastHandSeenMs = nowMs;
                }
                final isRecentlyActive = lastHandSeenMs > 0 &&
                    (nowMs - lastHandSeenMs) <= _activeGraceMs;
                final targetIntervalMs =
                    isRecentlyActive ? _activeIntervalMs : _idleIntervalMs;
                final elapsedMs = nowMs - frameStartMs;
                final delayMs = (targetIntervalMs - elapsedMs).clamp(0, 1000);
                _workerSendPort?.send({'type': 'next', 'delayMs': delayMs});
              }),
            );
            break;
        }
      });

      final cached = _cachedCamera;
      final isolate = await Isolate.spawn(
        _captureIsolateMain,
        _CaptureIsolateConfig(
          mainSendPort: receivePort.sendPort,
          isWindows: Platform.isWindows,
          isLinux: Platform.isLinux,
          cachedIndex: cached?.$1,
          cachedBackend: cached?.$2,
          maxCameraIndices: _maxCameraIndices,
          probeFrameAttempts: _probeFrameAttempts,
          probeTimeoutMs: _probeTimeoutMs,
          preferredWidth: _preferredWidth,
          preferredHeight: _preferredHeight,
          maxConsecutiveFailures: _maxConsecutiveFailures,
          idleIntervalMs: _idleIntervalMs,
        ),
        debugName: 'sendsnap_webcam_capture',
      );
      _captureIsolate = isolate;

      final ok = await readyCompleter.future;
      if (!ok || token != _sessionToken || _isDisposed) {
        if (token == _sessionToken) {
          await stop();
        }
        return false;
      }
      return true;
    } catch (e) {
      _lastError = 'Air Gesture failed: $e';
      _log('start error: $e');
      _isRunning = false;
      await stop();
      onError?.call(e);
      return false;
    } finally {
      _isStarting = false;
    }
  }

  Future<bool> _processFrameBytes({
    required int token,
    required hd.HandDetector detector,
    required Uint8List bytes,
    required int width,
    required int height,
    required int matType,
    required RawHandFrameCallback onFrame,
  }) async {
    try {
      final hands = await detector.detectFromMatBytes(
        bytes,
        width: width,
        height: height,
        matType: matType,
      );
      if (!_isRunning || token != _sessionToken || _isDisposed) return false;

      final hand = hands.firstOrNull;
      final landmarks = _extractNormalizedLandmarks(
        hand,
        fallbackWidth: width,
        fallbackHeight: height,
      );
      final detected = landmarks.length >= 21;
      if (detected && !_loggedFirstHand) {
        _loggedFirstHand = true;
        _log('Hand landmarks detected! score=${hand?.score}');
      }

      onFrame(
        detected: detected,
        landmarks: landmarks,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );
      return detected;
    } catch (e) {
      debugPrint('[WindowsAirGestureBackend] Inference error: $e');
      return false;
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

  Future<void> stop() async {
    _sessionToken++;
    _isRunning = false;

    final workerPort = _workerSendPort;
    _workerSendPort = null;
    try {
      workerPort?.send({'type': 'stop'});
    } catch (_) {}

    final sub = _portSub;
    _portSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}

    final port = _receivePort;
    _receivePort = null;
    try {
      port?.close();
    } catch (_) {}

    final isolate = _captureIsolate;
    _captureIsolate = null;
    if (isolate != null) {
      // Give the isolate a brief moment to release the webcam cleanly before
      // forcing shutdown if it's stuck inside a slow DirectShow driver call.
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        try {
          isolate.kill(priority: Isolate.immediate);
        } catch (_) {}
      });
    }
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

class _CaptureIsolateConfig {
  final SendPort mainSendPort;
  final bool isWindows;
  final bool isLinux;
  final int? cachedIndex;
  final int? cachedBackend;
  final int maxCameraIndices;
  final int probeFrameAttempts;
  final int probeTimeoutMs;
  final int preferredWidth;
  final int preferredHeight;
  final int maxConsecutiveFailures;
  final int idleIntervalMs;

  const _CaptureIsolateConfig({
    required this.mainSendPort,
    required this.isWindows,
    required this.isLinux,
    required this.cachedIndex,
    required this.cachedBackend,
    required this.maxCameraIndices,
    required this.probeFrameAttempts,
    required this.probeTimeoutMs,
    required this.preferredWidth,
    required this.preferredHeight,
    required this.maxConsecutiveFailures,
    required this.idleIntervalMs,
  });
}

(int index, int? backend)? _probeCameraInIsolate({
  required bool isWindows,
  required bool isLinux,
  required int? cachedIndex,
  required int? cachedBackend,
}) {
  final opened = _openCaptureSync(
    isWindows: isWindows,
    isLinux: isLinux,
    cachedIndex: cachedIndex,
    cachedBackend: cachedBackend,
    maxCameraIndices: 5,
    probeFrameAttempts: 10,
    probeTimeoutMs: 1500,
    preferredWidth: 320,
    preferredHeight: 240,
  );
  if (opened == null) return null;
  _disposeCaptureSync(opened.cap);
  return (opened.index, opened.backend);
}

void _captureIsolateMain(_CaptureIsolateConfig cfg) {
  final commandPort = ReceivePort();
  cv.VideoCapture? cap;
  bool stopped = false;
  int consecutiveFailures = 0;

  void log(String msg) {
    cfg.mainSendPort.send({'type': 'log', 'message': msg});
  }

  var opened = _openCaptureSync(
    isWindows: cfg.isWindows,
    isLinux: cfg.isLinux,
    cachedIndex: cfg.cachedIndex,
    cachedBackend: cfg.cachedBackend,
    maxCameraIndices: cfg.maxCameraIndices,
    probeFrameAttempts: cfg.probeFrameAttempts,
    probeTimeoutMs: cfg.probeTimeoutMs,
    preferredWidth: cfg.preferredWidth,
    preferredHeight: cfg.preferredHeight,
    onLog: log,
  );

  if (opened == null && cfg.cachedIndex != null) {
    // Only retry a full probe after a brief pause when reopening a previously
    // working camera (DirectShow/MSMF/V4L2 may still be releasing the device).
    sleep(const Duration(milliseconds: 300));
    opened = _openCaptureSync(
      isWindows: cfg.isWindows,
      isLinux: cfg.isLinux,
      cachedIndex: null,
      cachedBackend: null,
      maxCameraIndices: cfg.maxCameraIndices,
      probeFrameAttempts: cfg.probeFrameAttempts,
      probeTimeoutMs: cfg.probeTimeoutMs,
      preferredWidth: cfg.preferredWidth,
      preferredHeight: cfg.preferredHeight,
      onLog: log,
    );
  }

  if (opened == null || !opened.cap.isOpened) {
    _disposeCaptureSync(opened?.cap);
    cfg.mainSendPort.send({
      'type': 'failed',
      'error':
          'No working webcam found (check Windows Camera privacy or close other camera apps)',
    });
    commandPort.close();
    return;
  }

  cap = opened.cap;
  cfg.mainSendPort.send({
    'type': 'started',
    'sendPort': commandPort.sendPort,
    'index': opened.index,
    'backend': opened.backend,
    'info': opened.info,
  });

  Timer? nextTimer;

  void captureOneFrame() {
    final activeCap = cap;
    if (stopped || activeCap == null) return;
    cv.Mat? frame;
    cv.Mat? bgrFrame;
    cv.Mat? resizedFrame;
    cv.Mat? mirrored;

    try {
      final (ok, readMat) = activeCap.read();
      frame = readMat;
      if (stopped) return;

      if (!ok || readMat.isEmpty || readMat.cols <= 0 || readMat.rows <= 0) {
        consecutiveFailures++;
        if (consecutiveFailures >= cfg.maxConsecutiveFailures) {
          stopped = true;
          cfg.mainSendPort.send({
            'type': 'failed',
            'error': 'Webcam stopped delivering frames.',
          });
          _disposeCaptureSync(cap);
          cap = null;
          commandPort.close();
          return;
        }
        nextTimer?.cancel();
        nextTimer = Timer(
          Duration(milliseconds: cfg.idleIntervalMs),
          captureOneFrame,
        );
        return;
      }

      consecutiveFailures = 0;
      cv.Mat working = readMat;

      if (working.channels == 4) {
        bgrFrame = cv.cvtColor(working, cv.COLOR_BGRA2BGR);
        working = bgrFrame;
      } else if (working.channels == 1) {
        bgrFrame = cv.cvtColor(working, cv.COLOR_GRAY2BGR);
        working = bgrFrame;
      }

      if (working.cols > cfg.preferredWidth) {
        final scaledHeight = (working.rows * cfg.preferredWidth / working.cols)
            .round()
            .clamp(1, 2048);
        resizedFrame = cv.resize(
          working,
          (cfg.preferredWidth, scaledHeight),
          interpolation: cv.INTER_LINEAR,
        );
        working = resizedFrame;
      }

      mirrored = cv.flip(working, 1);
      final cv.Mat src = mirrored.isContinuous ? mirrored : mirrored.clone();
      final bytes = TransferableTypedData.fromList([src.data]);
      final width = src.cols;
      final height = src.rows;
      final matType = src.type.value;
      if (!identical(src, mirrored)) src.dispose();

      if (!stopped) {
        cfg.mainSendPort.send({
          'type': 'frame',
          'bytes': bytes,
          'width': width,
          'height': height,
          'matType': matType,
        });
      }
    } catch (e) {
      if (stopped) return;
      consecutiveFailures++;
      if (consecutiveFailures >= cfg.maxConsecutiveFailures) {
        stopped = true;
        cfg.mainSendPort.send({
          'type': 'failed',
          'error': 'Webcam capture error: $e',
        });
        _disposeCaptureSync(cap);
        cap = null;
        commandPort.close();
      } else {
        nextTimer?.cancel();
        nextTimer = Timer(
          Duration(milliseconds: cfg.idleIntervalMs),
          captureOneFrame,
        );
      }
    } finally {
      frame?.dispose();
      bgrFrame?.dispose();
      resizedFrame?.dispose();
      mirrored?.dispose();
    }
  }

  commandPort.listen((dynamic message) {
    if (message is! Map) return;
    final type = message['type'] as String?;
    if (type == 'stop') {
      stopped = true;
      nextTimer?.cancel();
      nextTimer = null;
      _disposeCaptureSync(cap);
      cap = null;
      commandPort.close();
    } else if (type == 'next' && !stopped) {
      final delayMs = (message['delayMs'] as int?) ?? 0;
      nextTimer?.cancel();
      if (delayMs <= 0) {
        captureOneFrame();
      } else {
        nextTimer = Timer(Duration(milliseconds: delayMs), captureOneFrame);
      }
    }
  });
}

({cv.VideoCapture cap, int index, int? backend, String info})? _openCaptureSync({
  required bool isWindows,
  required bool isLinux,
  required int? cachedIndex,
  required int? cachedBackend,
  required int maxCameraIndices,
  required int probeFrameAttempts,
  required int probeTimeoutMs,
  required int preferredWidth,
  required int preferredHeight,
  void Function(String)? onLog,
}) {
  void configureRes(cv.VideoCapture cap) {
    try {
      cap.set(cv.CAP_PROP_FRAME_WIDTH, preferredWidth.toDouble());
      cap.set(cv.CAP_PROP_FRAME_HEIGHT, preferredHeight.toDouble());
    } catch (_) {}
  }

  if (cachedIndex != null) {
    cv.VideoCapture? cap;
    try {
      cap = cachedBackend != null
          ? cv.VideoCapture.fromDevice(cachedIndex, apiPreference: cachedBackend)
          : cv.VideoCapture.fromDevice(cachedIndex);
      if (cap.isOpened) {
        configureRes(cap);
        return (
          cap: cap,
          index: cachedIndex,
          backend: cachedBackend,
          info: 'index=$cachedIndex backend=$cachedBackend (cached)',
        );
      }
      _disposeCaptureSync(cap);
    } catch (e) {
      _disposeCaptureSync(cap);
      onLog?.call('Cached camera reopen failed, falling back to full probe: $e');
    }
  }

  final List<int?> backends = isWindows
      ? <int?>[cv.CAP_DSHOW, cv.CAP_MSMF, null]
      : (isLinux ? <int?>[cv.CAP_V4L2, null] : <int?>[null]);

  (int index, int? backend)? uniformCandidate;
  (int index, int? backend)? monoCandidate;

  for (var index = 0; index < maxCameraIndices; index++) {
    for (final backend in backends) {
      cv.VideoCapture? cap;
      try {
        cap = backend != null
            ? cv.VideoCapture.fromDevice(index, apiPreference: backend)
            : cv.VideoCapture.fromDevice(index);

        if (!cap.isOpened) {
          _disposeCaptureSync(cap);
          continue;
        }

        configureRes(cap);
        final probe = _probeFirstFrameSync(
          cap,
          attempts: probeFrameAttempts,
          timeoutMs: probeTimeoutMs,
        );

        if (probe == null) {
          onLog?.call(
            'Device $index (backend $backend) opened but delivered no frames.',
          );
          _disposeCaptureSync(cap);
          continue;
        }

        if (probe.channels >= 3 && probe.hasVariance) {
          return (
            cap: cap,
            index: index,
            backend: backend,
            info: 'index=$index backend=$backend',
          );
        }

        if (probe.channels >= 3 && uniformCandidate == null) {
          uniformCandidate = (index, backend);
          onLog?.call(
            'Recorded uniform 3ch fallback index=$index backend=$backend',
          );
        } else if (probe.channels == 1 && monoCandidate == null) {
          monoCandidate = (index, backend);
          onLog?.call('Recorded 1ch fallback index=$index backend=$backend');
        }

        _disposeCaptureSync(cap);
      } catch (e) {
        _disposeCaptureSync(cap);
        onLog?.call('Open device $index (backend $backend) failed: $e');
      }
    }
  }

  final fallback = uniformCandidate ?? monoCandidate;
  if (fallback == null) return null;

  try {
    final cap = fallback.$2 != null
        ? cv.VideoCapture.fromDevice(fallback.$1, apiPreference: fallback.$2!)
        : cv.VideoCapture.fromDevice(fallback.$1);
    if (cap.isOpened) {
      configureRes(cap);
      return (
        cap: cap,
        index: fallback.$1,
        backend: fallback.$2,
        info: 'index=${fallback.$1} backend=${fallback.$2} (fallback)',
      );
    }
    _disposeCaptureSync(cap);
  } catch (e) {
    onLog?.call('Reopen fallback camera failed: $e');
  }
  return null;
}

({int channels, bool hasVariance})? _probeFirstFrameSync(
  cv.VideoCapture cap, {
  required int attempts,
  required int timeoutMs,
}) {
  ({int channels, bool hasVariance})? lastValid;
  final stopwatch = Stopwatch()..start();
  for (var attempt = 0;
      attempt < attempts && stopwatch.elapsedMilliseconds < timeoutMs;
      attempt++) {
    cv.Mat? mat;
    try {
      final (ok, readMat) = cap.read();
      mat = readMat;
      if (ok && !readMat.isEmpty && readMat.cols > 0 && readMat.rows > 0) {
        final result = (
          channels: readMat.channels,
          hasVariance: _hasFrameVarianceSync(readMat),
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
    sleep(const Duration(milliseconds: 45));
  }
  return lastValid;
}

bool _hasFrameVarianceSync(cv.Mat mat) {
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

void _disposeCaptureSync(cv.VideoCapture? cap) {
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
