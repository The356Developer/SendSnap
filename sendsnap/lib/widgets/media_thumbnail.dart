import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/local_storage_service.dart';
import '../services/media_thumbnail_service.dart';

/// Displays an image or video thumbnail for a [LocalItem], falling back to
/// [fallback] while loading, for unsupported file types, or on decode error.
class MediaThumbnail extends StatefulWidget {
  final LocalItem item;
  final Widget fallback;
  final double? width;
  final double? height;
  final double borderRadius;
  final int maxDecodeSize;
  final bool showVideoBadge;
  final double videoBadgeSize;

  const MediaThumbnail({
    super.key,
    required this.item,
    required this.fallback,
    this.width,
    this.height,
    this.borderRadius = 12,
    this.maxDecodeSize = 160,
    this.showVideoBadge = true,
    this.videoBadgeSize = 20,
  });

  @override
  State<MediaThumbnail> createState() => _MediaThumbnailState();
}

class _MediaThumbnailState extends State<MediaThumbnail> {
  Uint8List? _bytes;
  int _loadToken = 0;

  bool get _needsAsyncThumbnail {
    if (widget.item.isDirectory) return false;
    if (widget.item.isVideo) return true;
    if (widget.item.isImage && widget.item.path.startsWith('content://')) {
      return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _syncOrLoadThumbnail();
  }

  @override
  void didUpdateWidget(covariant MediaThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.path != widget.item.path ||
        oldWidget.item.isVideo != widget.item.isVideo ||
        oldWidget.item.isImage != widget.item.isImage ||
        oldWidget.maxDecodeSize != widget.maxDecodeSize) {
      _syncOrLoadThumbnail();
    }
  }

  void _syncOrLoadThumbnail() {
    _loadToken++;
    if (!_needsAsyncThumbnail) {
      _bytes = null;
      return;
    }

    final path = widget.item.path;
    final maxSize = widget.maxDecodeSize;
    if (MediaThumbnailService.hasCachedEntry(path, maxSize: maxSize)) {
      _bytes = MediaThumbnailService.getCached(path, maxSize: maxSize);
      return;
    }

    _bytes = null;
    final token = _loadToken;
    MediaThumbnailService.getThumbnail(
      path,
      isVideo: widget.item.isVideo,
      maxSize: maxSize,
    ).then((bytes) {
      if (!mounted || token != _loadToken) return;
      if (bytes != null) {
        setState(() {
          _bytes = bytes;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    if (item.isDirectory || (!item.isImage && !item.isVideo)) {
      return widget.fallback;
    }

    Widget content;
    if (item.isImage && !item.path.startsWith('content://')) {
      content = Image.file(
        File(item.path),
        fit: BoxFit.cover,
        cacheWidth: widget.maxDecodeSize,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => widget.fallback,
      );
    } else if (_bytes != null) {
      content = Stack(
        fit: StackFit.expand,
        children: [
          Image.memory(
            _bytes!,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => widget.fallback,
          ),
          if (item.isVideo && widget.showVideoBadge)
            Center(
              child: Container(
                width: widget.videoBadgeSize,
                height: widget.videoBadgeSize,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.58),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: widget.videoBadgeSize * 0.7,
                ),
              ),
            ),
        ],
      );
    } else {
      return widget.fallback;
    }

    if (widget.width != null || widget.height != null) {
      content = SizedBox(
        width: widget.width,
        height: widget.height,
        child: content,
      );
    }

    if (widget.borderRadius > 0) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(widget.borderRadius),
        child: content,
      );
    }
    return content;
  }
}
