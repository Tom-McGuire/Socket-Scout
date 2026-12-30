import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:network_suite_shared/network_suite_shared_core.dart';
import 'package:socket_scout/cli/socket_scout_cli_runner.dart';
import 'package:socket_scout/data/services/generator/demo_l2_generator.dart';
import 'package:socket_scout/data/services/wifi/wifi_discovery_service.dart';
import 'package:socket_scout/domain/models/network_adapter_info.dart';

Uint8List _buildPcapWithFrames(List<Uint8List> frames) {
  final out = BytesBuilder();
  final gh = ByteData(24)
    ..setUint32(0, 0xA1B2C3D4, Endian.little)
    ..setUint16(4, 2, Endian.little)
    ..setUint16(6, 4, Endian.little)
    ..setInt32(8, 0, Endian.little)
    ..setUint32(12, 0, Endian.little)
    ..setUint32(16, 65535, Endian.little)
    ..setUint32(20, 1, Endian.little);
  out.add(gh.buffer.asUint8List());

  var sec = 1700000000;
  for (final frame in frames) {
    final ph = ByteData(16)
      ..setUint32(0, sec++, Endian.little)
      ..setUint32(4, 0, Endian.little)
      ..setUint32(8, frame.length, Endian.little)
      ..setUint32(12, frame.length, Endian.little);
    out.add(ph.buffer.asUint8List());
    out.add(frame);
  }
  return out.toBytes();
}

class _FakeCaptureLocator extends CaptureBinaryLocator {
  _FakeCaptureLocator({this.binary, this.permission});

  final CaptureBinaryInfo? binary;
  final CapturePermissionResult? permission;

  @override
  Future<CaptureBinaryInfo?> findPreferredCaptureBinary({
    List<CaptureTool>? preferenceOrder,
    Map<CaptureTool, String>? customPaths,
    bool fetchVersion = false,
  }) async => binary;

  @override
  Future<CapturePermissionResult> checkCapturePermissions(
    CaptureTool tool, {
    String? binaryPath,
    String? customPath,
  }) async =>
      permission ??
      CapturePermissionResult(
        tool: tool,
        state: CapturePermissionState.granted,
        summary: 'ok',
        binaryPath: binaryPath,
      );
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('socket_scout_cli_test_');
    SuitePaths.setDataDirOverride(tempDir.path);
  });

  tearDown(() {
    SharedDeviceDatabase.instance.close();
    SuitePaths.resetOverrides();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<({int code, Map<String, dynamic> json, String rawOut, String rawErr})>
      runCli(
    List<String> args, {
    CaptureBinaryLocator? captureLocator,
    WifiDiscoveryService? wifiService,
    Future<List<NetworkAdapterInfo>> Function()? adapterProvider,
  }) async {
    final outBuf = StringBuffer();
    final errBuf = StringBuffer();
    final runner = SocketScoutCliRunner(
      outSink: outBuf,
      errSink: errBuf,
      hasTerminal: false,
      captureLocator: captureLocator,
      wifiService: wifiService,
      adapterProvider: adapterProvider,
    );
    final code = await runner.run(['--json', '--data-dir', tempDir.path, ...args]);
    final rawOut = outBuf.toString().trim();
    final decoded = rawOut.isNotEmpty
        ? jsonDecode(rawOut) as Map<String, dynamic>
        : <String, dynamic>{};
    return (
      code: code,
      json: decoded,
      rawOut: rawOut,
      rawErr: errBuf.toString(),
    );
  }

  group('SocketScoutCliRunner', () {
    test('version and capabilities report socket-scout on port 44108', () async {
      final ver = await runCli(['version']);
      expect(ver.code, SuiteExitCode.ok);
      expect(ver.json['ok'], isTrue);
      expect(ver.json['appId'], 'socket-scout');

      final caps = await runCli(['capabilities']);
      expect(caps.code, SuiteExitCode.ok);
      expect(caps.json['ok'], isTrue);
      final data = caps.json['data'] as Map<String, dynamic>;
      expect(data['defaultControlPort'], 44108);
      expect(data['defaultControlPort'], SuiteControlPorts.socketScout);
    });

    test('import-pcap dissects LLDP & CDP frames into structured frames[] and persists to history', () async {
      final pcapFile = File('${tempDir.path}/sample.pcap');
      pcapFile.writeAsBytesSync(
        _buildPcapWithFrames([
          DemoL2Generator.ciscoCatalyst9200Lldp(),
          DemoL2Generator.ciscoCatalyst9200Cdp(),
        ]),
      );

      final res = await runCli(['import-pcap', '--file', pcapFile.path]);
      expect(res.code, SuiteExitCode.ok);
      expect(res.json['ok'], isTrue);

      final data = res.json['data'] as Map<String, dynamic>;
      expect(data['frameCount'], 2);
      final frames = (data['frames'] as List).cast<Map<String, dynamic>>();
      expect(frames.length, 2);

      for (final frame in frames) {
        expect(frame.containsKey('protocol'), isTrue);
        expect(frame.containsKey('switchName'), isTrue);
        expect(frame.containsKey('portId'), isTrue);
        expect(frame.containsKey('vlan'), isTrue);
        expect(frame.containsKey('poeWatts'), isTrue);
        expect(frame.containsKey('speedMbps'), isTrue);
      }
      expect(frames.map((f) => f['protocol']).toSet(), {'LLDP', 'CDP'});

      // Verify history list returns persisted frames
      final hist = await runCli(['history', 'list', '--limit', '10']);
      expect(hist.code, SuiteExitCode.ok);
      final histData = hist.json['data'] as Map<String, dynamic>;
      expect(histData['totalCount'], 2);
      expect((histData['frames'] as List).length, 2);

      // Verify history export writes CSV file
      final csvPath = '${tempDir.path}/out.csv';
      final exp = await runCli([
        'history',
        'export',
        '--format',
        'csv',
        '--out',
        csvPath,
      ]);
      expect(exp.code, SuiteExitCode.ok);
      expect(File(csvPath).existsSync(), isTrue);
      expect(File(csvPath).readAsStringSync(), contains('Switch Hostname'));
    });

    test('listen returns exit code 5 when capture binary is missing', () async {
      final res = await runCli(
        ['listen', '--interface', 'eth0', '--duration', '1'],
        captureLocator: _FakeCaptureLocator(binary: null),
      );
      expect(res.code, SuiteExitCode.missingDependency);
      expect(res.code, 5);
      expect(res.json['ok'], isFalse);
      expect((res.json['error'] as Map)['code'], 'CAPTURE_BINARY_MISSING');
    });

    test('listen returns exit code 4 when capture permissions are denied', () async {
      const fakeBin = CaptureBinaryInfo(
        tool: CaptureTool.dumpcap,
        path: '/usr/bin/dumpcap',
      );
      final res = await runCli(
        ['listen', '--interface', 'eth0', '--duration', '1'],
        captureLocator: _FakeCaptureLocator(
          binary: fakeBin,
          permission: const CapturePermissionResult(
            tool: CaptureTool.dumpcap,
            state: CapturePermissionState.denied,
            summary: 'Missing CAP_NET_RAW',
            binaryPath: '/usr/bin/dumpcap',
            remediationCommand:
                "sudo setcap cap_net_raw,cap_net_admin=eip '/usr/bin/dumpcap'",
          ),
        ),
      );
      expect(res.code, SuiteExitCode.permissionDenied);
      expect(res.code, 4);
      expect(res.json['ok'], isFalse);
      expect((res.json['error'] as Map)['code'], 'CAPTURE_PERMISSION_DENIED');
    });

    test('wifi-scan returns structured AP & nearby data', () async {
      final wifiSvc = WifiDiscoveryService(
        platformOverride: 'linux',
        processRunner: (exe, args) async {
          if (exe == 'iw' && args.contains('link')) {
            return ProcessResult(
              0,
              0,
              'Connected to 00:18:0a:44:55:66 (on wlan0)\n\tSSID: CORP-5G\n\tfreq: 5180\n\tsignal: -54 dBm\n',
              '',
            );
          }
          return ProcessResult(0, 1, '', '');
        },
      );
      addTearDown(wifiSvc.dispose);

      final res = await runCli(
        ['wifi-scan', '--interface', 'wlan0'],
        wifiService: wifiSvc,
      );
      expect(res.code, SuiteExitCode.ok);
      final data = res.json['data'] as Map<String, dynamic>;
      expect(data['connected'], isTrue);
      expect((data['associatedAp'] as Map)['ssid'], 'CORP-5G');
      expect((data['associatedAp'] as Map)['bssid'], '00:18:0A:44:55:66');
    });

    test('adapters lists wired and Wi-Fi adapters', () async {
      final res = await runCli(
        ['adapters'],
        adapterProvider: () async => const [
          NetworkAdapterInfo(name: 'eth0', ipAddress: '10.0.0.5', kind: AdapterKind.wired),
          NetworkAdapterInfo(name: 'wlan0', ipAddress: null, isUp: false, kind: AdapterKind.wifi),
        ],
      );
      expect(res.code, SuiteExitCode.ok);
      final data = res.json['data'] as Map<String, dynamic>;
      expect(data['count'], 2);
      final adapters = (data['adapters'] as List).cast<Map<String, dynamic>>();
      expect(adapters[0]['kind'], 'wired');
      expect(adapters[1]['kind'], 'wifi');
      expect(adapters[1]['isWifi'], isTrue);
    });
  });
}
