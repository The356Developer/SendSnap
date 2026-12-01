import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;

typedef ThumbnailExtractor = Future<Uint8List?> Function(
  String path, {
  required bool isVideo,
  required int maxSize,
});

/// Extracts and caches JPEG thumbnails for videos and content:// media URIs.
///
/// Regular filesystem images should still use [Image.file] with `cacheWidth`
/// so Flutter's built-in image cache handles decoding and memory eviction.
class MediaThumbnailService {
  MediaThumbnailService._();

  static const MethodChannel _channel = MethodChannel(
    'com.the356company.sendsnap/file_utils',
  );
  static const int _maxCacheEntries = 180;
  static const int _maxConcurrent = 2;

  static final LinkedHashMap<String, Uint8List?> _cache =
      LinkedHashMap<String, Uint8List?>();
  static final Map<String, Future<Uint8List?>> _inFlight =
      <String, Future<Uint8List?>>{};
  static final Queue<Completer<void>> _waitQueue = Queue<Completer<void>>();
  static int _activeExtractions = 0;

  @visibleForTesting
  static ThumbnailExtractor? debugExtractorOverride;

  static String _cacheKey(String path, int maxSize) => '$path|$maxSize';

  /// Returns a cached thumbnail synchronously if available (including a cached
  /// `null` miss, indicated by [hasCachedEntry]).
  static Uint8List? getCached(String path, {int maxSize = 180}) {
    final key = _cacheKey(path, maxSize);
    if (!_cache.containsKey(key)) return null;
    final value = _cache.remove(key);
    _cache[key] = value;
    return value;
  }

  static bool hasCachedEntry(String path, {int maxSize = 180}) {
    return _cache.containsKey(_cacheKey(path, maxSize));
  }

  static Future<Uint8List?> getThumbnail(
    String path, {
    required bool isVideo,
    int maxSize = 180,
  }) {
    if (path.isEmpty) return Future<Uint8List?>.value(null);

    final key = _cacheKey(path, maxSize);
    if (_cache.containsKey(key)) {
      final cached = _cache.remove(key);
      _cache[key] = cached;
      return Future<Uint8List?>.value(cached);
    }

    final existing = _inFlight[key];
    if (existing != null) return existing;

    final future = _extractWithThrottle(
      key,
      path,
      isVideo: isVideo,
      maxSize: maxSize,
    );
    _inFlight[key] = future;
    return future;
  }

  static Future<Uint8List?> _extractWithThrottle(
    String key,
    String path, {
    required bool isVideo,
    required int maxSize,
  }) async {
    await _acquireSlot();
    try {
      final extractor = debugExtractorOverride;
      final bytes = extractor != null
          ? await extractor(path, isVideo: isVideo, maxSize: maxSize)
          : await _extractNativeOrDesktop(
              path,
              isVideo: isVideo,
              maxSize: maxSize,
            );
      _putCache(key, bytes);
      return bytes;
    } catch (e) {
      debugPrint('[MediaThumbnailService] Failed for $path: $e');
      _putCache(key, null);
      return null;
    } finally {
      _inFlight.remove(key);
      _releaseSlot();
    }
  }

  static Future<void> _acquireSlot() async {
    if (_activeExtractions < _maxConcurrent) {
      _activeExtractions++;
      return;
    }
    final completer = Completer<void>();
    _waitQueue.add(completer);
    await completer.future;
  }

  static void _releaseSlot() {
    if (_waitQueue.isNotEmpty) {
      final next = _waitQueue.removeFirst();
      next.complete();
    } else if (_activeExtractions > 0) {
      _activeExtractions--;
    }
  }

  static void _putCache(String key, Uint8List? bytes) {
    if (_cache.containsKey(key)) {
      _cache.remove(key);
    } else if (_cache.length >= _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = bytes;
  }

  static Future<Uint8List?> _extractNativeOrDesktop(
    String path, {
    required bool isVideo,
    required int maxSize,
  }) async {
    if (Platform.isAndroid) {
      return await _channel.invokeMethod<Uint8List>('getMediaThumbnail', {
        'path': path,
        'isVideo': isVideo,
        'maxSize': maxSize,
      });
    }

    if (isVideo && (Platform.isWindows || Platform.isLinux)) {
      return await _extractDesktopVideoFrame(path, maxSize: maxSize);
    }

    return null;
  }

  static Future<Uint8List?> _extractDesktopVideoFrame(
    String path, {
    required int maxSize,
  }) async {
    if (path.startsWith('content://')) return null;
    if (!File(path).existsSync()) return null;

    cv.VideoCapture? cap;
    cv.Mat? frame;
    cv.Mat? resized;
    try {
      cap = await cv.VideoCaptureAsync.fromFileAsync(path);
      if (!cap.isOpened) return null;

      // Try seeking ~500ms in to skip black intro frames; fall back to frame 0.
      cap.set(cv.CAP_PROP_POS_MSEC, 500);
      var (ok, mat) = await cap.readAsync();
      frame = mat;

      if (!ok || mat.isEmpty) {
        mat.dispose();
        frame = null;
        cap.set(cv.CAP_PROP_POS_FRAMES, 0);
        final retry = await cap.readAsync();
        ok = retry.$1;
        mat = retry.$2;
        frame = mat;
        if (!ok || mat.isEmpty) return null;
      }

      final w = frame.cols;
      final h = frame.rows;
      if (w <= 0 || h <= 0) return null;

      cv.Mat toEncode = frame;
      final longest = w > h ? w : h;
      if (longest > maxSize) {
        final scale = maxSize / longest;
        final targetW = (w * scale).round().clamp(1, maxSize);
        final targetH = (h * scale).round().clamp(1, maxSize);
        resized = await cv.resizeAsync(frame, (targetW, targetH));
        toEncode = resized;
      }

      final params = cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 80]);
      try {
        final (encodedOk, bytes) = await cv.imencodeAsync(
          '.jpg',
          toEncode,
          params: params,
        );
        return encodedOk && bytes.isNotEmpty ? bytes : null;
      } finally {
        params.dispose();
      }
    } catch (e) {
      debugPrint('[MediaThumbnailService] Desktop video thumb error: $e');
      return null;
    } finally {
      resized?.dispose();
      frame?.dispose();
      try {
        if (cap != null && cap.isOpened) {
          cap.release();
        }
      } catch (_) {}
      cap?.dispose();
    }
  }

  @visibleForTesting
  static void clearCache() {
    _cache.clear();
    _inFlight.clear();
  }
}
