/// What the wapps in a terminal keep for a person between logins.

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xprs_server/wapps/person_kv.dart';

void main() {
  test('what a wapp keeps for a person opens only with their key', () {
    final dir = Directory.systemTemp.createTempSync('person_lock_');
    final kv = PersonKv.instance..path = '${dir.path}/kv.zx';
    addTearDown(() {
      kv.close();
      kv.path = null;
      dir.deleteSync(recursive: true);
    });
    final anna = PersonKv.lockOf(BigInt.from(1234567)), ben = PersonKv.lockOf(BigInt.from(7654321));
    final marks = {'marks': Uint8List.fromList('a1b2c3 trash\n'.codeUnits)};
    kv.keep('X1ANNA', 'emails', marks, lock: anna);
    expect(kv.load('X1ANNA', 'emails', lock: anna), marks);
    expect(kv.load('X1ANNA', 'emails', lock: ben), isEmpty);
    expect(kv.load('X1ANNA', 'emails'), isEmpty);
    // What was kept before it was locked is still read.
    kv.keep('X1BENN', 'games', marks);
    expect(kv.load('X1BENN', 'games', lock: ben), marks);
  });
}
