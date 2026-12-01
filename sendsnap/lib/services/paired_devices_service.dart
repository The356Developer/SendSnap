import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/device.dart';

class PairedDevice {
  final String id;
  final String name;
  final String deviceType;
  final int pairedAtMs;

  const PairedDevice({
    required this.id,
    required this.name,
    required this.deviceType,
    required this.pairedAtMs,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'deviceType': deviceType,
        'pairedAtMs': pairedAtMs,
      };

  factory PairedDevice.fromJson(Map<String, dynamic> json) => PairedDevice(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? 'Unknown',
        deviceType: json['deviceType'] as String? ?? 'unknown',
        pairedAtMs: (json['pairedAtMs'] as num?)?.toInt() ?? 0,
      );
}

class PairedDevicesService {
  static const String _prefsKey = 'sendsnap_paired_devices_v1';

  final Map<String, PairedDevice> _paired = {};
  bool _loaded = false;

  List<PairedDevice> get devices => _paired.values.toList()
    ..sort((a, b) => b.pairedAtMs.compareTo(a.pairedAtMs));

  bool isPaired(String deviceId) =>
      deviceId.isNotEmpty && _paired.containsKey(deviceId);

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final entry in decoded) {
          if (entry is Map<String, dynamic>) {
            final dev = PairedDevice.fromJson(entry);
            if (dev.id.isNotEmpty) {
              _paired[dev.id] = dev;
            }
          }
        }
      }
    } catch (_) {}
  }

  Future<void> pair(NearbyDevice device) async {
    await load();
    if (device.id.isEmpty) return;
    _paired[device.id] = PairedDevice(
      id: device.id,
      name: device.name,
      deviceType: device.deviceType,
      pairedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await _save();
  }

  Future<void> unpair(String deviceId) async {
    await load();
    if (_paired.remove(deviceId) != null) {
      await _save();
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(_paired.values.map((e) => e.toJson()).toList());
      await prefs.setString(_prefsKey, encoded);
    } catch (_) {}
  }
}
