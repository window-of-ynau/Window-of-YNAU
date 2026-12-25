// Pure-Dart incremental Server-Sent Events (SSE) framer.
//
// Design guarantees:
// - Splits lines at the UTF-8 byte level (0x0A / 0x0D never appear inside
//   multi-byte UTF-8 sequences), so CJK / emoji split across arbitrary TCP
//   packet boundaries NEVER corrupts.
// - Supports `\r\n`, `\n`, and `\r` line endings, UTF-8 BOM stripping,
//   multi-line `data:` joining with `\n`, `event:`, `id:`, `retry:`, comments
//   (`:`), empty keepalive lines, and `[DONE]` sentinel detection.
// - Enforces strict byte bounds (`maxLineBytes` and `maxEventBytes`) so
//   pathological upstreams cannot OOM the client.

import 'dart:async';
import 'dart:convert';

/// A single framed Server-Sent Event.
class SseFrame {
  const SseFrame({
    required this.data,
    this.event,
    this.id,
    this.retry,
  });

  /// Optional `event:` field (null when omitted).
  final String? event;

  /// Joined `data:` payload lines (joined with `\n`).
  final String data;

  /// Last seen `id:` field, if any.
  final String? id;

  /// Optional `retry:` hint in milliseconds.
  final int? retry;

  /// True when the upstream sent the OpenAI-style `[DONE]` sentinel.
  bool get isDone => data == '[DONE]';

  @override
  String toString() => 'SseFrame(event: $event, id: $id, dataLen: ${data.length})';
}

/// Thrown (as a stream error) when an SSE stream violates hard safety bounds.
class SseFrameException implements Exception {
  const SseFrameException(this.code, this.message);

  /// `'LINE_TOO_LONG'` or `'PAYLOAD_TOO_LARGE'`.
  final String code;
  final String message;

  @override
  String toString() => 'SseFrameException($code: $message)';
}

/// Incremental `StreamTransformer<List<int>, SseFrame>`.
class SseFramer extends StreamTransformerBase<List<int>, SseFrame> {
  const SseFramer({
    this.maxLineBytes = defaultMaxLineBytes,
    this.maxEventBytes = defaultMaxEventBytes,
  });

  /// Default maximum single-line byte length (256 KiB).
  static const int defaultMaxLineBytes = 256 * 1024;

  /// Default maximum assembled event payload size (1 MiB).
  static const int defaultMaxEventBytes = 1024 * 1024;

  final int maxLineBytes;
  final int maxEventBytes;

  @override
  Stream<SseFrame> bind(Stream<List<int>> stream) {
    final StreamController<SseFrame> controller = StreamController<SseFrame>();
    StreamSubscription<List<int>>? subscription;

    final List<int> lineBytes = <int>[];
    final List<String> dataLines = <String>[];
    String? eventType;
    String? lastEventId;
    int? retryMs;
    int currentEventBytes = 0;
    bool sawCr = false;
    bool checkedBom = false;
    bool aborted = false;

    void abortWith(SseFrameException error) {
      if (aborted) {
        return;
      }
      aborted = true;
      if (!controller.isClosed) {
        controller.addError(error);
      }
      unawaited(subscription?.cancel());
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }

    void dispatchEvent() {
      if (dataLines.isEmpty) {
        // Per SSE spec: empty data buffer resets event type and emits nothing.
        eventType = null;
        currentEventBytes = 0;
        return;
      }
      final String joined = dataLines.join('\n');
      final SseFrame frame = SseFrame(
        event: eventType,
        data: joined,
        id: lastEventId,
        retry: retryMs,
      );
      dataLines.clear();
      eventType = null;
      retryMs = null;
      currentEventBytes = 0;
      if (!controller.isClosed) {
        controller.add(frame);
      }
    }

    void processLine(List<int> rawBytes) {
      if (aborted) {
        return;
      }
      List<int> bytes = rawBytes;
      if (!checkedBom) {
        checkedBom = true;
        if (bytes.length >= 3 &&
            bytes[0] == 0xEF &&
            bytes[1] == 0xBB &&
            bytes[2] == 0xBF) {
          bytes = bytes.sublist(3);
        }
      }
      if (bytes.isEmpty) {
        dispatchEvent();
        return;
      }
      final String line = utf8.decode(bytes, allowMalformed: true);
      if (line.startsWith(':')) {
        // Comment / keepalive line.
        return;
      }
      final int colon = line.indexOf(':');
      final String field;
      String value;
      if (colon == -1) {
        field = line;
        value = '';
      } else {
        field = line.substring(0, colon);
        value = line.substring(colon + 1);
        if (value.startsWith(' ')) {
          value = value.substring(1);
        }
      }

      switch (field) {
        case 'data':
          final int addedBytes =
              utf8.encode(value).length + (dataLines.isEmpty ? 0 : 1);
          if (currentEventBytes + addedBytes > maxEventBytes) {
            abortWith(
              SseFrameException(
                'PAYLOAD_TOO_LARGE',
                'SSE event payload exceeded limit ($maxEventBytes bytes)',
              ),
            );
            return;
          }
          currentEventBytes += addedBytes;
          dataLines.add(value);
        case 'event':
          eventType = value;
        case 'id':
          if (!value.contains('\u0000')) {
            lastEventId = value;
          }
        case 'retry':
          if (value.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(value)) {
            retryMs = int.tryParse(value);
          }
        default:
          // Ignore unknown fields per SSE specification.
          break;
      }
    }

    controller.onListen = () {
      subscription = stream.listen(
        (List<int> chunk) {
          if (aborted) {
            return;
          }
          for (int i = 0; i < chunk.length; i++) {
            final int byte = chunk[i];
            if (sawCr) {
              sawCr = false;
              if (byte == 0x0A) {
                continue;
              }
            }
            if (byte == 0x0A) {
              processLine(lineBytes);
              lineBytes.clear();
              if (aborted) {
                return;
              }
            } else if (byte == 0x0D) {
              sawCr = true;
              processLine(lineBytes);
              lineBytes.clear();
              if (aborted) {
                return;
              }
            } else {
              if (lineBytes.length >= maxLineBytes) {
                abortWith(
                  SseFrameException(
                    'LINE_TOO_LONG',
                    'SSE line exceeded limit ($maxLineBytes bytes)',
                  ),
                );
                return;
              }
              lineBytes.add(byte);
            }
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!aborted && !controller.isClosed) {
            controller.addError(error, stackTrace);
          }
        },
        onDone: () {
          if (!aborted) {
            if (lineBytes.isNotEmpty) {
              processLine(lineBytes);
              lineBytes.clear();
            }
            if (!aborted && dataLines.isNotEmpty) {
              dispatchEvent();
            }
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
          }
        },
        cancelOnError: false,
      );
    };

    controller.onPause = () => subscription?.pause();
    controller.onResume = () => subscription?.resume();
    controller.onCancel = () => subscription?.cancel();

    return controller.stream;
  }
}
