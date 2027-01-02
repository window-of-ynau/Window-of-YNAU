// t161：校方域名硬守卫（**功能必需，不是调试设施**）。
//
// 校方域名（ssoo/one/jwxt/jwgl/cas.ynau.edu.cn）有动态 JS 防护（瑞数一类）：
// 412 响应体是 `document.createElement("section"); $_ts=window['$_ts'] …` 这类挑战脚本，
// 必须真实执行 JS 才能拿到响应。因此**禁止**从 Dart HTTP / 云端 / CLI 直连校方接口；
// 校方数据只在 WebView 内用 `fetch` 取。
//
// 这条守卫在 t161 清理调试设施时被保留下来：它是**功能**（禁止直连校方接口），不是诊断工具。

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 校方域名（含子域判定用）。
const Set<String> kCampusHosts = <String>{
  'ssoo.ynau.edu.cn',
  'ssoo.ynu.edu.cn',
  'one.ynau.edu.cn',
  'jwxt.ynau.edu.cn',
  'jwgl.ynau.edu.cn',
  'cas.ynau.edu.cn',
  'software.ynau.edu.cn',
  'ynau.edu.cn',
  'ynu.edu.cn',
};

/// 校内局域网白名单源（如图书馆内网）：必须同时精确匹配 scheme、host 与端口。
const Set<(String, String, int)> kCampusLanOrigins = <(String, String, int)>{
  ('http', '10.8.225.101', 8013),
};

/// 通用校方域名匹配（精确相等或严格子域匹配，防 `evil-ynau.edu.cn` / `ynau.edu.cn.evil.com` 绕过）。
bool matchesAllowedHost(String host, Set<String> allowedSuffixes) {
  final String normalized = host.trim().toLowerCase();
  if (normalized.isEmpty) {
    return false;
  }
  for (final String suffix in allowedSuffixes) {
    final String clean = suffix.trim().toLowerCase();
    if (clean.isEmpty) {
      continue;
    }
    if (normalized == clean || normalized.endsWith('.$clean')) {
      return true;
    }
  }
  return false;
}

/// 是否属于校方域名（含子域）。
bool isCampusHost(String host) => matchesAllowedHost(host, kCampusHosts);

/// 校内局域网白名单源匹配（严格比对 scheme、host 与 port）。
bool matchesAllowedLanOrigin(
  Uri uri,
  Set<(String, String, int)> allowedOrigins,
) {
  final String scheme = uri.scheme.trim().toLowerCase();
  final String host = uri.host.trim().toLowerCase();
  if (host.isEmpty) {
    return false;
  }
  final int port = uri.port;
  for (final (String allowedScheme, String allowedHost, int allowedPort)
      in allowedOrigins) {
    if (scheme == allowedScheme.trim().toLowerCase() &&
        host == allowedHost.trim().toLowerCase() &&
        port == allowedPort) {
      return true;
    }
  }
  return false;
}

/// 校务内嵌浏览器导航 / Bridge 调用的 URI 白名单判定。
///
/// 仅允许 `http` / `https` 协议且 host 命中校方域名白名单，或精确命中
/// [allowedLanOrigins]（如校园内网图书馆服务）；
/// 拦截外部域名以及 `javascript:` / `file:` / `data:` / `intent:` 等非 HTTP(S) 协议。
bool isAllowedCampusUri(
  Uri? uri, {
  Set<String> allowedHosts = kCampusHosts,
  Set<(String, String, int)> allowedLanOrigins = kCampusLanOrigins,
}) {
  if (uri == null) {
    return false;
  }
  final String scheme = uri.scheme.toLowerCase();
  if (scheme != 'https' && scheme != 'http') {
    return false;
  }
  if (!uri.hasAuthority || uri.host.trim().isEmpty) {
    return false;
  }
  if (matchesAllowedHost(uri.host, allowedHosts)) {
    return true;
  }
  return matchesAllowedLanOrigin(uri, allowedLanOrigins);
}

/// 生成供 `UserScript.allowedOriginRules` 使用的校方源规则（禁止使用 `*` 通配符）。
Set<String> campusAllowedOriginRules({Set<String> baseDomains = const <String>{'ynau.edu.cn', 'ynu.edu.cn'}}) {
  final Set<String> rules = <String>{};
  for (final String domain in baseDomains) {
    final String clean = domain.trim().toLowerCase();
    if (clean.isEmpty) {
      continue;
    }
    rules.add('https://$clean');
    rules.add('https://*.$clean');
    rules.add('http://$clean');
    rules.add('http://*.$clean');
  }
  return Set<String>.unmodifiable(rules);
}

/// `InAppWebView.shouldOverrideUrlLoading` 的纯 Dart 决策函数（便于离线单测）。
NavigationActionPolicy evaluateCampusNavigation(
  Uri? uri, {
  Set<String> allowedHosts = kCampusHosts,
  Set<(String, String, int)> allowedLanOrigins = kCampusLanOrigins,
}) {
  return isAllowedCampusUri(
    uri,
    allowedHosts: allowedHosts,
    allowedLanOrigins: allowedLanOrigins,
  )
      ? NavigationActionPolicy.ALLOW
      : NavigationActionPolicy.CANCEL;
}
