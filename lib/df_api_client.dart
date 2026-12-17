import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:df_http/df_http.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:http/http.dart' as http;
import 'package:http/http.dart';

import 'src/http_telemetry.dart';

const List<int> _retryStatusCodes = [500, 501, 502, 503, 504];
const _idempotentMethods = {'GET', 'HEAD', 'OPTIONS', 'TRACE', 'PUT', 'DELETE'};
const _abortConfirmationTimeout = Duration(seconds: 1);

/// Centralized HTTP API client used for all network calls.
///
/// `DfApiClient` wraps the `http` package and provides:
/// - Unified GET/POST/PUT/PATCH/DELETE methods
/// - Automatic retry logic
/// - Token refresh handling
/// - Network connectivity checks
/// - Timeout handling
/// - Firebase Crashlytics error reporting
///
/// All requests are executed using configuration provided by
/// [DfHttpClientConfig].
class DfApiClient {
  /// Creates a new API client with the given HTTP configuration.
  DfApiClient({required this.httpApiConfig, http.Client? client, this.onErrorRecorded})
    : _telemetry = HttpTelemetry(httpApiConfig.telemetryRoutes),
      httpClient = client ?? http.Client();

  /// Use [DfApiClient] constructor instead.
  @Deprecated('Use [DfApiClient] constructor instead, copyWith will be removed in future versions.')
  DfApiClient copyWith({DfHttpClientConfig? httpApiConfig}) {
    return DfApiClient(httpApiConfig: httpApiConfig ?? this.httpApiConfig);
  }

  /// HTTP configuration used for all API calls.
  final DfHttpClientConfig httpApiConfig;

  final http.Client httpClient;

  final HttpTelemetry _telemetry;

  /// Receives the sanitized telemetry event and a null stack instead of Crashlytics.
  final Future<void> Function(Object error, StackTrace? stack)? onErrorRecorded;

  /// Global stream to notify the UI about internet connection status
  static final StreamController<bool> _connectionController = StreamController<bool>.broadcast();

  static Stream<bool> get onConnectivityChanged => _connectionController.stream;

  /// Executes a HTTP GET request for the given [apiPath].
  ///
  /// Applies:
  /// - Base URL resolution
  /// - Authorization headers
  /// - Timeout handling
  /// - Retry logic
  Future<Response?> get(String apiPath) => _sendRequest('GET', apiPath);

  /// Executes a HTTP POST request for the given [apiPath].
  ///
  /// By default, [body] is JSON-encoded. Set [jsonEncodeBody] to false to send it as-is.
  /// Set [retrySafe] only when the server guarantees replay is safe, for example
  /// when it deduplicates requests using the same idempotency key.
  Future<Response?> post(
    String apiPath, {
    Object? body,
    bool jsonEncodeBody = true,
    bool retrySafe = false,
  }) => _sendRequest('POST', apiPath, body: body, jsonEncodeBody: jsonEncodeBody, retrySafe: retrySafe);

  /// Executes a HTTP PATCH request for the given [apiPath].
  ///
  /// [retrySafe] has the same replay guarantee as in [post].
  Future<Response?> patch(
    String apiPath, {
    Object? body,
    bool jsonEncodeBody = true,
    bool retrySafe = false,
  }) => _sendRequest('PATCH', apiPath, body: body, jsonEncodeBody: jsonEncodeBody, retrySafe: retrySafe);

  /// Executes a HTTP PUT request for the given [apiPath].
  ///
  /// If [jsonEncodeBody] is `true`, the [body] will be JSON-encoded.
  Future<Response?> put(String apiPath, {Object? body, bool jsonEncodeBody = true}) =>
      _sendRequest('PUT', apiPath, body: body, jsonEncodeBody: jsonEncodeBody);

  /// Executes a HTTP DELETE request for the given [apiPath].
  ///
  /// Supports an optional request body and JSON encoding.
  Future<Response?> delete(String apiPath, {Object? body, bool jsonEncodeBody = true}) =>
      _sendRequest('DELETE', apiPath, body: body, jsonEncodeBody: jsonEncodeBody);

  /// Executes a HTTP Multipart request for the given [apiPath] and [method].
  ///
  /// Use [filesFactory] to create fresh files with equivalent contents for each
  /// attempt. Requests with non-empty [files] are sent once because the file
  /// streams are single-use. [retrySafe] has the same guarantee as in [post].
  Future<Response?> multipart(
    String method,
    String apiPath, {
    Map<String, String>? fields,
    List<MultipartFile>? files,
    List<MultipartFile> Function()? filesFactory,
    bool retrySafe = false,
  }) async {
    if (files != null && filesFactory != null) {
      throw ArgumentError('Provide either files or filesFactory.');
    }
    final requestFields = Map<String, String>.of(fields ?? const {});
    final requestFiles = List<MultipartFile>.of(files ?? const []);
    final apiUri = _generateApiUri(apiPath);

    return _processApiCall(
      requestFiles.isEmpty ? _retryCountFor(method, retrySafe: retrySafe) : 0,
      uri: apiUri,
      createRequest: (headers, abortTrigger) => AbortableMultipartRequest(method, apiUri, abortTrigger: abortTrigger)
        ..headers.addAll(headers)
        ..fields.addAll(requestFields)
        ..files.addAll(filesFactory?.call() ?? requestFiles),
    );
  }

  Future<Response?> _sendRequest(
    String method,
    String apiPath, {
    Object? body,
    bool jsonEncodeBody = true,
    bool retrySafe = false,
  }) async {
    final apiUri = _generateApiUri(apiPath);
    final requestBody = switch (body) {
      null => null,
      _ when jsonEncodeBody => jsonEncode(body),
      List values => List<int>.of(values.cast<int>()),
      Map fields => Map<String, String>.of(fields.cast<String, String>()),
      _ => body,
    };
    return _processApiCall(
      _retryCountFor(method, retrySafe: retrySafe),
      uri: apiUri,
      createRequest: (headers, abortTrigger) {
        final request = AbortableRequest(method, apiUri, abortTrigger: abortTrigger)
          ..headers.addAll(headers);
        final encoding = httpApiConfig.encoding;
        if (encoding != null && method != 'GET') request.encoding = encoding;
        switch (requestBody) {
          case null:
            break;
          case String text:
            request.body = text;
          case List<int> bytes:
            request.bodyBytes = bytes;
          case Map<String, String> fields:
            request.bodyFields = fields;
          default:
            throw ArgumentError('Unsupported request body');
        }
        return request;
      },
    );
  }

  int _retryCountFor(String method, {required bool retrySafe}) {
    final canReplay = retrySafe || _idempotentMethods.contains(method);
    return httpApiConfig.retryApiCall && canReplay ? httpApiConfig.maxRetryAttempts : 0;
  }

  Future<Response> _sendAttempt(BaseRequest request, Completer<void> abort) {
    final timeout = Duration(seconds: httpApiConfig.timeout);
    final attempt = _readResponse(request, abort.future);
    return attempt.timeout(timeout, onTimeout: () async {
      abort.complete();
      // Custom clients may ignore abortTrigger. Only retry once this attempt
      // finishes or confirms it was aborted. Bound the wait for confirmation.
      final stopped = await attempt
          .then<bool>((_) => true, onError: (Object error, StackTrace _) => error is RequestAbortedException)
          .timeout(_abortConfirmationTimeout, onTimeout: () => false);
      throw _RequestTimeout(timeout, canRetry: stopped);
    });
  }

  Future<Response> _readResponse(BaseRequest request, Future<void> abortTrigger) async {
    final response = await httpClient.send(request);
    final bytes = BytesBuilder(copy: false);
    final received = Completer<void>();
    final subscription = response.stream.listen(
      bytes.add,
      onError: (Object error, StackTrace stack) {
        if (!received.isCompleted) received.completeError(error, stack);
      },
      onDone: () {
        if (!received.isCompleted) received.complete();
      },
    );
    try {
      await Future.any([
        received.future,
        abortTrigger.then<void>((_) => throw RequestAbortedException()),
      ]);
    } finally {
      try {
        await subscription.cancel();
      } catch (_, stack) {
        Error.throwWithStackTrace(const _ResponseCancellationException(), stack);
      }
    }

    return Response.bytes(
      bytes.takeBytes(),
      response.statusCode,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// Core request execution pipeline.
  ///
  /// Responsibilities:
  /// - Token expiration detection
  /// - Token refresh synchronization
  /// - Retry handling for failed requests
  /// - Internet connectivity recovery
  /// - Crashlytics logging
  ///
  /// [retryCount] determines how many retry attempts are still allowed.
  Future<Response?> _processApiCall(
    int retryCount, {
    required BaseRequest Function(Map<String, String> headers, Future<void> abortTrigger) createRequest,
    required Uri uri,
    int? authenticationGeneration,
  }) async {
    Response? res;

    final generation = authenticationGeneration ?? httpApiConfig.authenticationGeneration;
    httpApiConfig.checkAuthenticationGeneration(generation);
    final headers = httpApiConfig.snapshotHeaders();
    const authorization = HttpHeaders.authorizationHeader;
    final configuredAuthorization = headers[authorization];
    for (final interceptor in httpApiConfig.interceptors) {
      await interceptor.onRequest(headers);
      httpApiConfig.checkAuthenticationGeneration(generation);
    }

    // Refresh only the default credential owned by this config.
    if (configuredAuthorization != null && headers[authorization] == configuredAuthorization) {
      await httpApiConfig.ensureValidAuthorization(generation);
      httpApiConfig.checkAuthenticationGeneration(generation);
      headers[authorization] = httpApiConfig.headers[authorization]!;
    }

    final abort = Completer<void>();
    final request = createRequest(Map.of(headers), abort.future);
    httpApiConfig.checkAuthenticationGeneration(generation);
    try {
      res = await _sendAttempt(request, abort);
    } catch (e) {
      if (e is SocketException) {
        // Notify UI that we lost connection
        _connectionController.add(false);

        //Checks if there is internet connection
        var connected = await httpApiConfig.hasInternetConnection();
        var maxConnectionCheckingAttempts = 5;

        //Seconds to wait before checking internet connection again
        var secondsToWait = 5;

        while (!connected && maxConnectionCheckingAttempts > 0) {
          maxConnectionCheckingAttempts--;
          await Future<void>.delayed(Duration(seconds: secondsToWait));

          if (secondsToWait < 10) {
            secondsToWait += 5;
          } else {
            secondsToWait = 5;
          }

          //Checks again if there is internet connection
          connected = await httpApiConfig.hasInternetConnection();

          _telemetry.event(HttpTelemetryKind.checkingConnectivity, uri: uri).log();
        }

        if (connected) {
          // Notify UI that we are back online
          _connectionController.add(true);
        } else {
          _telemetry.event(HttpTelemetryKind.networkUnavailable, uri: uri).log();
          throw const SocketException('No internet connection');
        }

        await _recordTelemetry(_telemetry.event(HttpTelemetryKind.networkFailure, uri: uri));
      } else {
        _telemetry.event(HttpTelemetryKind.requestFailure, uri: uri).log();
      }

      if (retryCount <= 0 ||
          e is RequestAbortedException ||
          e is _ResponseCancellationException ||
          e is _RequestTimeout && !e.canRetry) {
        rethrow;
      }
    }

    if (retryCount > 0 && (res == null || _retryStatusCodes.contains(res.statusCode))) {
      httpApiConfig.checkAuthenticationGeneration(generation);
      final retryPauseDurationMs = httpApiConfig.calculateRetryWaitingPeriod(retryCount);
      await _recordTelemetry(_telemetry.event(HttpTelemetryKind.retry, uri: uri, statusCode: res?.statusCode));

      await Future<void>.delayed(Duration(milliseconds: retryPauseDurationMs));
      return _processApiCall(
        retryCount - 1,
        uri: uri,
        createRequest: createRequest,
        authenticationGeneration: generation,
      );
    }
    _telemetry.event(HttpTelemetryKind.response, uri: uri, statusCode: res?.statusCode).log();
    return res;
  }

  /// Builds the full request [Uri] from the base API URL and [apiPath].
  Uri _generateApiUri(String apiPath) {
    try {
      return Uri.parse('${httpApiConfig.baseApiUrl}$apiPath');
    } on FormatException {
      throw const FormatException('Invalid API URI');
    }
  }

  /// Close underlying resources used by this client.
  /// Call this when the client is no longer needed.
  void dispose() {
    try {
      httpClient.close();
    } catch (_) {
      _telemetry.event(HttpTelemetryKind.clientCloseFailure).log();
    }
  }

  /// Records a generic event. The legacy payload arguments are omitted from telemetry.
  Future<void> tryRecordException({required Exception exception, StackTrace? stack, String? body}) =>
      _recordTelemetry(_telemetry.event(HttpTelemetryKind.reportedError));

  Future<void> _recordTelemetry(HttpTelemetryEvent event) async {
    event.log();
    try {
      final recorder = onErrorRecorded;
      if (recorder != null) {
        await recorder(event, null);
      } else {
        await FirebaseCrashlytics.instance.recordError(event, null, printDetails: false);
      }
    } catch (_) {
      _telemetry.event(HttpTelemetryKind.reportingFailure).log();
    }
  }
}

class _RequestTimeout extends TimeoutException {
  _RequestTimeout(Duration duration, {required this.canRetry}) : super('HTTP request timed out', duration);

  final bool canRetry;
}

class _ResponseCancellationException implements Exception {
  const _ResponseCancellationException();

  @override
  String toString() => 'HTTP response cancellation failed';
}
