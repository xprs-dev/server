// `xprs-server collection ...`: write and read a collection (a sealed .zx,
// docs/plan-collections.md) on the machine that holds the disks, signed as
// the station. Every command is a call into the core's XprsCollectionBook.
import 'dart:io';

import 'package:xprs_core/src/services/collections/collection.dart';
import 'package:reticulum/reticulum.dart' show NostrCrypto;
import 'package:xprs_core/src/services/collections/collection_book_io.dart';
import 'package:xprs_core/src/services/collections/collection_served_io.dart' show collectionCallsignOf, collectionKeyFileOf;

const collectionUsage = '''
xprs-server collection <command> <file.zx> ...

  create  <file.zx> <name>              a new collection, the station its admin
  add     <file.zx> <file-or-dir> [at]  add or replace (a directory: everything in it)
  rm      <file.zx> <path>...           remove files or folders
  mv      <file.zx> <from> <to>         move a file or folder
  meta    <file.zx> <path> <title> [description] [tag,tag...]
  maintainers <file.zx> +npub... -npub...  add or remove maintainers (admin only)
  list    <file.zx> [prefix]            files, with version and size
  changes <file.zx> <since-version> [prefix]
  seals   <file.zx>                     each version: sealed, by whom
  id      <file.zx>                     the collection's id (for keep_collections)''';

/// Runs one collection command; returns the exit code. [signKey] gives the
/// station's key (nsec) for commands that write.
Future<int> runCollection(List<String> args, String? Function() signKey) async {
  if (args.isEmpty || args.first == 'help' || args.length < 2) {
    stdout.writeln(collectionUsage);
    return args.isEmpty || args.first == 'help' ? 0 : 2;
  }
  final cmd = args[0], zx = args[1], rest = args.sublist(2);
  // The collection's own key (its X6, plan-collections §2b.1), kept beside
  // the archive; a collection made before that is signed by the station.
  String key() {
    final kf = File(collectionKeyFileOf(zx));
    if (kf.existsSync()) return kf.readAsStringSync().trim();
    final k = signKey();
    if (k == null || k.isEmpty) {
      throw StateError('no station identity in this data directory');
    }
    return k;
  }

  try {
    switch (cmd) {
      case 'create':
        if (rest.isEmpty) return _bad('create <file.zx> <name>');
        // A key of its own: the collection is an X6 (XPRS.md §10.11), not
        // the station; it can be handed on without the station's key.
        final kp = NostrCrypto.generateKeyPair();
        final kf = File(collectionKeyFileOf(zx));
        if (kf.existsSync()) return _bad('$zx already has a key: ${kf.path}');
        kf.writeAsStringSync(kp.nsec);
        await Process.run('chmod', ['600', kf.path]);
        final b = await XprsCollectionBook.create(zx, name: rest.join(' '), signKey: kp.nsec);
        stdout.writeln('created $zx: ${collectionCallsignOf(kp.publicKeyHex)} '
            '(its key in ${kf.path}; keep it private)');
        await b.close();
        return 0;
      case 'add':
        if (rest.isEmpty) return _bad('add <file.zx> <file-or-dir> [at]');
        final from = rest[0];
        final at = rest.length > 1 ? rest[1].replaceAll(RegExp(r'/+$'), '') : '';
        final files = <(String, String)>[];
        if (await FileSystemEntity.isDirectory(from)) {
          final base = Directory(from).absolute.path;
          await for (final e in Directory(base).list(recursive: true, followLinks: false)) {
            if (e is! File) continue;
            final rel = e.path.substring(base.length + 1);
            files.add((e.path, at.isEmpty ? rel : '$at/$rel'));
          }
        } else {
          final name = from.split(Platform.pathSeparator).last;
          files.add((from, at.isEmpty ? name : (rest[1].endsWith('/') ? '$at/$name' : at)));
        }
        if (files.isEmpty) return _bad('nothing to add in $from');
        final b = await XprsCollectionBook.open(zx);
        await b.add(files, signKey: key());
        stdout.writeln('added ${files.length} file(s): version ${b.generation}');
        await b.close();
        return 0;
      case 'rm':
        if (rest.isEmpty) return _bad('rm <file.zx> <path>...');
        final b = await XprsCollectionBook.open(zx);
        await b.remove(rest, signKey: key());
        stdout.writeln('removed: version ${b.generation}');
        await b.close();
        return 0;
      case 'mv':
        if (rest.length != 2) return _bad('mv <file.zx> <from> <to>');
        final b = await XprsCollectionBook.open(zx);
        await b.rename(rest[0], rest[1], signKey: key());
        stdout.writeln('moved: version ${b.generation}');
        await b.close();
        return 0;
      case 'meta':
        if (rest.length < 2) return _bad('meta <file.zx> <path> <title> [description] [tags]');
        final b = await XprsCollectionBook.open(zx);
        await b.setMeta(
            rest[0],
            CollectionMeta(
              title: rest[1],
              description: rest.length > 2 ? rest[2] : null,
              tags: rest.length > 3
                  ? [for (final t in rest[3].split(',')) if (t.trim().isNotEmpty) t.trim()]
                  : const [],
            ),
            signKey: key());
        stdout.writeln('described ${rest[0]}: version ${b.generation}');
        await b.close();
        return 0;
      case 'maintainers':
        final add = [for (final a in rest) if (a.startsWith('+')) a.substring(1)];
        final del = [for (final a in rest) if (a.startsWith('-')) a.substring(1)];
        if (add.isEmpty && del.isEmpty) return _bad('maintainers <file.zx> +npub -npub');
        final b = await XprsCollectionBook.open(zx);
        await b.setMaintainers(adminKey: key(), add: add, remove: del);
        stdout.writeln('maintainers changed: version ${b.generation}');
        await b.close();
        return 0;
      case 'list':
        final b = await XprsCollectionBook.open(zx);
        for (final e in await b.entries(prefix: rest.isEmpty ? '' : rest[0])) {
          stdout.writeln('${e.sinceGeneration.toString().padLeft(5)} '
              '${e.size.toString().padLeft(12)}  ${e.path}'
              '${e.title == null ? '' : '  "${e.title}"'}');
        }
        stdout.writeln('version ${b.generation}');
        await b.close();
        return 0;
      case 'changes':
        final since = rest.isEmpty ? null : int.tryParse(rest[0]);
        if (since == null) return _bad('changes <file.zx> <since-version> [prefix]');
        final b = await XprsCollectionBook.open(zx);
        for (final c in await b.changesSince(since, prefix: rest.length > 1 ? rest[1] : '')) {
          stdout.writeln('${c.generation.toString().padLeft(5)} ${c.kind.name.padRight(8)} ${c.path}');
        }
        await b.close();
        return 0;
      case 'id':
        final b = await XprsCollectionBook.open(zx);
        stdout.writeln(await b.id() ?? '(no seals: no id)');
        await b.close();
        return 0;
      case 'seals':
        final b = await XprsCollectionBook.open(zx);
        for (final s in await b.seals()) {
          stdout.writeln('${s.generation.toString().padLeft(5)} ${s.state.name}'
              '${s.role == null ? '' : ' by the ${s.role}'}'
              '${s.problem == null ? '' : ': ${s.problem}'}');
        }
        await b.close();
        return 0;
    }
    return _bad("unknown collection command '$cmd'");
  } catch (e) {
    stderr.writeln('collection $cmd: $e');
    return 1;
  }
}

int _bad(String what) {
  stderr.writeln('usage: xprs-server collection $what (collection help)');
  return 2;
}
