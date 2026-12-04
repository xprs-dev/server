/// Paths under the server's own HOME.
///
/// The core keeps its tree under `$HOME/.local/share/xprs`; the server puts
/// the settings file and the names keeper there too.
library;

/// The station's settings file under its HOME (the administrator's settings
/// among them; FileKeyValueStore).
String settingsPathFor(String home) =>
    '$home/.local/share/xprs/server_settings.json';

/// The names keeper's files under its HOME: the record store and the
/// operator's release requests (`names-release`, bin only, never the network).
String namesDirFor(String home) => '$home/.local/share/xprs/names';
