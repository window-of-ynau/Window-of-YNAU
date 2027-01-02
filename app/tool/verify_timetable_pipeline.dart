// 端到端冒烟（v2 纯 Dart，无 FFI / 无 DLL）：解析 fixture → 落 SQLite → 查询。
//
// 用法（在 `app/` 下）：
//   dart run tool/verify_timetable_pipeline.dart

import 'dart:io';

import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/timetable_service.dart';

Future<void> main() async {
  final String sample =
      File('assets/fixtures/timetable_sample.html').readAsStringSync();
  final String revamp =
      File('assets/fixtures/timetable_revamp.html').readAsStringSync();
  final Directory dir = Directory.systemTemp.createTempSync('yunong-smoke-');
  final String dbPath = '${dir.path}${Platform.pathSeparator}timetable.db';

  try {
    final TimetableService service = TimetableService(dbPath: dbPath);

    stdout.writeln('[1] 导入正常课表：');
    final ImportOutcome imported = await service.importHtml(
      html: sample,
      term: '2026-2027-1',
    );
    stdout.writeln('    imported=${imported.imported}, warnings=${imported.warnings.length}');

    stdout.writeln('[2] 查询课表：');
    final List<StoredCourse> listed =
        await service.listCourses(term: '2026-2027-1');
    final String names = listed.map((StoredCourse c) => c.name).join(', ');
    stdout.writeln('    $names');

    stdout.writeln('[3] 导入改版页面（必须失败、不落库）：');
    bool revampRejected = false;
    try {
      await service.importHtml(html: revamp, term: '2026-2027-1');
    } on TimetableException catch (err) {
      revampRejected = true;
      stdout.writeln('    rejected (${err.code}): ${err.userHint}');
    }

    stdout.writeln('[4] 再次查询（旧数据必须还在）：');
    final List<StoredCourse> again =
        await service.listCourses(term: '2026-2027-1');
    final String againNames = again.map((StoredCourse c) => c.name).join(', ');
    final bool kept = againNames.contains('高等数学A');
    stdout.writeln('    旧数据保留：$kept');

    final bool ok = revampRejected &&
        names.contains('高等数学A') &&
        kept &&
        againNames.contains('大学英语');
    stdout.writeln(ok ? 'SMOKE OK' : 'SMOKE FAILED');
    exitCode = ok ? 0 : 1;
  } finally {
    PersonalDatabasePool.close(dbPath);
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  }
}
