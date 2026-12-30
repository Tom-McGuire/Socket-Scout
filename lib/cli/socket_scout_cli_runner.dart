import 'dart:async';
import 'dart:io';

import 'package:network_suite_shared/network_suite_shared_core.dart';

import '../data/repositories/switch_discovery_repository.dart';
import '../data/services/capture/capture_service.dart';
import '../data/services/database/switch_database_service.dart';
import '../data/services/export/export_service.dart';
import '../data/services/network/network_adapter_service.dart';
import '../data/services/wifi/wifi_discovery_service.dart';
import '../domain/models/network_adapter_info.dart';
import '../domain/models/switch_port_discovery.dart';
import '../domain/models/wifi_ap_discovery.dart';

/// Canonical Socket Scout version constant shared across CLI and Control Server.
const String socketScoutVersion = '0.7.0-beta+1';

/// Pure-Dart CLI runner for **Socket Scout** (`socket_scout_cli`), exposing
/// live LLDP/CDP listening, offline PCAP/PCAPNG dissection, Wi-Fi AP scanning,
/// SQLite history query/export, adapter discovery, and `gui` control commands.
class SocketScoutCliRunner extends SuiteCliRunner {
  SocketScoutCliRunner({
    super.outSink,
    super.errSink,
    super.hasTerminal,
    super.environment,
    CaptureBinaryLocator? captureLocator,
    WifiDiscoveryService? wifiService,
    Future<List<NetworkAdapterInfo>> Function()? adapterProvider,
  }) : _shutdownHook = _ShutdownHook(),
       super(
         appId: 'socket-scout',
         appName: 'Socket Scout',
         version: socketScoutVersion,
         executableName: 'socket_scout_cli',
         description:
             'Socket Scout pure-Dart CLI worker — Layer-2 LLDP/CDP switch port '
             'dissector, Wi-Fi AP scout, offline PCAP importer, and history tool.',
         defaultControlPort: SuiteControlPorts.socketScout,
         supportedModes: const ['headless', 'connect'],
         onShutdown: null,
       ) {
    addCommand(_ListenCommand(_shutdownHook, captureLocator: captureLocator));
    addCommand(_ImportPcapCommand());
    addCommand(
      _WifiScanCommand(
        wifiService: wifiService,
        adapterProvider: adapterProvider,
      ),
    );
    addCommand(_HistoryCommand());
    addCommand(_AdaptersCommand(adapterProvider: adapterProvider));
    addCommand(_GuiCommand());
  }

  final _ShutdownHook _shutdownHook;

  @override
  Future<void> Function()? get onShutdown => _shutdownHook.trigger;

  Future<void> requestGracefulShutdown() => _shutdownHook.trigger();
}

class _ShutdownHook {
  Future<void> Function()? _handler;

  void register(Future<void> Function()? handler) {
    _handler = handler;
  }

  Future<void> trigger() async {
    final fn = _handler;
    if (fn != null) {
      await fn();
    }
  }
}

/// Parses an approximate PoE wattage (in Watts) from [SwitchPortDiscovery.powerMdi]
/// when present (supports CDP milliwatts e.g. `15400 mW`, explicit watts e.g.
/// `30.0 W`, or IEEE 802.3 PoE class hints).
double? parsePoeWatts(String? powerMdi) {
  if (powerMdi == null || powerMdi.trim().isEmpty) return null;
  final mwMatch =
      RegExp(r'([\d.]+)\s*mW', caseSensitive: false).firstMatch(powerMdi);
  if (mwMatch != null) {
    final mw = double.tryParse(mwMatch.group(1)!);
    if (mw != null) return double.parse((mw / 1000.0).toStringAsFixed(2));
  }
  final wMatch =
      RegExp(r'([\d.]+)\s*W\b', caseSensitive: false).firstMatch(powerMdi);
  if (wMatch != null) {
    return double.tryParse(wMatch.group(1)!);
  }
  final classMatch =
      RegExp(r'Class\s+(\d+)', caseSensitive: false).firstMatch(powerMdi);
  if (classMatch != null) {
    final cls = int.tryParse(classMatch.group(1)!);
    return switch (cls) {
      0 || 3 => 15.4,
      1 => 4.0,
      2 => 7.0,
      4 => 30.0,
      5 => 45.0,
      6 => 60.0,
      7 => 75.0,
      8 => 90.0,
      _ => null,
    };
  }
  return null;
}

/// Converts a [SwitchPortDiscovery] into the canonical CLI JSON frame map.
Map<String, dynamic> switchDiscoveryToCliJson(SwitchPortDiscovery d) {
  return {
    if (d.id != null) 'id': d.id,
    'timestampUtc': d.timestamp.toUtc().toIso8601String(),
    'protocol': d.protocol.label,
    'switchName': d.switchHostname,
    'switchModel': d.switchModel,
    'portId': d.portId,
    if (d.portDescription != null) 'portDescription': d.portDescription,
    'vlan': d.vlanId,
    if (d.vlanName != null) 'vlanName': d.vlanName,
    if (d.managementIp != null) 'managementIp': d.managementIp,
    if (d.chassisId != null) 'chassisId': d.chassisId,
    'poeWatts': parsePoeWatts(d.powerMdi),
    if (d.powerMdi != null) 'powerMdi': d.powerMdi,
    'speedMbps': d.linkSpeedMbps,
    if (d.duplex != null) 'duplex': d.duplex,
    if (d.isHalfDuplex != null) 'isHalfDuplex': d.isHalfDuplex,
    'hasLinkDegradationWarning': d.hasLinkDegradationWarning,
    if (d.advertisedCapabilities != null)
      'advertisedCapabilities': d.advertisedCapabilities,
    if (d.operationalMauType != null)
      'operationalMauType': d.operationalMauType,
    if (d.mtu != null) 'mtu': d.mtu,
    if (d.ttl != null) 'ttl': d.ttl,
    'capabilities': d.capabilities,
    'interfaceName': d.interfaceName,
    'isDemo': d.isDemo,
  };
}

/// Converts a [WifiApDiscovery] into a CLI JSON map.
Map<String, dynamic> wifiDiscoveryToCliJson(WifiApDiscovery ap) {
  return {
    'timestampUtc': ap.timestamp.toUtc().toIso8601String(),
    'interfaceName': ap.interfaceName,
    'ssid': ap.ssid,
    'bssid': ap.normalizedBssid,
    if (ap.apHostname != null) 'apHostname': ap.apHostname,
    if (ap.resolvedVendor != null) 'vendor': ap.resolvedVendor,
    'band': ap.band.label,
    'channel': ap.channel,
    'frequencyMhz': ap.frequencyMhz,
    'channelWidthMhz': ap.channelWidthMhz,
    'rssiDbm': ap.rssiDbm,
    'signalPercent': ap.effectiveSignalPercent,
    'signalQuality': ap.signalQualityLabel,
    'txRateMbps': ap.txRateMbps,
    'rxRateMbps': ap.rxRateMbps,
    if (ap.wifiStandard != null) 'wifiStandard': ap.wifiStandard,
    if (ap.securityType != null) 'securityType': ap.securityType,
    'neighborCount': ap.neighbors.length,
  };
}

/// Converts a [WifiNeighborAp] into a CLI JSON map.
Map<String, dynamic> wifiNeighborToCliJson(WifiNeighborAp n) {
  return {
    'bssid': n.normalizedBssid,
    'ssid': n.ssid ?? '<Hidden SSID>',
    if (n.apHostname != null) 'apHostname': n.apHostname,
    if (n.resolvedVendor != null) 'vendor': n.resolvedVendor,
    'band': n.band.label,
    'channel': n.channel,
    'frequencyMhz': n.frequencyMhz,
    'rssiDbm': n.rssiDbm,
    'signalPercent': n.effectiveSignalPercent,
    'signalQuality': n.signalQualityLabel,
    if (n.securityType != null) 'securityType': n.securityType,
    'isConnected': n.isConnected,
  };
}

int _parsePositiveInt(String raw, String flagName) {
  final parsed = int.tryParse(raw.trim());
  if (parsed == null || parsed <= 0) {
    throw SuiteCliException(
      exitCode: SuiteExitCode.usageError,
      code: 'INVALID_ARGUMENT',
      message: '--$flagName must be a positive integer (got "$raw").',
    );
  }
  return parsed;
}

// =============================================================================
// listen [--interface <name>] [--duration <35>] [--max-frames <n>]
// =============================================================================

class _ListenCommand extends SuiteCliCommand {
  _ListenCommand(
    this._shutdownHook, {
    CaptureBinaryLocator? captureLocator,
  }) : _captureLocator = captureLocator ?? CaptureBinaryLocator() {
    argParser
      ..addOption(
        'interface',
        abbr: 'i',
        help: 'Network interface name to listen on (defaults to "any").',
        defaultsTo: 'any',
      )
      ..addOption(
        'duration',
        abbr: 'd',
        help: 'Maximum listen duration in seconds.',
        defaultsTo: '35',
      )
      ..addOption(
        'max-frames',
        abbr: 'n',
        help: 'Stop automatically after dissecting this many LLDP/CDP frames.',
      );
  }

  final _ShutdownHook _shutdownHook;
  final CaptureBinaryLocator _captureLocator;

  @override
  String get name => 'listen';

  @override
  String get description =>
      'Listen passively for live LLDP/CDP switch advertisements on a network interface.';

  @override
  Future<int> run() async {
    final res = argResults!;
    final interfaceName = (res.option('interface') ?? 'any').trim();
    final durationSec = _parsePositiveInt(res.option('duration')!, 'duration');
    final maxFramesRaw = res.option('max-frames');
    final maxFrames =
        maxFramesRaw != null ? _parsePositiveInt(maxFramesRaw, 'max-frames') : null;

    // 1. Check capture binary availability (exit code 5 if missing)
    final binaryInfo = await _captureLocator.findPreferredCaptureBinary();
    if (binaryInfo == null) {
      return emitFailure(
        exitCode: SuiteExitCode.missingDependency,
        code: 'CAPTURE_BINARY_MISSING',
        message:
            'No packet capture binary (dumpcap, tshark, or tcpdump) was found on this system.',
      );
    }

    // 2. Check capture permissions (exit code 4 if denied)
    final perm = await _captureLocator.checkCapturePermissions(
      binaryInfo.tool,
      binaryPath: binaryInfo.path,
    );
    if (perm.state == CapturePermissionState.denied) {
      return emitFailure(
        exitCode: SuiteExitCode.permissionDenied,
        code: 'CAPTURE_PERMISSION_DENIED',
        message: perm.summary,
        data: {
          'binary': binaryInfo.path,
          if (perm.remediationCommand != null)
            'remediationCommand': perm.remediationCommand,
        },
      );
    }

    final repo = SwitchDiscoveryRepository();
    await repo.init();
    final captured = <SwitchPortDiscovery>[];
    final completer = Completer<void>();
    Timer? durationTimer;
    StreamSubscription<SwitchPortDiscovery>? discSub;
    StreamSubscription<CaptureStatus>? statusSub;

    void finish() {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }

    _shutdownHook.register(() async {
      await repo.captureService.stopCapture();
      finish();
    });

    try {
      discSub = repo.onNewDiscovery.listen((d) {
        captured.add(d);
        if (maxFrames != null && captured.length >= maxFrames) {
          finish();
        }
      });

      statusSub = repo.captureService.onStatusChanged.listen((status) {
        if (status == CaptureStatus.error || status == CaptureStatus.stopped) {
          finish();
        }
      });

      final started = await repo.captureService.startCapture(
        interfaceName: interfaceName,
      );
      if (!started) {
        final err = repo.captureService.lastError ?? 'Failed to start capture.';
        final isPerm = err.toLowerCase().contains('permission') ||
            err.toLowerCase().contains('setcap');
        return emitFailure(
          exitCode: isPerm
              ? SuiteExitCode.permissionDenied
              : SuiteExitCode.runtimeError,
          code: isPerm ? 'CAPTURE_PERMISSION_DENIED' : 'CAPTURE_START_FAILED',
          message: err,
        );
      }

      durationTimer = Timer(Duration(seconds: durationSec), finish);
      await completer.future;
      await repo.captureService.stopCapture();

      if (repo.captureService.status == CaptureStatus.error &&
          repo.captureService.lastError != null &&
          captured.isEmpty) {
        final err = repo.captureService.lastError!;
        final isPerm = err.toLowerCase().contains('permission') ||
            err.toLowerCase().contains('setcap');
        return emitFailure(
          exitCode: isPerm
              ? SuiteExitCode.permissionDenied
              : SuiteExitCode.runtimeError,
          code: isPerm ? 'CAPTURE_PERMISSION_DENIED' : 'CAPTURE_ERROR',
          message: err,
        );
      }

      final framesJson =
          captured.map(switchDiscoveryToCliJson).toList(growable: false);
      return emitSuccess(
        {
          'interface': interfaceName,
          'durationSeconds': durationSec,
          'frameCount': framesJson.length,
          'frames': framesJson,
        },
        tableRenderer: (_) => _renderFramesTable(captured),
      );
    } finally {
      durationTimer?.cancel();
      _shutdownHook.register(null);
      await discSub?.cancel();
      await statusSub?.cancel();
      repo.dispose();
      SharedDeviceDatabase.instance.close();
    }
  }
}

// =============================================================================
// import-pcap --file <path>
// =============================================================================

class _ImportPcapCommand extends SuiteCliCommand {
  _ImportPcapCommand() {
    argParser.addOption(
      'file',
      abbr: 'f',
      help: 'Path to a .pcap or .pcapng capture file containing LLDP/CDP frames.',
    );
  }

  @override
  String get name => 'import-pcap';

  @override
  String get description =>
      'Dissect LLDP and CDP frames from an offline .pcap or .pcapng capture file.';

  @override
  Future<int> run() async {
    final res = argResults!;
    final rawPath = res.option('file')?.trim() ??
        (res.rest.isNotEmpty ? res.rest.first.trim() : '');
    if (rawPath.isEmpty) {
      return emitFailure(
        exitCode: SuiteExitCode.usageError,
        code: 'MISSING_FILE',
        message: 'Required option --file <path> was not provided.',
      );
    }

    final file = File(rawPath);
    if (!file.existsSync()) {
      return emitFailure(
        exitCode: SuiteExitCode.runtimeError,
        code: 'FILE_NOT_FOUND',
        message: 'Capture file does not exist: $rawPath',
      );
    }

    final repo = SwitchDiscoveryRepository();
    await repo.init();
    final frames = <SwitchPortDiscovery>[];
    final sub = repo.onNewDiscovery.listen(frames.add);

    try {
      await repo.importPcapFile(file);
      // Allow broadcast stream microtasks to deliver all frames
      await Future<void>.delayed(Duration.zero);

      final framesJson =
          frames.map(switchDiscoveryToCliJson).toList(growable: false);
      return emitSuccess(
        {
          'file': file.path,
          'frameCount': framesJson.length,
          'frames': framesJson,
        },
        tableRenderer: (_) => _renderFramesTable(frames),
      );
    } catch (e) {
      return emitFailure(
        exitCode: SuiteExitCode.runtimeError,
        code: 'PCAP_IMPORT_FAILED',
        message: 'Failed to dissect capture file "$rawPath": $e',
      );
    } finally {
      await sub.cancel();
      repo.dispose();
      SharedDeviceDatabase.instance.close();
    }
  }
}

// =============================================================================
// wifi-scan [--interface <name>]
// =============================================================================

class _WifiScanCommand extends SuiteCliCommand {
  _WifiScanCommand({
    this.wifiService,
    Future<List<NetworkAdapterInfo>> Function()? adapterProvider,
  }) : _adapterProvider =
           adapterProvider ?? NetworkAdapterService.getAvailableAdapters {
    argParser.addOption(
      'interface',
      abbr: 'i',
      help: 'Wi-Fi adapter name to scan (auto-detects first Wi-Fi adapter if omitted).',
    );
  }

  final WifiDiscoveryService? wifiService;
  final Future<List<NetworkAdapterInfo>> Function() _adapterProvider;

  @override
  String get name => 'wifi-scan';

  @override
  String get description =>
      'Scan the associated Wi-Fi Access Point (BSSID/RF telemetry) and nearby visible APs.';

  @override
  Future<int> run() async {
    final res = argResults!;
    var iface = res.option('interface')?.trim() ?? '';

    if (iface.isEmpty) {
      final adapters = await _adapterProvider();
      final wifiAdapters = adapters.where((a) => a.isWifi).toList();
      if (wifiAdapters.isNotEmpty) {
        iface = wifiAdapters.first.name;
      } else {
        iface = Platform.isWindows ? 'Wi-Fi' : (Platform.isMacOS ? 'en0' : 'wlan0');
      }
    }

    final ownsService = wifiService == null;
    final service = wifiService ?? WifiDiscoveryService();
    try {
      final poll = await service.pollOnce(
        interfaceName: iface,
        forceNeighborScan: true,
      );

      if (poll.isPermissionBlocked) {
        return emitFailure(
          exitCode: SuiteExitCode.permissionDenied,
          code: 'WIFI_PERMISSION_BLOCKED',
          message: poll.error ?? 'OS Location Services permission is required.',
          data: {
            'interface': iface,
            'permissionBlocked': true,
          },
        );
      }

      final nearby = poll.nearbyAps.isNotEmpty
          ? poll.nearbyAps
          : (poll.discovery?.neighbors ?? const <WifiNeighborAp>[]);
      final nearbyJson =
          nearby.map(wifiNeighborToCliJson).toList(growable: false);

      return emitSuccess(
        {
          'interface': iface,
          'connected': poll.discovery != null,
          'associatedAp': poll.discovery != null
              ? wifiDiscoveryToCliJson(poll.discovery!)
              : null,
          'nearbyCount': nearbyJson.length,
          'nearbyAps': nearbyJson,
          if (poll.error != null) 'note': poll.error,
        },
        tableRenderer: (_) {
          final buf = StringBuffer();
          if (poll.discovery != null) {
            final ap = poll.discovery!;
            buf.writeln(
              'Connected AP: ${ap.displayName}  SSID=${ap.ssid}  BSSID=${ap.normalizedBssid}  ${ap.formattedChannel}  ${ap.formattedRssi}',
            );
          } else {
            buf.writeln('Not connected to a Wi-Fi network on $iface.');
          }
          if (nearby.isNotEmpty) {
            buf.writeln('');
            buf.writeln(
              '${'BAND'.padRight(9)} ${'SSID'.padRight(24)} ${'BSSID'.padRight(19)} ${'CH'.padRight(5)} SIGNAL',
            );
            buf.writeln('-' * 72);
            for (final n in nearby) {
              buf.writeln(
                '${n.band.label.padRight(9)} ${(n.ssid ?? '<Hidden>').padRight(24)} ${n.normalizedBssid.padRight(19)} ${(n.channel?.toString() ?? '-').padRight(5)} ${n.formattedRssi}',
              );
            }
          }
          return buf.toString().trimRight();
        },
      );
    } finally {
      if (ownsService) {
        service.dispose();
      }
      SharedDeviceDatabase.instance.close();
    }
  }
}

// =============================================================================
// history list | export
// =============================================================================

class _HistoryCommand extends SuiteCliCommand {
  _HistoryCommand() {
    addSubcommand(_HistoryListSubcommand());
    addSubcommand(_HistoryExportSubcommand());
  }

  @override
  String get name => 'history';

  @override
  String get description =>
      'Query or export persisted switch-port discoveries from socket_scout.db.';
}

class _HistoryListSubcommand extends SuiteCliCommand {
  _HistoryListSubcommand() {
    argParser.addOption(
      'limit',
      abbr: 'l',
      help: 'Maximum number of discovery records to return.',
      defaultsTo: '50',
    );
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List persisted LLDP/CDP switch-port discoveries.';

  @override
  Future<int> run() async {
    final limit = _parsePositiveInt(argResults!.option('limit')!, 'limit');
    final db = SwitchDatabaseService();
    await db.init();
    try {
      final records = db.getDiscoveries(limit: limit);
      final total = db.countDiscoveries();
      final framesJson =
          records.map(switchDiscoveryToCliJson).toList(growable: false);
      return emitSuccess(
        {
          'totalCount': total,
          'returnedCount': framesJson.length,
          'frames': framesJson,
        },
        tableRenderer: (_) => _renderFramesTable(records),
      );
    } finally {
      db.close();
    }
  }
}

class _HistoryExportSubcommand extends SuiteCliCommand {
  _HistoryExportSubcommand() {
    argParser
      ..addOption(
        'format',
        abbr: 'f',
        allowed: const ['csv', 'json', 'text'],
        defaultsTo: 'json',
        help: 'Export format (csv, json, or text).',
      )
      ..addOption(
        'out',
        abbr: 'o',
        help: 'Optional output file path (writes to payload if omitted).',
      )
      ..addOption(
        'limit',
        abbr: 'l',
        help: 'Maximum number of records to export.',
        defaultsTo: '500',
      );
  }

  @override
  String get name => 'export';

  @override
  String get description => 'Export persisted switch-port discoveries to CSV, JSON, or text.';

  @override
  Future<int> run() async {
    final res = argResults!;
    final format = res.option('format')!;
    final outPath = res.option('out')?.trim();
    final limit = _parsePositiveInt(res.option('limit')!, 'limit');

    final db = SwitchDatabaseService();
    await db.init();
    try {
      final records = db.getDiscoveries(limit: limit);
      final content = switch (format) {
        'csv' => ExportService.toCsv(records),
        'text' => ExportService.toTextReport(records),
        _ => ExportService.toJson(records),
      };

      if (outPath != null && outPath.isNotEmpty) {
        final file = File(outPath);
        if (!file.parent.existsSync()) {
          file.parent.createSync(recursive: true);
        }
        await file.writeAsString(content);
        return emitSuccess({
          'format': format,
          'count': records.length,
          'outputFile': file.path,
          'bytesWritten': content.length,
        });
      }

      return emitSuccess(
        {
          'format': format,
          'count': records.length,
          'content': content,
        },
        tableRenderer: (_) => content,
      );
    } finally {
      db.close();
    }
  }
}

// =============================================================================
// adapters
// =============================================================================

class _AdaptersCommand extends SuiteCliCommand {
  _AdaptersCommand({
    Future<List<NetworkAdapterInfo>> Function()? adapterProvider,
  }) : _adapterProvider =
           adapterProvider ?? NetworkAdapterService.getAvailableAdapters;

  final Future<List<NetworkAdapterInfo>> Function() _adapterProvider;

  @override
  String get name => 'adapters';

  @override
  String get description =>
      'List available local wired Ethernet and Wi-Fi network adapters.';

  @override
  Future<int> run() async {
    final adapters = await _adapterProvider();
    final rows = adapters
        .map(
          (a) => {
            'name': a.name,
            'displayName': a.displayName ?? a.name,
            'ipv4': a.ipAddress,
            'kind': a.kind.name,
            'isWifi': a.isWifi,
            'isUp': a.isUp,
            'isAll': a.isAllInterfaces,
          },
        )
        .toList(growable: false);

    return emitSuccess(
      {
        'count': rows.length,
        'adapters': rows,
      },
      tableRenderer: (_) {
        final buf = StringBuffer();
        buf.writeln(
          '${'NAME'.padRight(24)} ${'KIND'.padRight(8)} ${'IPV4'.padRight(16)} STATE',
        );
        buf.writeln('-' * 60);
        for (final row in rows) {
          buf.writeln(
            '${(row['name'] as String).padRight(24)} ${(row['kind'] as String).padRight(8)} ${((row['ipv4'] as String?) ?? '-').padRight(16)} ${(row['isUp'] as bool) ? 'UP' : 'DOWN'}',
          );
        }
        return buf.toString().trimRight();
      },
    );
  }
}

// =============================================================================
// gui status | results | shutdown
// =============================================================================

class _GuiCommand extends SuiteCliCommand {
  _GuiCommand() {
    addSubcommand(
      _GuiActionSubcommand('status', 'Query GET /status on running GUI instance.'),
    );
    addSubcommand(
      _GuiActionSubcommand('results', 'Query GET /results on running GUI instance.'),
    );
    addSubcommand(
      _GuiActionSubcommand('shutdown', 'Send POST /shutdown to running GUI instance.'),
    );
  }

  @override
  String get name => 'gui';

  @override
  String get description =>
      'Inspect or shut down a running Socket Scout GUI instance (port 44108).';
}

class _GuiActionSubcommand extends SuiteCliCommand {
  _GuiActionSubcommand(this.name, this.description);

  @override
  final String name;

  @override
  final String description;

  @override
  String get executionMode => 'connect';

  @override
  Future<int> run() async {
    final client = SuiteControlClient.resolve(
      appIdOrAlias: 'socket-scout',
      hostOverride: suiteRunner.controlHost,
      portOverride: suiteRunner.controlPortOption,
      tokenOverride: suiteRunner.controlToken,
      timeout: suiteRunner.timeoutDuration ?? const Duration(seconds: 5),
    );

    final SuiteCliEnvelope response;
    switch (name) {
      case 'status':
        response = await client.getStatus();
      case 'results':
        response = await client.getResults();
      case 'shutdown':
        response = await client.shutdown();
      default:
        return emitFailure(
          exitCode: SuiteExitCode.usageError,
          code: 'UNKNOWN_SUBCOMMAND',
          message: 'Unknown gui subcommand: $name',
        );
    }

    if (!response.ok) {
      return emitFailure(
        exitCode: SuiteExitCode.runtimeError,
        code: response.error?.code ?? 'CONTROL_ERROR',
        message: response.error?.message ?? 'Control server returned error.',
        data: response.data,
      );
    }

    return emitSuccess(response.data);
  }
}

String _renderFramesTable(List<SwitchPortDiscovery> frames) {
  if (frames.isEmpty) {
    return 'No LLDP/CDP switch-port frames found.';
  }
  final buf = StringBuffer();
  buf.writeln(
    '${'PROTO'.padRight(6)} ${'SWITCH'.padRight(26)} ${'PORT'.padRight(22)} ${'VLAN'.padRight(6)} MGMT IP',
  );
  buf.writeln('-' * 78);
  for (final d in frames) {
    buf.writeln(
      '${d.protocol.label.padRight(6)} ${d.switchHostname.padRight(26)} ${d.portId.padRight(22)} ${(d.vlanId?.toString() ?? '-').padRight(6)} ${d.managementIp ?? '-'}',
    );
  }
  return buf.toString().trimRight();
}
