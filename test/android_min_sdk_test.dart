import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// API level an Android `.so` was built for, read from its
/// `.note.android.ident` ELF note (name "Android", type 1).
int _apiLevelOf(File so) {
  final bytes = so.readAsBytesSync();
  final data = ByteData.sublistView(bytes);
  // namesz = 8, descsz = 0x84, type = 1, then "Android\0".
  const header = [8, 0, 0, 0, 0x84, 0, 0, 0, 1, 0, 0, 0];
  final note = [...header, ...'Android'.codeUnits, 0];
  for (var i = 0; i + note.length + 4 <= bytes.length; i += 4) {
    var matches = true;
    for (var j = 0; j < note.length && matches; j++) {
      matches = bytes[i + j] == note[j];
    }
    if (matches) return data.getUint32(i + note.length, Endian.little);
  }
  throw StateError('No Android ident note in ${so.path}');
}

void main() {
  final gradle = File('android/build.gradle').readAsStringSync();
  final minSdk = int.parse(
    RegExp(
      r'^\s*minSdk\s*=\s*(\d+)',
      multiLine: true,
    ).firstMatch(gradle)!.group(1)!,
  );

  // A library built for a newer API than minSdk installs fine and then
  // fails to load on the older devices.
  for (final abi in ['arm64-v8a', 'armeabi-v7a', 'x86_64']) {
    test('$abi library loads on minSdk $minSdk', () {
      final so = File('android/src/main/jniLibs/$abi/dbas_sqlite.so');
      expect(_apiLevelOf(so), lessThanOrEqualTo(minSdk));
    });
  }
}
