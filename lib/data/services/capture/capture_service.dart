import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:network_suite_shared/network_suite_shared_core.dart';
import '../../../domain/models/switch_port_discovery.dart';
import '../parser/cdp_dissector.dart';
import '../parser/lldp_dissector.dart';

enum CaptureStatus {
  idle,
  starting,
  listening,
  stopped,
  error,
}

class CaptureService {
  CaptureService({this.onLog}) {
    _pcapParser = StreamingPcapParser(onDesync: _handleParserDesync);
  }

  final void Function(String message)? onLog;
  void _log(String message) => onLog?.call(message);

  Process? _process;
  bool _intentionalStop = false;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  late final StreamingPcapParser _pcapParser;

  bool get isStreamDesynced => _pcapParser.isDesynced;
  String? get lastDesyncReason => _pcapParser.lastDesyncReason;

  final _discoveryController = StreamController<SwitchPortDiscovery>.broadcast();
  Stream<SwitchPortDiscovery> get onDiscovery => _discoveryController.stream;

  final _statusController = StreamController<CaptureStatus>.broadcast();
  Stream<CaptureStatus> get onStatusChanged => _statusController.stream;

  CaptureStatus _status = CaptureStatus.idle;
  CaptureStatus get status => _status;

  String? _lastError;
  String? get lastError => _lastError;

  String _generatedCommandLine = '';
  String get generatedCommandLine => _generatedCommandLine;

  int _framesReceived = 0;
  int get framesReceived => _framesReceived;

  /// Locates capture executable (tcpdump, dumpcap, tshark).
  static Future<String?> findCaptureBinary({
    CaptureBinaryLocator? locator,
  }) async {
    final resolvedLocator = locator ?? CaptureBinaryLocator();
    final info = await resolvedLocator.findPreferredCaptureBinary();
    return info?.path;
  }

  /// Builds the BPF filter and execution arguments.
  static String get bpfFilter =>
      'ether proto 0x88cc or (ether[12:2] <= 1500 and ether[20:2] == 0x2000)';

  /// Starts listening for Layer 2 multicast frames on the specified interface.
  Future<bool> startCapture({
    required String interfaceName,
  }) async {
    if (_process != null) {
      await stopCapture();
      await Future.delayed(const Duration(milliseconds: 100));
    }

    _intentionalStop = false;
    _setStatus(CaptureStatus.starting);
    _lastError = null;
    _framesReceived = 0;
    _pcapParser.reset();

    final binary = await findCaptureBinary();
    if (binary == null) {
      _lastError =
          'No packet capture binary (tcpdump, dumpcap, or tshark) found on system.';
      _setStatus(CaptureStatus.error);
      return false;
    }

    final isTcpdump = binary.toLowerCase().contains('tcpdump');
    final isTshark = binary.toLowerCase().contains('tshark');

    final args = <String>[];
    if (isTcpdump) {
      args.addAll([
        '-i', interfaceName,
        '-U', // Packet-buffered stdout
        '-s', '0', // Capture full packet
        '-w', '-', // Output raw PCAP stream to stdout
        bpfFilter,
      ]);
    } else if (isTshark) {
      args.addAll([
        '-i', interfaceName,
        '-l', // Flush stdout after each packet
        '-F', 'pcap',
        '-w', '-',
        '-f', bpfFilter,
      ]);
    } else {
      // dumpcap
      args.addAll([
        '-i', interfaceName,
        '-P', // Save file in PCAP format
        '-w', '-',
        '-f', bpfFilter,
      ]);
    }

    _generatedCommandLine = '$binary ${args.join(' ')}';
    _log('Executing capture: $_generatedCommandLine');

    try {
      final spawnedProcess = await Process.start(binary, args);
      _process = spawnedProcess;
      _setStatus(CaptureStatus.listening);

      _stdoutSub = spawnedProcess.stdout.listen(
        (chunk) => _handleDataChunk(chunk, interfaceName),
        onError: (e) {
          if (!_intentionalStop && _process == spawnedProcess) {
            _log('Capture stdout error: $e');
            _lastError = 'Capture read error: $e';
            _setStatus(CaptureStatus.error);
          }
        },
        onDone: () {
          _log('Capture stdout closed.');
          if (!_intentionalStop &&
              _process == spawnedProcess &&
              _status == CaptureStatus.listening) {
            _setStatus(CaptureStatus.stopped);
          }
        },
      );

      _stderrSub = spawnedProcess.stderr.listen((errBytes) {
        if (_intentionalStop || _process != spawnedProcess) return;
        final errText = String.fromCharCodes(errBytes);
        _log('Capture stderr: $errText');
        if (errText.contains('permission') ||
            errText.contains('Operation not permitted') ||
            errText.contains('You don\'t have permission')) {
          _lastError =
              'Capture Permission Denied. Run with elevated privileges or execute:\n'
              "sudo setcap cap_net_raw,cap_net_admin=eip '$binary'";
          _setStatus(CaptureStatus.error);
        } else if (errText.contains('No such device') ||
            errText.contains('That device is not up')) {
          _lastError = errText.trim();
          _setStatus(CaptureStatus.error);
        }
      });

      spawnedProcess.exitCode.then((code) {
        _log('Capture process exited with code $code');
        if (_process == spawnedProcess && !_intentionalStop) {
          if (_status == CaptureStatus.listening) {
            // Signal codes: -15 (SIGTERM), -2 (SIGINT), -9 (SIGKILL), 143, 130, -1
            final isKilledBySignal = code == -15 ||
                code == -2 ||
                code == -9 ||
                code == -1 ||
                code == 143 ||
                code == 130;
            if (code != 0 && !isKilledBySignal && _lastError == null) {
              _lastError = 'Capture process exited unexpectedly with code $code';
              _setStatus(CaptureStatus.error);
            } else {
              _setStatus(CaptureStatus.stopped);
            }
          }
        }
      });

      return true;
    } catch (e) {
      _lastError = 'Failed to spawn capture process: $e';
      _setStatus(CaptureStatus.error);
      return false;
    }
  }

  void _handleParserDesync(String reason, int streamByteOffset) {
    _log(
      'CaptureService: PCAP stream desync at byte $streamByteOffset: $reason',
    );
    _lastError =
        'Capture stream desynchronized at byte $streamByteOffset ($reason). '
        'Capture stopped — click Start Listening to restart.';
    _intentionalStop = true;
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        proc.kill(ProcessSignal.sigterm);
      } catch (_) {}
    }
    unawaited(_stdoutSub?.cancel());
    _stdoutSub = null;
    unawaited(_stderrSub?.cancel());
    _stderrSub = null;
    _setStatus(CaptureStatus.error);
  }

  void _handleDataChunk(List<int> chunk, String interfaceName) {
    try {
      final packets = _pcapParser.appendChunk(chunk);
      for (final pkt in packets) {
        _framesReceived++;
        final discovery = dissectRawFrame(
          pkt.data,
          timestamp: pkt.timestamp,
          interfaceName: interfaceName,
        );
        if (discovery != null) {
          _discoveryController.add(discovery);
        }
      }
    } catch (e) {
      _log('Error parsing streaming pcap chunk: $e');
    }
  }

  void handleChunkForTest(List<int> chunk, {String interfaceName = 'eth0'}) {
    _handleDataChunk(chunk, interfaceName);
  }

  /// Dissects an arbitrary raw frame (used for live capture, file import, or demo data).
  static SwitchPortDiscovery? dissectRawFrame(
    Uint8List rawBytes, {
    DateTime? timestamp,
    String interfaceName = 'eth0',
  }) {
    if (LldpDissector.isLldpFrame(rawBytes)) {
      return LldpDissector.dissect(
        packet: rawBytes,
        timestamp: timestamp,
        interfaceName: interfaceName,
      );
    } else if (CdpDissector.isCdpFrame(rawBytes)) {
      return CdpDissector.dissect(
        packet: rawBytes,
        timestamp: timestamp,
        interfaceName: interfaceName,
      );
    }
    return null;
  }

  Future<void> stopCapture() async {
    _intentionalStop = true;
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        proc.kill(ProcessSignal.sigterm);
      } catch (_) {}
    }
    await _stdoutSub?.cancel();
    _stdoutSub = null;
    await _stderrSub?.cancel();
    _stderrSub = null;
    _setStatus(CaptureStatus.stopped);
  }

  void protectedSetStatus(CaptureStatus s) => _setStatus(s);

  void emitDiscoveryForTest(SwitchPortDiscovery discovery) {
    _discoveryController.add(discovery);
  }

  void _setStatus(CaptureStatus s) {
    _status = s;
    if (!_statusController.isClosed) {
      _statusController.add(s);
    }
  }

  void dispose() {
    stopCapture();
    _discoveryController.close();
    _statusController.close();
  }
}
