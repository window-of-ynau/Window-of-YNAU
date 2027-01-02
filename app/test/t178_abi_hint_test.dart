// t178（v2 纯 Dart）：去 Rust 后不再存在原生库 ABI 兼容问题，CoreStatus.probe 恒定就绪。

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/core_status.dart';

void main() {
  tearDown(() => CoreStatus.debugLatest = null);

  group('v2 纯 Dart 引擎状态（零原生库 / 全 ABI 就绪）', () {
    test('CoreStatus.probe 恒定返回 pure-dart 2.0.0-dart 就绪态', () {
      final CoreStatus status = CoreStatus.probe();
      expect(status.ok, isTrue);
      expect(status.ready, isTrue);
      expect(status.engine, 'pure-dart');
      expect(status.version, '2.0.0-dart');
      expect(status.label, contains('已就绪'));
      expect(status.label, contains('pure-dart'));
      expect(CoreStatus.latest, same(status));
    });

    test('CoreStatus.testOnly 支持注入失败态供设置页诊断回归', () {
      const CoreStatus bad = CoreStatus.testOnly(
        ok: false,
        detail: '模拟初始化异常',
      );
      expect(bad.ok, isFalse);
      expect(bad.ready, isFalse);
      expect(bad.label, '端侧核心：模拟初始化异常');
    });
  });
}
