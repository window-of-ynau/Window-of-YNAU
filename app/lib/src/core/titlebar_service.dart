// 标题栏跟随主题（v2 纯 Dart：通过 MethodChannel `yunong/titlebar` 调 Windows DWM）。
//
// 契约：
// - 通道名：`yunong/titlebar`
// - 方法：`setDark`，参数：`{'dark': bool}`
// - 返回：`''` 表示成功；`'NOT_FOUND'` 表示窗口句柄尚未就绪（重试一次）；`'UNSUPPORTED'` 表示非 Windows 或无原生实现。
//
// 失败策略：标题栏只是装饰，任何异常（含 MissingPluginException / PlatformException）均安全吞掉并返回 `'UNSUPPORTED'`，
// 绝不影响启动或其他功能。

import 'package:flutter/services.dart';

import '../theme/theme_controller.dart';

/// 抽象：测试可注入，生产默认 [MethodChannelTitleBarBackend]。
abstract class TitleBarBackend {
  /// 返回状态码（`''` 表示成功）；实现不得抛异常。
  Future<String> setDark(bool dark);
}

/// 纯 Dart + Flutter MethodChannel 实现（Windows runner 在 `flutter_window.cpp` 处理 `setDark`）。
class MethodChannelTitleBarBackend implements TitleBarBackend {
  MethodChannelTitleBarBackend({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'yunong/titlebar';

  final MethodChannel _channel;

  @override
  Future<String> setDark(bool dark) async {
    try {
      final Object? result = await _channel.invokeMethod<Object?>(
        'setDark',
        <String, Object?>{'dark': dark},
      );
      if (result == null || result == true || result == '') {
        return '';
      }
      if (result is String) {
        return result;
      }
      if (result is Map<Object?, Object?>) {
        if (result['ok'] == true) {
          return '';
        }
        final Object? code = result['code'];
        if (code is String) {
          return code;
        }
      }
      return '';
    } on MissingPluginException {
      return 'UNSUPPORTED';
    } on PlatformException catch (err) {
      return err.code.isEmpty ? 'UNSUPPORTED' : err.code;
    } on Object {
      return 'UNSUPPORTED';
    }
  }
}

/// 主题 → 标题栏明暗：只有深蓝玻璃是深色。
bool titleBarDarkFor(AppThemeId id) => id == AppThemeId.deepGlass;

/// 把主题同步到原生标题栏；`NOT_FOUND`（窗口未建）重试一次。
Future<void> syncTitleBar(
  TitleBarBackend backend,
  AppThemeId id, {
  Future<void> Function(Duration)? sleep,
}) async {
  final bool dark = titleBarDarkFor(id);
  final String code = await backend.setDark(dark);
  if (code == 'NOT_FOUND') {
    await (sleep ?? Future<void>.delayed)(const Duration(milliseconds: 400));
    await backend.setDark(dark);
  }
}
