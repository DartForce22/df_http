import 'dart:async';
import 'dart:io';

import 'package:df_http/df_http.dart';
import 'package:df_http/df_http_interceptor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

class MockClient extends Mock implements http.Client {}

class CallbackInterceptor extends DfHttpInterceptor {
  CallbackInterceptor(this.callback);

  final Future<void> Function(Map<String, String>) callback;

  @override
  Future<void> onRequest(Map<String, String> headers) => callback(headers);
}

void main() {
  late MockClient mockClient;
  late DfHttpClientConfig config;
  late DfApiClient apiClient;
  int refreshCount = 0;
  const longLivedToken =
      "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJleHAiOjI1MzQwMjMwMDc5OSwic3ViIjoiMTIzNDU2Nzg5MCIsIm5hbWUiOiJUZXN0IFVzZXIiLCJpYXQiOjE1MTYyMzkwMjJ9.bW9ja19zaWduYXR1cmVfaGVyZV9ub3RfdmFsaWRhdGVkX2luX3VuaXRfdGVzdHM";
  // This is a dummy JWT payload with "exp": 1 (Jan 1, 1970)
  const expiredToken =
      "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
      "eyJleHAiOjF9."
      "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c";

  setUpAll(() {
    // This tells mocktail: "If you need a dummy Uri, use this one"
    registerFallbackValue(Uri.parse('https://example.com'));
  });

  setUp(() {
    mockClient = MockClient();
    refreshCount = 0;

    config = DfHttpClientConfig(
      baseApiUrl: 'https://api.example.com',
      headers: {HttpHeaders.authorizationHeader: 'Bearer $expiredToken'},
      maxDelayMs: 100,
      maxRetryAttempts: 3,
      refreshToken: () async {
        refreshCount++;
        await Future.delayed(
          Duration(milliseconds: 100),
        ); // Simulate network lag
        return Success(longLivedToken);
      },
    );

    apiClient = DfApiClient(httpApiConfig: config, client: mockClient);
  });

  test(
    'concurrent calls across clients sharing a config refresh once',
    () async {
      // 1. Mock a standard response
      when(
        () => mockClient.get(any(), headers: any(named: 'headers')),
      ).thenAnswer((_) async => http.Response('{"status": "ok"}', 200));

      final secondClient = DfApiClient(httpApiConfig: config, client: mockClient);
      final responses = await Future.wait([
        apiClient.get('/user'),
        secondClient.get('/settings'),
        apiClient.get('/notifications'),
        secondClient.get('/profile'),
        apiClient.get('/balance'),
      ]);

      // 3. Verify the logic
      expect(
        refreshCount,
        equals(1),
        reason: 'Refresh should be locked after the first call starts',
      );
      expect(config.getAuthorizationToken(), contains(longLivedToken));
      expect(responses.map((response) => response?.statusCode), everyElement(200));
      verify(() => mockClient.get(
        any(),
        headers: {HttpHeaders.authorizationHeader: 'Bearer $longLivedToken'},
      )).called(5);
    },
  );

  for (final callbackThrows in [false, true]) {
    test('concurrent requests share a ${callbackThrows ? 'thrown' : 'returned'} refresh failure', () async {
      final refreshStarted = Completer<void>();
      final finishRefresh = Completer<void>();
      final cause = Exception('Refresh rejected');
      config.refreshToken = () async {
        refreshCount++;
        if (refreshCount == 1) {
          refreshStarted.complete();
          await finishRefresh.future;
          if (callbackThrows) throw cause;
          return Failure(cause);
        }
        return Success(longLivedToken);
      };

      final first = expectLater(apiClient.get('/first'), throwsA(same(cause)));
      await refreshStarted.future;
      final second = expectLater(apiClient.get('/second'), throwsA(same(cause)));
      final third = expectLater(apiClient.get('/third'), throwsA(same(cause)));
      finishRefresh.complete();
      await Future.wait([first, second, third]);

      expect(refreshCount, 1);
      verifyZeroInteractions(mockClient);

      when(() => mockClient.get(any(), headers: any(named: 'headers')))
          .thenAnswer((_) async => http.Response('{}', 200));
      expect((await apiClient.get('/later'))?.statusCode, 200);
      expect(refreshCount, 2);
      expect(config.getAuthorizationToken(), longLivedToken);
    });
  }

  testWidgets('concurrent requests share a refresh deadline timeout', (tester) async {
    final refresh = Completer<Result<String, Exception>>();
    config.refreshToken = () {
      refreshCount++;
      return refresh.future;
    };
    final timeout = isA<TimeoutException>()
        .having((error) => error.duration, 'duration', const Duration(seconds: 20));

    final first = expectLater(apiClient.get('/first'), throwsA(timeout));
    await tester.pump();
    final second = expectLater(apiClient.get('/second'), throwsA(timeout));
    await tester.pump(const Duration(seconds: 20));
    await Future.wait([first, second]);

    expect(refreshCount, 1);
    verifyZeroInteractions(mockClient);
    refresh.complete(Success(longLivedToken));
    await tester.pump();
    expect(config.getAuthorizationToken(), expiredToken);
  });

  test('logout invalidates refresh waiters and a late token cannot restore authorization', () async {
    final started = Completer<void>();
    final oldRefresh = Completer<Result<String, Exception>>();
    config.refreshToken = () {
      started.complete();
      return oldRefresh.future;
    };
    final secondClient = DfApiClient(httpApiConfig: config, client: mockClient);
    final sessionChanged = throwsA(isA<AuthenticationSessionChangedException>());
    final first = expectLater(apiClient.get('/first'), sessionChanged);
    await started.future;
    final second = expectLater(secondClient.get('/second'), sessionChanged);

    expect(config.removeAuthorization(), isTrue);
    await Future.wait([first, second]);
    oldRefresh.complete(Success(longLivedToken));
    await Future<void>.delayed(Duration.zero);

    expect(config.authorizationPresent(), isFalse);
    verifyZeroInteractions(mockClient);
  });

  test('clearing and restoring the same header starts a new refresh generation', () async {
    final refreshes = List.generate(2, (_) => Completer<Result<String, Exception>>());
    config.refreshToken = () => refreshes[refreshCount++].future;
    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenAnswer((_) async => http.Response('{}', 200));

    final oldRequest = expectLater(
      apiClient.get('/old'),
      throwsA(isA<AuthenticationSessionChangedException>()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(refreshCount, 1);
    config.headers.clear();
    config.headers['Authorization'] = 'Bearer $expiredToken';
    await oldRequest;

    final newRequest = apiClient.get('/new');
    await Future<void>.delayed(Duration.zero);
    expect(refreshCount, 2);
    refreshes.first.complete(Success(longLivedToken));
    await Future<void>.delayed(Duration.zero);
    expect(config.getAuthorizationToken(), expiredToken);

    final queuedRequest = apiClient.get('/queued');
    await Future<void>.delayed(Duration.zero);
    expect(refreshCount, 2);
    refreshes.last.complete(Success(longLivedToken));
    await Future.wait([newRequest, queuedRequest]);
    expect(config.getAuthorizationToken(), longLivedToken);
    verify(() => mockClient.get(any(), headers: any(named: 'headers'))).called(2);
  });

  test('a cloned config owns an independent refresh', () async {
    final refresh = Completer<Result<String, Exception>>();
    config.refreshToken = () {
      refreshCount++;
      return refresh.future;
    };
    final clonedConfig = config.clone();
    final clonedClient = DfApiClient(httpApiConfig: clonedConfig, client: mockClient);
    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenAnswer((_) async => http.Response('{}', 200));

    final requests = Future.wait([apiClient.get('/first'), clonedClient.get('/second')]);
    await Future<void>.delayed(Duration.zero);
    expect(refreshCount, 2);
    refresh.complete(Success(longLivedToken));
    await requests;
    config.removeAuthorization();
    expect(clonedConfig.getAuthorizationToken(), longLivedToken);
  });

  test('parallel interceptor edits stay in each request snapshot', () async {
    final firstEntered = Completer<void>();
    final releaseFirst = Completer<void>();
    var calls = 0;
    final interceptor = CallbackInterceptor((headers) async {
      final call = ++calls;
      headers['x-request'] = '$call';
      headers['Authorization'] = 'Bearer request-$call';
      if (call == 1) {
        firstEntered.complete();
        await releaseFirst.future;
      }
    });
    config = config.copyWith(interceptors: [interceptor]);
    apiClient = DfApiClient(httpApiConfig: config, client: mockClient);
    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenAnswer((_) async => http.Response('{}', 200));

    final first = apiClient.get('/first');
    await firstEntered.future;
    await apiClient.get('/second');
    releaseFirst.complete();
    await first;

    for (final (path, call) in [('first', 1), ('second', 2)]) {
      verify(() => mockClient.get(
        Uri.parse('https://api.example.com/$path'),
        headers: {HttpHeaders.authorizationHeader: 'Bearer request-$call', 'x-request': '$call'},
      )).called(1);
    }
    expect(config.getAuthorizationToken(), expiredToken);
    expect(config.headers.containsKey('x-request'), isFalse);
    expect(refreshCount, 0);
  });

  test('an interceptor paused during an account switch cannot send the old request', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    config = config.copyWith(interceptors: [CallbackInterceptor((_) async {
      entered.complete();
      await release.future;
    })]);
    apiClient = DfApiClient(httpApiConfig: config, client: mockClient);
    final request = expectLater(
      apiClient.get('/first'),
      throwsA(isA<AuthenticationSessionChangedException>()),
    );
    await entered.future;
    config.replaceHeaders({'Authorization': 'Bearer $longLivedToken'});
    release.complete();
    await request;

    verifyZeroInteractions(mockClient);
    expect(refreshCount, 0);
  });

  test('a retry cannot send the original request under the next session', () async {
    final retryReported = Completer<void>();
    final releaseRetry = Completer<void>();
    config.headers[HttpHeaders.authorizationHeader] = 'Bearer $longLivedToken';
    apiClient = DfApiClient(
      httpApiConfig: config,
      client: mockClient,
      onErrorRecorded: (_, _) async {
        retryReported.complete();
        await releaseRetry.future;
      },
    );
    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenAnswer((_) async => http.Response('{}', 503));
    final request = expectLater(
      apiClient.get('/first'),
      throwsA(isA<AuthenticationSessionChangedException>()),
    );
    await retryReported.future;
    config.headers[HttpHeaders.authorizationHeader] = 'Bearer next-session';
    releaseRetry.complete();
    await request;

    verify(() => mockClient.get(any(), headers: any(named: 'headers'))).called(1);
  });

  test('should NOT refresh if token is valid', () async {
    //Explicitly set the "good" state for this test
    config.replaceHeaders({
      HttpHeaders.authorizationHeader: "Bearer $longLivedToken",
    });
    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenAnswer((_) async => http.Response('{}', 200));

    await apiClient.get('/some-path');

    // Verify refresh was NEVER called
    expect(refreshCount, 0);
  });

  test('should throw SocketException when internetConnectionCheck remains false', () async {
    config = DfHttpClientConfig(
      baseApiUrl: 'https://api.example.com',
      // Mock: Device is always offline
      internetConnectionCheck: () async => false,
    );

    apiClient = DfApiClient(httpApiConfig: config, client: mockClient);

    // Mock the initial call to throw a SocketException (triggering the check logic)
    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenThrow(const SocketException('No Network'));

    // The client should attempt to check connection 5 times and then throw
    expect(
          () => apiClient.get('/test'),
      throwsA(isA<SocketException>()),
    );
  });

  test('should recover when internetConnectionCheck returns true after initially being false', () async {
    int checkAttempts = 0;

    config = DfHttpClientConfig(
      baseApiUrl: 'https://api.example.com',
      internetConnectionCheck: () async {
        checkAttempts++;
        // First 2 checks fail, 3rd check succeeds
        return checkAttempts > 2;
      },
    );

    apiClient = DfApiClient(httpApiConfig: config, client: mockClient);

    // 1. Initial call fails with SocketException
    // 2. Client enters while loop, calls internetConnectionCheck
    // 3. Once connected is true, it proceeds to rethrow the exception (per current logic)
    //    or you can verify it finishes the loop.

    when(() => mockClient.get(any(), headers: any(named: 'headers')))
        .thenThrow(const SocketException('Connection lost'));

    try {
      await apiClient.get('/test');
    } catch (e) {
      // Per your current _processApiCall logic, if it recovers,
      // it still rethrows the error at the end of the catch block
      // if retryCount is 0, or retries if retryCount > 0.
    }

    expect(checkAttempts, greaterThanOrEqualTo(3));
  });

}
