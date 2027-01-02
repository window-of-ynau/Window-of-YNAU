// Suite B - File B: Low-coverage core module branches & practical UX latency baselines.
// Covers:
// - LiteMarkdownView (H1-H4, inline styles, fenced code + copy tap, blockquotes, lists, [@cite], empty/malformed, >64 LRU eviction)
// - ToolRegistry (unknown tool, desktopOnly guard, missing/invalid args, exception isolation, timeout/cancel, list schemas)
// - DartSearchBackend (empty/whitespace query, Serper/Tavily/Brave/CloudProxy, HTTP 401/403/429/500, timeout/network exception)
// - AuthService + HttpAuthApi (register, fetchMe, serverBaseUrl persistence/notification, notifyListeners, concurrent refresh & logout cleanup)
// - AppBrandConfig / BrandRegistry (white-label brand switching, defaults, feature flags, host validation, copyWith)
// - SecureSecretBackend & FlutterSecureStorageClient (corrupted/missing payload degradation, DPAPI channel fault isolation)
// - ModelSelector (compact vs wide, sheet navigation for provider/preset/model/effort/cloud)
// - Practical UX budget metrics (60-chunk SSE coalescing rebuild count, 100-entry KB FTS5 latency, 200-turn DCP compaction time)

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:yunong/src/brand/brand_config.dart';
import 'package:yunong/src/chat/chat_page.dart';
import 'package:yunong/src/chat/model_selector.dart';
import 'package:yunong/src/core/auth/dart_auth_refresh_backend.dart';
import 'package:yunong/src/core/auth_service.dart';
import 'package:yunong/src/core/chat_service.dart';
import 'package:yunong/src/core/db/personal_database.dart';
import 'package:yunong/src/core/kb/kb_crypto.dart';
import 'package:yunong/src/core/kb/kb_engine.dart';
import 'package:yunong/src/core/kb/kb_models.dart';
import 'package:yunong/src/core/model/model_client.dart';
import 'package:yunong/src/core/provider_store.dart';
import 'package:yunong/src/core/search/dart_search_backend.dart';
import 'package:yunong/src/core/secret_service.dart';
import 'package:yunong/src/core/secrets/secure_secret_backend.dart';
import 'package:yunong/src/core/turn/context_compactor.dart';
import 'package:yunong/src/core/turn/tool_registry.dart';
import 'package:yunong/src/l10n/strings.dart';
import 'package:yunong/src/ui/markdown_view.dart';

import 'support/test_window.dart';

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------

class _FakeAuthAccountApi implements AuthAccountApi {
  int loginCount = 0;
  int registerCount = 0;
  int refreshCount = 0;
  int fetchMeCount = 0;
  int logoutCount = 0;
  bool throwOnFetchMe = false;
  bool throwOnLogout = false;
  AuthException? refreshError;
  Completer<AuthTokens>? pendingRefresh;

  @override
  Future<AuthTokens> login({required String email, required String password}) async {
    loginCount += 1;
    return AuthTokens(accessToken: 'acc-$loginCount', refreshToken: 'ref-$loginCount');
  }

  @override
  Future<AuthTokens> register({
    required String email,
    required String password,
    String? inviteCode,
  }) async {
    registerCount += 1;
    return AuthTokens(
      accessToken: 'reg-acc-$registerCount',
      refreshToken: 'reg-ref-$registerCount',
    );
  }

  @override
  Future<AuthTokens> refresh({required String refreshToken}) async {
    refreshCount += 1;
    if (pendingRefresh != null) {
      return pendingRefresh!.future;
    }
    if (refreshError != null) {
      throw refreshError!;
    }
    return AuthTokens(
      accessToken: 'rot-acc-$refreshCount',
      refreshToken: 'rot-ref-$refreshCount',
    );
  }

  @override
  Future<void> logout({required String accessToken}) async {
    logoutCount += 1;
    if (throwOnLogout) {
      throw const AuthException('NETWORK', 'offline');
    }
  }

  @override
  Future<AccountProfile?> fetchMe({required String accessToken}) async {
    fetchMeCount += 1;
    if (throwOnFetchMe) {
      throw StateError('me unavailable');
    }
    return const AccountProfile(
      email: 'student@ynau.edu.cn',
      planActive: true,
      planCode: 'pro-yearly',
      expiresAt: '2027-09-01T00:00:00Z',
    );
  }
}

class _BasicOnlyAuthApi implements AuthApi {
  @override
  Future<AuthTokens> login({required String email, required String password}) async =>
      const AuthTokens(accessToken: 'a', refreshToken: 'r');

  @override
  Future<void> logout({required String accessToken}) async {}

  @override
  Future<AuthTokens> refresh({required String refreshToken}) async =>
      const AuthTokens(accessToken: 'a2', refreshToken: 'r2');
}

class _ReadySecretBackend implements SecretBackend {
  @override
  Map<String, dynamic> getSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****ux'},
      };

  @override
  Map<String, dynamic> setSecret({
    required String key,
    required String value,
    required String dbPath,
  }) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'set': true, 'masked': 'sk-****ux'},
      };

  @override
  Map<String, dynamic> deleteSecret({required String key, required String dbPath}) =>
      <String, dynamic>{
        'ok': true,
        'data': <String, dynamic>{'deleted': true},
      };
}

class _BurstChatBackend implements ChatBackend {
  _BurstChatBackend(this.onStart);
  final void Function(bool Function(String chunkJson) onChunk) onStart;

  @override
  int start(String requestJson, bool Function(String chunkJson) onChunk) {
    onStart(onChunk);
    return 1;
  }

  @override
  void cancel(int handle) {}
}

class _RealHttpOverrides extends HttpOverrides {}

String _collectRichText(WidgetTester tester) {
  final StringBuffer sb = StringBuffer();
  for (final Text textWidget in tester.widgetList<Text>(find.byType(Text))) {
    if (textWidget.data != null) {
      sb.writeln(textWidget.data);
    }
    if (textWidget.textSpan != null) {
      sb.writeln(textWidget.textSpan!.toPlainText());
    }
  }
  for (final SelectableText st in tester.widgetList<SelectableText>(find.byType(SelectableText))) {
    if (st.data != null) {
      sb.writeln(st.data);
    }
    if (st.textSpan != null) {
      sb.writeln(st.textSpan!.toPlainText());
    }
  }
  return sb.toString();
}

void main() {
  group('1. LiteMarkdownView rendering, copy action, malformed & >64 LRU cache', () {
    testWidgets('renders H1-H4, inline spans, code block copy tap, blockquotes, lists, [@cite], empty & malformed', (WidgetTester tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      // Empty markdown renders ellipsis placeholder.
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: LiteMarkdownView(data: ''))),
      );
      expect(find.text('…'), findsOneWidget);

      // Rich document exercising every block and inline syntax.
      const String fullMd = '''
# Heading One
## Heading Two
### Heading Three
#### Heading Four

Paragraph with **bold text**, *italic text*, ~~strikethrough~~, `inlineCode()`, and citation [@smith2026].

> Quote line one
> Quote line two

---
***
___

- Bullet dash
* Bullet star
• Bullet dot

1. Ordered first
2. Ordered second

```dart
final x = 42;
print(x);
```

```
plainCode();
```
''';

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: LiteMarkdownView(data: fullMd),
            ),
          ),
        ),
      );

      final String rendered = _collectRichText(tester);
      expect(rendered, contains('Heading One'));
      expect(rendered, contains('Heading Two'));
      expect(rendered, contains('Heading Three'));
      expect(rendered, contains('Heading Four'));
      expect(rendered, contains('bold text'));
      expect(rendered, contains('italic text'));
      expect(rendered, contains('~~strikethrough~~'));
      expect(rendered, contains('inlineCode()'));
      expect(rendered, contains('[@smith2026]'));
      expect(rendered, contains('Quote line one'));
      expect(rendered, contains('Bullet dash'));
      expect(rendered, contains('Ordered first'));
      expect(rendered, contains('final x = 42;'));
      expect(find.text('dart'), findsOneWidget);
      expect(find.text('code'), findsOneWidget);
      expect(find.byType(Divider), findsNWidgets(3));

      // Tap copy button on the first fenced code block and wait out its 2s timer.
      await tester.tap(find.text(UiS.copyCode).first);
      await tester.pump();
      expect(copiedText, 'final x = 42;\nprint(x);');
      expect(find.text(UiS.copied), findsOneWidget);
      await tester.pump(const Duration(seconds: 2, milliseconds: 50));
      expect(find.text(UiS.copied), findsNothing);

      // Selectable mode + malformed unclosed code fence / unclosed inline markers.
      const String malformed = '''
Unclosed **bold and *italic and `code and [@broken
```python
def unclosed():
    return 1''';
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LiteMarkdownView(data: malformed, selectable: true),
          ),
        ),
      );
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.text('python'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('exercises >64 distinct inputs for LRU parse cache eviction cleanly', (WidgetTester tester) async {
      for (int i = 0; i < 80; i++) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: LiteMarkdownView(data: '# Entry $i\n\nBody with **token-$i** and [@ref$i].'),
            ),
          ),
        );
      }
      // Repeat an older entry after eviction to ensure clean re-parse & LRU promotion.
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LiteMarkdownView(data: '# Entry 0\n\nBody with **token-0** and [@ref0].'),
          ),
        ),
      );
      expect(_collectRichText(tester), contains('Entry 0'));
      expect(tester.takeException(), isNull);
    });
  });

  group('2. ToolRegistry validation, isolation & schema listing', () {
    test('covers unknown tools, missing/bad args, desktopOnly guard, throwing handlers, timeout, cancel & schemas', () async {
      final ToolRegistry registry = ToolRegistry.withBuiltins();
      final ToolExecutionContext ctx = ToolExecutionContext(cancelToken: CancelToken());

      // Listing schemas.
      expect(
        registry.availableTools().map((ToolDefinition d) => d.name),
        containsAll(<String>[
          'memory_search',
          'memory_save',
          'memory_restore',
          'kb_search',
          'timetable_query',
          'web_search',
        ]),
      );
      expect(registry.protocolSpecs().length, 6);
      expect(registry.get('memory_search'), isNotNull);
      expect(registry.get('non_existent'), isNull);

      // Unknown tool.
      expect(registry.validateArgs('unknown_tool', const <String, dynamic>{}), contains('未知工具'));
      final ToolExecutionResult unknownRes = await registry.execute(
        'unknown_tool',
        const <String, dynamic>{},
        ctx,
      );
      expect(unknownRes.ok, isFalse);
      expect(unknownRes.errorCode, 'NOT_ALLOWED');

      // Desktop-only tool blocked on mobile.
      registry.register(
        const ToolDefinition(
          name: 'desktop_tool',
          description: 'desktop only',
          parametersSchema: <String, dynamic>{'type': 'object', 'properties': <String, dynamic>{}},
          platformSupport: PlatformSupport.desktopOnly,
        ),
        handler: (_, __, ___) async => const ToolExecutionResult.success(summary: 'ok'),
      );
      expect(
        registry.availableTools(isDesktop: false).any((ToolDefinition d) => d.name == 'desktop_tool'),
        isFalse,
      );
      final ToolExecutionResult mobileDeny = await registry.execute(
        'desktop_tool',
        const <String, dynamic>{},
        ctx,
        isDesktop: false,
      );
      expect(mobileDeny.errorCode, 'NOT_ALLOWED');
      registry.unregister('desktop_tool');

      // Missing & malformed args across built-in validators.
      final List<(String, Map<String, dynamic>)> badCases = <(String, Map<String, dynamic>)>[
        ('memory_search', <String, dynamic>{}),
        ('memory_search', <String, dynamic>{'query': '   '}),
        ('memory_search', <String, dynamic>{'query': 'ok', 'limit': 99}),
        ('memory_save', <String, dynamic>{'title': 't'}),
        ('memory_save', <String, dynamic>{'title': '', 'content': 'c'}),
        ('memory_save', <String, dynamic>{'title': 't', 'content': 'c', 'kind': 'invalid'}),
        ('memory_save', <String, dynamic>{'title': 't', 'content': 'c', 'source': 123}),
        ('timetable_query', <String, dynamic>{'term': 42}),
        ('timetable_query', <String, dynamic>{'week': 0}),
        ('timetable_query', <String, dynamic>{'weekday': 8}),
        ('web_search', <String, dynamic>{'query': ''}),
        ('web_search', <String, dynamic>{'query': 'rice', 'max_results': 0}),
        ('memory_restore', <String, dynamic>{'ref': '   '}),
        ('memory_restore', <String, dynamic>{'ref': 'dcp_123456789012', 'offset': -1}),
        ('memory_restore', <String, dynamic>{'ref': 'dcp_123456789012', 'max_chars': 99999}),
      ];
      for (final (String name, Map<String, dynamic> args) in badCases) {
        final ToolExecutionResult r = await registry.execute(name, args, ctx);
        expect(r.ok, isFalse, reason: '$name with $args must fail');
        expect(r.errorCode, 'BAD_ARGS', reason: '$name with $args');
      }

      // Unregistered handler -> TOOL_ERROR.
      final ToolExecutionResult noHandler = await registry.execute(
        'memory_search',
        const <String, dynamic>{'query': 'valid'},
        ctx,
      );
      expect(noHandler.errorCode, 'TOOL_ERROR');

      // Throwing tool isolation + error sanitization.
      registry.bindHandler('memory_search', (String name, Map<String, dynamic> args, ToolExecutionContext c) async {
        throw StateError('boom sk-secret-1234567890abcdef');
      });
      final ToolExecutionResult throwRes = await registry.execute(
        'memory_search',
        const <String, dynamic>{'query': 'valid'},
        ctx,
      );
      expect(throwRes.ok, isFalse);
      expect(throwRes.errorCode, 'TOOL_ERROR');
      expect(throwRes.summary, isNot(contains('sk-secret-1234567890abcdef')));

      // TimeoutException isolation.
      registry.bindHandler('web_search', (String name, Map<String, dynamic> args, ToolExecutionContext c) async {
        throw TimeoutException('upstream stalled');
      });
      final ToolExecutionResult timeoutRes = await registry.execute(
        'web_search',
        const <String, dynamic>{'query': 'ynau'},
        ctx,
      );
      expect(timeoutRes.errorCode, 'TIMEOUT');

      // Cancelled token short-circuits immediately.
      final CancelToken cancelled = CancelToken()..cancel();
      final ToolExecutionResult cancelRes = await registry.execute(
        'memory_search',
        const <String, dynamic>{'query': 'valid'},
        ToolExecutionContext(cancelToken: cancelled),
      );
      expect(cancelRes.errorCode, 'CANCELLED');

      // memory_restore without store -> NOT_READY; missing blob -> NOT_FOUND.
      final ToolExecutionResult notReady = await registry.execute(
        'memory_restore',
        const <String, dynamic>{'ref': 'memory://dcp_000000000000'},
        ctx,
      );
      expect(notReady.errorCode, 'NOT_READY');

      final ToolExecutionResult notFound = await registry.execute(
        'memory_restore',
        const <String, dynamic>{'ref': 'memory://dcp_000000000000'},
        ToolExecutionContext(cancelToken: CancelToken(), blobStore: InMemoryBlobStore()),
      );
      expect(notFound.errorCode, 'NOT_FOUND');

      // ToolExecutionResult.toModelOutput serialization modes.
      expect(const ToolExecutionResult.success(summary: 'plain').toModelOutput(), 'plain');
      expect(
        const ToolExecutionResult.success(summary: 's', data: 'raw-string').toModelOutput(),
        'raw-string',
      );
      final Map<String, dynamic> mapOut = jsonDecode(
        const ToolExecutionResult.success(
          summary: 'ok',
          data: <String, dynamic>{'k': 1},
        ).toModelOutput(),
      ) as Map<String, dynamic>;
      expect(mapOut['ok'], isTrue);
      expect((mapOut['data'] as Map<String, dynamic>)['k'], 1);
      final Map<String, dynamic> errOut = jsonDecode(cancelRes.toModelOutput()) as Map<String, dynamic>;
      expect(errOut['ok'], isFalse);
      expect(errOut['code'], 'CANCELLED');
    });
  });

  group('3. DartSearchBackend query edge cases & fault paths', () {
    test('rejects empty/whitespace query, handles Serper, HTTP errors, timeouts & network errors', () async {
      final DartSearchBackend unconfigured = DartSearchBackend.fixed(const SearchConfig());
      await expectLater(
        unconfigured.search('   '),
        throwsA(isA<SearchBackendException>().having((SearchBackendException e) => e.code, 'code', 'BAD_ARGS')),
      );
      await expectLater(
        unconfigured.search('valid query'),
        throwsA(isA<SearchBackendException>().having((SearchBackendException e) => e.code, 'code', 'NOT_CONFIGURED')),
      );

      // evaluateStatus branches for cloudProxy & channel='cloud'
      expect(
        DartSearchBackend.fixed(
          const SearchConfig(
            provider: SearchProviderKind.cloudProxy,
            cloudBaseUrl: 'invalid-url',
          ),
        ).evaluateStatus().available,
        isFalse,
      );
      expect(
        DartSearchBackend.fixed(
          const SearchConfig(
            provider: SearchProviderKind.cloudProxy,
            cloudBaseUrl: 'https://api.example.com',
            cloudToken: '',
          ),
        ).evaluateStatus().available,
        isFalse,
      );
      expect(
        DartSearchBackend.fixed(
          const SearchConfig(
            provider: SearchProviderKind.none,
            cloudBaseUrl: 'https://api.example.com',
            cloudToken: 'tok',
            cloudEntitled: true,
          ),
        ).evaluateStatus(channel: 'cloud').available,
        isTrue,
      );

      // Serper BYOK success + header verification.
      String? seenApiKey;
      final DartSearchBackend serper = DartSearchBackend.fixed(
        const SearchConfig(provider: SearchProviderKind.serper, apiKey: 'serper-secret-key'),
        clientFactory: () => MockClient((http.Request req) async {
          seenApiKey = req.headers['X-API-KEY'];
          return http.Response(
            jsonEncode(<String, dynamic>{
              'organic': <Map<String, dynamic>>[
                <String, dynamic>{
                  'title': 'YNAU Official',
                  'link': 'https://www.ynau.edu.cn/',
                  'snippet': 'Yunnan Agricultural University',
                  'date': '2026-10-01',
                },
                <String, dynamic>{'title': 'Skip missing link'},
              ],
            }),
            200,
          );
        }),
      );
      final WebSearchResponse serperResp = await serper.search('YNAU');
      expect(seenApiKey, 'serper-secret-key');
      expect(serperResp.hits, hasLength(1));
      expect(serperResp.hits.first.publishedDate, '2026-10-01');

      // HTTP 401, 403, 429, 500, malformed JSON, non-object JSON.
      for (final (int status, String body, String expectedCode) in <(int, String, String)>[
        (401, 'bad key sk-secret-abc123456789', 'UNAUTHORIZED'),
        (403, '{"error":{"code":"FORBIDDEN","message":"nope"}}', 'FORBIDDEN'),
        (429, 'too many requests', 'RATE_LIMITED'),
        (500, 'server panic', 'UPSTREAM_ERROR'),
        (200, 'not-json', 'UPSTREAM_ERROR'),
        (200, '[1,2,3]', 'UPSTREAM_ERROR'),
      ]) {
        final DartSearchBackend failing = DartSearchBackend.fixed(
          const SearchConfig(
            provider: SearchProviderKind.tavily,
            apiKey: 'sk-secret-abc123456789',
          ),
          clientFactory: () => MockClient((_) async => http.Response(body, status)),
        );
        await expectLater(
          failing.search('test'),
          throwsA(
            isA<SearchBackendException>()
                .having((SearchBackendException e) => e.code, 'code', expectedCode)
                .having(
                  (SearchBackendException e) => e.message,
                  'message',
                  isNot(contains('sk-secret-abc123456789')),
                ),
          ),
        );
      }

      // Timeout & SocketException handling (on Brave GET & Tavily POST).
      final DartSearchBackend braveTimeout = DartSearchBackend.fixed(
        const SearchConfig(provider: SearchProviderKind.brave, apiKey: 'brave-key-xyz'),
        clientFactory: () => MockClient((_) async => throw TimeoutException('slow')),
      );
      await expectLater(
        braveTimeout.search('test'),
        throwsA(isA<SearchBackendException>().having((SearchBackendException e) => e.code, 'code', 'NETWORK')),
      );

      final DartSearchBackend postSocketErr = DartSearchBackend.fixed(
        const SearchConfig(provider: SearchProviderKind.tavily, apiKey: 'tavily-secret-xyz'),
        clientFactory: () => MockClient((_) async => throw const SocketException('dns failed')),
      );
      await expectLater(
        postSocketErr.search('test'),
        throwsA(isA<SearchBackendException>().having((SearchBackendException e) => e.code, 'code', 'NETWORK')),
      );
    });
  });

  group('4. AuthService & HttpAuthApi lifecycle, serverBaseUrl & concurrency', () {
    test('covers register, fetchMe, serverBaseUrl updates, notifyListeners, concurrent refresh & signOut cleanup', () async {
      final _FakeAuthAccountApi api = _FakeAuthAccountApi();
      final MemoryTokenVault vault = MemoryTokenVault();
      final AuthService auth = AuthService(
        api: api,
        vault: vault,
        baseUrl: 'http://127.0.0.1:8080/',
      );
      addTearDown(auth.dispose);

      int notifications = 0;
      auth.addListener(() => notifications += 1);

      expect(auth.serverBaseUrl, 'http://127.0.0.1:8080');
      auth.setServerBaseUrl('https://cloud.ynau.example.com///');
      expect(auth.serverBaseUrl, 'https://cloud.ynau.example.com');
      expect(notifications, 1);

      // No-op on empty or identical URL.
      auth.setServerBaseUrl('   ');
      auth.setServerBaseUrl('https://cloud.ynau.example.com');
      expect(notifications, 1);

      // Register fires notifyListeners, persists tokens, and runs fetchMe.
      await auth.register(email: 'fan@ynau.edu.cn', password: 'pw', inviteCode: 'VIP');
      expect(auth.signedIn, isTrue);
      expect(auth.maskedEmail, 'f***@ynau.edu.cn');
      expect(auth.profile?.planActive, isTrue);
      expect(auth.profile?.planCode, 'pro-yearly');
      expect(await vault.read(kAuthAccessTokenKey), 'reg-acc-1');
      expect(notifications, greaterThanOrEqualTo(3));

      // fetchMe exception degrades silently without losing profile/sign-in.
      api.throwOnFetchMe = true;
      final AccountProfile? retained = await auth.refreshProfile();
      expect(retained?.planCode, 'pro-yearly');
      api.throwOnFetchMe = false;

      // Concurrent forceRefresh calls & logout cleanup even when server logout fails.
      api.pendingRefresh = Completer<AuthTokens>();
      final Future<String?> f1 = auth.accessToken(forceRefresh: true);
      final Future<String?> f2 = auth.accessToken(forceRefresh: true);
      api.pendingRefresh!.complete(
        const AuthTokens(accessToken: 'conc-acc', refreshToken: 'conc-ref'),
      );
      api.pendingRefresh = null;
      expect(await f1, 'conc-acc');
      expect(await f2, 'conc-acc');

      api.throwOnLogout = true;
      await auth.signOut();
      expect(auth.signedIn, isFalse);
      expect(auth.profile, isNull);
      expect(await vault.read(kAuthAccessTokenKey), isNull);
      expect(await vault.read(kAuthRefreshTokenKey), isNull);

      // Non-AuthAccountApi rejects register cleanly with UNSUPPORTED.
      final AuthService basicAuth = AuthService(api: _BasicOnlyAuthApi(), vault: MemoryTokenVault());
      addTearDown(basicAuth.dispose);
      await expectLater(
        basicAuth.register(email: 'a@b.com', password: '123'),
        throwsA(isA<AuthException>().having((AuthException e) => e.code, 'code', 'UNSUPPORTED')),
      );
    });

    test('HttpAuthApi executes register, login, fetchMe, refresh & error mapping against loopback HttpServer', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((HttpRequest req) async {
          final String body = await utf8.decoder.bind(req).join();
          req.response.headers.contentType = ContentType.json;
          if (req.uri.path == '/api/v1/auth/register') {
            final Map<String, dynamic> payload = jsonDecode(body) as Map<String, dynamic>;
            if (payload['invite_code'] == 'BAD') {
              req.response.statusCode = 403;
              req.response.write(jsonEncode(<String, dynamic>{
                'error': <String, dynamic>{'code': 'INVITE_REQUIRED', 'message': 'invite needed'},
              }));
            } else if (payload['email'] == 'dup@ynau.edu.cn') {
              req.response.statusCode = 409;
              req.response.write(jsonEncode(<String, dynamic>{
                'error': <String, dynamic>{'code': 'EMAIL_EXISTS'},
              }));
            } else {
              req.response.statusCode = 201;
              req.response.write(jsonEncode(<String, dynamic>{
                'data': <String, dynamic>{
                  'access_token': 'srv-acc-1',
                  'refresh_token': 'srv-ref-1',
                },
              }));
            }
          } else if (req.uri.path == '/api/v1/me') {
            req.response.statusCode = 200;
            req.response.write(jsonEncode(<String, dynamic>{
              'data': <String, dynamic>{
                'email': 'u@ynau.edu.cn',
                'entitlement': <String, dynamic>{
                  'active': true,
                  'plan_code': 'semester',
                  'expires_at': '2027-02-01',
                },
              },
            }));
          } else if (req.uri.path == '/api/v1/auth/login') {
            req.response.statusCode = 401;
            req.response.write(jsonEncode(<String, dynamic>{
              'error': <String, dynamic>{'message': 'bad password'},
            }));
          } else {
            req.response.statusCode = 204;
          }
          await req.response.close();
        });

        final String baseUrl = 'http://127.0.0.1:${server.port}';
        final HttpAuthApi httpApi = HttpAuthApi(baseUrl: baseUrl);

        final AuthTokens reg = await httpApi.register(
          email: 'u@ynau.edu.cn',
          password: 'pw',
          inviteCode: 'OK',
        );
        expect(reg.accessToken, 'srv-acc-1');

        final AccountProfile? me = await httpApi.fetchMe(accessToken: reg.accessToken);
        expect(me?.email, 'u@ynau.edu.cn');
        expect(me?.planActive, isTrue);
        expect(me?.planCode, 'semester');

        await expectLater(
          httpApi.register(email: 'u@ynau.edu.cn', password: 'pw', inviteCode: 'BAD'),
          throwsA(isA<AuthException>().having((AuthException e) => e.code, 'code', 'INVITE_REQUIRED')),
        );
        await expectLater(
          httpApi.register(email: 'dup@ynau.edu.cn', password: 'pw'),
          throwsA(isA<AuthException>().having((AuthException e) => e.code, 'code', 'EMAIL_EXISTS')),
        );
        await expectLater(
          httpApi.login(email: 'u@ynau.edu.cn', password: 'wrong'),
          throwsA(isA<AuthException>().having((AuthException e) => e.code, 'code', 'WRONG_CREDENTIALS')),
        );
        await httpApi.logout(accessToken: reg.accessToken);
      }, _RealHttpOverrides());
    });
  });

  group('5. AppBrandConfig & BrandRegistry white-label switching & feature flags', () {
    test('covers BrandFeatureFlags JSON/equality, SchoolProfile host matching, AppBrandConfig overrides & BrandRegistry', () {
      const BrandFeatureFlags flagsA = BrandFeatureFlags(
        enableCampusAdapter: true,
        enablePaperWorkbench: false,
        enableKnowledgePacks: true,
        enableCloudSync: false,
      );
      final BrandFeatureFlags flagsRoundtrip = BrandFeatureFlags.fromJson(flagsA.toJson());
      expect(flagsRoundtrip, flagsA);
      expect(flagsRoundtrip.hashCode, flagsA.hashCode);
      expect(
        flagsA.copyWith(enablePaperWorkbench: true).enablePaperWorkbench,
        isTrue,
      );

      final SchoolProfile custom = SchoolProfile.generic.copyWith(
        id: 'kmu',
        displayName: 'Kunming Demo Univ',
        appName: 'KMU Window',
        exportFilePrefix: 'KMU Window',
        campusDomainSuffix: '.kmu.edu.cn.',
        allowedCampusDomains: const <String>['portal.kmu.edu.cn'],
        portalEntryUrl: 'https://portal.kmu.edu.cn',
        campusAdapterId: 'campus_kmu',
      );
      expect(custom.matchesCampusHost('sub.kmu.edu.cn'), isTrue);
      expect(custom.matchesCampusHost('kmu.edu.cn'), isTrue);
      expect(custom.matchesCampusHost('evil-kmu.edu.cn'), isFalse);
      expect(custom.matchesCampusHost('  '), isFalse);
      expect(custom == custom.copyWith(), isTrue);
      expect(custom.hashCode, custom.copyWith().hashCode);

      final AppBrandConfig cfg = AppBrandConfig.fromProfile(
        custom,
        appNameOverride: 'Override Name',
        featureOverrides: flagsA,
        supportUrl: 'https://help.kmu.edu.cn',
        privacyPolicyUrl: 'https://help.kmu.edu.cn/privacy',
      );
      expect(cfg.appName, 'Override Name');
      expect(cfg.enableCampusAdapter, isTrue);
      expect(cfg.enablePaperWorkbench, isFalse);
      expect(cfg.timetableIcsFileName('2026-2027-1'), 'KMU Window-课表-2026-2027-1.ics');
      expect(cfg.backupFileName('20261229'), 'KMU Window-backup-20261229.ynbackup');
      final AppBrandConfig cleared = cfg.copyWith(
        clearAppNameOverride: true,
        clearFeatureOverrides: true,
      );
      expect(cleared.appName, 'KMU Window');
      expect(cleared.enablePaperWorkbench, isTrue);

      final BrandRegistry registry = BrandRegistry.withDefaults();
      registry.register(custom);
      expect(registry.activate('kmu').id, 'kmu');
      expect(registry.activeConfig.schoolId, 'kmu');
      expect(registry.unregister('kmu'), isTrue);
      // Unregistering active profile falls back to first remaining profile ('generic').
      expect(registry.activeProfile.id, 'generic');
      expect(registry.resolveOrGeneric('unknown-id').schoolId, 'generic');
      expect(registry.resolveOrGeneric('ynau').schoolId, 'ynau');
      expect(() => registry.activate('does-not-exist'), throwsStateError);
    });
  });

  group('6. SecureSecretBackend & FlutterSecureStorageClient fault degradation', () {
    test('handles corrupted/missing stored payloads cleanly without leaking plaintext', () async {
      final InMemorySecureStorageClient client = InMemorySecureStorageClient(
        initialValues: const <String, String>{'byok_api_key': 'sk-plain-never-leak'},
      );
      final SecureStorageSecretBackend backend = SecureStorageSecretBackend(
        client: client,
        backendName: 'test-keystore',
      );

      // Missing key returns set: false.
      final SecureSecretStatus missing = await backend.status('missing_key');
      expect(missing.present, isFalse);
      expect(missing.masked, isEmpty);

      // Inject read failure -> status reports broken: true without throwing; get throws STORAGE.
      client.failReads = true;
      final SecureSecretStatus brokenStatus = await backend.status('byok_api_key');
      expect(brokenStatus.broken, isTrue);
      expect(brokenStatus.masked, '****');
      expect(brokenStatus.toString(), isNot(contains('sk-plain-never-leak')));

      await expectLater(
        backend.get('byok_api_key'),
        throwsA(isA<SecretException>().having((SecretException e) => e.code, 'code', 'STORAGE')),
      );

      // preload() tolerates readAll failure gracefully.
      await backend.preload();

      // delete clears broken state even if read throws.
      client.failReads = false;
      expect(await backend.delete('byok_api_key'), isTrue);
      expect((await backend.status('byok_api_key')).present, isFalse);

      // degradeOnWriteFailure: false throws STORAGE when write fails.
      client.failWrites = true;
      final SecureStorageSecretBackend strictBackend = SecureStorageSecretBackend(
        client: client,
        degradeOnWriteFailure: false,
      );
      await expectLater(
        strictBackend.save('strict_key', 'sk-strict-value'),
        throwsA(isA<SecretException>().having((SecretException e) => e.code, 'code', 'STORAGE')),
      );

      // MemorySecretBackend sync + async paths never expose plaintext in toString().
      final MemorySecretBackend mem = MemorySecretBackend(degraded: true);
      final SecureSecretStatus memSaved = await mem.save('k1', 'sk-memory-secret-9999');
      expect(memSaved.degraded, isTrue);
      expect(mem.toString(), isNot(contains('sk-memory-secret-9999')));
      expect(await mem.get('k1'), 'sk-memory-secret-9999');
      expect(await mem.delete('k1'), isTrue);
      expect(mem.getSecret(key: 'bad key!', dbPath: '')['ok'], isFalse);
    });

    test('FlutterSecureStorageClient ignores corrupted .dpapi entries during readAll', () async {
      final Directory tempSecrets =
          Directory.systemTemp.createTempSync('ynau_dpapi_test_');
      addTearDown(() {
        if (tempSecrets.existsSync()) {
          tempSecrets.deleteSync(recursive: true);
        }
      });

      const MethodChannel channel = MethodChannel('yunong/secure_storage');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        final Map<dynamic, dynamic> args =
            (call.arguments as Map<dynamic, dynamic>?) ?? const <dynamic, dynamic>{};
        if (call.method == 'protect') {
          final Uint8List bytes = args['bytes'] as Uint8List;
          return Uint8List.fromList(<int>[0xAA, ...bytes]);
        }
        if (call.method == 'unprotect') {
          final Uint8List bytes = args['bytes'] as Uint8List;
          if (bytes.isEmpty || bytes.first != 0xAA) {
            throw PlatformException(code: 'DPAPI_UNPROTECT_FAILED', message: 'corrupt');
          }
          return Uint8List.fromList(bytes.sublist(1));
        }
        if (call.method == 'write' || call.method == 'delete') {
          return null;
        }
        if (call.method == 'readAll') {
          return <String, String>{};
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final FlutterSecureStorageClient client = FlutterSecureStorageClient(
        channel: channel,
        secretsDirProvider: () => tempSecrets.path,
      );
      await client.write(key: 'good_key', value: 'sk-good-12345');
      // Write a corrupted .dpapi file alongside valid entry (on Windows).
      File('${tempSecrets.path}${Platform.pathSeparator}corrupt.dpapi')
          .writeAsBytesSync(<int>[0x00, 0x01, 0x02]);

      final Map<String, String> all = await client.readAll();
      if (Platform.isWindows) {
        expect(all['good_key'], 'sk-good-12345');
        expect(await client.read(key: 'good_key'), 'sk-good-12345');
      }
      await client.delete(key: 'good_key');
    });
  });

  group('7. ModelSelector widget interactions (wide & compact)', () {
    testWidgets('opens provider/model/effort sheets and triggers callbacks', (WidgetTester tester) async {
      setTestWindow(tester, 1280, 800);
      String? pickedProvider;
      String? pickedModel;
      String? pickedEffort;
      bool usedCloud = false;

      const List<ProviderConfig> providers = <ProviderConfig>[
        ProviderConfig(
          id: 'p1',
          name: 'DeepSeek',
          baseUrl: 'https://api.deepseek.com',
          models: <String>['deepseek-flash', 'deepseek-v4-pro'],
        ),
        ProviderConfig(
          id: 'p2',
          name: 'CustomOpenAI',
          baseUrl: 'https://api.openai.com',
          models: <String>['GPT6.1Sol'],
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: ModelSelector(
                providers: providers,
                activeProviderId: 'p1',
                models: const <String>['deepseek-flash', 'deepseek-v4-pro'],
                model: 'deepseek-flash',
                effort: 'auto',
                signedIn: false,
                onProviderChanged: (String v) => pickedProvider = v,
                onModelChanged: (String v) => pickedModel = v,
                onEffortChanged: (String v) => pickedEffort = v,
                onUseCloud: () => usedCloud = true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open sheet -> pick model -> pick effort -> tap cloud row.
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('模型'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('deepseek-v4-pro'));
      await tester.pumpAndSettle();
      expect(pickedModel, 'deepseek-v4-pro');

      await tester.tap(find.text('推理等级'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('高'));
      await tester.pumpAndSettle();
      expect(pickedEffort, 'high');

      await tester.tap(find.text('供应商'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('CustomOpenAI'));
      await tester.pumpAndSettle();
      expect(pickedProvider, 'p2');

      await tester.tap(find.text('套餐通道'));
      await tester.pumpAndSettle();
      expect(usedCloud, isTrue);

      // Compact width (<600) with empty providers renders cleanly.
      setTestWindow(tester, 400, 800);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: Center(child: ModelSelector())),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('model-selector-button')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('8. Practical UX budget metrics', () {
    testWidgets('UX budget (1): 60-chunk burst SSE coalescing keeps LiteMarkdownView rebuilds well below 60', (WidgetTester tester) async {
      setTestWindow(tester, 1280, 800);
      late bool Function(String) emitChunk;
      final _BurstChatBackend backend = _BurstChatBackend((bool Function(String) onChunk) {
        emitChunk = onChunk;
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatPage(
              service: ChatService(backend: backend),
              secretService: SecretService(backend: _ReadySecretBackend(), dbPath: ''),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('composer-input')), 'Stream burst test');
      await tester.tap(find.byKey(const Key('send-button')));
      await tester.pump();

      int mdRebuilds = 0;
      final void Function(Element, bool)? prevHook = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
        if (element.widget is LiteMarkdownView) {
          mdRebuilds += 1;
        }
        prevHook?.call(element, builtOnce);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = prevHook);

      final StringBuffer expected = StringBuffer();
      for (int i = 0; i < 60; i++) {
        final String token = 'c$i ';
        expected.write(token);
        emitChunk(jsonEncode(<String, dynamic>{'type': 'delta', 'text': token}));
      }
      // Pump 1 frame (leading-edge flush), then 40ms (trailing coalesced flush), then done.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      emitChunk(jsonEncode(<String, dynamic>{'type': 'done', 'finish': 'stop'}));
      await tester.pumpAndSettle();

      final String allText = _collectRichText(tester);
      expect(allText, contains('c0 '));
      expect(allText, contains('c59 '));
      expect(mdRebuilds, lessThanOrEqualTo(10));
      // ignore: avoid_print
      print('[UX_BUDGET] 60-chunk burst SSE -> LiteMarkdownView rebuilds = $mdRebuilds (budget <= 10)');
    });

    test('UX budget (2): encrypted KB FTS5 query latency on 100 entries', () async {
      final Directory tempDir =
          Directory.systemTemp.createTempSync('ynau_kb_ux_budget_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final PersonalDatabase personalDb = PersonalDatabase.openInMemory();
      addTearDown(personalDb.close);
      final KbCrypto crypto = KbCrypto();
      final SimpleKeyPair keyPair = await crypto.generateTestKeyPair(
        seed: List<int>.generate(32, (int i) => i + 5),
      );
      final KbPackEngine engine = KbPackEngine(
        personalDb: personalDb,
        secureStorage: InMemorySecureStorageClient(),
        kbDir: tempDir.path,
        crypto: crypto,
      );
      addTearDown(engine.dispose);

      final List<KbEntry> entries = List<KbEntry>.generate(
        100,
        (int i) => KbEntry(
          entryId: 'kb-entry-$i',
          version: i + 1,
          category: 'agronomy',
          title: i == 77
              ? 'Yunnan Plateau Rice Blast Prevention Guide #$i'
              : 'Crop Physiology Monograph Chapter $i',
          content: i == 77
              ? 'Detailed protocol for Magnaporthe oryzae management in Yunnan highland rice fields.'
              : 'Standard agronomic reference note number $i covering soil moisture and nitrogen.',
          sourceRef: 'ynau://doc/$i',
          tags: i == 77 ? 'rice,blast,yunnan' : 'soil,nitrogen',
          deleted: false,
          updatedAt: '2026-12-29T00:00:00Z',
        ),
      );
      final KbDiffPayload diff = await crypto.signDiffForTest(
        keyPair: keyPair,
        packId: 'ux-bench-pack',
        fromVersion: 0,
        latestVersion: 100,
        keyVersion: 1,
        entries: entries,
      );
      final KbLease lease = KbLease(
        packId: 'ux-bench-pack',
        keyVersion: 1,
        dekB64: base64Encode(List<int>.filled(32, 0x2A)),
        leaseExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        ttlHours: 1,
      );
      await engine.applySignedDiff(diff, lease: lease);

      final Stopwatch sw = Stopwatch()..start();
      final List<KbSearchHit> hits = await engine.search('ux-bench-pack', 'Magnaporthe highland');
      sw.stop();

      expect(hits, isNotEmpty);
      expect(hits.first.entryId, 'kb-entry-77');
      expect(sw.elapsedMilliseconds, lessThan(500));
      // ignore: avoid_print
      print('[UX_BUDGET] Encrypted KB FTS5 query (100 entries) = ${sw.elapsedMicroseconds / 1000.0} ms (budget < 500 ms)');
    });

    test('UX budget (3): 200-turn DCP compaction wall time', () {
      final PersonalDatabase db = PersonalDatabase.openInMemory();
      addTearDown(db.close);
      final DcpContextCompactor compactor = DcpContextCompactor(
        config: const DcpConfig(
          contextWindowTokens: 4096,
          thresholdRatio: 0.70,
          headroomTokens: 1024,
          maxSummaryTokens: 1024,
          keepTailMessages: 6,
          maxToolOutputChars: 600,
        ),
        blobStore: PersonalDbBlobStore(db),
      );

      final List<DcpMessage> messages = <DcpMessage>[
        const DcpMessage(role: 'system', content: 'System prompt'),
      ];
      for (int t = 1; t <= 200; t++) {
        messages.add(DcpMessage(role: 'user', content: 'Question $t about Yunnan agriculture and soil pH.'));
        if (t % 20 == 0) {
          messages.add(
            DcpMessage(
              role: 'tool',
              toolName: 'memory_search',
              content: List<String>.filled(30, 'Tool result line $t. ').join(),
            ),
          );
        }
        messages.add(DcpMessage(role: 'assistant', content: 'Answer $t summarizing crop metrics.'));
      }

      final Stopwatch sw = Stopwatch()..start();
      final DcpCompactionResult pruned = compactor.pruneOversizedToolOutputs(messages);
      final DcpCompactionResult compacted = compactor.compact(pruned.messages);
      sw.stop();

      expect(compacted.compacted, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(2000));
      // ignore: avoid_print
      print('[UX_BUDGET] 200-turn DCP prune+compact = ${sw.elapsedMicroseconds / 1000.0} ms (budget < 2000 ms)');
    });
  });
}
