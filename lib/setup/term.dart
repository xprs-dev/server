/*
 * The installer's terminal: the banner, sections, aligned fields, step marks
 * and questions, in colour on a terminal that takes it and plain otherwise
 * (NO_COLOR, TERM=dumb, a pipe). Box and mark characters fall back to ASCII
 * when the locale is not UTF-8.
 *
 * Questions are asked on the controlling terminal, never on stdin: the
 * installer may run as `curl ... | sudo sh`, where stdin is the script.
 *
 * [SetupTerm] is the interface the wizard talks to; [ScriptedTerm] answers
 * from a list and keeps what was said, for tests.
 */
import 'dart:convert';
import 'dart:io';

abstract class SetupTerm {
  /// Whether questions can be asked at all.
  bool get interactive;

  void banner(String version);
  void section(String title);
  void line([String text = '']);
  void field(String label, String value);
  void note(String text);
  void ok(String text);
  void warn(String text);
  void step(String text);

  /// Asks [prompt]; null when there is no terminal to ask on.
  String? ask(String prompt, {String? hint, bool secret = false});

  /// Yes or no, [yes] when the answer is empty.
  bool confirm(String prompt, {bool yes = true}) {
    while (true) {
      final a = ask(prompt, hint: yes ? 'Y/n' : 'y/N');
      if (a == null) return yes;
      final v = a.trim().toLowerCase();
      if (v.isEmpty) return yes;
      if (v == 'y' || v == 'yes') return true;
      if (v == 'n' || v == 'no') return false;
      note('Type y or n.');
    }
  }

  /// A framed block of label: value lines (the review, the summary).
  void card(String title, List<(String, String)> rows);
}

/// What the terminal can show.
class _Style {
  _Style({required this.color, required this.unicode});
  final bool color;
  final bool unicode;

  String c(String code, String s) => color ? '\x1B[${code}m$s\x1B[0m' : s;
  String bold(String s) => c('1', s);
  String dim(String s) => c('2', s);
  String accent(String s) => c('38;5;45', s);
  String green(String s) => c('38;5;114', s);
  String yellow(String s) => c('38;5;221', s);

  String get rule => unicode ? '─' : '-';
  String get okMark => unicode ? '✔' : '+';
  String get warnMark => unicode ? '!' : '!';
  String get stepMark => unicode ? '›' : '>';
  String get dot => unicode ? '•' : '*';
  String get tl => unicode ? '╭' : '+';
  String get tr => unicode ? '╮' : '+';
  String get bl => unicode ? '╰' : '+';
  String get br => unicode ? '╯' : '+';
  String get v => unicode ? '│' : '|';
}

/// The real terminal: /dev/tty for questions, stdout for everything else.
class TtyTerm extends SetupTerm {
  TtyTerm({bool? interactive})
    : _interactive = interactive ?? Tty.available,
      _s = _Style(color: _colorWanted(), unicode: _utf8Locale());

  final bool _interactive;
  final _Style _s;

  static bool _colorWanted() {
    final env = Platform.environment;
    if (env.containsKey('NO_COLOR')) return false;
    if ((env['TERM'] ?? '') == 'dumb') return false;
    return stdout.hasTerminal || Tty.available;
  }

  static bool _utf8Locale() {
    final env = Platform.environment;
    final l = env['LC_ALL'] ?? env['LC_CTYPE'] ?? env['LANG'] ?? '';
    // Most terminals today are UTF-8 even with LANG unset (a bare sudo).
    if (l.isEmpty) return true;
    return l.toUpperCase().contains('UTF-8') ||
        l.toUpperCase().contains('UTF8');
  }

  @override
  bool get interactive => _interactive;

  static const _art = [
    r'     _  __ ____  ____  _____',
    r'    | |/ // __ \/ __ \/ ___/',
    r'    |   // /_/ / /_/ /\__ \ ',
    r'   /   |/ ____/ _, _/___/ / ',
    r'  /_/|_/_/   /_/ |_|/____/  ',
  ];

  // A cyan-to-blue fall down the letters.
  static const _shades = [
    '38;5;51',
    '38;5;45',
    '38;5;39',
    '38;5;33',
    '38;5;27',
  ];

  @override
  void banner(String version) {
    stdout.writeln();
    for (var i = 0; i < _art.length; i++) {
      stdout.writeln(_s.c('1;${_shades[i]}', _art[i]));
    }
    stdout.writeln();
    stdout.writeln(
      '   ${_s.bold('XPRS server')} ${_s.dim(version)}  '
      '${_s.dim('Reticulum node ${_s.dot} archiver ${_s.dot} web chat ${_s.dot} world maps')}',
    );
  }

  @override
  void section(String title) {
    stdout.writeln();
    final bar = _s.rule * (56 - title.length).clamp(4, 56);
    stdout.writeln('${_s.accent(_s.bold(title))} ${_s.dim(bar)}');
  }

  @override
  void line([String text = '']) =>
      stdout.writeln(text.isEmpty ? '' : '  $text');

  @override
  void field(String label, String value) =>
      stdout.writeln('  ${_s.dim(label.padRight(14))} $value');

  @override
  void note(String text) => stdout.writeln('  ${_s.dim(text)}');

  @override
  void ok(String text) => stdout.writeln('  ${_s.green(_s.okMark)} $text');

  @override
  void warn(String text) =>
      stdout.writeln('  ${_s.yellow(_s.warnMark)} ${_s.yellow(text)}');

  @override
  void step(String text) =>
      stdout.writeln('  ${_s.dim(_s.stepMark)} ${_s.dim(text)}');

  @override
  String? ask(String prompt, {String? hint, bool secret = false}) {
    if (!_interactive) return null;
    final h = hint == null ? '' : ' ${_s.dim('[$hint]')}';
    return Tty.ask('  ${_s.accent('?')} ${_s.bold(prompt)}$h ', secret: secret);
  }

  @override
  void card(String title, List<(String, String)> rows) {
    final labelW = rows.isEmpty
        ? 0
        : rows.map((r) => r.$1.length).reduce((a, b) => a > b ? a : b);
    final width = [
      title.length + 2,
      for (final r in rows) labelW + 2 + r.$2.length + 1,
    ].reduce((a, b) => a > b ? a : b).clamp(30, 100);
    stdout.writeln();
    final top = _s.rule * (width - title.length - 1);
    stdout.writeln(
      _s.accent('  ${_s.tl}${_s.rule} ') +
          _s.bold(title) +
          _s.accent(' $top${_s.tr}'),
    );
    for (final r in rows) {
      final text = '${r.$1.padRight(labelW)}  ${r.$2}';
      final pad = (width + 1 - text.length).clamp(1, 200);
      stdout.writeln(
        '${_s.accent('  ${_s.v}')} ${_s.dim(r.$1.padRight(labelW))}  ${r.$2}${' ' * pad}${_s.accent(_s.v)}',
      );
    }
    stdout.writeln(_s.accent('  ${_s.bl}${_s.rule * (width + 2)}${_s.br}'));
  }
}

/// Answers from a script and keeps every line said: for tests.
class ScriptedTerm extends SetupTerm {
  ScriptedTerm(List<String> answers, {this.interactive = true})
    : _answers = List.of(answers);

  final List<String> _answers;
  final List<String> said = [];
  final List<String> asked = [];

  @override
  final bool interactive;

  String get output => said.join('\n');

  @override
  void banner(String version) => said.add('BANNER $version');
  @override
  void section(String title) => said.add('== $title');
  @override
  void line([String text = '']) => said.add(text);
  @override
  void field(String label, String value) => said.add('$label: $value');
  @override
  void note(String text) => said.add(text);
  @override
  void ok(String text) => said.add('OK $text');
  @override
  void warn(String text) => said.add('WARN $text');
  @override
  void step(String text) => said.add('> $text');
  @override
  void card(String title, List<(String, String)> rows) {
    said.add('[$title]');
    for (final r in rows) {
      said.add('${r.$1}: ${r.$2}');
    }
  }

  @override
  String? ask(String prompt, {String? hint, bool secret = false}) {
    if (!interactive) return null;
    asked.add(prompt);
    if (_answers.isEmpty) {
      throw StateError('no scripted answer for: $prompt');
    }
    return _answers.removeAt(0);
  }
}

/// The controlling terminal, for reading answers.
class Tty {
  static bool get available {
    if (stdin.hasTerminal) return true;
    if (!Platform.isLinux && !Platform.isMacOS) return false;
    try {
      File('/dev/tty').openSync(mode: FileMode.read).closeSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static String? ask(String prompt, {bool secret = false}) {
    final useStdin = stdin.hasTerminal;
    if (!useStdin && !available) return null;
    if (secret) _stty(['-echo']);
    try {
      _write(prompt);
      String? answer;
      if (useStdin) {
        try {
          answer = stdin.readLineSync();
        } on StdinException {
          return null;
        }
      } else {
        final f = File('/dev/tty').openSync(mode: FileMode.read);
        try {
          final bytes = <int>[];
          while (true) {
            final b = f.readByteSync();
            if (b == -1) return null;
            if (b == 10) break;
            if (b != 13) bytes.add(b);
          }
          answer = utf8.decode(bytes, allowMalformed: true);
        } finally {
          f.closeSync();
        }
      }
      return answer;
    } on FileSystemException {
      return null;
    } finally {
      if (secret) {
        _stty(['echo']);
        _write('\n');
      }
    }
  }

  static void _write(String text) {
    if (stdin.hasTerminal) {
      stdout.write(text);
      return;
    }
    try {
      final out = File('/dev/tty').openSync(mode: FileMode.writeOnly);
      try {
        out.writeFromSync(utf8.encode(text));
        out.flushSync();
      } finally {
        out.closeSync();
      }
    } on FileSystemException {
      stdout.write(text);
    }
  }

  static void _stty(List<String> args) {
    try {
      Process.runSync('stty', ['-F', '/dev/tty', ...args]);
    } catch (_) {
      // A terminal that cannot change echo is not a reason to fail setup.
    }
  }
}
