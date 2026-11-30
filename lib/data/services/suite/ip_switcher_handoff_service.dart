import 'dart:io';
import 'package:path/path.dart' as p;
import '../../../domain/models/switch_port_discovery.dart';

typedef HandoffProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  ProcessStartMode mode,
});

class IpSwitcherHandoffResult {
  const IpSwitcherHandoffResult({
    required this.launched,
    required this.subnetCidr,
    required this.arguments,
    this.executablePath,
    this.errorMessage,
  });

  final bool launched;
  final String subnetCidr;
  final List<String> arguments;
  final String? executablePath;
  final String? errorMessage;

  String get commandPreview =>
      '${executablePath ?? 'ip_switcher'} ${arguments.map((a) => a.contains(' ') ? '"$a"' : a).join(' ')}';
}

/// Launches Network Suite's IP Profile Switcher (`IP-Switcher`) with
/// `--suggest-subnet`, `--vlan`, and `--switch-name` context derived from a
/// decoded LLDP/CDP switch discovery.
class IpSwitcherHandoffService {
  static final RegExp _ipv4Regex = RegExp(
    r'^((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)$',
  );

  /// Returns true if [ip] is a valid IPv4 address suitable for subnet handoff.
  static bool isValidIpv4(String? ip) {
    if (ip == null) return false;
    return _ipv4Regex.hasMatch(ip.trim());
  }

  /// Derives a `/24` subnet CIDR hint from a switch management IPv4 address.
  static String? deriveSubnetCidr(String? managementIp) {
    if (!isValidIpv4(managementIp)) return null;
    final octets = managementIp!.trim().split('.');
    return '${octets[0]}.${octets[1]}.${octets[2]}.0/24';
  }

  /// Builds canonical CLI arguments for `IP-Switcher`.
  static List<String> buildArguments({
    required String subnetCidr,
    int? vlanId,
    String? switchHostname,
  }) {
    final args = <String>['--suggest-subnet', subnetCidr];
    if (vlanId != null) {
      args.addAll(['--vlan', '$vlanId']);
    }
    final cleanHost = switchHostname?.trim();
    if (cleanHost != null &&
        cleanHost.isNotEmpty &&
        !cleanHost.toLowerCase().startsWith('unknown')) {
      args.addAll(['--switch-name', cleanHost]);
    }
    return args;
  }

  /// Attempts to locate and launch `IP-Switcher` for the given [discovery].
  static Future<IpSwitcherHandoffResult> launchForDiscovery(
    SwitchPortDiscovery discovery, {
    HandoffProcessStarter? processStarter,
    String? executableOverride,
  }) async {
    final subnetCidr = deriveSubnetCidr(discovery.managementIp);
    if (subnetCidr == null) {
      return const IpSwitcherHandoffResult(
        launched: false,
        subnetCidr: '',
        arguments: [],
        errorMessage: 'No valid IPv4 Management Address decoded for this switch.',
      );
    }

    final args = buildArguments(
      subnetCidr: subnetCidr,
      vlanId: discovery.vlanId,
      switchHostname: discovery.displayName,
    );

    final exePath = executableOverride ?? await _locateExecutable();
    if (exePath == null) {
      return IpSwitcherHandoffResult(
        launched: false,
        subnetCidr: subnetCidr,
        arguments: args,
        errorMessage:
            'IP Profile Switcher (IP-Switcher) was not found in PATH or sibling suite directory.',
      );
    }

    try {
      final starter = processStarter ?? Process.start;
      await starter(
        exePath,
        args,
        mode: ProcessStartMode.detached,
      );
      return IpSwitcherHandoffResult(
        launched: true,
        subnetCidr: subnetCidr,
        arguments: args,
        executablePath: exePath,
      );
    } catch (e) {
      return IpSwitcherHandoffResult(
        launched: false,
        subnetCidr: subnetCidr,
        arguments: args,
        executablePath: exePath,
        errorMessage: 'Failed to launch IP-Switcher: $e',
      );
    }
  }

  static Future<String?> _locateExecutable() async {
    final candidates = <String>[];
    final currentExeDir = File(Platform.resolvedExecutable).parent.path;
    final parentDir = Directory(currentExeDir).parent.path;

    if (Platform.isWindows) {
      candidates.addAll([
        p.join(currentExeDir, 'ip_switcher.exe'),
        p.join(parentDir, 'ip_switcher', 'ip_switcher.exe'),
        p.join(parentDir, 'IP-Switcher', 'ip_switcher.exe'),
      ]);
    } else if (Platform.isMacOS) {
      candidates.addAll([
        '/Applications/IP Switcher.app/Contents/MacOS/ip_switcher',
        p.join(parentDir, 'ip_switcher'),
      ]);
    } else {
      candidates.addAll([
        p.join(currentExeDir, 'ip_switcher'),
        p.join(parentDir, 'ip_switcher', 'ip_switcher'),
        '/usr/local/bin/ip_switcher',
        '/usr/bin/ip_switcher',
      ]);
    }

    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }

    // Check PATH via `which` / `where`
    try {
      final probe = Platform.isWindows ? 'where' : 'which';
      for (final binName in ['ip_switcher', 'ip-switcher']) {
        final res = await Process.run(probe, [binName]);
        if (res.exitCode == 0) {
          final firstLine = res.stdout
              .toString()
              .split(RegExp(r'\r?\n'))
              .map((l) => l.trim())
              .firstWhere((l) => l.isNotEmpty, orElse: () => '');
          if (firstLine.isNotEmpty) return firstLine;
        }
      }
    } catch (_) {}

    return null;
  }
}
