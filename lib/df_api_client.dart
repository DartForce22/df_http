import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:df_http/df_http.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:http/http.dart' as http;
import 'package:http/http.dart';

import '/utils/utils.dart';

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
    : httpClient = client ?? http.Client();

  /// Use [DfApiClient] constructor instead.
  @Deprecated('Use [DfApiClient] constructor instead, copyWith will be removed in future versions.')
  DfApiClient copyWith({DfHttpClientConfig? httpApiConfig}) {
    return DfApiClient(httpApiConfig: httpApiConfig ?? this.httpApiConfig);
  }

  /// HTTP configuration used for all API calls.
  final DfHttpClientConfig httpApiConfig;

  final http.Client httpClient;

  /// Add a callback for recording errors to avoid Firebase dependency in tests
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
      apiPath: apiPath,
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
    Logger.log('--------> START OF $method API CALL <--------', type: LogType.api, tag: 'DF-API-CLIENT');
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
      apiPath: apiPath,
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
            throw ArgumentError.value(body, 'body', 'Unsupported request body');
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
      throw _RequestTimeout(request.url, timeout, canRetry: stopped);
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
        abortTrigger.then<void>((_) => throw RequestAbortedException(request.url)),
      ]);
    } finally {
      try {
        await subscription.cancel();
      } catch (error, stack) {
        Error.throwWithStackTrace(_ResponseCancellationException(error), stack);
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
    required String apiPath,
    int? authenticationGeneration,
  }) async {
    Logger.log("--------> PROCESSING API CALL", type: LogType.api, tag: "DF-API-CLIENT");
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
    } catch (e, s) {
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

          Logger.log('--------> CHECKING INTERNET CONNECTION', type: LogType.warning, tag: "DF-API-CLIENT");
        }

        if (connected) {
          // Notify UI that we are back online
          _connectionController.add(true);
        } else {
          Logger.log('No internet after $maxConnectionCheckingAttempts attempts', type: LogType.error);
          // either rethrow a SocketException or return null to let caller handle
          throw SocketException('No internet connection');
        }

        await tryRecordException(exception: e, stack: s);
      }
      final body = res?.body ?? '';
      final snippet = body.length > 200 ? '${body.substring(0, 200)}... (truncated)' : body;

      Logger.log(
        '--------> $e \n API CALL EXCEPTION \n RESPONSE BODY= $snippet',
        type: LogType.error,
        tag: "DF-API-CLIENT",
      );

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
      Logger.log(
        '--------> RETRY API CALL AFTER $retryPauseDurationMs milliseconds - $retryCount RETRIES LEFT',
        type: LogType.warning,
        tag: "DF-API-CLIENT",
      );

      await tryRecordException(
        exception: Exception(
          '-------->STATUS CODE (${res?.statusCode}) RETRY API PATH=($apiPath) CALL AFTER $retryPauseDurationMs milliseconds - $retryCount RETRIES LEFT',
        ),
        body: res?.body,
      );

      await Future<void>.delayed(Duration(milliseconds: retryPauseDurationMs));
      return _processApiCall(
        retryCount - 1,
        apiPath: apiPath,
        createRequest: createRequest,
        authenticationGeneration: generation,
      );
    }
    Logger.log("--------> API RESPONSE STATUS CODE ${res?.statusCode}", type: LogType.api, tag: "DF-API-CLIENT");
    Logger.log("--------> END OF API CALL <--------\n", type: LogType.api, tag: "DF-API-CLIENT");
    return res;
  }

  /// Builds the full request [Uri] from the base API URL and [apiPath].
  Uri _generateApiUri(String apiPath) {
    Logger.log("--------> GENERATING API URL", type: LogType.api, tag: "DF-API-CLIENT");
    Logger.log("--------> API URL '${httpApiConfig.baseApiUrl}$apiPath'", type: LogType.api, tag: "DF-API-CLIENT");
    return Uri.parse('${httpApiConfig.baseApiUrl}$apiPath');
  }

  /// Close underlying resources used by this client.
  /// Call this when the client is no longer needed.
  void dispose() {
    try {
      httpClient.close();
      Logger.log("DF-API-CLIENT httpClient closed", type: LogType.api, tag: "DF-API-CLIENT");
    } catch (e) {
      Logger.log("Failed closing httpClient: $e", type: LogType.warning, tag: "DF-API-CLIENT");
    }
  }

  /// Attempts to log an exception to an external monitoring service.
  ///
  /// If [onErrorRecorded] is provided in the constructor, the exception
  /// will be passed to that callback (ideal for unit testing or custom logging).
  ///
  /// Otherwise, it defaults to logging via **Firebase Crashlytics** with
  /// the 'df_http' tag. Failures during the logging process itself are
  /// caught and printed to the [Logger] to prevent the app from crashing
  /// while trying to report an error.
  ///
  /// Parameters:
  /// - [exception]: The error object encountered during the API call.
  /// - [stack]: The stack trace associated with the error for easier debugging.
  Future<void> tryRecordException({required Exception exception, StackTrace? stack, String? body}) async {
    if (onErrorRecorded != null) {
      await onErrorRecorded!(exception, stack);
    } else {
      try {
        await FirebaseCrashlytics.instance.recordError(
          exception,
          stack,
          reason: body ?? 'a non-fatal error',
          information: ['df_http'],
        );
      } catch (e) {
        Logger.log("Failed logging to firebase crashlytics: $e", type: LogType.warning);
      }
    }
  }
}

class _RequestTimeout extends TimeoutException {
  _RequestTimeout(Uri uri, Duration duration, {required this.canRetry})
    : super('HTTP request timed out for $uri', duration);

  final bool canRetry;
}

class _ResponseCancellationException implements Exception {
  _ResponseCancellationException(this.cause);

  final Object cause;

  @override
  String toString() => 'HTTP response cancellation failed: $cause';
}
