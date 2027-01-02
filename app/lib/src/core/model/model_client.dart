// Pure-Dart streaming HTTP client for BYOK direct and Cloud Plan proxy calls.
//
// Features:
// - Injectable `http.Client Function()` for deterministic unit/integration tests.
// - Cooperative `CancelToken` that immediately aborts active HTTP connections.
// - Persistent idle deadline (reset on every incoming byte chunk) plus
//   first-byte timeout.
// - Strict HTTP 4xx/5xx sanitization (never leaks API keys, Bearer tokens, or
//   raw HTML error pages) and non-SSE Content-Type detection.

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../l10n/strings.dart';
import '../chat_service.dart';
import 'protocol_adapter.dart';
import 'sse_framer.dart';

/// Cooperative cancellation token shared across HTTP requests and tool calls.
class CancelToken {
  bool _cancelled = false;
  final Completer<void> _completer = Completer<void>();
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;
  Future<void> get whenCancelled => _completer.future;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    if (!_completer.isCompleted) {
      _completer.complete();
    }
    final List<void Function()> snapshot = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final void Function() listener in snapshot) {
      try {
        listener();
      } on Object {
        // Best-effort abort; never let one listener block others.
      }
    }
  }
}

/// Timeout configuration for model HTTP streaming.
class ModelTimeouts {
  const ModelTimeouts({
    this.connect = const Duration(seconds: 15),
    this.firstByte = const Duration(seconds: 30),
    this.idle = const Duration(seconds: 30),
  });

  final Duration connect;
  final Duration firstByte;
  final Duration idle;
}

/// Sanitizes an upstream error body so API keys, Bearer tokens, and raw HTML
/// pages are never exposed to users or diagnostics.
String sanitizeUpstreamError(
  String raw, {
  Iterable<String> secrets = const <String>[],
  int maxLength = 240,
}) {
  String cleaned = raw.trim();
  if (cleaned.isEmpty) {
    return '上游服务返回错误';
  }

  // Try extracting structured JSON error message first.
  try {
    final Object? decoded = jsonDecode(cleaned);
    if (decoded is Map<String, dynamic>) {
      final Object? errObj = decoded['error'];
      if (errObj is Map<String, dynamic> && errObj['message'] is String) {
        cleaned = (errObj['message'] as String).trim();
      } else if (decoded['message'] is String) {
        cleaned = (decoded['message'] as String).trim();
      }
    }
  } on FormatException {
    // Not JSON; fall through to raw text/HTML sanitization.
  }

  // Reject raw HTML error pages (e.g. nginx 502 / Cloudflare HTML).
  final String lower = cleaned.toLowerCase();
  if (lower.contains('<!doctype html') ||
      lower.contains('<html') ||
      lower.contains('<head>') ||
      lower.contains('<body')) {
    return '上游返回了异常网页响应，请稍后重试';
  }

  // Redact any known secret values first.
  for (final String secret in secrets) {
    if (secret.isNotEmpty) {
      cleaned = cleaned.replaceAll(secret, '[REDACTED]');
    }
  }

  // Redact common secret patterns (OpenAI/Anthropic/DeepSeek keys & Bearer tokens).
  cleaned = cleaned.replaceAll(
    RegExp(r'Bearer\s+[A-Za-z0-9._\-+/=]+', caseSensitive: false),
    'Bearer [REDACTED]',
  );
  cleaned = cleaned.replaceAll(
    RegExp(r'\bsk-[A-Za-z0-9_\-]{4,}'),
    '[REDACTED]',
  );
  cleaned = cleaned.replaceAll(
    RegExp(r'\bAIza[0-9A-Za-z_\-]{10,}'),
    '[REDACTED]',
  );
  cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();

  if (cleaned.length > maxLength) {
    cleaned = '${cleaned.substring(0, maxLength)}…';
  }
  return cleaned.isEmpty ? '上游服务返回错误' : cleaned;
}

/// Maps HTTP status codes to normalized error codes.
String mapHttpStatusToErrorCode(int statusCode, {String? body}) {
  if (body != null && body.isNotEmpty) {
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
  }
  return switch (statusCode) {
    401 => 'UNAUTHORIZED',
    402 => 'QUOTA_EXCEEDED',
    403 => 'UNAUTHORIZED',
    408 || 504 => 'UPSTREAM_TIMEOUT',
    413 => 'MESSAGE_TOO_LARGE',
    429 => 'RATE_LIMITED',
    _ => 'UPSTREAM_ERROR',
  };
}

/// Resolves the cloud plan streaming endpoint `/api/v1/chat/stream`.
Uri resolveCloudStreamEndpoint(String cloudBaseUrl) {
  String base = cloudBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  if (base.endsWith('/api/v1/chat/stream')) {
    return Uri.parse(base);
  }
  if (base.endsWith('/api/v1')) {
    base = base.substring(0, base.length - '/api/v1'.length);
  }
  return Uri.parse('$base/api/v1/chat/stream');
}

/// Pure-Dart streaming model HTTP client (BYOK direct + Cloud Plan proxy).
class ModelClient {
  ModelClient({
    http.Client Function()? clientFactory,
    this.timeouts = const ModelTimeouts(),
    this.adapter = const ProtocolAdapter(),
    this.sseFramer = const SseFramer(),
  }) : _clientFactory = clientFactory ?? http.Client.new;

  final http.Client Function() _clientFactory;
  final ModelTimeouts timeouts;
  final ProtocolAdapter adapter;
  final SseFramer sseFramer;

  static const int _maxErrorBodyBytes = 16 * 1024;

  /// Streams a direct BYOK model round using one of the 3 supported protocols.
  Stream<ModelStreamEvent> streamDirect({
    required ChatProtocol protocol,
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<ProtocolMessage> messages,
    List<ProtocolToolSpec> tools = const <ProtocolToolSpec>[],
    String? toolChoice,
    int? maxOutputTokens,
    CancelToken? cancelToken,
  }) async* {
    if (apiKey.trim().isEmpty) {
      yield const ModelErrorEvent(
        code: 'UNAUTHORIZED',
        message: '未配置 API Key',
      );
      return;
    }
    if (baseUrl.trim().isEmpty) {
      yield const ModelErrorEvent(
        code: 'BAD_INPUT',
        message: '未配置模型服务地址（base_url）',
      );
      return;
    }
    if (protocol == ChatProtocol.anthropic &&
        !supportsAnthropicProtocol(baseUrl)) {
      yield const ModelErrorEvent(
        code: 'BAD_INPUT',
        message: '当前 base_url 不支持 Anthropic Messages 协议',
      );
      return;
    }
    if (protocol == ChatProtocol.gemini &&
        !supportsGeminiProtocol(baseUrl)) {
      yield const ModelErrorEvent(
        code: 'BAD_INPUT',
        message: ProtocolS.geminiUnsupportedBaseUrl,
      );
      return;
    }

    final ProtocolHttpRequest prepared = adapter.buildRequest(
      protocol: protocol,
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      messages: messages,
      tools: tools,
      toolChoice: toolChoice,
      maxOutputTokens: maxOutputTokens,
    );
    final ProtocolStreamParser parser = adapter.createParser(protocol);

    yield* _executeSseStream(
      uri: prepared.uri,
      headers: prepared.headers,
      bodyBytes: utf8.encode(jsonEncode(prepared.body)),
      secrets: <String>[apiKey],
      cancelToken: cancelToken,
      parseFrame: parser.parseFrame,
      onStreamFinish: parser.finish,
    );
  }

  /// Streams a Cloud Plan proxy turn (`POST <serverUrl>/api/v1/chat/stream`).
  Stream<ModelStreamEvent> streamCloud({
    required String cloudBaseUrl,
    required String cloudToken,
    required Map<String, dynamic> requestBody,
    CancelToken? cancelToken,
  }) async* {
    if (cloudToken.trim().isEmpty) {
      yield const ModelErrorEvent(
        code: 'UNAUTHORIZED',
        message: '未登录套餐账号或访问令牌为空',
      );
      return;
    }
    if (cloudBaseUrl.trim().isEmpty) {
      yield const ModelErrorEvent(
        code: 'BAD_INPUT',
        message: '未配置套餐服务端地址',
      );
      return;
    }

    final Uri uri = resolveCloudStreamEndpoint(cloudBaseUrl);
    final _CloudSseParser parser = _CloudSseParser();

    yield* _executeSseStream(
      uri: uri,
      headers: <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        'Authorization': 'Bearer $cloudToken',
      },
      bodyBytes: utf8.encode(jsonEncode(requestBody)),
      secrets: <String>[cloudToken],
      cancelToken: cancelToken,
      parseFrame: parser.parseFrame,
      onStreamFinish: parser.finish,
    );
  }

  Stream<ModelStreamEvent> _executeSseStream({
    required Uri uri,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    required List<String> secrets,
    required CancelToken? cancelToken,
    required List<ModelStreamEvent> Function(SseFrame frame) parseFrame,
    required List<ModelStreamEvent> Function() onStreamFinish,
  }) {
    final StreamController<ModelStreamEvent> controller =
        StreamController<ModelStreamEvent>();
    http.Client? activeClient;
    bool clientClosed = false;
    bool streamCancelled = false;

    void closeClient() {
      if (!clientClosed) {
        clientClosed = true;
        activeClient?.close();
      }
    }

    bool isAborted() => streamCancelled || cancelToken?.isCancelled == true;

    Future<void> run() async {
      if (isAborted()) {
        if (!controller.isClosed) {
          await controller.close();
        }
        return;
      }

      final http.Client client = _clientFactory();
      activeClient = client;

      void onCancel() {
        closeClient();
      }

      cancelToken?.addListener(onCancel);

      try {
        final http.Request request = http.Request('POST', uri)
          ..headers.addAll(headers)
          ..bodyBytes = bodyBytes;

        final http.StreamedResponse response;
        try {
          response = await client.send(request).timeout(timeouts.firstByte);
        } on TimeoutException {
          if (cancelToken?.isCancelled != true && !controller.isClosed) {
            controller.add(
              const ModelErrorEvent(
                code: 'UPSTREAM_TIMEOUT',
                message: '上游响应超时，请稍后重试',
              ),
            );
          }
          return;
        } on Object catch (err) {
          if (cancelToken?.isCancelled == true) {
            return;
          }
          if (!controller.isClosed) {
            controller.add(
              ModelErrorEvent(
                code: 'UPSTREAM_ERROR',
                message: sanitizeUpstreamError(
                  err.toString(),
                  secrets: secrets,
                ),
              ),
            );
          }
          return;
        }

        if (cancelToken?.isCancelled == true) {
          return;
        }

        if (response.statusCode < 200 || response.statusCode >= 300) {
          final String errBody = await _readBoundedBody(
            response.stream,
            maxBytes: _maxErrorBodyBytes,
            timeout: timeouts.idle,
          );
          final String code = mapHttpStatusToErrorCode(
            response.statusCode,
            body: errBody,
          );
          final String message = sanitizeUpstreamError(
            errBody,
            secrets: secrets,
          );
          if (!controller.isClosed) {
            controller.add(ModelErrorEvent(code: code, message: message));
          }
          return;
        }

        final String contentType =
            (response.headers['content-type'] ?? '').toLowerCase();
        if (!contentType.contains('text/event-stream')) {
          final String preview = await _readBoundedBody(
            response.stream,
            maxBytes: 2048,
            timeout: timeouts.idle,
          );
          final String sanitized = sanitizeUpstreamError(
            preview,
            secrets: secrets,
          );
          if (!controller.isClosed) {
            controller.add(
              ModelErrorEvent(
                code: 'UPSTREAM_ERROR',
                message:
                    '上游未返回事件流（Content-Type: ${contentType.isEmpty ? "未知" : contentType}）：$sanitized',
              ),
            );
          }
          return;
        }

        // Pump response bytes through a persistent idle timeout watchdog and
        // the incremental UTF-8-safe SseFramer.
        final Stream<List<int>> guardedBytes = _withIdleTimeout(
          response.stream,
          idleTimeout: timeouts.idle,
          onTimeout: closeClient,
        );

        bool sawTerminal = false;
        await for (final SseFrame frame in guardedBytes.transform(sseFramer)) {
          if (cancelToken?.isCancelled == true) {
            return;
          }
          final List<ModelStreamEvent> events = parseFrame(frame);
          for (final ModelStreamEvent event in events) {
            if (cancelToken?.isCancelled == true || controller.isClosed) {
              return;
            }
            controller.add(event);
            if (event is ModelDoneEvent || event is ModelErrorEvent) {
              sawTerminal = true;
            }
          }
          if (sawTerminal || frame.isDone) {
            break;
          }
        }

        if (!sawTerminal && cancelToken?.isCancelled != true) {
          for (final ModelStreamEvent event in onStreamFinish()) {
            if (cancelToken?.isCancelled == true || controller.isClosed) {
              return;
            }
            controller.add(event);
          }
        }
      } on TimeoutException {
        if (cancelToken?.isCancelled != true && !controller.isClosed) {
          controller.add(
            const ModelErrorEvent(
              code: 'UPSTREAM_TIMEOUT',
              message: '上游流式响应空闲超时',
            ),
          );
        }
      } on SseFrameException catch (err) {
        if (cancelToken?.isCancelled != true && !controller.isClosed) {
          controller.add(
            ModelErrorEvent(code: 'UPSTREAM_ERROR', message: err.message),
          );
        }
      } on Object catch (err) {
        if (cancelToken?.isCancelled != true && !controller.isClosed) {
          controller.add(
            ModelErrorEvent(
              code: 'UPSTREAM_ERROR',
              message: sanitizeUpstreamError(err.toString(), secrets: secrets),
            ),
          );
        }
      } finally {
        cancelToken?.removeListener(onCancel);
        closeClient();
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }

    controller.onListen = () {
      unawaited(run());
    };
    controller.onCancel = () {
      streamCancelled = true;
      closeClient();
    };
    return controller.stream;
  }

  Stream<List<int>> _withIdleTimeout(
    Stream<List<int>> source, {
    required Duration idleTimeout,
    required void Function() onTimeout,
  }) {
    final StreamController<List<int>> out = StreamController<List<int>>();
    StreamSubscription<List<int>>? sub;
    Timer? timer;

    void resetTimer() {
      timer?.cancel();
      timer = Timer(idleTimeout, () {
        onTimeout();
        if (!out.isClosed) {
          out.addError(TimeoutException('SSE idle timeout', idleTimeout));
          unawaited(sub?.cancel());
          unawaited(out.close());
        }
      });
    }

    out.onListen = () {
      resetTimer();
      sub = source.listen(
        (List<int> chunk) {
          resetTimer();
          if (!out.isClosed) {
            out.add(chunk);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          timer?.cancel();
          if (!out.isClosed) {
            out.addError(error, stackTrace);
          }
        },
        onDone: () {
          timer?.cancel();
          if (!out.isClosed) {
            unawaited(out.close());
          }
        },
        cancelOnError: true,
      );
    };
    out.onCancel = () {
      timer?.cancel();
      return sub?.cancel();
    };
    return out.stream;
  }

  Future<String> _readBoundedBody(
    Stream<List<int>> stream, {
    required int maxBytes,
    required Duration timeout,
  }) async {
    final List<int> collected = <int>[];
    try {
      await for (final List<int> chunk in stream.timeout(timeout)) {
        final int remaining = maxBytes - collected.length;
        if (remaining <= 0) {
          break;
        }
        if (chunk.length <= remaining) {
          collected.addAll(chunk);
        } else {
          collected.addAll(chunk.sublist(0, remaining));
          break;
        }
      }
    } on Object {
      // Best-effort read of error body.
    }
    return utf8.decode(collected, allowMalformed: true);
  }
}

/// Parses SSE frames emitted by Yunong's Cloud Plan proxy (`/api/v1/chat/stream`).
class _CloudSseParser {
  bool _doneEmitted = false;
  bool _errorEmitted = false;

  List<ModelStreamEvent> parseFrame(SseFrame frame) {
    final List<ModelStreamEvent> out = <ModelStreamEvent>[];
    if (frame.isDone) {
      return finish();
    }
    Object? decoded;
    try {
      decoded = jsonDecode(frame.data);
    } on FormatException {
      return out;
    }
    if (decoded is! Map<String, dynamic>) {
      return out;
    }
    final String type = (decoded['type'] as String?) ?? frame.event ?? '';
    switch (type) {
      case 'meta':
        out.add(
          ModelMetaEvent(
            requestId: decoded['request_id'] as String?,
            model: decoded['model'] as String?,
          ),
        );
      case 'delta':
        final Object? text = decoded['text'];
        if (text is String && text.isNotEmpty) {
          out.add(ModelDeltaEvent(text));
        }
      case 'usage':
        final Object? usage = decoded['usage'];
        final Map<String, dynamic> src =
            usage is Map<String, dynamic> ? usage : decoded;
        out.add(
          ModelUsageEvent(
            promptTokens: _intVal(src['prompt_tokens']),
            completionTokens: _intVal(src['completion_tokens']),
          ),
        );
      case 'done':
        if (!_doneEmitted && !_errorEmitted) {
          _doneEmitted = true;
          final String reason = (decoded['finish'] as String?) ??
              (decoded['reason'] as String?) ??
              'stop';
          out.add(ModelDoneEvent(finishReason: reason));
        }
      case 'error':
        _errorEmitted = true;
        final String code = (decoded['code'] as String?) ?? 'UPSTREAM_ERROR';
        final String message = (decoded['message'] as String?) ?? '云端服务异常';
        out.add(ModelErrorEvent(code: code, message: message));
      case 'ping':
        break;
      default:
        break;
    }
    return out;
  }

  List<ModelStreamEvent> finish() {
    if (!_doneEmitted && !_errorEmitted) {
      _doneEmitted = true;
      return const <ModelStreamEvent>[ModelDoneEvent(finishReason: 'stop')];
    }
    return const <ModelStreamEvent>[];
  }

  int? _intVal(Object? v) {
    if (v is int) {
      return v;
    }
    if (v is num) {
      return v.toInt();
    }
    return null;
  }
}
