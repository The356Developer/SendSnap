import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../config/constants.dart';
import '../models/device.dart';
import 'device_avatar.dart';

/// An ethereal, borderless edge portal dock that uses a feathered gradient aura.
/// Replaces boxy cards and harsh borders with an organic ambient light bleed
/// and elegant light typography along the bezel.
class SegmentedEdgePortalDock extends StatefulWidget {
  final List<NearbyDevice> devices;
  final void Function(NearbyDevice target, List<File> files) onFileDropped;
  final void Function(NearbyDevice? target, double penetration, double normalizedY)? onHoverChanged;

  const SegmentedEdgePortalDock({
    super.key,
    required this.devices,
    required this.onFileDropped,
    this.onHoverChanged,
  });

  @override
  State<SegmentedEdgePortalDock> createState() => _SegmentedEdgePortalDockState();
}

class _SegmentedEdgePortalDockState extends State<SegmentedEdgePortalDock>
    with SingleTickerProviderStateMixin {
  String? _hoveredDeviceId;
  late AnimationController _pulseController;
  late Animation<double> _pulseAnimation;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
    )..repeat(reverse: true);

    _pulseAnimation = CurvedAnimation(
      parent: _pulseController,
      curve: Curves.easeInOut,
    );
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.devices.isEmpty) return const SizedBox.shrink();

    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final displayDevices = widget.devices.take(4).toList();

    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: RepaintBoundary(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: displayDevices.map((device) {
            final isHovered = _hoveredDeviceId == device.id;
            return _buildFeatheredPortal(device, isHovered, displayDevices.length, isRtl);
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildFeatheredPortal(NearbyDevice device, bool isHovered, int totalCount, bool isRtl) {
    final double portalHeight = totalCount == 1
        ? 280.0
        : totalCount == 2
            ? 180.0
            : totalCount == 3
                ? 130.0
                : 105.0;

    return DragTarget<List<File>>(
      onWillAcceptWithDetails: (details) {
        if (_hoveredDeviceId != device.id) {
          setState(() => _hoveredDeviceId = device.id);
          HapticFeedback.selectionClick();
          widget.onHoverChanged?.call(device, 1.0, 0.5);
        }
        return true;
      },
      onLeave: (data) {
        if (_hoveredDeviceId == device.id) {
          setState(() => _hoveredDeviceId = null);
          widget.onHoverChanged?.call(null, 0.0, 0.0);
        }
      },
      onAcceptWithDetails: (details) {
        setState(() => _hoveredDeviceId = null);
        HapticFeedback.heavyImpact();
        widget.onHoverChanged?.call(null, 0.0, 0.0);
        widget.onFileDropped(device, details.data);
      },
      builder: (context, candidateData, rejectedData) {
        final active = isHovered || candidateData.isNotEmpty;
        final devColor = DeviceAvatar(device: device).accentColor;

        return AnimatedContainer(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          width: active ? 200.0 : 88.0,
          height: portalHeight,
          child: Stack(
            alignment: AlignmentDirectional.centerEnd,
            children: [
              // 1. Zero-blur feathered radial aura driven directly by the animation
              //    (no widget tree rebuilds or layout passes per frame).
              Positioned.fill(
                child: CustomPaint(
                  painter: _FeatheredEdgeAuraPainter(
                    color: devColor,
                    pulse: _pulseAnimation,
                    active: active,
                    isRtl: isRtl,
                  ),
                ),
              ),

              // 2. Floating Ethereal Content with Fancy Light Typography
              PositionedDirectional(
                end: 12,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _getDeviceIcon(device.deviceType),
                      color: Colors.white.withValues(alpha: active ? 1.0 : 0.88),
                      size: active ? 18 : 15,
                    ),
                    const SizedBox(height: 8),
                    RotatedBox(
                      quarterTurns: isRtl ? 1 : 3,
                      child: Text(
                        device.name.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: active ? 1.0 : 0.90),
                          fontSize: 10,
                          fontWeight: FontWeight.w400,
                          letterSpacing: isRtl ? 0.0 : 2.4,
                          fontFeatures: const [FontFeature.enable('smcp')],
                          shadows: [
                            Shadow(
                              color: AppColors.primary.withValues(alpha: active ? 0.85 : 0.55),
                              blurRadius: active ? 8 : 4,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (active) ...[
                      const SizedBox(height: 6),
                      Icon(
                        Icons.arrow_forward_ios_rounded,
                        color: Colors.white.withValues(alpha: 0.9),
                        size: 11,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  IconData _getDeviceIcon(String type) {
    final t = type.toLowerCase();
    if (t.contains('windows')) return Icons.laptop_windows_rounded;
    if (t.contains('mac') || t.contains('ios') || t.contains('apple')) return Icons.apple;
    if (t.contains('linux')) return Icons.terminal_rounded;
    if (t.contains('android')) return Icons.android_rounded;
    return Icons.smartphone_rounded;
  }
}

/// Paints a soft, feathered radial aura along the edge using a GPU-cheap
/// [RadialGradient] shader instead of expensive per-frame Gaussian [MaskFilter.blur].
class _FeatheredEdgeAuraPainter extends CustomPainter {
  final Color color;
  final Animation<double> pulse;
  final bool active;
  final bool isRtl;

  _FeatheredEdgeAuraPainter({
    required this.color,
    required this.pulse,
    required this.active,
    this.isRtl = false,
  }) : super(repaint: pulse);

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    final double p = pulse.value;
    final double baseAlpha = active ? 0.78 : (0.26 + (p * 0.16));
    final double reach = active ? w : (w * (0.82 + p * 0.18));
    final double centerX = isRtl ? 0.0 : w;

    final auraRect = Rect.fromCenter(
      center: Offset(centerX, h / 2),
      width: reach * 2.0,
      height: h,
    );

    final gradient = RadialGradient(
      center: Alignment.center,
      radius: 0.5,
      colors: [
        color.withValues(alpha: (baseAlpha * 0.95).clamp(0.0, 1.0)),
        color.withValues(alpha: (baseAlpha * 0.45).clamp(0.0, 1.0)),
        color.withValues(alpha: 0.0),
      ],
      stops: const [0.0, 0.52, 1.0],
    );

    final paint = Paint()..shader = gradient.createShader(auraRect);
    canvas.drawOval(auraRect, paint);
  }

  @override
  bool shouldRepaint(covariant _FeatheredEdgeAuraPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.active != active ||
      oldDelegate.isRtl != isRtl;
}
