import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:network_suite_shared/network_suite_shared.dart';
import 'package:provider/provider.dart';
import 'package:socket_scout/data/repositories/switch_discovery_repository.dart';
import 'package:socket_scout/data/services/database/switch_database_service.dart';
import 'package:socket_scout/data/services/generator/demo_l2_generator.dart';
import 'package:socket_scout/data/services/parser/lldp_dissector.dart';
import 'package:socket_scout/data/services/suite/ip_switcher_handoff_service.dart';
import 'package:socket_scout/domain/models/launch_adapter_config.dart';
import 'package:socket_scout/domain/models/network_adapter_info.dart';
import 'package:socket_scout/ui/features/scout/view_models/socket_scout_view_model.dart';
import 'package:socket_scout/ui/features/scout/views/socket_scout_screen.dart';
import 'package:socket_scout/ui/theme/app_theme.dart';

Uint8List _buildMinimalPcap(Uint8List ethFrame) {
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

  final ph = ByteData(16)
    ..setUint32(0, 1700000000, Endian.little)
    ..setUint32(4, 0, Endian.little)
    ..setUint32(8, ethFrame.length, Endian.little)
    ..setUint32(12, ethFrame.length, Endian.little);
  out.add(ph.buffer.asUint8List());
  out.add(ethFrame);
  return out.toBytes();
}

Uint8List _buildLldpFrameWithMacPhy({
  required int pmdCaps,
  required int mauType,
}) {
  final frame = BytesBuilder();
  // Ethernet header: LLDP multicast dest + src MAC + EtherType 0x88CC
  frame.add([0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E]);
  frame.add([0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33]);
  frame.add([0x88, 0xCC]);

  void addTlv(int type, List<int> value) {
    final hdr = ((type & 0x7F) << 9) | (value.length & 0x01FF);
    frame.add([(hdr >> 8) & 0xFF, hdr & 0xFF]);
    frame.add(value);
  }

  // Chassis ID (MAC)
  addTlv(1, [4, 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33]);
  // Port ID
  addTlv(2, [5, ...'Gi1/0/5'.codeUnits]);
  // TTL
  addTlv(3, [0, 120]);
  // System Name
  addTlv(5, 'SW-TEST-01'.codeUnits);
  // IEEE 802.3 MAC/PHY Config (OUI 00:12:0F, subtype 1, 5-byte payload)
  addTlv(127, [
    0x00, 0x12, 0x0F, 0x01,
    0x03, // AutoNeg supported + enabled
    (pmdCaps >> 8) & 0xFF, pmdCaps & 0xFF,
    (mauType >> 8) & 0xFF, mauType & 0xFF,
  ]);
  // End of LLDPDU
  addTlv(0, []);
  return frame.toBytes();
}

void main() {
  group('Issue #6: CLI --open-pcap support', () {
    test('parses --open-pcap in space and equals forms', () {
      final a = LaunchAdapterConfig.fromArgs(['--open-pcap', '/tmp/cap.pcap']);
      expect(a.hasOpenPcap, isTrue);
      expect(a.openPcapPath, '/tmp/cap.pcap');

      final b = LaunchAdapterConfig.fromArgs(['--open-pcap=/tmp/cap.pcapng']);
      expect(b.hasOpenPcap, isTrue);
      expect(b.openPcapPath, '/tmp/cap.pcapng');
    });

    test('auto-imports PCAP file on SocketScoutViewModel startup', () async {
      SharedDeviceDatabase.instance.close();
      await SharedDeviceDatabase.instance.init(dbPath: ':memory:');
      addTearDown(() => SharedDeviceDatabase.instance.close());

      final tmpDir = Directory.systemTemp.createTempSync('socket_scout_pcap_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final pcapFile = File('${tmpDir.path}/sample.pcap');
      pcapFile.writeAsBytesSync(
        _buildMinimalPcap(DemoL2Generator.ciscoCatalyst9200Lldp()),
      );

      final db = SwitchDatabaseService()..initInMemory();
      final repo = SwitchDiscoveryRepository(
        dbService: db,
        sharedDb: SharedDeviceDatabase.instance,
      );
      final vm = SocketScoutViewModel(
        repository: repo,
        initialAdapters: const [
          NetworkAdapterInfo(name: 'eth0', kind: AdapterKind.wired),
        ],
        initialAdapterConfig: LaunchAdapterConfig(openPcapPath: pcapFile.path),
      );
      addTearDown(vm.dispose);

      await vm.initFuture;
      expect(vm.totalDiscoveriesCount, 1);
      expect(vm.lastError, isNull);
      expect(vm.selectedDiscovery, isNotNull);
    });
  });

  group('Issue #5: Link Speed & Duplex Mismatch Warning', () {
    test('decodes IEEE 802.3 Advertised Capabilities & Operational MAU Type', () {
      // 100BASE-TX Half-Duplex (MAU 15) on Gigabit-advertised port
      final degradedFrame = _buildLldpFrameWithMacPhy(
        pmdCaps: 0x5001, // 10BASE-T FD, 100BASE-TX FD, 1000BASE-T FD
        mauType: 15, // 100BASE-TX Half-Duplex
      );
      final degraded = LldpDissector.dissect(packet: degradedFrame);
      expect(degraded, isNotNull);
      expect(degraded!.linkSpeedMbps, 100);
      expect(degraded.isHalfDuplex, isTrue);
      expect(degraded.operationalMauType, '100BASE-TX Half-Duplex');
      expect(degraded.advertisedCapabilities, contains('1000BASE-T FD'));
      expect(degraded.hasLinkDegradationWarning, isTrue);
      expect(degraded.linkWarningLabel, contains('100BASE-TX Half-Duplex'));

      // 1000BASE-T Full-Duplex (MAU 30) -> no warning
      final healthyFrame = _buildLldpFrameWithMacPhy(
        pmdCaps: 0x5001,
        mauType: 30,
      );
      final healthy = LldpDissector.dissect(packet: healthyFrame);
      expect(healthy, isNotNull);
      expect(healthy!.linkSpeedMbps, 1000);
      expect(healthy.isHalfDuplex, isFalse);
      expect(healthy.hasLinkDegradationWarning, isFalse);
    });
  });

  group('Issue #4: IP-Switcher Subnet Handoff Service', () {
    test('validates IPv4, derives /24 CIDR, and builds CLI arguments', () {
      expect(IpSwitcherHandoffService.isValidIpv4('10.10.20.4'), isTrue);
      expect(IpSwitcherHandoffService.isValidIpv4('fe80::1'), isFalse);
      expect(IpSwitcherHandoffService.isValidIpv4(null), isFalse);

      expect(
        IpSwitcherHandoffService.deriveSubnetCidr('192.168.100.254'),
        '192.168.100.0/24',
      );

      final args = IpSwitcherHandoffService.buildArguments(
        subnetCidr: '10.10.20.0/24',
        vlanId: 20,
        switchHostname: 'SW-CORE-01',
      );
      expect(args, [
        '--suggest-subnet',
        '10.10.20.0/24',
        '--vlan',
        '20',
        '--switch-name',
        'SW-CORE-01',
      ]);
    });
  });

  group('Issues #4, #5, #9: Widget UI Verification', () {
    setUp(() async {
      AppTheme.isDark = true;
      SharedDeviceDatabase.instance.close();
      await SharedDeviceDatabase.instance.init(dbPath: ':memory:');
    });

    tearDown(() {
      SharedDeviceDatabase.instance.close();
    });

    testWidgets(
      'renders Degraded Link badge, Configure NIC for Subnet button, Inspector MAU fields, and Top Bar Help icon',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() => tester.view.resetPhysicalSize());

        final db = SwitchDatabaseService()..initInMemory();
        final repo = SwitchDiscoveryRepository(
          dbService: db,
          sharedDb: SharedDeviceDatabase.instance,
        );
        final vm = SocketScoutViewModel(
          repository: repo,
          initialAdapters: const [
            NetworkAdapterInfo(
              name: 'eth0',
              ipAddress: '10.10.20.42',
              kind: AdapterKind.wired,
            ),
          ],
        );
        addTearDown(vm.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<SocketScoutViewModel>.value(
            value: vm,
            child: MaterialApp(
              theme: AppTheme.darkTheme(),
              home: const SocketScoutScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Issue #9: Top bar ? Help icon button & USER_MANUAL.pdf present
        expect(find.byTooltip('User Manual (PDF)'), findsOneWidget);
        expect(File('USER_MANUAL.pdf').existsSync(), isTrue);

        // Inject degraded link discovery
        vm.loadDemoData();
        final degraded = vm.discoveries.first.copyWith(
          managementIp: '10.10.20.4',
          vlanId: 20,
          linkSpeedMbps: 100,
          isHalfDuplex: true,
          advertisedCapabilities: '100BASE-TX FD, 1000BASE-T FD',
          operationalMauType: '100BASE-TX Half-Duplex',
        );
        vm.selectDiscovery(degraded);
        await tester.pumpAndSettle();

        // Issue #5: Amber warning badge + Detail Inspector fields
        expect(
          find.text('DEGRADED LINK: 100BASE-TX Half-Duplex'),
          findsOneWidget,
        );
        expect(find.text('ADVERTISED CAPABILITIES'), findsOneWidget);
        expect(find.text('OPERATIONAL MAU TYPE'), findsOneWidget);

        // Issue #4: Configure NIC for Subnet button next to Management IP
        expect(find.text('Configure NIC for Subnet'), findsOneWidget);
      },
    );
  });
}
