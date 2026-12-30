import 'dart:io';

import 'package:socket_scout/cli/socket_scout_cli_runner.dart';

Future<void> main(List<String> args) async {
  final runner = SocketScoutCliRunner();
  runner.installSignalHandlers();
  try {
    exitCode = await runner.run(args);
  } finally {
    await runner.disposeSignalHandlers();
  }
}
