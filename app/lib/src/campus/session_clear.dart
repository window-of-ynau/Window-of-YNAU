// security M3：清除校务会话（WebView2 用户数据），**不碰**课表/记忆数据库。
//
// 为什么要单独一层：设置页只负责交互；真正的删除要有「路径护栏」和可被单测替换的
// Cookie 清理回调，避免误删 `<数据根>` 本身或数据库文件。

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../core/app_paths.dart';
import '../l10n/strings.dart';
import 'webview_fetcher.dart';

class CampusSessionClearResult {
  const CampusSessionClearResult({
    required this.ok,
    this.removedEntries = 0,
    this.cookiesCleared = false,
    this.pending = false,
    this.error,
  });

  final bool ok;
  final int removedEntries;
  final bool cookiesCleared;

  /// Windows 下 WebView2 正在占用目录锁时，已写入启动清理标记 `.clear-webview-pending`，
  /// 将在下次应用启动时完成删除。
  final bool pending;
  final String? error;
}

class CampusSessionClearService {
  const CampusSessionClearService({
    this.webViewDataDir,
    this.databasePath,
    this.dataDir,
    this.clearCookies,
    this.beforeDelete,
    this.deleteDir,
    this.isAndroidOverride,
  });

  static const String pendingMarkerFileName = '.clear-webview-pending';

  /// 测试可注入固定目录；生产走 [AppPaths.webViewDataDir]。
  final String? webViewDataDir;
  final String? databasePath;
  final String? dataDir;

  /// 测试可注入（验证"插件 clear 被调用"）；生产用 flutter_inappwebview 的 CookieManager。
  final Future<bool> Function()? clearCookies;

  /// 删除目录前的钩子（默认关闭活跃 WebView 并等待 300ms 释放文件锁）。
  final Future<void> Function()? beforeDelete;

  /// 测试可注入（模拟 Windows errno 5/32 文件锁）。
  final Future<void> Function(Directory dir)? deleteDir;

  /// 测试可注入模拟 Android 平台路径护栏分支。
  final bool? isAndroidOverride;

  /// 启动待清理标记文件路径：`<数据根>/.clear-webview-pending`。
  static String pendingMarkerPath({String? dataDir}) {
    final String root = dataDir ?? AppPaths.dataDir;
    return <String>[root, pendingMarkerFileName].join(Platform.pathSeparator);
  }

  /// 判断异常是否属于 Windows 文件锁 / 拒绝访问（errno 5 / errno 32 / sharing violation）。
  static bool isLockedError(Object error) {
    if (error is FileSystemException) {
      final int? code = error.osError?.errorCode;
      if (code == 5 || code == 32) {
        return true;
      }
    }
    final String lower = error.toString().toLowerCase();
    return lower.contains('access is denied') ||
        lower.contains('being used by another process') ||
        lower.contains('sharing violation') ||
        lower.contains('errno = 5') ||
        lower.contains('errno = 32');
  }

  static bool _isSafeWebViewDir({
    required String dataDir,
    required String dbPath,
    required String webviewDir,
  }) {
    final String sep = Platform.pathSeparator;
    final bool insideDataRoot =
        webviewDir.startsWith('$dataDir$sep') && webviewDir != dataDir;
    final bool dbInsideWebview =
        dbPath == webviewDir || dbPath.startsWith('$webviewDir$sep');
    return insideDataRoot && !dbInsideWebview;
  }

  /// 应用启动时调用：若存在 `.clear-webview-pending` 标记，在 WebView2 启动前补删目录。
  static Future<bool> clearPendingOnStartup({
    String? dataDir,
    String? webViewDataDir,
    String? databasePath,
    Future<void> Function(Directory dir)? deleteDir,
  }) async {
    final String root = dataDir ?? AppPaths.dataDir;
    final String dbPath = databasePath ?? AppPaths.databasePath;
    final File marker = File(pendingMarkerPath(dataDir: root));
    if (!marker.existsSync()) {
      return false;
    }

    String target = webViewDataDir ?? AppPaths.webViewDataDir;
    try {
      final String recorded = marker.readAsStringSync().trim();
      if (recorded.isNotEmpty) {
        target = recorded;
      }
    } on Object {
      // 读取失败则回退到默认 webViewDataDir
    }

    // 纵深防御：即使标记文件被篡改，也绝不删除数据根或数据库文件。
    if (!_isSafeWebViewDir(dataDir: root, dbPath: dbPath, webviewDir: target)) {
      debugPrint('[campus_session] 忽略不安全的待清理标记路径');
      try {
        await marker.delete();
      } on Object catch (err) {
        debugPrint('[campus_session] 删除无效标记失败: ${err.runtimeType}');
      }
      return false;
    }

    try {
      final Directory dir = Directory(target);
      if (dir.existsSync()) {
        if (deleteDir != null) {
          await deleteDir(dir);
        } else {
          await dir.delete(recursive: true);
        }
      }
      if (marker.existsSync()) {
        await marker.delete();
      }
      return true;
    } on Object catch (err) {
      debugPrint('[campus_session] 启动清理 WebView 目录失败: ${err.runtimeType}');
      return false;
    }
  }

  Future<CampusSessionClearResult> clear() async {
    final String root = dataDir ?? AppPaths.dataDir;
    final String dbPath = databasePath ?? AppPaths.databasePath;
    final String webviewDir = webViewDataDir ?? AppPaths.webViewDataDir;
    final String sep = Platform.pathSeparator;
    final bool isAndroid = isAndroidOverride ?? Platform.isAndroid;

    // 绝对护栏（全平台生效）：绝不能把数据根本身或含数据库的路径当会话目录。
    final bool targetsRootOrDb = webviewDir == root ||
        dbPath == webviewDir ||
        dbPath.startsWith('$webviewDir$sep');
    final bool safeSubdir = _isSafeWebViewDir(
      dataDir: root,
      dbPath: dbPath,
      webviewDir: webviewDir,
    );

    if (targetsRootOrDb || (!isAndroid && !safeSubdir)) {
      return const CampusSessionClearResult(
        ok: false,
        error: SettingsS.clearSessionBadPath,
      );
    }

    int removed = 0;
    bool pending = false;
    final Directory dir = Directory(webviewDir);

    if (safeSubdir && dir.existsSync()) {
      try {
        await (beforeDelete ??
            WebViewSchoolFetcher.closeActiveWebViewsForSessionClear)();
      } on Object catch (err) {
        debugPrint('[campus_session] beforeDelete 异常: ${err.runtimeType}');
      }

      try {
        if (dir.existsSync()) {
          removed = dir.listSync(recursive: false).length;
          if (deleteDir != null) {
            await deleteDir!(dir);
          } else {
            await dir.delete(recursive: true);
          }
        }
      } on Object catch (error) {
        if (isLockedError(error)) {
          pending = true;
          try {
            final File marker = File(pendingMarkerPath(dataDir: root));
            if (!marker.parent.existsSync()) {
              marker.parent.createSync(recursive: true);
            }
            marker.writeAsStringSync(webviewDir, flush: true);
          } on Object catch (markerErr) {
            debugPrint('[campus_session] 写入待清理标记失败: ${markerErr.runtimeType}');
          }
        } else {
          return CampusSessionClearResult(
            ok: false,
            removedEntries: removed,
            error: '$error',
          );
        }
      }
    }

    // 移动端 Cookie 由系统 WebView 管理（即使 webview2 目录不存在/路径不同也照常清理）；
    // Windows 即使目录被锁延迟到下次启动，也同步尝试清一次插件 Cookie。
    bool cookies = false;
    try {
      cookies = await (clearCookies ?? _clearCookiesViaPlugin)();
    } on Object {
      cookies = false;
    }

    return CampusSessionClearResult(
      ok: true,
      removedEntries: removed,
      cookiesCleared: cookies,
      pending: pending,
    );
  }

  static Future<bool> _clearCookiesViaPlugin() async {
    await CookieManager.instance().deleteAllCookies();
    return true;
  }
}
