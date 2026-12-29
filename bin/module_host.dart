// The module process alone, for the tests (test/support/module_host.dart); the
// server is its own (`xprs-server module-host`).
import 'package:wapp_host/wapp_host.dart';

Future<void> main() => moduleChildMain();
