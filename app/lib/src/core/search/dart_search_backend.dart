// Pure-Dart Search backend implementing `SearchBackend` (ADR-19 honesty first).
//
// Supported search providers:
// - BYOK direct: Tavily, Brave Search, Serper
// - Paid Cloud Proxy: `POST <serverUrl>/api/v1/search` with Bearer token
//   (handles `403 ENTITLEMENT_EXPIRED` cleanly; NEVER sends BYOK keys to/from
//   our server).
// - None: honestly reports `available: false` with an actionable reason.

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../model/model_client.dart';
import '../search_service.dart';

/// Configured web search provider kind.
enum SearchProviderKind {
  tavily('tavily', 'Tavily'),
  brave('brave', 'Brave Search'),
  serper('serper', 'Serper'),
  cloudProxy('cloud_proxy', '我方代理'),
  none('none', '未配置');

  const SearchProviderKind(this.wire, this.label);

  final String wire;
  final String label;

  bool get isByok =>
      this == SearchProviderKind.tavily ||
      this == SearchProviderKind.brave ||
      this == SearchProviderKind.serper;
}

/// Snapshot of web search configuration.
class SearchConfig {
  const SearchConfig({
    this.provider = SearchProviderKind.none,
    this.apiKey,
    this.customBaseUrl,
    this.cloudBaseUrl,
    this.cloudToken,
    this.cloudEntitled = true,
  });

  final SearchProviderKind provider;
  final String? apiKey;
  final String? customBaseUrl;
  final String? cloudBaseUrl;
  final String? cloudToken;
  final bool cloudEntitled;
}

/// A single normalized web search hit.
class WebSearchHit {
  const WebSearchHit({
    required this.title,
    required this.url,
    required this.snippet,
    this.publishedDate,
  });

  final String title;
  final String url;
  final String snippet;
  final String? publishedDate;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title,
        'url': url,
        'snippet': snippet,
        if (publishedDate != null && publishedDate!.isNotEmpty)
          'published_date': publishedDate,
      };
}

/// Normalized response from a web search query.
class WebSearchResponse {
  const WebSearchResponse({
    required this.query,
    required this.provider,
    required this.hits,
  });

  final String query;
  final SearchProviderKind provider;
  final List<WebSearchHit> hits;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'query': query,
        'provider': provider.wire,
        'hits': hits.map((WebSearchHit h) => h.toJson()).toList(growable: false),
      };
}

/// Structured error thrown by [DartSearchBackend.search].
class SearchBackendException implements Exception {
  const SearchBackendException(this.code, this.message);

  /// E.g. `NOT_CONFIGURED`, `ENTITLEMENT_EXPIRED`, `UNAUTHORIZED`,
  /// `RATE_LIMITED`, `UPSTREAM_ERROR`, `NETWORK`, `BAD_ARGS`.
  final String code;
  final String message;

  @override
  String toString() => 'SearchBackendException($code: $message)';
}

/// Pure-Dart implementation of [SearchBackend] + live web search execution.
class DartSearchBackend implements SearchBackend {
  DartSearchBackend({
    required SearchConfig Function() configProvider,
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 15),
  })  : _configProvider = configProvider,
        _clientFactory = clientFactory ?? http.Client.new;

  factory DartSearchBackend.fixed(
    SearchConfig config, {
    http.Client Function()? clientFactory,
    Duration timeout = const Duration(seconds: 15),
  }) =>
      DartSearchBackend(
        configProvider: () => config,
        clientFactory: clientFactory,
        timeout: timeout,
      );

  final SearchConfig Function() _configProvider;
  final http.Client Function() _clientFactory;
  final Duration timeout;

  static const String _defaultTavilyBaseUrl = 'https://api.tavily.com';
  static const String _defaultBraveBaseUrl = 'https://api.search.brave.com';
  static const String _defaultSerperBaseUrl = 'https://google.serper.dev';

  /// Evaluates honest availability status for UI + tool gating.
  SearchStatus evaluateStatus({
    String channel = 'byok',
    String protocol = 'openai_completions',
  }) {
    final SearchConfig cfg = _configProvider();
    final String key = (cfg.apiKey ?? '').trim();
    final String cloudUrl = (cfg.cloudBaseUrl ?? '').trim();
    final String cloudToken = (cfg.cloudToken ?? '').trim();

    if (cfg.provider.isByok) {
      if (key.isNotEmpty) {
        return SearchStatus(
          source: SearchSource.byok,
          label: SearchSource.byok.label,
          available: true,
        );
      }
      return SearchStatus(
        source: SearchSource.none,
        label: SearchSource.none.label,
        available: false,
        hint: '已选择 ${cfg.provider.label}，但未填写搜索 API Key',
      );
    }

    if (cfg.provider == SearchProviderKind.cloudProxy) {
      if (!_isValidHttpUrl(cloudUrl)) {
        return const SearchStatus(
          source: SearchSource.none,
          label: '未配置',
          available: false,
          hint: '未配置有效的云端搜索服务地址',
        );
      }
      if (cloudToken.isEmpty) {
        return const SearchStatus(
          source: SearchSource.none,
          label: '未配置',
          available: false,
          hint: '请先登录套餐账号以启用云端联网搜索',
        );
      }
      if (!cfg.cloudEntitled) {
        return const SearchStatus(
          source: SearchSource.none,
          label: '未配置',
          available: false,
          hint: '套餐已过期或无联网搜索权益',
        );
      }
      return SearchStatus(
        source: SearchSource.proxy,
        label: SearchSource.proxy.label,
        available: true,
      );
    }

    // Even when `channel == 'cloud'`, never lie if cloud URL/token/entitlement
    // are missing.
    if (channel == 'cloud' &&
        _isValidHttpUrl(cloudUrl) &&
        cloudToken.isNotEmpty &&
        cfg.cloudEntitled) {
      return SearchStatus(
        source: SearchSource.proxy,
        label: SearchSource.proxy.label,
        available: true,
      );
    }

    return const SearchStatus.unknown();
  }

  @override
  Map<String, dynamic> status({
    required String channel,
    required String protocol,
    required String dbPath,
  }) {
    final SearchStatus st = evaluateStatus(
      channel: channel,
      protocol: protocol,
    );
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{
        'source': st.source.wire,
        'label': st.label,
        'available': st.available,
        'hint': st.hint,
        'reason': st.hint,
      },
    };
  }

  /// Executes a web search query using the configured BYOK provider or paid
  /// Cloud Proxy. Never forwards BYOK keys to/from Yunong's server.
  Future<WebSearchResponse> search(
    String query, {
    int maxResults = 5,
  }) async {
    final String trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      throw const SearchBackendException('BAD_ARGS', '搜索关键词不能为空');
    }
    final int limit = maxResults.clamp(1, 10);
    final SearchConfig cfg = _configProvider();
    final SearchStatus st = evaluateStatus();
    if (!st.available) {
      throw SearchBackendException(
        'NOT_CONFIGURED',
        st.hint.isNotEmpty ? st.hint : '未配置联网搜索，模型无法获取实时信息',
      );
    }

    return switch (cfg.provider) {
      SearchProviderKind.tavily => _searchTavily(cfg, trimmedQuery, limit),
      SearchProviderKind.brave => _searchBrave(cfg, trimmedQuery, limit),
      SearchProviderKind.serper => _searchSerper(cfg, trimmedQuery, limit),
      SearchProviderKind.cloudProxy =>
        _searchCloudProxy(cfg, trimmedQuery, limit),
      SearchProviderKind.none => throw const SearchBackendException(
          'NOT_CONFIGURED',
          '未配置联网搜索，模型无法获取实时信息',
        ),
    };
  }

  Future<WebSearchResponse> _searchTavily(
    SearchConfig cfg,
    String query,
    int maxResults,
  ) async {
    final String apiKey = cfg.apiKey!.trim();
    final String base = _trimSlash(cfg.customBaseUrl ?? _defaultTavilyBaseUrl);
    final Uri uri = Uri.parse(
      base.endsWith('/search') ? base : '$base/search',
    );
    final Map<String, dynamic> payload = await _sendJsonPost(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'Bearer $apiKey',
      },
      body: <String, dynamic>{
        'api_key': apiKey,
        'query': query,
        'max_results': maxResults,
      },
      secrets: <String>[apiKey],
    );

    final List<WebSearchHit> hits = <WebSearchHit>[];
    final Object? rawResults = payload['results'];
    if (rawResults is List<dynamic>) {
      for (final Object? item in rawResults) {
        if (item is! Map<String, dynamic>) {
          continue;
        }
        final String url = (item['url'] as String?) ?? '';
        if (url.isEmpty) {
          continue;
        }
        hits.add(
          WebSearchHit(
            title: (item['title'] as String?) ?? url,
            url: url,
            snippet: (item['content'] as String?) ??
                (item['snippet'] as String?) ??
                '',
            publishedDate: item['published_date'] as String?,
          ),
        );
      }
    }
    return WebSearchResponse(
      query: query,
      provider: SearchProviderKind.tavily,
      hits: hits,
    );
  }

  Future<WebSearchResponse> _searchBrave(
    SearchConfig cfg,
    String query,
    int maxResults,
  ) async {
    final String apiKey = cfg.apiKey!.trim();
    final String base = _trimSlash(cfg.customBaseUrl ?? _defaultBraveBaseUrl);
    final String endpoint = base.endsWith('/res/v1/web/search')
        ? base
        : '$base/res/v1/web/search';
    final Uri uri = Uri.parse(endpoint).replace(
      queryParameters: <String, String>{
        'q': query,
        'count': '$maxResults',
      },
    );

    final http.Client client = _clientFactory();
    try {
      final http.Response resp = await client
          .get(
            uri,
            headers: <String, String>{
              'Accept': 'application/json',
              'X-Subscription-Token': apiKey,
            },
          )
          .timeout(timeout);
      final Map<String, dynamic> payload = _decodeResponse(
        resp,
        secrets: <String>[apiKey],
        isCloudProxy: false,
      );
      final List<WebSearchHit> hits = <WebSearchHit>[];
      final Object? webObj = payload['web'];
      final Object? rawResults =
          webObj is Map<String, dynamic> ? webObj['results'] : null;
      if (rawResults is List<dynamic>) {
        for (final Object? item in rawResults) {
          if (item is! Map<String, dynamic>) {
            continue;
          }
          final String url = (item['url'] as String?) ?? '';
          if (url.isEmpty) {
            continue;
          }
          hits.add(
            WebSearchHit(
              title: (item['title'] as String?) ?? url,
              url: url,
              snippet: (item['description'] as String?) ?? '',
              publishedDate: item['age'] as String?,
            ),
          );
        }
      }
      return WebSearchResponse(
        query: query,
        provider: SearchProviderKind.brave,
        hits: hits,
      );
    } on SearchBackendException {
      rethrow;
    } on TimeoutException {
      throw const SearchBackendException('NETWORK', '搜索请求超时，请稍后重试');
    } on Object catch (err) {
      throw SearchBackendException(
        'NETWORK',
        sanitizeUpstreamError(err.toString(), secrets: <String>[apiKey]),
      );
    } finally {
      client.close();
    }
  }

  Future<WebSearchResponse> _searchSerper(
    SearchConfig cfg,
    String query,
    int maxResults,
  ) async {
    final String apiKey = cfg.apiKey!.trim();
    final String base = _trimSlash(cfg.customBaseUrl ?? _defaultSerperBaseUrl);
    final Uri uri = Uri.parse(
      base.endsWith('/search') ? base : '$base/search',
    );
    final Map<String, dynamic> payload = await _sendJsonPost(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'X-API-KEY': apiKey,
      },
      body: <String, dynamic>{
        'q': query,
        'num': maxResults,
      },
      secrets: <String>[apiKey],
    );

    final List<WebSearchHit> hits = <WebSearchHit>[];
    final Object? rawResults = payload['organic'];
    if (rawResults is List<dynamic>) {
      for (final Object? item in rawResults) {
        if (item is! Map<String, dynamic>) {
          continue;
        }
        final String url = (item['link'] as String?) ?? '';
        if (url.isEmpty) {
          continue;
        }
        hits.add(
          WebSearchHit(
            title: (item['title'] as String?) ?? url,
            url: url,
            snippet: (item['snippet'] as String?) ?? '',
            publishedDate: item['date'] as String?,
          ),
        );
      }
    }
    return WebSearchResponse(
      query: query,
      provider: SearchProviderKind.serper,
      hits: hits,
    );
  }

  Future<WebSearchResponse> _searchCloudProxy(
    SearchConfig cfg,
    String query,
    int maxResults,
  ) async {
    final String token = cfg.cloudToken!.trim();
    final Uri uri = _resolveCloudSearchEndpoint(cfg.cloudBaseUrl!);
    // Strictly send ONLY query + max_results and Bearer token (never BYOK keys).
    final Map<String, dynamic> payload = await _sendJsonPost(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: <String, dynamic>{
        'query': query,
        'max_results': maxResults,
      },
      secrets: <String>[token],
      isCloudProxy: true,
    );

    final Object? dataObj = payload['data'];
    final Object? rawResults = payload['results'] ??
        (dataObj is Map<String, dynamic> ? dataObj['results'] : null);
    final List<WebSearchHit> hits = <WebSearchHit>[];
    if (rawResults is List<dynamic>) {
      for (final Object? item in rawResults) {
        if (item is! Map<String, dynamic>) {
          continue;
        }
        final String url = (item['url'] as String?) ?? '';
        if (url.isEmpty) {
          continue;
        }
        hits.add(
          WebSearchHit(
            title: (item['title'] as String?) ?? url,
            url: url,
            snippet: (item['snippet'] as String?) ??
                (item['content'] as String?) ??
                '',
            publishedDate: item['published_date'] as String?,
          ),
        );
      }
    }
    return WebSearchResponse(
      query: query,
      provider: SearchProviderKind.cloudProxy,
      hits: hits,
    );
  }

  Future<Map<String, dynamic>> _sendJsonPost({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, dynamic> body,
    required List<String> secrets,
    bool isCloudProxy = false,
  }) async {
    final http.Client client = _clientFactory();
    try {
      final http.Response resp = await client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);
      return _decodeResponse(
        resp,
        secrets: secrets,
        isCloudProxy: isCloudProxy,
      );
    } on SearchBackendException {
      rethrow;
    } on TimeoutException {
      throw const SearchBackendException('NETWORK', '搜索请求超时，请稍后重试');
    } on Object catch (err) {
      throw SearchBackendException(
        'NETWORK',
        sanitizeUpstreamError(err.toString(), secrets: secrets),
      );
    } finally {
      client.close();
    }
  }

  Map<String, dynamic> _decodeResponse(
    http.Response resp, {
    required List<String> secrets,
    required bool isCloudProxy,
  }) {
    final String bodyText = utf8.decode(resp.bodyBytes, allowMalformed: true);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      final String code = _extractErrorCode(resp.statusCode, bodyText);
      if (resp.statusCode == 403 && code == 'ENTITLEMENT_EXPIRED') {
        throw const SearchBackendException(
          'ENTITLEMENT_EXPIRED',
          '套餐已过期或无联网搜索权益，请续费后重试',
        );
      }
      final String sanitized = sanitizeUpstreamError(
        bodyText,
        secrets: secrets,
      );
      if (resp.statusCode == 401) {
        throw SearchBackendException(
          'UNAUTHORIZED',
          isCloudProxy ? '登录已过期，请重新登录套餐账号' : '搜索 API Key 无效或未授权',
        );
      }
      if (resp.statusCode == 403) {
        throw SearchBackendException(
          code == 'UPSTREAM_ERROR' ? 'UNAUTHORIZED' : code,
          sanitized,
        );
      }
      if (resp.statusCode == 429) {
        throw const SearchBackendException('RATE_LIMITED', '搜索请求过于频繁，请稍后再试');
      }
      throw SearchBackendException(code, sanitized);
    }

    try {
      final Object? decoded = jsonDecode(bodyText);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      throw const SearchBackendException('UPSTREAM_ERROR', '搜索服务返回了非对象 JSON');
    } on FormatException {
      throw SearchBackendException(
        'UPSTREAM_ERROR',
        sanitizeUpstreamError(bodyText, secrets: secrets),
      );
    }
  }

  String _extractErrorCode(int statusCode, String body) {
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final Object? errObj = decoded['error'];
        final String? envelopeCode = (errObj is Map<String, dynamic>
                ? errObj['code'] as String?
                : null) ??
            decoded['code'] as String?;
        if (envelopeCode != null && envelopeCode.isNotEmpty) {
          return envelopeCode;
        }
      }
    } on FormatException {
      // Ignore non-JSON bodies.
    }
    return mapHttpStatusToErrorCode(statusCode);
  }

  Uri _resolveCloudSearchEndpoint(String cloudBaseUrl) {
    String base = _trimSlash(cloudBaseUrl);
    if (base.endsWith('/api/v1/search')) {
      return Uri.parse(base);
    }
    if (base.endsWith('/api/v1')) {
      base = base.substring(0, base.length - '/api/v1'.length);
    }
    return Uri.parse('$base/api/v1/search');
  }

  String _trimSlash(String raw) => raw.trim().replaceAll(RegExp(r'/+$'), '');

  bool _isValidHttpUrl(String raw) {
    if (raw.isEmpty) {
      return false;
    }
    final Uri? uri = Uri.tryParse(raw);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }
}
