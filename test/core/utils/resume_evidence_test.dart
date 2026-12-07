import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grablytic/core/utils/resume_evidence.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('resume-evidence-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('finds a .part file in a subfolder', () async {
    final nested = Directory('${root.path}/Show/Season 1')
      ..createSync(recursive: true);
    File('${nested.path}/episode.mp4.part').writeAsStringSync('x');

    expect(await hasPartialDlFiles([root.path]), isTrue);
  });

  test('standalone .aria2 without .part is not resumable evidence', () async {
    File('${root.path}/movie.mp4.aria2').writeAsStringSync('x');
    expect(await hasPartialDlFiles([root.path]), isFalse);
  });

  test('aria2 download with companion .part and .part.aria2 is evidence', () async {
    File('${root.path}/movie.mp4.part').writeAsStringSync('x');
    File('${root.path}/movie.mp4.part.aria2').writeAsStringSync('x');
    expect(await hasPartialDlFiles([root.path]), isTrue);
  });

  test('per-fragment worker temp files do not count as standalone evidence', () async {
    File('${root.path}/clip.mp4.part-Frag3.part').writeAsStringSync('x');
    expect(await hasPartialDlFiles([root.path]), isFalse);
  });

  test('a finished download is not evidence', () async {
    File('${root.path}/movie.mp4').writeAsStringSync('x');
    File('${root.path}/notes.txt').writeAsStringSync('x');
    expect(await hasPartialDlFiles([root.path]), isFalse);
  });

  test('checks every root even when the first root hits maxEntries', () async {
    final second = await Directory.systemTemp.createTemp('resume-second-');
    addTearDown(() async {
      if (await second.exists()) await second.delete(recursive: true);
    });
    for (var i = 0; i < 8; i++) {
      File('${root.path}/done_$i.mp4').writeAsStringSync('x');
    }
    File('${second.path}/late.mp4.part').writeAsStringSync('x');

    expect(await hasPartialDlFiles([root.path, second.path], maxEntries: 5), isTrue);
  });

  test('a missing or unreadable root is not an error', () async {
    expect(
      await hasPartialDlFiles(['${root.path}/does-not-exist', '']),
      isFalse,
    );
  });

  test('stops at the depth bound (depth 4 matches scan_resume_candidates)', () async {
    var dir = root;
    for (var i = 0; i < 4; i++) {
      dir = Directory('${dir.path}/d$i')..createSync();
    }
    File('${dir.path}/depth4.mp4.part').writeAsStringSync('x');

    expect(await hasPartialDlFiles([root.path], maxDepth: 2), isFalse);
    expect(await hasPartialDlFiles([root.path]), isTrue);

    final tooDeep = Directory('${dir.path}/d4')..createSync();
    File('${tooDeep.path}/depth5.mp4.part').writeAsStringSync('x');
    await File('${dir.path}/depth4.mp4.part').delete();
    expect(await hasPartialDlFiles([root.path]), isFalse);
  });

  test('does not walk symlinked directories', () async {
    final target = await Directory.systemTemp.createTemp('resume-link-');
    addTearDown(() async {
      if (await target.exists()) await target.delete(recursive: true);
    });
    File('${target.path}/x.mp4.part').writeAsStringSync('x');
    Link('${root.path}/link').createSync(target.path);

    expect(await hasPartialDlFiles([root.path]), isFalse);
  });
}
