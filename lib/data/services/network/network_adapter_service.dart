import 'dart:io';
import 'package:flutter/foundation.dart';
import '../../../domain/models/network_adapter_info.dart';

class _WindowsWifiInterfaceInfo {
  const _WindowsWifiInterfaceInfo({
    required this.name,
    this.description,
    this.macAddress,
    this.isConnected = false,
  });

  final String name;
  final String? description;
  final String? macAddress;
  final bool isConnected;
}

class NetworkAdapterService {
  static Future<List<NetworkAdapterInfo>> getAvailableAdapters() async {
    final adapterMap = <String, NetworkAdapterInfo>{};

    // Detect OS Wi-Fi interfaces (including disconnected ones on Windows & macOS)
    final osProbe = await _probeOsWifiAdapters();
    final osWifiNames = osProbe.wifiNames;

    // 1. Enumerate standard interfaces with IP addresses via NetworkInterface
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      ).timeout(const Duration(milliseconds: 600), onTimeout: () => []);

      for (final iface in interfaces) {
        String? ipv4;
        for (final addr in iface.addresses) {
          if (addr.type == InternetAddressType.IPv4 && !addr.isLoopback) {
            ipv4 = addr.address;
            break;
          }
        }

        final kind = classifyAdapterKind(
          iface.name,
          osWifiNames: osWifiNames,
          hasLinuxWirelessDir: _hasLinuxWirelessDir(iface.name),
        );

        adapterMap[iface.name] = NetworkAdapterInfo(
          name: iface.name,
          displayName: iface.name,
          ipAddress: ipv4,
          isLoopback: false,
          isUp: true,
          kind: kind,
        );
      }
    } catch (e) {
      debugPrint('NetworkInterface.list enumeration error: $e');
    }

    // 2. Discover unnumbered/disconnected physical adapters
    if (Platform.isLinux) {
      try {
        final sysNetDir = Directory('/sys/class/net');
        if (sysNetDir.existsSync()) {
          for (final entity in sysNetDir.listSync()) {
            final ifName = entity.path.split('/').last;
            if (ifName == 'lo' ||
                ifName.startsWith('docker') ||
                ifName.startsWith('veth')) {
              continue;
            }
            if (!adapterMap.containsKey(ifName)) {
              final kind = classifyAdapterKind(
                ifName,
                osWifiNames: osWifiNames,
                hasLinuxWirelessDir: _hasLinuxWirelessDir(ifName),
              );
              adapterMap[ifName] = NetworkAdapterInfo(
                name: ifName,
                displayName: ifName,
                ipAddress: null, // No IP assigned yet
                isLoopback: false,
                isUp: !kind.isWifiKind,
                kind: kind,
              );
            }
          }
        }
      } catch (e) {
        debugPrint('/sys/class/net enumeration error: $e');
      }
    } else if (Platform.isWindows) {
      // Include disconnected Windows Wi-Fi adapters reported by `netsh wlan show interfaces`
      for (final wifi in osProbe.windowsInterfaces) {
        final alreadyPresent = adapterMap.values.any((existing) {
          final lower = existing.name.toLowerCase();
          return lower == wifi.name.toLowerCase() ||
              (wifi.description != null &&
                  lower == wifi.description!.toLowerCase());
        });
        if (!alreadyPresent) {
          adapterMap[wifi.name] = NetworkAdapterInfo(
            name: wifi.name,
            displayName: wifi.name,
            ipAddress: null,
            macAddress: wifi.macAddress,
            isLoopback: false,
            isUp: wifi.isConnected,
            kind: AdapterKind.wifi,
          );
        }
      }
    } else if (Platform.isMacOS) {
      // Include disconnected macOS Wi-Fi devices reported by `networksetup -listallhardwareports`
      for (final device in osProbe.macWifiDevices) {
        if (!adapterMap.containsKey(device)) {
          adapterMap[device] = NetworkAdapterInfo(
            name: device,
            displayName: '$device (Wi-Fi)',
            ipAddress: null,
            isLoopback: false,
            isUp: false,
            kind: AdapterKind.wifi,
          );
        }
      }
    }

    final result = adapterMap.values.toList();
    // Sort adapters alphabetically by name
    result.sort((a, b) => a.name.compareTo(b.name));

    // Add 'any' interface
    result.insert(0, NetworkAdapterInfo.all);

    return result;
  }

  static bool _hasLinuxWirelessDir(String ifaceName) {
    if (!Platform.isLinux) return false;
    try {
      return Directory('/sys/class/net/$ifaceName/wireless').existsSync() ||
          Directory('/sys/class/net/$ifaceName/phy80211').existsSync();
    } catch (_) {
      return false;
    }
  }

  static Future<
      ({
        Set<String> wifiNames,
        List<_WindowsWifiInterfaceInfo> windowsInterfaces,
        Set<String> macWifiDevices,
      })> _probeOsWifiAdapters() async {
    final names = <String>{};
    var windowsIfaces = <_WindowsWifiInterfaceInfo>[];
    var macDevices = <String>{};
    try {
      if (Platform.isWindows) {
        final res = await Process.run(
          'netsh',
          ['wlan', 'show', 'interfaces'],
        ).timeout(const Duration(milliseconds: 1200));
        if (res.exitCode == 0) {
          final out = res.stdout.toString();
          names.addAll(parseWindowsWifiAdapterNames(out));
          windowsIfaces = _parseWindowsWifiInterfacesInternal(out);
        }
      } else if (Platform.isMacOS) {
        final res = await Process.run(
          'networksetup',
          ['-listallhardwareports'],
        ).timeout(const Duration(milliseconds: 1200));
        if (res.exitCode == 0) {
          macDevices = parseMacOsWifiDevices(res.stdout.toString());
          names.addAll(macDevices);
        }
      }
    } catch (e) {
      debugPrint('Wi-Fi adapter OS probe warning: $e');
    }
    return (
      wifiNames: names,
      windowsInterfaces: windowsIfaces,
      macWifiDevices: macDevices,
    );
  }

  /// Classifies an interface name as wired, wifi, any, or other.
  static AdapterKind classifyAdapterKind(
    String interfaceName, {
    Set<String> osWifiNames = const {},
    bool hasLinuxWirelessDir = false,
  }) {
    final trimmed = interfaceName.trim();
    final lower = trimmed.toLowerCase();

    if (lower == 'any') return AdapterKind.any;

    if (hasLinuxWirelessDir) return AdapterKind.wifi;

    for (final wifiName in osWifiNames) {
      if (wifiName.trim().toLowerCase() == lower) {
        return AdapterKind.wifi;
      }
    }

    // Fallback naming heuristics across Linux, Windows, macOS
    if (lower.startsWith('wlan') ||
        lower.startsWith('wlp') ||
        lower.startsWith('wlo') ||
        lower.startsWith('wlx') ||
        lower.startsWith('wifi') ||
        lower.contains('wi-fi') ||
        lower.contains('wireless') ||
        lower.contains('airport')) {
      return AdapterKind.wifi;
    }

    return AdapterKind.wired;
  }

  /// Parses `netsh wlan show interfaces` output for interface `Name` and `Description` values.
  static Set<String> parseWindowsWifiAdapterNames(String output) {
    final result = <String>{};
    for (final rawLine in output.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      final match =
          RegExp(r'^(Name|Description)\s*:\s*(.+)$', caseSensitive: false)
              .firstMatch(line);
      if (match != null) {
        final value = match.group(2)?.trim();
        if (value != null && value.isNotEmpty) {
          result.add(value);
        }
      }
    }
    return result;
  }

  /// Parses `netsh wlan show interfaces` output into `NetworkAdapterInfo` entries,
  /// including disconnected Wi-Fi adapters that have no IPv4 address.
  static List<NetworkAdapterInfo> parseWindowsWifiAdapters(String output) {
    return _parseWindowsWifiInterfacesInternal(output)
        .map(
          (w) => NetworkAdapterInfo(
            name: w.name,
            displayName: w.name,
            ipAddress: null,
            macAddress: w.macAddress,
            isLoopback: false,
            isUp: w.isConnected,
            kind: AdapterKind.wifi,
          ),
        )
        .toList();
  }

  static List<_WindowsWifiInterfaceInfo> _parseWindowsWifiInterfacesInternal(
    String output,
  ) {
    final result = <_WindowsWifiInterfaceInfo>[];
    String? currentName;
    String? currentDesc;
    String? currentMac;
    bool currentConnected = false;

    void flush() {
      final name = currentName;
      if (name != null && name.isNotEmpty) {
        result.add(
          _WindowsWifiInterfaceInfo(
            name: name,
            description: currentDesc,
            macAddress: currentMac,
            isConnected: currentConnected,
          ),
        );
      }
    }

    for (final rawLine in output.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final sepIdx = line.indexOf(':');
      if (sepIdx <= 0) continue;
      final key = line.substring(0, sepIdx).trim().toLowerCase();
      final val = line.substring(sepIdx + 1).trim();

      if (key == 'name') {
        flush();
        currentName = val;
        currentDesc = null;
        currentMac = null;
        currentConnected = false;
      } else if (key == 'description') {
        currentDesc = val;
      } else if (key == 'physical address') {
        currentMac = val;
      } else if (key == 'state') {
        currentConnected = val.toLowerCase() == 'connected';
      }
    }
    flush();

    return result;
  }

  /// Parses `networksetup -listallhardwareports` output and returns Device names (e.g. `en0`)
  /// associated with `Wi-Fi` or `AirPort` hardware ports.
  static Set<String> parseMacOsWifiDevices(String output) {
    final result = <String>{};
    bool isWifiPort = false;
    for (final rawLine in output.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        isWifiPort = false;
        continue;
      }
      final portMatch = RegExp(r'^Hardware Port:\s*(.+)$', caseSensitive: false)
          .firstMatch(line);
      if (portMatch != null) {
        final portName = portMatch.group(1)!.trim().toLowerCase();
        isWifiPort =
            portName.contains('wi-fi') || portName.contains('airport');
        continue;
      }
      if (isWifiPort) {
        final devMatch =
            RegExp(r'^Device:\s*(.+)$', caseSensitive: false).firstMatch(line);
        if (devMatch != null) {
          final device = devMatch.group(1)!.trim();
          if (device.isNotEmpty) {
            result.add(device);
          }
          isWifiPort = false;
        }
      }
    }
    return result;
  }
}

extension on AdapterKind {
  bool get isWifiKind => this == AdapterKind.wifi;
}
