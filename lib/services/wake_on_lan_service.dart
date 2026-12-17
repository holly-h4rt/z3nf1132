import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

/// Wake on LAN device model
class WolDevice {
  final String id;
  String name;
  String mac; // Supports: - or no delimiter input, internally normalized to uppercase colon delimited
  String broadcast; // Broadcast address, such as 192.168.1.255 (leave blank to use 255.255.255.255)
  int port; // UDP port, default 9

  WolDevice({
    required this.id,
    required this.name,
    required this.mac,
    this.broadcast = '',
    this.port = 9,
  });

  /// Normalize MAC (uppercase, colon separated), illegal return null
  static String? normalizeMac(String input) {
    final cleaned = input.trim().replaceAll(RegExp(r'[\s:.\-]'), '');
    if (!RegExp(r'^[0-9A-Fa-f]{12}$').hasMatch(cleaned)) return null;
    final upper = cleaned.toUpperCase();
    return RegExp(r'.{2}').allMatches(upper).map((m) => m.group(0)!).join(':');
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'mac': mac,
        'broadcast': broadcast,
        'port': port,
      };

  factory WolDevice.fromJson(Map<String, dynamic> json) => WolDevice(
        id: json['id'] as String,
        name: json['name'] as String? ?? '',
        mac: json['mac'] as String? ?? '',
        broadcast: json['broadcast'] as String? ?? '',
        port: (json['port'] as num?)?.toInt() ?? 9,
      );
}

/// Wake-on-LAN service: device list persistence + magic packet sending
class WakeOnLanService {
  static const _prefKey = 'wol_devices';

  /// Read the list of saved devices
  static Future<List<WolDevice>> loadDevices() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefKey);
      if (raw == null || raw.isEmpty) return [];
      final list = jsonDecode(raw) as List;
      return list
          .map((e) => WolDevice.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Save device list
  static Future<void> saveDevices(List<WolDevice> devices) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _prefKey, jsonEncode(devices.map((d) => d.toJson()).toList()));
    } catch (_) {}
  }

  /// Construct magic packet: 6×0xFF + 16×MAC (102 bytes in total)
  static Uint8List buildMagicPacket(String normalizedMac) {
    final macBytes = normalizedMac
        .split(':')
        .map((s) => int.parse(s, radix: 16))
        .toList();
    final packet = BytesBuilder();
    for (var i = 0; i < 6; i++) {
      packet.addByte(0xFF);
    }
    for (var i = 0; i < 16; i++) {
      packet.add(macBytes);
    }
    return packet.toBytes();
  }

  /// Send wake-up packet. The same broadcast address is sent three times to improve reliability.
  /// Returns null on success, otherwise an error message (localized by the caller) is returned.
  static Future<String?> sendPacket(WolDevice device) async {
    final mac = WolDevice.normalizeMac(device.mac);
    if (mac == null) return 'invalid_mac';
    final addr = device.broadcast.trim().isEmpty
        ? '255.255.255.255'
        : device.broadcast.trim();
    final port = device.port <= 0 || device.port > 65535 ? 9 : device.port;
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind('0.0.0.0', 0);
      socket.broadcastEnabled = true;
      final packet = buildMagicPacket(mac);
      for (var i = 0; i < 3; i++) {
        socket.send(packet, InternetAddress(addr), port);
      }
      return null;
    } on SocketException {
      return 'send_failed';
    } catch (_) {
      return 'send_failed';
    } finally {
      socket?.close();
    }
  }
}
