import 'dart:async';

import 'package:df_http/df_http.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class StreamingClient extends http.BaseClient {
  StreamingClient(this.onSend);

  final Future<http.StreamedResponse> Function(http.BaseRequest) onSend;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      onSend(request);
}

DfApiClient apiClient(http.Client client, {bool retryApiCall = true}) {
  final api = DfApiClient(
    httpApiConfig: DfHttpClientConfig(
      baseApiUrl: 'https://example.com',
      retryApiCall: retryApiCall,
      maxRetryAttempts: 1,
      maxDelayMs: 0,
      timeout: 1,
    ),
    client: client,
    onErrorRecorded: (_, _) async {},
  );
  addTearDown(api.dispose);
  return api;
}

http.StreamedResponse ok() =>
    http.StreamedResponse(Stream.value([111, 107]), 200);

void main() {
  test(
    'disabled retries send a POST 503 once even if the request opts in',
    () async {
      var calls = 0;
      final api = apiClient(
        MockClient((request) async {
          expect(request.method, 'POST');
          calls++;
          return http.Response('unavailable', 503);
        }),
        retryApiCall: false,
      );

      expect((await api.post('/write', retrySafe: true))?.statusCode, 503);
      expect(calls, 1);
    },
  );

  test('disabled retries send an idempotent request once', () async {
    var calls = 0;
    final api = apiClient(
      MockClient((request) async {
        calls++;
        return http.Response('unavailable', 503);
      }),
      retryApiCall: false,
    );

    expect((await api.get('/read'))?.statusCode, 503);
    expect(calls, 1);
  });

  test(
    'POST, PATCH, and extension methods are not retried by default',
    () async {
      final methods = <String>[];
      final api = apiClient(
        MockClient((request) async {
          methods.add(request.method);
          return http.Response('unavailable', 503);
        }),
      );

      expect((await api.post('/write'))?.statusCode, 503);
      expect((await api.patch('/write'))?.statusCode, 503);
      expect((await api.multipart('CUSTOM', '/write'))?.statusCode, 503);
      expect(methods, ['POST', 'PATCH', 'CUSTOM']);
    },
  );

  test('a replay-safe POST retries with the original request body', () async {
    final body = {'setting': 'enabled'};
    final payloads = <String>[];
    final api = apiClient(
      MockClient((request) async {
        expect(request.method, 'POST');
        payloads.add(request.body);
        body['setting'] = 'disabled';
        return http.Response('', payloads.length == 1 ? 503 : 200);
      }),
    );

    expect(
      (await api.post(
        '/write',
        body: body,
        jsonEncodeBody: false,
        retrySafe: true,
      ))?.statusCode,
      200,
    );
    expect(payloads, ['setting=enabled', 'setting=enabled']);
  });

  test(
    'multipart retries use fresh factory files and skip single-use files',
    () async {
      var calls = 0;
      final api = apiClient(
        MockClient((request) async {
          expect(request.body, contains('file contents'));
          calls++;
          return http.Response('', calls < 3 ? 503 : 200);
        }),
      );
      http.MultipartFile file() =>
          http.MultipartFile.fromString('file', 'file contents');

      expect(
        (await api.multipart('PUT', '/upload', files: [file()]))?.statusCode,
        503,
      );
      expect(calls, 1);
      final result = await api.multipart(
        'POST',
        '/upload',
        filesFactory: () => [file()],
        retrySafe: true,
      );
      expect(result?.statusCode, 200);
      expect(calls, 3);
    },
  );

  test('a timeout aborts the pending send before the next attempt', () async {
    final abortSeen = Completer<void>();
    final cleanup = Completer<void>();
    var calls = 0;
    var firstActive = false;
    var overlapped = false;
    final api = apiClient(
      StreamingClient((request) async {
        if (++calls > 1) {
          overlapped = firstActive;
          return ok();
        }
        firstActive = true;
        await (request as http.Abortable).abortTrigger!;
        abortSeen.complete();
        await cleanup.future;
        firstActive = false;
        throw http.RequestAbortedException(request.url);
      }),
    );

    final result = api.get('/read');
    await abortSeen.future;
    expect(firstActive, isTrue);
    expect(calls, 1);

    cleanup.complete();
    expect((await result)?.body, 'ok');
    expect(calls, 2);
    expect(overlapped, isFalse);
  });

  test(
    'a body timeout waits for asynchronous stream cancellation before retrying',
    () async {
      final cleanup = Completer<void>();
      var calls = 0;
      final cancelStarted = Completer<void>();
      var firstActive = true;
      var overlapped = false;
      final body = StreamController<List<int>>(
        onCancel: () async {
          cancelStarted.complete();
          await cleanup.future;
          firstActive = false;
        },
      );
      final api = apiClient(
        StreamingClient((_) async {
          if (++calls == 1) return http.StreamedResponse(body.stream, 200);
          overlapped = firstActive;
          return ok();
        }),
      );

      final result = api.multipart('PUT', '/upload');
      await cancelStarted.future;
      expect(calls, 1);

      cleanup.complete();
      expect((await result)?.statusCode, 200);
      expect(calls, 2);
      expect(overlapped, isFalse);
      await body.close();
    },
  );

  test(
    'a client that never acknowledges abort has no overlapping retry',
    () async {
      final pending = Completer<http.StreamedResponse>();
      var calls = 0;
      var aborted = false;
      final api = apiClient(
        StreamingClient((request) {
          calls++;
          unawaited(
            (request as http.Abortable).abortTrigger!.then(
              (_) => aborted = true,
            ),
          );
          return pending.future;
        }),
      );

      await expectLater(
        api.get('/read'),
        throwsA(isA<TimeoutException>()),
      );
      expect(aborted, isTrue);
      expect(calls, 1);

      pending.complete(ok());
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
    },
  );
}
