import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sendsnap/services/local_storage_service.dart';
import 'package:sendsnap/services/media_thumbnail_service.dart';
import 'package:sendsnap/widgets/media_thumbnail.dart';

// 1x1 transparent PNG bytes.
final Uint8List _samplePngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

LocalItem _makeItem({
  required String path,
  required String name,
  required String extension,
  bool isDirectory = false,
}) {
  return LocalItem(
    path: path,
    name: name,
    size: 1024,
    modified: DateTime(2026, 1, 1),
    isDirectory: isDirectory,
    extension: extension,
  );
}

void main() {
  setUp(() {
    MediaThumbnailService.clearCache();
    MediaThumbnailService.debugExtractorOverride = null;
  });

  tearDown(() {
    MediaThumbnailService.clearCache();
    MediaThumbnailService.debugExtractorOverride = null;
  });

  group('MediaThumbnailService', () {
    test('caches extracted thumbnails and deduplicates in-flight calls', () async {
      var callCount = 0;
      final completer = Completer<Uint8List?>();
      MediaThumbnailService.debugExtractorOverride = (
        path, {
        required isVideo,
        required maxSize,
      }) {
        callCount++;
        return completer.future;
      };

      final f1 = MediaThumbnailService.getThumbnail('/tmp/clip.mp4', isVideo: true);
      final f2 = MediaThumbnailService.getThumbnail('/tmp/clip.mp4', isVideo: true);

      await Future<void>.delayed(Duration.zero);
      expect(callCount, 1);
      completer.complete(_samplePngBytes);

      final r1 = await f1;
      final r2 = await f2;
      expect(r1, _samplePngBytes);
      expect(r2, _samplePngBytes);

      // Subsequent call hits in-memory cache.
      final r3 = await MediaThumbnailService.getThumbnail('/tmp/clip.mp4', isVideo: true);
      expect(r3, _samplePngBytes);
      expect(callCount, 1);
    });

    test('caches null misses so failed files are not retried repeatedly', () async {
      var callCount = 0;
      MediaThumbnailService.debugExtractorOverride = (
        path, {
        required isVideo,
        required maxSize,
      }) async {
        callCount++;
        return null;
      };

      expect(await MediaThumbnailService.getThumbnail('/tmp/bad.mp4', isVideo: true), isNull);
      expect(await MediaThumbnailService.getThumbnail('/tmp/bad.mp4', isVideo: true), isNull);
      expect(callCount, 1);
      expect(MediaThumbnailService.hasCachedEntry('/tmp/bad.mp4'), isTrue);
    });
  });

  group('MediaThumbnail widget', () {
    testWidgets('shows fallback for non-media files and directories', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                MediaThumbnail(
                  item: _makeItem(path: '/tmp/doc.pdf', name: 'doc.pdf', extension: '.pdf'),
                  fallback: const Text('PDF_FALLBACK'),
                ),
                MediaThumbnail(
                  item: _makeItem(
                    path: '/tmp/folder',
                    name: 'folder',
                    extension: '',
                    isDirectory: true,
                  ),
                  fallback: const Text('DIR_FALLBACK'),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.text('PDF_FALLBACK'), findsOneWidget);
      expect(find.text('DIR_FALLBACK'), findsOneWidget);
    });

    testWidgets('renders video thumbnail and play badge when bytes are extracted', (tester) async {
      MediaThumbnailService.debugExtractorOverride = (
        path, {
        required isVideo,
        required maxSize,
      }) async {
        expect(isVideo, isTrue);
        return _samplePngBytes;
      };

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaThumbnail(
              item: _makeItem(path: '/tmp/movie.mp4', name: 'movie.mp4', extension: '.mp4'),
              width: 44,
              height: 44,
              fallback: const Text('VIDEO_FALLBACK'),
            ),
          ),
        ),
      );

      expect(find.text('VIDEO_FALLBACK'), findsOneWidget);

      await tester.pumpAndSettle();

      expect(find.text('VIDEO_FALLBACK'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    });

    testWidgets('keeps fallback when video extraction returns null', (tester) async {
      MediaThumbnailService.debugExtractorOverride = (
        path, {
        required isVideo,
        required maxSize,
      }) async =>
          null;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaThumbnail(
              item: _makeItem(path: '/tmp/corrupt.mp4', name: 'corrupt.mp4', extension: '.mp4'),
              width: 44,
              height: 44,
              fallback: const Text('VIDEO_FALLBACK'),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('VIDEO_FALLBACK'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
    });
  });
}
