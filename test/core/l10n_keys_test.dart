import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Set<String> _keys(Map<String, Object?> json, [String prefix = '']) {
  return {
    for (final entry in json.entries)
      ...(entry.value is Map<String, Object?>
          ? _keys(entry.value! as Map<String, Object?>, '$prefix${entry.key}.')
          : {'$prefix${entry.key}'}),
  };
}

void main() {
  Map<String, Object?> load(String code) =>
      jsonDecode(File('assets/translations/$code.json').readAsStringSync()) as Map<String, Object?>;

  test('English and Arabic have exactly the same keys', () {
    expect(_keys(load('ar')), _keys(load('en')));
  });

  test('every translation key used in lib/ exists', () {
    final keys = _keys(load('en'));
    final used = <String>{};
    final pattern = RegExp(r"'([a-z_]+\.[a-z_.]+)'\.tr\(");
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      used.addAll(pattern.allMatches(file.readAsStringSync()).map((m) => m.group(1)!));
    }
    expect(used.difference(keys), isEmpty);
  });

  test('face check texts (face check §4.3) exist in English and Arabic', () {
    const keys = {
      'face.consent_title',
      'face.consent_body',
      'face.agree',
      'face.not_now',
      'face.ask_hr',
      'face.title',
      'face.step',
      'face.look_straight',
      'face.blink',
      'face.turn_one_side',
      'face.turn_other_side',
      'face.no_live_camera',
      'face.sending',
      'face.registered',
      'face.registered_body',
      'face.continue',
      'face.failed',
      'face.blink_hint',
      'face.no_blink_hint',
      'face.last_try',
      'result.row_face_review',
      'result.reason.face_mismatch',
    };
    expect(_keys(load('en')), containsAll(keys));
    expect(_keys(load('ar')), containsAll(keys));
  });
}
