// The module process alone, for the tests (test/support/module_host.dart); the
// server is its own (`xprs-server module-host`).
import 'package:xprs_server/wapps/module_child.dart';

Future<void> main() => moduleChildMain();
