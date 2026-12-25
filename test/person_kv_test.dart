import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_server/wapps/person_kv.dart';

void main() {
  late Directory dir;
  final kv = PersonKv.instance;
  Uint8List b(String s) => Uint8List.fromList(s.codeUnits);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('person_kv');
    kv.path = '${dir.path}/kept/kv.zx';
  });
  tearDown(() {
    kv.close();
    dir.deleteSync(recursive: true);
  });

  test('kept per callsign and wapp, also after the store was closed', () {
    expect(kv.load('X1AAAA', 'games'), isEmpty);
    kv.keep('X1AAAA', 'games', {'save.cinder': b('scene=square\n')});
    kv.keep('X1BBBB', 'games', {'save.cinder': b('scene=start\n')});
    kv.keep('X1AAAA', 'other', {'k': b('v')});
    expect(String.fromCharCodes(kv.load('X1AAAA', 'games')['save.cinder']!), 'scene=square\n');
    expect(String.fromCharCodes(kv.load('X1BBBB', 'games')['save.cinder']!), 'scene=start\n');
    kv.close();
    expect(String.fromCharCodes(kv.load('X1AAAA', 'games')['save.cinder']!), 'scene=square\n');
    expect(kv.load('X1AAAA', 'other').keys, ['k']);
  });

  test('nothing left when the wapp deleted everything', () {
    kv.keep('X1AAAA', 'games', {'a': b('1')});
    kv.keep('X1AAAA', 'games', const {});
    expect(kv.load('X1AAAA', 'games'), isEmpty);
  });

  test('more than the limit is not kept, and what was kept stays', () {
    kv.keep('X1AAAA', 'games', {'a': b('small')});
    kv.keep('X1AAAA', 'games', {'a': Uint8List(PersonKv.most)});
    expect(String.fromCharCodes(kv.load('X1AAAA', 'games')['a']!), 'small');
  });

  test('what all visitors of a wapp share is one value for everybody', () {
    expect(kv.shared('games', 'all/cinder/news'), isNull);
    kv.keepShared('games', 'all/cinder/news', b('X1AAAA came'));
    kv.keep('X1AAAA', 'games', {'a': b('1')});
    expect(String.fromCharCodes(kv.shared('games', 'all/cinder/news')!), 'X1AAAA came');
    expect(kv.shared('other', 'all/cinder/news'), isNull);
    expect(kv.load('X1AAAA', 'games').keys, ['a']);
    kv.keepShared('games', 'all/cinder/news', Uint8List(PersonKv.mostShared + 1));
    expect(String.fromCharCodes(kv.shared('games', 'all/cinder/news')!), 'X1AAAA came');
    kv.keepShared('games', 'k' * (PersonKv.longestKey + 1), b('x'));
    expect(kv.shared('games', 'k' * (PersonKv.longestKey + 1)), isNull);
    kv.keepShared('games', 'all/cinder/news', Uint8List(0));
    expect(kv.shared('games', 'all/cinder/news'), isNull);
  });

  test('without a place nothing is kept and nothing fails', () {
    kv.close();
    kv.path = null;
    kv.keep('X1AAAA', 'games', {'a': b('1')});
    expect(kv.load('X1AAAA', 'games'), isEmpty);
  });
}
