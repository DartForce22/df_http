import 'dart:io';

import 'package:df_http/df_http.dart';
import 'package:df_http/src/http_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const routes = {'/v1/orders/{id}': 'orders.detail'};

  test('retry telemetry uses the configured identifier and HTTP status only', () async {
    final reports = <Object>[];
    final reportStacks = <StackTrace?>[];
    var calls = 0;
    final api = DfApiClient(
      httpApiConfig: DfHttpClientConfig(
        baseApiUrl: 'https://private-host.example/v1',
        telemetryRoutes: routes,
        headers: const {'x-private': 'header-secret'},
        maxRetryAttempts: 1,
        maxDelayMs: 0,
      ),
      client: MockClient((request) async {
        expect(request.url.pathSegments.last, 'private/customer');
        expect(request.url.queryParameters['token'], 'query-secret');
        expect(request.headers['x-private'], 'header-secret');
        calls++;
        return http.Response(
          '{"account":"body-secret"}',
          503,
          reasonPhrase: 'reason-secret',
          headers: const {'x-server-secret': 'response-header-secret'},
        );
      }),
      onErrorRecorded: (event, stack) async {
        reports.add(event);
        reportStacks.add(stack);
        throw StateError('reporter-secret');
      },
    );
    addTearDown(api.dispose);

    final response = await api.get('/orders/private%2Fcustomer?token=query-secret#fragment-secret');

    expect(calls, 2);
    expect(response?.body, '{"account":"body-secret"}');
    expect(reports.map((event) => event.toString()), ['retry route=orders.detail status=503']);
    expect(reportStacks, [null]);
  });

  test('network failure telemetry omits the socket error and an unlisted URL', () async {
    final reports = <Object>[];
    const failure = SocketException('socket-secret https://example.com/?token=query-secret');
    final api = DfApiClient(
      httpApiConfig: DfHttpClientConfig(
        baseApiUrl: 'https://example.com/v1',
        telemetryRoutes: routes,
        retryApiCall: false,
        internetConnectionCheck: () async => true,
      ),
      client: MockClient((_) async => throw failure),
      onErrorRecorded: (event, stack) async {
        expect(stack, isNull);
        reports.add(event);
      },
    );
    addTearDown(api.dispose);

    await expectLater(api.get('/unlisted/private-id?token=query-secret'), throwsA(same(failure)));
    expect(reports.map((event) => event.toString()), ['networkFailure']);
  });

  test('direct reporters omit legacy exception, body and stack arguments', () async {
    final reports = <(String, StackTrace?)>[];
    final api = DfApiClient(
      httpApiConfig: DfHttpClientConfig(baseApiUrl: 'https://example.com'),
      client: MockClient((_) async => http.Response('', 200)),
      onErrorRecorded: (event, stack) async => reports.add((event.toString(), stack)),
    );
    addTearDown(api.dispose);

    await api.tryRecordException(
      exception: Exception('error-secret'),
      body: 'body-secret',
      stack: StackTrace.fromString('stack-secret'),
    );

    expect(reports, [('reportedError', null)]);
  });

  test('the shared formatter drops unlisted routes and invalid status metadata', () {
    final telemetry = HttpTelemetry(routes);
    final unlisted = telemetry.event(
      HttpTelemetryKind.response,
      uri: Uri.parse('https://private-host.example/v1/unlisted/private-id?token=query-secret'),
      statusCode: 404,
    );
    final malformed = telemetry.event(
      HttpTelemetryKind.response,
      uri: Uri.parse('https://private-host.example/v1/orders/%FF?token=query-secret'),
      statusCode: 900,
    );

    expect(unlisted.toString(), 'response status=404');
    expect(malformed.toString(), 'response');
    expect(
      () => HttpTelemetry({'/v1/orders/{id}': 'orders.detail\nprivate-field'}),
      throwsArgumentError,
    );
  });
}
