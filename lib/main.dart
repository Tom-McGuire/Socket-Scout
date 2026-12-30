import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';
import 'package:network_suite_shared/network_suite_shared.dart';
import 'package:provider/provider.dart';
import 'cli/socket_scout_cli_runner.dart';
import 'data/repositories/switch_discovery_repository.dart';
import 'data/services/capture/capture_service.dart';
import 'data/services/database/switch_database_service.dart';
import 'domain/models/launch_adapter_config.dart';
import 'ui/features/scout/view_models/socket_scout_view_model.dart';
import 'ui/features/scout/views/socket_scout_screen.dart';
import 'ui/theme/app_theme.dart';

String? _readArgValue(List<String> args, String flag) {
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == flag && i + 1 < args.length) {
      return args[i + 1].trim();
    }
    if (arg.startsWith('$flag=')) {
      return arg.substring(flag.length + 1).trim();
    }
  }
  return null;
}

Future<void> main([List<String> args = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();

  final dataDir = _readArgValue(args, '--data-dir');
  if (dataDir != null && dataDir.isNotEmpty) {
    SuitePaths.setDataDirOverride(dataDir);
  }

  final launchAdapterConfig = LaunchAdapterConfig.fromArgs(args);
  final controlPortStr = _readArgValue(args, '--control-port');
  final controlPort =
      controlPortStr != null ? int.tryParse(controlPortStr) : null;
  final controlHost = _readArgValue(args, '--control-host') ?? '127.0.0.1';
  final controlToken =
      _readArgValue(args, '--control-token') ??
      Platform.environment['SCOUT_CONTROL_TOKEN'];

  try {
    if (!SharedDeviceDatabase.instance.isInitialized) {
      await SharedDeviceDatabase.instance.init();
    }
    final mode = await SharedDeviceDatabase.instance.getThemeMode();
    AppTheme.applyThemeMode(mode);
  } catch (e) {
    debugPrint('SharedDeviceDatabase init warning: $e');
  }

  runApp(
    SocketScoutApp(
      launchAdapterConfig: launchAdapterConfig,
      controlPort: controlPort,
      controlHost: controlHost,
      controlToken: controlToken,
    ),
  );
}

class SocketScoutApp extends StatefulWidget {
  const SocketScoutApp({
    super.key,
    this.launchAdapterConfig,
    this.viewModel,
    this.database,
    this.controlPort,
    this.controlHost = '127.0.0.1',
    this.controlToken,
  });

  final LaunchAdapterConfig? launchAdapterConfig;
  final SocketScoutViewModel? viewModel;
  final SharedDeviceDatabase? database;
  final int? controlPort;
  final String controlHost;
  final String? controlToken;

  @override
  State<SocketScoutApp> createState() => _SocketScoutAppState();
}

class _SocketScoutAppState extends State<SocketScoutApp>
    with WidgetsBindingObserver {
  late ThemeMode _themeMode;
  late final SocketScoutViewModel _viewModel;
  late final bool _ownsViewModel;
  StreamSubscription<void>? _dbSubscription;
  Timer? _pollTimer;
  SuiteControlServer? _controlServer;

  SharedDeviceDatabase get _db =>
      widget.database ?? SharedDeviceDatabase.instance;

  ThemeMode get _currentThemeMode =>
      AppTheme.isDark ? ThemeMode.dark : ThemeMode.light;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsViewModel = widget.viewModel == null;
    if (widget.viewModel != null) {
      _viewModel = widget.viewModel!;
    } else {
      final dbService = SwitchDatabaseService();
      final captureService = CaptureService();
      final repository = SwitchDiscoveryRepository(
        dbService: dbService,
        captureService: captureService,
        sharedDb: _db,
      );
      _viewModel = SocketScoutViewModel(
        repository: repository,
        initialAdapterConfig: widget.launchAdapterConfig,
      );
    }

    _themeMode = _currentThemeMode;
    _syncTheme();
    _dbSubscription = _db.onDatabaseChanged.listen((_) => _syncTheme());
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      _pollTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _syncTheme(),
      );
      unawaited(_startControlServer());
    }
  }

  Future<void> _startControlServer() async {
    final server = SuiteControlServer(
      appId: 'socket-scout',
      version: socketScoutVersion,
      port: widget.controlPort ?? SuiteControlPorts.socketScout,
      host: widget.controlHost,
      mode: 'gui',
      authToken: widget.controlToken,
      runtimeRegistry: SuiteRuntimeRegistry(),
      onStatus: () => {
        'listening': _viewModel.isListening,
        'mode': _viewModel.isWifiMode ? 'wifi' : 'wired',
        'activeAdapter': _viewModel.selectedAdapter?.name,
        'activeAdapterIp': _viewModel.selectedAdapter?.ipAddress,
        'framesReceived': _viewModel.framesReceived,
        'totalDiscoveriesCount': _viewModel.totalDiscoveriesCount,
        'totalWifiDiscoveriesCount': _viewModel.totalWifiDiscoveriesCount,
        'lastError': _viewModel.lastError,
      },
      onCapabilities: () => {
        'appId': 'socket-scout',
        'appName': 'Socket Scout',
        'version': socketScoutVersion,
        'mode': 'gui',
        'defaultControlPort': SuiteControlPorts.socketScout,
        'actions': const ['start', 'stop', 'import-pcap', 'clear'],
      },
      onResults: () {
        final frames = _viewModel.discoveries
            .take(200)
            .map(switchDiscoveryToCliJson)
            .toList(growable: false);
        final wifi = _viewModel.wifiDiscoveries
            .take(100)
            .map(wifiDiscoveryToCliJson)
            .toList(growable: false);
        return {
          'totalCount': _viewModel.totalDiscoveriesCount,
          'frames': frames,
          'wifiCount': _viewModel.totalWifiDiscoveriesCount,
          'wifiDiscoveries': wifi,
        };
      },
      onAction: (actionName, params) async {
        switch (actionName) {
          case 'start':
            await _viewModel.startListening();
            return {
              'listening': _viewModel.isListening,
              'activeAdapter': _viewModel.selectedAdapter?.name,
            };
          case 'stop':
            await _viewModel.stopListening();
            return {'listening': false};
          case 'import-pcap':
            final path = (params['file'] as String?)?.trim() ?? '';
            if (path.isEmpty) {
              throw ArgumentError('Missing required "file" parameter.');
            }
            final count = await _viewModel.importPcapFile(File(path));
            return {'file': path, 'importedCount': count};
          case 'clear':
            _viewModel.clearAll();
            return {'cleared': true};
          default:
            throw ArgumentError('Unknown action: $actionName');
        }
      },
      onShutdown: () async {
        await _teardownRuntime();
        exit(0);
      },
    );

    try {
      await server.start();
      _controlServer = server;
    } catch (e) {
      debugPrint('SuiteControlServer startup warning: $e');
    }
  }

  Future<void> _teardownRuntime() async {
    try {
      await _controlServer?.stop();
      _controlServer = null;
    } catch (_) {}
    try {
      await _viewModel.stopListening();
    } catch (_) {}
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await _teardownRuntime();
    return AppExitResponse.exit;
  }

  Future<void> _syncTheme() async {
    try {
      final modeStr = await _db.getThemeMode();
      AppTheme.applyThemeMode(modeStr);
      final nextMode = _currentThemeMode;
      if (mounted && _themeMode != nextMode) {
        setState(() {
          _themeMode = nextMode;
        });
      }
    } catch (_) {
      // Ignore if shared database is unavailable during startup or tests.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dbSubscription?.cancel();
    _pollTimer?.cancel();
    unawaited(_controlServer?.stop());
    if (_ownsViewModel) {
      _viewModel.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = MaterialApp(
      title: 'Socket Scout - Switch Port Identifier',
      debugShowCheckedModeBanner: false,
      themeMode: _themeMode,
      theme: AppTheme.lightTheme(),
      darkTheme: AppTheme.darkTheme(),
      home: KeyedSubtree(
        key: ValueKey(_themeMode),
        child: const SocketScoutScreen(),
      ),
    );

    return ChangeNotifierProvider<SocketScoutViewModel>.value(
      value: _viewModel,
      child: app,
    );
  }
}
