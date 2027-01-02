// 校务入口内嵌浏览器页面（#126：教务门户 / 成绩查询 / 图书馆 / 正版软件）。
//
// ADR-11 隐私边界：
// - 复用 `WebViewSession.ensureEnvironment()`（Windows WebView2 持久化目录）与系统 CookieManager，
//   使校务 SSO 登录态在课表与各校务入口间互通，且 Cookie 100% 留在本机容器内，不上传、不注入远端脚本。
// - 严格经 `evaluateCampusNavigation` 校方域名与局域网源白名单拦截外域与非 HTTP(S) 协议。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../l10n/strings.dart';
import '../theme/yunong_tokens.dart';
import 'campus_bridge.dart';
import 'campus_entries.dart';
import 'campus_guard.dart';
import 'webview_session.dart';

/// 校务内嵌 WebView 控制器抽象（同时适配真实 `InAppWebViewController` 与无头单测桩）。
abstract class CampusPortalWebViewController {
  Future<void> loadUrl(Uri url);
  Future<void> reload();
  Future<void> goBack();
  Future<void> goForward();
  Future<bool> canGoBack();
  Future<bool> canGoForward();
  Future<void> stopLoading() async {}
  void dispose() {}
}

class _InAppCampusPortalWebViewController
    implements CampusPortalWebViewController {
  _InAppCampusPortalWebViewController(this._controller);

  final InAppWebViewController _controller;

  @override
  Future<void> loadUrl(Uri url) => _controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(url.toString())),
      );

  @override
  Future<void> reload() => _controller.reload();

  @override
  Future<void> goBack() => _controller.goBack();

  @override
  Future<void> goForward() => _controller.goForward();

  @override
  Future<bool> canGoBack() => _controller.canGoBack();

  @override
  Future<bool> canGoForward() => _controller.canGoForward();

  @override
  Future<void> stopLoading() => _controller.stopLoading();

  @override
  void dispose() => _controller.dispose();
}

/// 传递给 `webViewBuilder` 的生命周期与导航回调集合。
class CampusPortalWebViewCallbacks {
  const CampusPortalWebViewCallbacks({
    required this.onWebViewCreated,
    required this.onLoadStart,
    required this.onLoadStop,
    required this.onProgressChanged,
    required this.onTitleChanged,
    required this.onReceivedError,
    required this.onReceivedHttpError,
    required this.shouldOverrideUrlLoading,
    required this.onCreateWindow,
  });

  final void Function(CampusPortalWebViewController controller) onWebViewCreated;
  final void Function(Uri? url) onLoadStart;
  final void Function(Uri? url) onLoadStop;
  final void Function(int progress) onProgressChanged;
  final void Function(String? title) onTitleChanged;
  final void Function({
    required bool isForMainFrame,
    String? description,
    String? type,
  }) onReceivedError;
  final void Function({
    required bool isForMainFrame,
    required int statusCode,
  }) onReceivedHttpError;
  final NavigationActionPolicy Function(Uri? uri) shouldOverrideUrlLoading;
  final Future<bool> Function(Uri? uri) onCreateWindow;
}

/// 测试可注入的 WebView 构建器签名。
typedef CampusPortalWebViewBuilder = Widget Function(
  BuildContext context,
  Uri initialUrl,
  WebViewEnvironment? environment,
  CampusPortalWebViewCallbacks callbacks,
);

/// 提取用于横幅展示的已拦截目标摘要（仅保留 host[:port] 或 scheme:，不带 query/path）。
String formatBlockedCampusTarget(Uri? uri) {
  if (uri == null) {
    return CampusS.blockedTargetUnknown;
  }
  final String scheme = uri.scheme.trim().toLowerCase();
  final String host = uri.host.trim();
  if (scheme != 'http' && scheme != 'https') {
    return scheme.isEmpty ? CampusS.blockedTargetUnknown : '$scheme:';
  }
  if (host.isEmpty) {
    return '$scheme:';
  }
  return uri.hasPort ? '$host:${uri.port}' : host;
}

class _PortalErrorState {
  const _PortalErrorState({required this.hint});

  final String hint;
}

/// 校务入口内嵌浏览器页面（通用 Portal / 成绩 / 图书馆 / 正版软件）。
class CampusPortalWebViewPage extends StatefulWidget {
  const CampusPortalWebViewPage({
    super.key,
    required this.entry,
    this.webViewBuilder,
    this.environmentLoader,
  });

  final CampusEntry entry;
  final CampusPortalWebViewBuilder? webViewBuilder;
  final Future<WebViewEnvironment?> Function()? environmentLoader;

  @override
  State<CampusPortalWebViewPage> createState() =>
      _CampusPortalWebViewPageState();
}

class _CampusPortalWebViewPageState extends State<CampusPortalWebViewPage> {
  late final Uri _entryUri = Uri.parse(widget.entry.url);
  late Uri _currentUri = _entryUri;

  CampusPortalWebViewController? _controller;
  WebViewEnvironment? _environment;
  bool _environmentReady = false;
  bool _isUnavailable = false;
  int _progress = 0;
  String? _pageTitle;
  String? _blockedTarget;
  _PortalErrorState? _errorState;
  bool _canGoBack = false;
  bool _canGoForward = false;
  int _retryEpoch = 0;

  @override
  void initState() {
    super.initState();
    _initPlatformAndEnvironment();
  }

  bool _isDefaultWebViewPlatformAvailable() {
    if (!WebViewSession.isSupportedPlatform) {
      return false;
    }
    try {
      return InAppWebViewPlatform.instance != null;
    } on Object {
      return false;
    }
  }

  void _initPlatformAndEnvironment() {
    if (widget.webViewBuilder == null && !_isDefaultWebViewPlatformAvailable()) {
      _isUnavailable = true;
      _environmentReady = true;
      return;
    }
    _isUnavailable = false;

    final Future<WebViewEnvironment?> Function()? loader =
        widget.environmentLoader ??
            (widget.webViewBuilder == null && WebViewSession.needsEnvironment
                ? WebViewSession.ensureEnvironment
                : null);

    if (loader == null) {
      _environmentReady = true;
      return;
    }

    _environmentReady = false;
    unawaited(_loadEnvironment(loader));
  }

  Future<void> _loadEnvironment(
    Future<WebViewEnvironment?> Function() loader,
  ) async {
    try {
      final WebViewEnvironment? env = await loader();
      if (!mounted) {
        return;
      }
      setState(() {
        _environment = env;
        _environmentReady = true;
        _errorState = null;
      });
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() {
        _environmentReady = true;
        _errorState = const _PortalErrorState(
          hint: CampusS.webViewUnavailableHint,
        );
      });
    }
  }

  @override
  void dispose() {
    _controller = null;
    super.dispose();
  }

  String _displayHostMeta() {
    final String host = _currentUri.host.trim();
    final String hostWithPort =
        host.isEmpty ? widget.entry.url : (_currentUri.hasPort ? '$host:${_currentUri.port}' : host);
    final String? title = _pageTitle?.trim();
    if (title != null && title.isNotEmpty && title != widget.entry.label) {
      return '$hostWithPort · $title';
    }
    return hostWithPort;
  }

  Future<void> _refreshNavigationHistory() async {
    final CampusPortalWebViewController? controller = _controller;
    if (controller == null) {
      return;
    }
    try {
      final bool back = await controller.canGoBack();
      final bool forward = await controller.canGoForward();
      if (!mounted || _controller != controller) {
        return;
      }
      if (back != _canGoBack || forward != _canGoForward) {
        setState(() {
          _canGoBack = back;
          _canGoForward = forward;
        });
      }
    } on Object {
      // 控制器在切换/销毁瞬间可能已释放，忽略历史状态刷新异常
    }
  }

  void _handleWebViewCreated(CampusPortalWebViewController controller) {
    _controller = controller;
    unawaited(_refreshNavigationHistory());
  }

  void _handleLoadStart(Uri? url) {
    if (!mounted) {
      return;
    }
    setState(() {
      if (url != null) {
        _currentUri = url;
      }
      _progress = 0;
      _errorState = null;
    });
    unawaited(_refreshNavigationHistory());
  }

  void _handleLoadStop(Uri? url) {
    if (!mounted) {
      return;
    }
    setState(() {
      if (url != null) {
        _currentUri = url;
      }
      _progress = 100;
    });
    unawaited(_refreshNavigationHistory());
  }

  void _handleProgressChanged(int progress) {
    if (!mounted) {
      return;
    }
    final int clamped = progress.clamp(0, 100);
    if (clamped == _progress) {
      return;
    }
    setState(() {
      _progress = clamped;
    });
  }

  void _handleTitleChanged(String? title) {
    if (!mounted) {
      return;
    }
    final String? normalized = title?.trim();
    if (normalized == _pageTitle) {
      return;
    }
    setState(() {
      _pageTitle = normalized;
    });
  }

  void _handleReceivedError({
    required bool isForMainFrame,
    String? description,
    String? type,
  }) {
    if (!isForMainFrame || !mounted) {
      return;
    }
    final String code = classifyWebViewError(description, type: type);
    final String hint = code == 'CERT'
        ? CampusS.certErrorHint
        : CampusS.networkErrorHint;
    setState(() {
      _progress = 0;
      _errorState = _PortalErrorState(hint: hint);
    });
  }

  void _handleReceivedHttpError({
    required bool isForMainFrame,
    required int statusCode,
  }) {
    if (!isForMainFrame || statusCode < 400 || !mounted) {
      return;
    }
    setState(() {
      _progress = 0;
      _errorState = _PortalErrorState(hint: CampusS.httpErrorHint(statusCode));
    });
  }

  NavigationActionPolicy _handleOverrideUrlLoading(Uri? uri) {
    final NavigationActionPolicy decision = evaluateCampusNavigation(uri);
    if (decision == NavigationActionPolicy.CANCEL && mounted) {
      setState(() {
        _blockedTarget = formatBlockedCampusTarget(uri);
      });
    }
    return decision;
  }

  Future<bool> _handleCreateWindow(Uri? uri) async {
    final NavigationActionPolicy decision = evaluateCampusNavigation(uri);
    if (decision == NavigationActionPolicy.CANCEL) {
      if (mounted) {
        setState(() {
          _blockedTarget = formatBlockedCampusTarget(uri);
        });
      }
      return false;
    }
    final CampusPortalWebViewController? controller = _controller;
    if (uri != null && controller != null) {
      await controller.loadUrl(uri);
    }
    return false;
  }

  Future<void> _goBack() async {
    final CampusPortalWebViewController? controller = _controller;
    if (controller == null || !_canGoBack) {
      return;
    }
    await controller.goBack();
    await _refreshNavigationHistory();
  }

  Future<void> _goForward() async {
    final CampusPortalWebViewController? controller = _controller;
    if (controller == null || !_canGoForward) {
      return;
    }
    await controller.goForward();
    await _refreshNavigationHistory();
  }

  Future<void> _reload() async {
    if (_errorState != null || _isUnavailable) {
      await _retry();
      return;
    }
    final CampusPortalWebViewController? controller = _controller;
    if (controller == null) {
      return;
    }
    setState(() {
      _errorState = null;
      _progress = 0;
    });
    await controller.reload();
  }

  Future<void> _goHome() async {
    final CampusPortalWebViewController? controller = _controller;
    setState(() {
      _currentUri = _entryUri;
      _blockedTarget = null;
      _errorState = null;
      _progress = 0;
      if (controller == null && !_isUnavailable) {
        _retryEpoch += 1;
      }
    });
    if (controller != null) {
      await controller.loadUrl(_entryUri);
    }
  }

  Future<void> _retry() async {
    if (_isUnavailable) {
      if (!mounted) {
        return;
      }
      setState(() {
        _initPlatformAndEnvironment();
      });
      return;
    }
    if (!_environmentReady) {
      return;
    }
    final CampusPortalWebViewController? controller = _controller;
    setState(() {
      _errorState = null;
      _blockedTarget = null;
      _progress = 0;
      if (widget.webViewBuilder == null) {
        _retryEpoch += 1;
      }
    });
    if (widget.webViewBuilder != null && controller != null) {
      await controller.reload();
    }
  }

  CampusPortalWebViewCallbacks _buildCallbacks() =>
      CampusPortalWebViewCallbacks(
        onWebViewCreated: _handleWebViewCreated,
        onLoadStart: _handleLoadStart,
        onLoadStop: _handleLoadStop,
        onProgressChanged: _handleProgressChanged,
        onTitleChanged: _handleTitleChanged,
        onReceivedError: _handleReceivedError,
        onReceivedHttpError: _handleReceivedHttpError,
        shouldOverrideUrlLoading: _handleOverrideUrlLoading,
        onCreateWindow: _handleCreateWindow,
      );

  Widget _buildDefaultWebView(BuildContext context) {
    return InAppWebView(
      key: ValueKey<String>('campus-portal-webview-${widget.entry.name}-$_retryEpoch'),
      webViewEnvironment: _environment,
      initialUrlRequest: URLRequest(url: WebUri(_currentUri.toString())),
      initialSettings: WebViewSession.settings()
        ..useShouldOverrideUrlLoading = true
        ..supportMultipleWindows = true,
      onWebViewCreated: (InAppWebViewController controller) {
        _handleWebViewCreated(_InAppCampusPortalWebViewController(controller));
      },
      onLoadStart: (_, WebUri? url) {
        _handleLoadStart(url?.uriValue);
      },
      onLoadStop: (_, WebUri? url) {
        _handleLoadStop(url?.uriValue);
      },
      onProgressChanged: (_, int progress) {
        _handleProgressChanged(progress);
      },
      onTitleChanged: (_, String? title) {
        _handleTitleChanged(title);
      },
      shouldOverrideUrlLoading: (
        _,
        NavigationAction navigationAction,
      ) async {
        return _handleOverrideUrlLoading(navigationAction.request.url?.uriValue);
      },
      onCreateWindow: (
        InAppWebViewController controller,
        CreateWindowAction createWindowAction,
      ) async {
        final Uri? targetUri = createWindowAction.request.url?.uriValue;
        final NavigationActionPolicy decision =
            evaluateCampusNavigation(targetUri);
        if (decision == NavigationActionPolicy.CANCEL) {
          if (mounted) {
            setState(() {
              _blockedTarget = formatBlockedCampusTarget(targetUri);
            });
          }
          return false;
        }
        await controller.loadUrl(urlRequest: createWindowAction.request);
        return false;
      },
      onReceivedError: (
        _,
        WebResourceRequest request,
        WebResourceError error,
      ) {
        if (error.type == WebResourceErrorType.CANCELLED) {
          return;
        }
        _handleReceivedError(
          isForMainFrame: request.isForMainFrame == true,
          description: error.description,
          type: error.type.toString(),
        );
      },
      onReceivedHttpError: (
        _,
        WebResourceRequest request,
        WebResourceResponse errorResponse,
      ) {
        final int? statusCode = errorResponse.statusCode;
        if (statusCode == null) {
          return;
        }
        _handleReceivedHttpError(
          isForMainFrame: request.isForMainFrame == true,
          statusCode: statusCode,
        );
      },
    );
  }

  Widget _buildToolbarButton({
    required Key buttonKey,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
    required YunongTokens tokens,
  }) {
    final bool enabled = onPressed != null;
    return IconButton(
      key: buttonKey,
      onPressed: onPressed,
      tooltip: tooltip,
      icon: Icon(
        icon,
        size: 20,
        color: enabled ? tokens.ink : tokens.inkFaint,
      ),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 32, height: 32),
      visualDensity: VisualDensity.compact,
      splashRadius: 16,
    );
  }

  Widget _buildToolbar(BuildContext context, YunongTokens tokens) {
    final bool canTriggerActions =
        _controller != null || _errorState != null || _isUnavailable;
    return Container(
      key: const Key('campus-webview-toolbar'),
      height: 44,
      decoration: BoxDecoration(
        color: tokens.surface,
        border: Border(
          bottom: BorderSide(color: tokens.hairline, width: tokens.borderWidth),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final bool showBadgeText = constraints.maxWidth >= 520;
          return Row(
            children: <Widget>[
              _buildToolbarButton(
                buttonKey: const Key('campus-webview-back'),
                icon: Icons.arrow_back_rounded,
                tooltip: CampusS.navBack,
                onPressed: _canGoBack && _controller != null ? _goBack : null,
                tokens: tokens,
              ),
              _buildToolbarButton(
                buttonKey: const Key('campus-webview-forward'),
                icon: Icons.arrow_forward_rounded,
                tooltip: CampusS.navForward,
                onPressed:
                    _canGoForward && _controller != null ? _goForward : null,
                tokens: tokens,
              ),
              _buildToolbarButton(
                buttonKey: const Key('campus-webview-reload'),
                icon: Icons.refresh_rounded,
                tooltip: CampusS.navReload,
                onPressed: canTriggerActions ? _reload : null,
                tokens: tokens,
              ),
              _buildToolbarButton(
                buttonKey: const Key('campus-webview-home'),
                icon: Icons.home_outlined,
                tooltip: CampusS.navHome,
                onPressed:
                    (_controller != null || _errorState != null) ? _goHome : null,
                tokens: tokens,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      widget.entry.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.15,
                        fontWeight: tokens.strongWeight,
                        color: tokens.ink,
                      ),
                    ),
                    Text(
                      _displayHostMeta(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.15,
                        color: tokens.inkSoft,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: CampusS.localSessionTooltip,
                child: Container(
                  key: const Key('campus-webview-privacy-badge'),
                  padding: EdgeInsets.symmetric(
                    horizontal: showBadgeText ? 8 : 6,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.surfaceAlt,
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                    border: Border.all(
                      color: tokens.hairline,
                      width: tokens.borderWidth,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(
                        Icons.lock_outline,
                        size: 13,
                        color: tokens.inkSoft,
                      ),
                      if (showBadgeText) ...<Widget>[
                        const SizedBox(width: 4),
                        Text(
                          CampusS.localSessionBadge,
                          style: TextStyle(
                            fontSize: tokens.metaSize,
                            color: tokens.inkSoft,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildBlockedBanner(YunongTokens tokens) {
    final String target = _blockedTarget!;
    return Container(
      key: const Key('campus-webview-blocked-banner'),
      decoration: BoxDecoration(
        color: tokens.warnBg,
        border: Border(
          bottom: BorderSide(color: tokens.warnLine, width: tokens.borderWidth),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: <Widget>[
          Icon(Icons.gpp_maybe_outlined, size: 16, color: tokens.warnFg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              CampusS.blockedNavigationBanner(target),
              style: TextStyle(
                fontSize: tokens.metaSize,
                color: tokens.warnFg,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          IconButton(
            key: const Key('campus-webview-blocked-dismiss'),
            onPressed: () => setState(() => _blockedTarget = null),
            icon: Icon(Icons.close_rounded, size: 16, color: tokens.warnFg),
            tooltip: CampusS.dismissNotice,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  Widget _buildFallbackOrErrorView(
    BuildContext context,
    YunongTokens tokens, {
    required String hint,
  }) {
    final bool isLibrary = widget.entry == CampusEntry.library;
    return ColoredBox(
      color: tokens.canvas,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              key: const Key('campus-webview-error-state'),
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  _isUnavailable
                      ? widget.entry.icon
                      : Icons.cloud_off_outlined,
                  size: 36,
                  color: tokens.inkSoft,
                ),
                const SizedBox(height: 12),
                Text(
                  widget.entry.label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: tokens.titleSize,
                    fontWeight: tokens.titleWeight,
                    color: tokens.ink,
                  ),
                ),
                const SizedBox(height: 6),
                SelectableText(
                  widget.entry.url,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: tokens.metaSize,
                    color: tokens.inkSoft,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  hint,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: tokens.bodySize,
                    height: tokens.bodyHeight,
                    color: tokens.bodyText,
                  ),
                ),
                if (isLibrary) ...<Widget>[
                  const SizedBox(height: 12),
                  Container(
                    key: const Key('campus-webview-library-hint'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: tokens.surfaceAlt,
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                      border: Border.all(
                        color: tokens.hairline,
                        width: tokens.borderWidth,
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Icon(
                            Icons.lan_outlined,
                            size: 16,
                            color: tokens.inkSoft,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            CampusS.libraryIntranetHint,
                            style: TextStyle(
                              fontSize: tokens.metaSize,
                              height: 1.45,
                              color: tokens.inkSoft,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                FilledButton.icon(
                  key: const Key('campus-webview-retry'),
                  onPressed: _retry,
                  style: FilledButton.styleFrom(
                    backgroundColor: tokens.ctaBg,
                    foregroundColor: tokens.ctaFg,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                    ),
                  ),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text(CampusS.retryLoad),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, YunongTokens tokens) {
    if (_isUnavailable) {
      return _buildFallbackOrErrorView(
        context,
        tokens,
        hint: CampusS.webViewUnavailableHint,
      );
    }
    if (!_environmentReady) {
      return ColoredBox(
        color: tokens.canvas,
        child: Center(
          child: Text(
            CampusS.preparingWebView,
            style: TextStyle(
              fontSize: tokens.bodySize,
              color: tokens.inkSoft,
            ),
          ),
        ),
      );
    }

    final Widget webView = widget.webViewBuilder != null
        ? widget.webViewBuilder!(
            context,
            _currentUri,
            _environment,
            _buildCallbacks(),
          )
        : _buildDefaultWebView(context);

    final _PortalErrorState? error = _errorState;
    if (error == null) {
      return webView;
    }

    final Widget errorView = _buildFallbackOrErrorView(
      context,
      tokens,
      hint: error.hint,
    );

    // 测试 builder 模式下保活子树以便 Retry 直接驱动 fake controller；
    // 生产 WebView 模式下卸载原生 WebView，避免 Windows WebView2 HWND 覆盖错误页。
    if (widget.webViewBuilder != null) {
      return Stack(
        fit: StackFit.expand,
        children: <Widget>[
          Visibility(
            visible: false,
            maintainState: true,
            child: webView,
          ),
          errorView,
        ],
      );
    }
    return errorView;
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    return ColoredBox(
      color: tokens.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildToolbar(context, tokens),
          if (_progress > 0 && _progress < 100)
            LinearProgressIndicator(
              key: const Key('campus-webview-progress'),
              value: _progress / 100.0,
              minHeight: 2,
              backgroundColor: tokens.hairline,
              valueColor: AlwaysStoppedAnimation<Color>(tokens.accent),
            ),
          if (_blockedTarget != null) _buildBlockedBanner(tokens),
          Expanded(child: _buildBody(context, tokens)),
        ],
      ),
    );
  }
}
