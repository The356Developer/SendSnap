import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../config/constants.dart';
import '../models/device.dart';
import '../providers/device_provider.dart';
import '../services/air_gesture_service.dart';
import '../services/permission_service.dart';

class PairedDevicesSheet extends StatefulWidget {
  final AirGestureService airGestureService;

  const PairedDevicesSheet({
    super.key,
    required this.airGestureService,
  });

  static Future<void> show(
    BuildContext context, {
    required AirGestureService airGestureService,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => PairedDevicesSheet(airGestureService: airGestureService),
    );
  }

  @override
  State<PairedDevicesSheet> createState() => _PairedDevicesSheetState();
}

class _PairedDevicesSheetState extends State<PairedDevicesSheet> {
  bool _bgAirGrabRunning = false;
  bool _togglingBgAir = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final devProv = Provider.of<DeviceProvider>(context, listen: false);
      if (!devProv.isDiscovering && !devProv.isAdvertising) {
        unawaited(devProv.startActiveDiscovery());
      } else {
        unawaited(devProv.refreshNetworkStatus(forceRefresh: true));
      }
    });
    _loadBgState();
  }

  Future<void> _loadBgState() async {
    if (!Platform.isAndroid && !Platform.isWindows) return;
    final running = await widget.airGestureService.isBackgroundAirGrabRunning();
    if (mounted) {
      setState(() => _bgAirGrabRunning = running);
    }
  }

  Future<void> _toggleBackgroundAirGrab(bool enable) async {
    if (_togglingBgAir || (!Platform.isAndroid && !Platform.isWindows)) return;
    setState(() => _togglingBgAir = true);
    try {
      if (!enable) {
        await widget.airGestureService.stopBackgroundAirGrab();
        if (mounted) setState(() => _bgAirGrabRunning = false);
        return;
      }

      if (Platform.isAndroid) {
        final camGranted = await PermissionService().requestCameraPermission();
        if (!camGranted) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Camera permission is required for View & Grab.'),
              ),
            );
          }
          return;
        }

        if (await Permission.notification.isDenied) {
          await Permission.notification.request();
        }
      }

      // Stop any in-app AirGestureService instance before starting the
      // background service so the camera never contends.
      await widget.airGestureService.stop();
      final started = await widget.airGestureService.startBackgroundAirGrab();
      if (mounted) {
        setState(() => _bgAirGrabRunning = started);
        if (started) {
          HapticFeedback.mediumImpact();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                Platform.isWindows
                    ? 'View & Grab active! Open any photo or window and close your fist to grab it.'
                    : 'View & Grab active! Open any photo and close your fist to grab it.',
              ),
            ),
          );
        } else if (Platform.isWindows) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                widget.airGestureService.lastDesktopError ??
                    'Could not start webcam for View & Grab.',
              ),
            ),
          );
        }
      }
    } finally {
      if (mounted) setState(() => _togglingBgAir = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final devProv = context.watch<DeviceProvider>();
    final nearby = devProv.nearbyDevices;
    final paired = devProv.pairedDevices;
    final nearbyIds = nearby.map((d) => d.id).toSet();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isDark ? const Color(0xFF161922) : Colors.white;

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 16, 8),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(
                      Icons.devices_other_rounded,
                      color: AppColors.primary,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Pair & Air Share',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          'Pair once to grab & drop photos automatically',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppColors.textSecondaryOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh_rounded),
                    tooltip: 'Search nearby',
                    onPressed: () {
                      unawaited(devProv.startActiveDiscovery());
                    },
                  ),
                ],
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                children: [
                  if (Platform.isAndroid || Platform.isWindows) ...[
                    _buildViewAndGrabCard(context),
                    const SizedBox(height: 16),
                  ],
                  Text(
                    'NEARBY PAIRABLE DEVICES (${nearby.length})',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.7,
                      color: AppColors.textSecondaryOf(context),
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (nearby.isEmpty)
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              'Searching for nearby SendSnap devices on Wi-Fi / Direct...',
                              style: TextStyle(
                                fontSize: 13,
                                color: AppColors.textSecondaryOf(context),
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                    ...nearby.map(
                      (device) => _buildNearbyTile(context, devProv, device),
                    ),
                  if (paired.any((p) => !nearbyIds.contains(p.id))) ...[
                    const SizedBox(height: 18),
                    Text(
                      'SAVED PAIRED DEVICES (OFFLINE)',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.7,
                        color: AppColors.textSecondaryOf(context),
                      ),
                    ),
                    const SizedBox(height: 8),
                    ...paired
                        .where((p) => !nearbyIds.contains(p.id))
                        .map((p) => _buildOfflinePairedTile(context, devProv, p)),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildViewAndGrabCard(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            AppColors.primary.withValues(alpha: 0.14),
            AppColors.primary.withValues(alpha: 0.05),
          ],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: AppColors.primary.withValues(alpha: 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.pan_tool_rounded, color: AppColors.primary, size: 20),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'View & Grab Outside App',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5),
                ),
              ),
              Switch.adaptive(
                value: _bgAirGrabRunning,
                onChanged: _togglingBgAir ? null : _toggleBackgroundAirGrab,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            Platform.isWindows
                ? 'Keep Air Grab armed even when minimized to the system tray. Open any photo or window on your PC and close your fist to grab it for your paired device.'
                : 'Keep Air Grab armed while viewing photos in Gallery or any app. Close your fist to grab, then open your hand at your paired device.',
            style: TextStyle(
              fontSize: 12,
              color: AppColors.textSecondaryOf(context),
            ),
          ),
          if (Platform.isAndroid) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.add_to_home_screen_rounded, size: 17),
                label: const Text('Add Quick Settings Tile'),
                onPressed: () async {
                  final added =
                      await widget.airGestureService.requestQuickSettingsTile();
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        added
                            ? 'SendSnap Air tile added to Quick Settings!'
                            : 'Swipe down your Quick Settings panel and tap Edit to pin "SendSnap Air".',
                      ),
                    ),
                  );
                },
              ),
            ),
          ] else if (Platform.isWindows) ...[
            const SizedBox(height: 8),
            Text(
              'Tip: You can also toggle this anytime from the SendSnap taskbar tray icon.',
              style: TextStyle(
                fontSize: 11.5,
                color: AppColors.textSecondaryOf(context),
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildNearbyTile(
    BuildContext context,
    DeviceProvider devProv,
    NearbyDevice device,
  ) {
    final paired = devProv.isDevicePaired(device.id);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: paired
            ? AppColors.primary.withValues(alpha: 0.10)
            : Colors.grey.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(14),
        border: paired
            ? Border.all(color: AppColors.primary.withValues(alpha: 0.35))
            : null,
      ),
      child: Row(
        children: [
          Icon(
            _iconForType(device.deviceType),
            color: paired ? AppColors.primary : null,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                Text(
                  paired ? 'Paired • Ready for Air Grab' : 'Nearby • Tap to pair',
                  style: TextStyle(
                    fontSize: 12,
                    color: paired
                        ? AppColors.primary
                        : AppColors.textSecondaryOf(context),
                  ),
                ),
              ],
            ),
          ),
          FilledButton.tonal(
            onPressed: () {
              HapticFeedback.selectionClick();
              if (paired) {
                unawaited(devProv.unpairDevice(device.id));
              } else {
                unawaited(devProv.pairDevice(device));
              }
            },
            child: Text(paired ? 'Paired' : 'Pair'),
          ),
        ],
      ),
    );
  }

  Widget _buildOfflinePairedTile(
    BuildContext context,
    DeviceProvider devProv,
    dynamic pairedDevice,
  ) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.grey.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(
            _iconForType(pairedDevice.deviceType as String),
            color: AppColors.textSecondaryOf(context),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  pairedDevice.name as String,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                Text(
                  'Offline',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondaryOf(context),
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () =>
                unawaited(devProv.unpairDevice(pairedDevice.id as String)),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
  }

  IconData _iconForType(String type) {
    switch (type.toLowerCase()) {
      case 'windows':
      case 'linux':
      case 'macos':
        return Icons.laptop_rounded;
      default:
        return Icons.smartphone_rounded;
    }
  }
}
