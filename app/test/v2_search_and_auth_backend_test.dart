import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunong/src/core/auth/dart_auth_refresh_backend.dart';
import 'package:yunong/src/core/auth_service.dart';
import 'package:yunong/src/core/search/dart_search_backend.dart';
import 'package:yunong/src/core/search_service.dart';
import 'package:yunong/src/core/secret_service.dart';

class _InMemorySecureStore implements SecureKeyValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _FakeSecretBackend implements SecretBackend {
  final Map<String, String> saved = <String, String>{};

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) {
    saved[key] = value;
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{'set': true, 'masked': '****'},
    };
  }

  @override
  Map<String, dynamic> getSecret({
    required String key,
    required String dbPath,
  }) {
    final String? val = saved[key];
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{
        'set': val != null,
        'masked': val == null ? '' : '****',
        if (val != null) 'value': val,
      },
    };
  }

  @override
  Map<String, dynamic> deleteSecret({
    required String key,
    required String dbPath,
  }) {
    final bool removed = saved.remove(key) != null;
    return <String, dynamic>{
      'ok': true,
      'data': <String, dynamic>{'deleted': removed},
    };
  }
}

void main() {
  group('DartSearchBackend honest SearchStatus', () {
    test('unconfigured returns available: false with honest hint', () async {
      final DartSearchBackend backend = DartSearchBackend.fixed(
        const SearchConfig(provider: SearchProviderKind.none),
      );
      final SearchService service = SearchService(backend: backend);
      final SearchStatus status = await service.status(
        channel: 'byok',
        protocol: 'openai_completions',
      );
      expect(status.available, isFalse);
      expect(status.source, SearchSource.none);
      expect(status.hint, isNotEmpty);
    });

    test('BYOK provider without API key honestly reports unavailable', () async {
      final DartSearchBackend backend = DartSearchBackend.fixed(
        const SearchConfig(provider: SearchProviderKind.tavily, apiKey: ''),
      );
      final SearchService service = SearchService(backend: backend);
      final SearchStatus status = await service.status(
        channel: 'byok',
        protocol: 'openai_completions',
      );
      expect(status.available, isFalse);
      expect(status.source, SearchSource.none);
      expect(status.hint, contains('API Key'));
    });

    test('BYOK provider with API key reports available: true (byok)', () async {
      final DartSearchBackend backend = DartSearchBackend.fixed(
        const SearchConfig(
          provider: SearchProviderKind.tavily,
          apiKey: 'tvly-live-key',
        ),
      );
      final SearchService service = SearchService(backend: backend);
      final SearchStatus status = await service.status(
        channel: 'byok',
        protocol: 'openai_completions',
      );
      expect(status.available, isTrue);
      expect(status.source, SearchSource.byok);
    });

    test('Cloud proxy with expired entitlement reports available: false',
        () async {
      final DartSearchBackend backend = DartSearchBackend.fixed(
        const SearchConfig(
          provider: SearchProviderKind.cloudProxy,
          cloudBaseUrl: 'https://api.yunong.example',
          cloudToken: 'jwt-valid',
          cloudEntitled: false,
        ),
      );
      final SearchService service = SearchService(backend: backend);
      final SearchStatus status = await service.status(
        channel: 'cloud',
        protocol: 'openai_completions',
      );
      expect(status.available, isFalse);
      expect(status.source, SearchSource.none);
      expect(status.hint, contains('套餐'));
    });

    test('Cloud proxy with URL + token + entitlement reports available: true',
        () async {
      final DartSearchBackend backend = DartSearchBackend.fixed(
        const SearchConfig(
          provider: SearchProviderKind.cloudProxy,
          cloudBaseUrl: 'https://api.yunong.example',
          cloudToken: 'jwt-valid',
          cloudEntitled: true,
        ),
      );
      final SearchService service = SearchService(backend: backend);
      final SearchStatus status = await service.status(
        channel: 'cloud',
        protocol: 'openai_completions',
      );
      expect(status.available, isTrue);
      expect(status.source, SearchSource.proxy);
    });
  });

  group('DartSearchBackend local HttpServer execution', () {
    late HttpServer server;
    late String baseUrl;
    late Future<void> Function(HttpRequest req) handler;

    setUp(() async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 404;
        await req.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';
      unawaited(
        server.forEach((HttpRequest req) async {
          await handler(req);
        }),
      );
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('Tavily BYOK search parses hits cleanly', () async {
      handler = (HttpRequest req) async {
        expect(req.method, 'POST');
        expect(req.uri.path, '/search');
        final Map<String, dynamic> body =
            jsonDecode(await utf8.decoder.bind(req).join())
                as Map<String, dynamic>;
        expect(body['query'], '云南农业大学 校历');
        expect(body['max_results'], 3);
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'results': <Map<String, dynamic>>[
              <String, dynamic>{
                'title': '云南农业大学2026校历',
                'url': 'https://www.ynau.edu.cn/calendar',
                'content': '秋季学期第1周开学。',
              },
            ],
          }),
        );
        await req.response.close();
      };

      final DartSearchBackend backend = DartSearchBackend.fixed(
        SearchConfig(
          provider: SearchProviderKind.tavily,
          apiKey: 'tvly-secret-123',
          customBaseUrl: baseUrl,
        ),
      );

      final WebSearchResponse result =
          await backend.search('云南农业大学 校历', maxResults: 3);
      expect(result.provider, SearchProviderKind.tavily);
      expect(result.hits, hasLength(1));
      expect(result.hits.single.title, '云南农业大学2026校历');
      expect(result.hits.single.snippet, '秋季学期第1周开学。');
    });

    test('Brave BYOK search sends X-Subscription-Token and parses web.results',
        () async {
      handler = (HttpRequest req) async {
        expect(req.method, 'GET');
        expect(req.uri.path, '/res/v1/web/search');
        expect(req.uri.queryParameters['q'], '昆明天气');
        expect(req.uri.queryParameters['count'], '2');
        expect(req.headers.value('x-subscription-token'), 'brave-key-999');
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'web': <String, dynamic>{
              'results': <Map<String, dynamic>>[
                <String, dynamic>{
                  'title': '昆明今日天气',
                  'url': 'https://weather.example/km',
                  'description': '晴，18-26℃',
                  'age': '2 hours ago',
                },
              ],
            },
          }),
        );
        await req.response.close();
      };

      final DartSearchBackend backend = DartSearchBackend.fixed(
        SearchConfig(
          provider: SearchProviderKind.brave,
          apiKey: 'brave-key-999',
          customBaseUrl: baseUrl,
        ),
      );

      final WebSearchResponse result =
          await backend.search('昆明天气', maxResults: 2);
      expect(result.provider, SearchProviderKind.brave);
      expect(result.hits, hasLength(1));
      expect(result.hits.single.snippet, '晴，18-26℃');
      expect(result.hits.single.publishedDate, '2 hours ago');
    });

    test('Cloud proxy posts to /api/v1/search with Bearer and never sends BYOK key',
        () async {
      handler = (HttpRequest req) async {
        expect(req.method, 'POST');
        expect(req.uri.path, '/api/v1/search');
        expect(req.headers.value('authorization'), 'Bearer jwt-plan-token');
        final String rawBody = await utf8.decoder.bind(req).join();
        expect(rawBody, isNot(contains('byok-never-send')));
        final Map<String, dynamic> body =
            jsonDecode(rawBody) as Map<String, dynamic>;
        expect(body.keys.toSet(), <String>{'query', 'max_results'});
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'ok': true,
            'data': <String, dynamic>{
              'results': <Map<String, dynamic>>[
                <String, dynamic>{
                  'title': '代理搜索结果',
                  'url': 'https://example.com/1',
                  'snippet': '来自云端代理',
                },
              ],
            },
          }),
        );
        await req.response.close();
      };

      final DartSearchBackend backend = DartSearchBackend.fixed(
        SearchConfig(
          provider: SearchProviderKind.cloudProxy,
          apiKey: 'byok-never-send',
          cloudBaseUrl: '$baseUrl/api/v1',
          cloudToken: 'jwt-plan-token',
          cloudEntitled: true,
        ),
      );

      final WebSearchResponse result = await backend.search('校园网公告');
      expect(result.provider, SearchProviderKind.cloudProxy);
      expect(result.hits, hasLength(1));
      expect(result.hits.single.title, '代理搜索结果');
    });

    test('Cloud proxy 403 ENTITLEMENT_EXPIRED throws clean SearchBackendException',
        () async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 403;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'ok': false,
            'error': <String, dynamic>{
              'code': 'ENTITLEMENT_EXPIRED',
              'message': 'Subscription expired',
            },
          }),
        );
        await req.response.close();
      };

      final DartSearchBackend backend = DartSearchBackend.fixed(
        SearchConfig(
          provider: SearchProviderKind.cloudProxy,
          cloudBaseUrl: baseUrl,
          cloudToken: 'jwt-expired-plan',
          cloudEntitled: true,
        ),
      );

      await expectLater(
        backend.search('测试过期'),
        throwsA(
          isA<SearchBackendException>().having(
            (SearchBackendException e) => e.code,
            'code',
            'ENTITLEMENT_EXPIRED',
          ),
        ),
      );
    });
  });

  group('SecretTokenVault + DartAuthRefreshBackend', () {
    late HttpServer server;
    late String baseUrl;
    late Future<void> Function(HttpRequest req) handler;

    setUp(() async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 404;
        await req.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';
      unawaited(
        server.forEach((HttpRequest req) async {
          await handler(req);
        }),
      );
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('SecretTokenVault persists real tokens and ignores rust-managed placeholder',
        () async {
      final _InMemorySecureStore secureStore = _InMemorySecureStore();
      final _FakeSecretBackend secretBackend = _FakeSecretBackend();
      final SecretTokenVault vault = SecretTokenVault(
        secretBackend: secretBackend,
        secureStore: secureStore,
      );

      await vault.write(kAuthRefreshTokenKey, 'rust-managed');
      expect(await vault.read(kAuthRefreshTokenKey), isNull);

      await vault.write(kAuthRefreshTokenKey, 'real-refresh-token-v1');
      expect(await vault.read(kAuthRefreshTokenKey), 'real-refresh-token-v1');
      expect(secretBackend.saved[kAuthRefreshTokenKey], 'real-refresh-token-v1');

      await vault.delete(kAuthRefreshTokenKey);
      expect(await vault.read(kAuthRefreshTokenKey), isNull);
      expect(secretBackend.saved.containsKey(kAuthRefreshTokenKey), isFalse);
    });

    test('DartAuthRefreshBackend rotates tokens on 200 and updates vault',
        () async {
      handler = (HttpRequest req) async {
        expect(req.method, 'POST');
        expect(req.uri.path, '/api/v1/auth/refresh');
        final Map<String, dynamic> body =
            jsonDecode(await utf8.decoder.bind(req).join())
                as Map<String, dynamic>;
        expect(body['refresh_token'], 'refresh-v1');

        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'ok': true,
            'data': <String, dynamic>{
              'access_token': 'access-v2',
              'refresh_token': 'refresh-v2',
            },
          }),
        );
        await req.response.close();
      };

      final SecretTokenVault vault = SecretTokenVault(
        secureStore: _InMemorySecureStore(),
      );
      await vault.write(kAuthAccessTokenKey, 'access-v1');
      await vault.write(kAuthRefreshTokenKey, 'refresh-v1');

      final DartAuthRefreshBackend backend = DartAuthRefreshBackend(
        baseUrl: '$baseUrl/api/v1',
        vault: vault,
      );

      final Map<String, dynamic> resp = await backend.refreshFromStore();
      expect(resp['ok'], isTrue);
      final Map<String, dynamic> data = resp['data'] as Map<String, dynamic>;
      expect(data['access_token'], 'access-v2');
      expect(data['refresh_token'], 'refresh-v2');
      expect(data['rotated'], isTrue);

      // Vault now holds rotated tokens (no 'rust-managed' placeholder!).
      expect(await vault.read(kAuthAccessTokenKey), 'access-v2');
      expect(await vault.read(kAuthRefreshTokenKey), 'refresh-v2');
    });

    test('DartAuthRefreshBackend clears vault on 401 UNAUTHORIZED', () async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 401;
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"code":"UNAUTHORIZED"}');
        await req.response.close();
      };

      final SecretTokenVault vault = SecretTokenVault(
        secureStore: _InMemorySecureStore(),
      );
      await vault.write(kAuthAccessTokenKey, 'access-old');
      await vault.write(kAuthRefreshTokenKey, 'refresh-revoked');

      final DartAuthRefreshBackend backend = DartAuthRefreshBackend(
        baseUrl: baseUrl,
        vault: vault,
      );

      final Map<String, dynamic> resp = await backend.refreshFromStore();
      expect(resp['ok'], isFalse);
      expect(resp['code'], 'UNAUTHORIZED');
      expect(await vault.read(kAuthAccessTokenKey), isNull);
      expect(await vault.read(kAuthRefreshTokenKey), isNull);
    });

    test('DartAuthRefreshBackend preserves vault tokens on 503 NETWORK error',
        () async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 503;
        req.response.write('Service Unavailable');
        await req.response.close();
      };

      final SecretTokenVault vault = SecretTokenVault(
        secureStore: _InMemorySecureStore(),
      );
      await vault.write(kAuthAccessTokenKey, 'access-keep');
      await vault.write(kAuthRefreshTokenKey, 'refresh-keep');

      final DartAuthRefreshBackend backend = DartAuthRefreshBackend(
        baseUrl: baseUrl,
        vault: vault,
      );

      final Map<String, dynamic> resp = await backend.refreshFromStore();
      expect(resp['ok'], isFalse);
      expect(resp['code'], 'NETWORK');
      expect(await vault.read(kAuthAccessTokenKey), 'access-keep');
      expect(await vault.read(kAuthRefreshTokenKey), 'refresh-keep');
    });

    test('AuthService.restore() integrates cleanly with DartAuthRefreshBackend',
        () async {
      handler = (HttpRequest req) async {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'access_token': 'restored-access',
            'refresh_token': 'restored-refresh',
          }),
        );
        await req.response.close();
      };

      final SecretTokenVault vault = SecretTokenVault(
        secureStore: _InMemorySecureStore(),
      );
      await vault.write(kAuthRefreshTokenKey, 'initial-refresh');

      final DartAuthRefreshBackend backend = DartAuthRefreshBackend(
        baseUrl: baseUrl,
        vault: vault,
      );
      final AuthService auth = AuthService(
        baseUrl: baseUrl,
        vault: vault,
        refreshBackend: backend,
      );

      final bool ok = await auth.restore();
      expect(ok, isTrue);
      expect(auth.signedIn, isTrue);
      expect(await auth.accessToken(), 'restored-access');
      expect(await vault.read(kAuthRefreshTokenKey), 'restored-refresh');
    });
  });
}
