import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../config/constants.dart';
import '../l10n/app_localizations.dart';
import '../providers/device_provider.dart';
import '../services/bidi_helper.dart';
import 'bouncing_card.dart';

/// Simple, user-friendly connection help & status sheet without technical UDP/TCP jargon.
class NetworkDiagnosticsSheet extends StatelessWidget {
  final DeviceProvider devProv;

  const NetworkDiagnosticsSheet({super.key, required this.devProv});

  static Future<void> show(BuildContext context, DeviceProvider devProv) {
    devProv.refreshNetworkStatus(forceRefresh: true);
    return showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => NetworkDiagnosticsSheet(devProv: devProv),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sheetBg = isDark ? const Color(0xFF171B24) : Colors.white;
    final textPrimary = isDark ? const Color(0xFFF3F5F8) : AppColors.textPrimary;
    final textSecondary =
        isDark ? const Color(0xFF9BA3B4) : AppColors.textSecondary;

    return AnimatedBuilder(
      animation: devProv,
      builder: (context, _) {
        final ip = devProv.localIp;
        final hasLan = devProv.hasLanIp;
        final isReady = hasLan;
        final maxHeight = MediaQuery.of(context).size.height * 0.82;

        return BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Container(
            constraints: BoxConstraints(maxHeight: maxHeight),
            decoration: BoxDecoration(
              color: sheetBg.withValues(alpha: 0.96),
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(32)),
              border: Border.all(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.12)
                    : Colors.white,
                width: 1.5,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 32,
                  offset: const Offset(0, -10),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 14, 24, 0),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Center(
                        child: Container(
                          width: 44,
                          height: 5,
                          decoration: BoxDecoration(
                            color: (isDark ? Colors.white : Colors.black)
                                .withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: (isReady
                                      ? AppColors.success
                                      : AppColors.warning)
                                  .withValues(alpha: 0.15),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              isReady
                                  ? Icons.wifi_rounded
                                  : Icons.wifi_off_rounded,
                              color: isReady
                                  ? AppColors.success
                                  : AppColors.warning,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  l10n?.networkDiagTitle ?? 'Connection Help',
                                  style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.4,
                                    color: textPrimary,
                                  ),
                                ),
                                Text(
                                  isReady
                                      ? 'Your device is ready to share files'
                                      : 'Connect both devices to the same Wi-Fi or Personal Hotspot',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: Icon(
                              Icons.close_rounded,
                              color: textSecondary,
                            ),
                            onPressed: () => Navigator.pop(context),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Flexible(
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: (isDark ? Colors.white : Colors.black)
                                .withValues(alpha: 0.04),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: (isDark ? Colors.white : Colors.black)
                                  .withValues(alpha: 0.06),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Row(
                                    children: [
                                      Container(
                                        width: 10,
                                        height: 10,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: isReady
                                              ? AppColors.success
                                              : AppColors.warning,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        hasLan
                                            ? (l10n?.homeWifiConnected ??
                                                'Wi-Fi Connected')
                                            : (devProv.isWifiEnabled
                                                ? (l10n?.homeWifiDisconnected ??
                                                    'No Wi-Fi')
                                                : 'Wi-Fi is Turned Off'),
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: textPrimary,
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (hasLan && ip != null)
                                    GestureDetector(
                                      onTap: () {
                                        Clipboard.setData(
                                          ClipboardData(text: ip),
                                        );
                                        HapticFeedback.selectionClick();
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          const SnackBar(
                                            content: Text('IP address copied!'),
                                            duration: Duration(seconds: 1),
                                          ),
                                        );
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppColors.primary
                                              .withValues(alpha: 0.12),
                                          borderRadius:
                                              BorderRadius.circular(12),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              BidiHelper.isolate(ip),
                                              style: const TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w700,
                                                color: AppColors.primary,
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            const Icon(
                                              Icons.copy_rounded,
                                              size: 13,
                                              color: AppColors.primary,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              if (hasLan && devProv.localIps.length > 1) ...[
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: devProv.localIps
                                      .skip(1)
                                      .map(
                                        (altIp) => GestureDetector(
                                          onTap: () {
                                            Clipboard.setData(
                                              ClipboardData(text: altIp),
                                            );
                                            HapticFeedback.selectionClick();
                                            ScaffoldMessenger.of(context)
                                                .showSnackBar(
                                              const SnackBar(
                                                content: Text(
                                                  'IP address copied!',
                                                ),
                                                duration: Duration(seconds: 1),
                                              ),
                                            );
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 9,
                                              vertical: 4,
                                            ),
                                            decoration: BoxDecoration(
                                              color: (isDark
                                                      ? Colors.white
                                                      : Colors.black)
                                                  .withValues(alpha: 0.06),
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  BidiHelper.isolate(altIp),
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    fontWeight: FontWeight.w600,
                                                    color: textSecondary,
                                                  ),
                                                ),
                                                const SizedBox(width: 4),
                                                Icon(
                                                  Icons.copy_rounded,
                                                  size: 11,
                                                  color: textSecondary,
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ],
                              if (Platform.isAndroid || Platform.isWindows) ...[
                                const SizedBox(height: 14),
                                _buildQuickActionsRow(isDark, textPrimary),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 18),
                        _buildStepItem(
                          icon: Icons.wifi_tethering_rounded,
                          title: '1. Connect via Wi-Fi or Personal Hotspot',
                          description:
                              'Use the same Wi-Fi network, or turn on Personal Hotspot on one phone and connect the other phone\'s Wi-Fi to it.',
                          isDark: isDark,
                          textPrimary: textPrimary,
                          textSecondary: textSecondary,
                        ),
                        const SizedBox(height: 10),
                        _buildStepItem(
                          icon: Icons.swap_horiz_rounded,
                          title: '2. Open Send & Receive',
                          description:
                              'Tap Receive on one device and Send on the other — they will link automatically once on the same Hotspot or Wi-Fi.',
                          isDark: isDark,
                          textPrimary: textPrimary,
                          textSecondary: textSecondary,
                        ),
                        const SizedBox(height: 10),
                        _buildStepItem(
                          icon: Icons.qr_code_scanner_rounded,
                          title: '3. Or connect with QR / IP',
                          description:
                              'Tap QR Code on the receiver and scan it from the sender, or enter the receiver IP manually.',
                          isDark: isDark,
                          textPrimary: textPrimary,
                          textSecondary: textSecondary,
                        ),
                        const SizedBox(height: 18),
                        BouncingCard(
                          onTap: () => Navigator.pop(context),
                          child: Container(
                            height: 48,
                            decoration: BoxDecoration(
                              gradient: AppColors.primaryGradient,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: const Center(
                              child: Text(
                                'Got It',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 15,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _launchSettings({required bool hotspot}) async {
    HapticFeedback.selectionClick();
    if (hotspot) {
      await devProv.openHotspotSettings();
    } else {
      await devProv.openWifiSettings();
    }
    await Future.delayed(const Duration(milliseconds: 600));
    await devProv.refreshNetworkStatus(forceRefresh: true);
  }

  Widget _buildQuickActionsRow(bool isDark, Color textPrimary) {
    Widget buildButton({
      required IconData icon,
      required String label,
      required bool isPrimary,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: BouncingCard(
          onTap: onTap,
          child: Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: isPrimary
                  ? AppColors.warning
                  : (isDark
                      ? Colors.white.withValues(alpha: 0.09)
                      : Colors.black.withValues(alpha: 0.05)),
              borderRadius: BorderRadius.circular(13),
              border: isPrimary
                  ? null
                  : Border.all(
                      color: (isDark ? Colors.white : Colors.black)
                          .withValues(alpha: 0.12),
                    ),
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: 17,
                    color: isPrimary ? Colors.black : textPrimary,
                  ),
                  const SizedBox(width: 7),
                  Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: isPrimary ? Colors.black : textPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        buildButton(
          icon: Icons.wifi_tethering_rounded,
          label: 'Open Hotspot',
          isPrimary: true,
          onTap: () => _launchSettings(hotspot: true),
        ),
        const SizedBox(width: 10),
        buildButton(
          icon: Icons.wifi_rounded,
          label: 'Open Wi-Fi',
          isPrimary: false,
          onTap: () => _launchSettings(hotspot: false),
        ),
      ],
    );
  }

  Widget _buildStepItem({
    required IconData icon,
    required String title,
    required String description,
    required bool isDark,
    required Color textPrimary,
    required Color textSecondary,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1F2430) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: (isDark ? Colors.white : Colors.black)
              .withValues(alpha: 0.06),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, size: 18, color: AppColors.primary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  description,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: textSecondary,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
