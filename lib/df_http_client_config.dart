import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '/models/result.dart';
import 'df_http_interceptor.dart';
import 'utils/jwt_decoder.dart';
import 'utils/logger.dart';

/// A queued request's authentication session changed before it could be sent.
class AuthenticationSessionChangedException implements Exception {
  const AuthenticationSessionChangedException();

  @override
  String toString() => 'Authentication session changed before the request could be sent';
}

/// Configuration object for HTTP API calls used with df_http.
///
/// This class defines how requests are made, retried, and how headers are
/// handled. It also supports token refresh logic.
class DfHttpClientConfig {
  /// Creates a new [DfHttpClientConfig] instance.
  ///
  /// [baseApiUrl] is required and should be the base URL for your API.
  ///
  /// - [encoding]: Optional request/response encoding (e.g. UTF-8).
  /// - [headers]: Default headers added to every request.
  /// - [timeout]: Per-attempt timeout in seconds, including the response body (default: 10).
  /// - [retryApiCall]: Master switch for automatic retries of replayable requests.
  /// - [waitForTokenRefresh]: Whether requests should wait until token refresh completes.
  /// - [maxRetryAttempts]: Maximum number of retry attempts for failed requests.
  /// - [telemetryRoutes]: Allowlisted URI path templates mapped to static route identifiers.
  /// - [refreshToken]: Callback used to refresh the configured token when it expires.
  /// - [maxDelayMs]: Represent the maximum waiting time on API retry. Default set to _60000ms_
  /// - [internetConnectionCheck] Check if the device is really connected to the internet by default it
  /// check if the 'example.com' is available, the custom logic can be implemented
  /// ---
  /// - [random]: Provide a "seeded" Random in tests so that the retry delay is predictable
  ///
  DfHttpClientConfig({
    required this.baseApiUrl,
    this.encoding,
    Map<String, String> headers = const {},
    this.timeout = 10,
    this.retryApiCall = true,
    this.waitForTokenRefresh = true,
    this.maxRetryAttempts = 3,
    Future<Result<String, Exception>> Function()? refreshToken,
    this.maxDelayMs = 60000,
    this.interceptors = const [],
    Map<String, String> telemetryRoutes = const {},
    Random? random,
    Future<bool> Function()? internetConnectionCheck,
  }) : _refreshToken = refreshToken,
       _rand = random ?? Random(),
       telemetryRoutes = Map.unmodifiable(telemetryRoutes),
       hasInternetConnection =
           internetConnectionCheck ?? _hasInternetConnection {
    _headerValues.addAll(headers);
  }

  final int maxDelayMs;
  final String baseApiUrl;
  final Encoding? encoding;
  final int timeout;
  final bool retryApiCall;
  bool waitForTokenRefresh;
  final int maxRetryAttempts;
  final List<DfHttpInterceptor> interceptors;
  final Map<String, String> telemetryRoutes;

  Future<bool> Function() hasInternetConnection;

  /// Used to generate random jitter value for the retry waiting time
  final Random _rand;

  final _headerValues = _copyHeaders(const {});
  late final _headers = _SessionHeaders(_headerValues, invalidateAuthenticationSession);
  Future<Result<String, Exception>> Function()? _refreshToken;
  int _authenticationGeneration = 0;
  ({Future<void> future, Completer<void> invalidated})? _refresh;

  /// Mutable default headers owned by this config, with case-insensitive names.
  /// Header maps passed to the constructor or setter are copied.
  Map<String, String> get headers => _headers;

  set headers(Map<String, String> value) {
    final replacement = _copyHeaders(value);
    final authorizationChanged = _headerValues[HttpHeaders.authorizationHeader] !=
        replacement[HttpHeaders.authorizationHeader];
    _headerValues
      ..clear()
      ..addAll(replacement);
    if (authorizationChanged) invalidateAuthenticationSession();
  }

  Future<Result<String, Exception>> Function()? get refreshToken => _refreshToken;

  set refreshToken(Future<Result<String, Exception>> Function()? value) {
    if (_refreshToken == value) return;
    _refreshToken = value;
    invalidateAuthenticationSession();
  }

  int get authenticationGeneration => _authenticationGeneration;

  /// Invalidates queued requests and refresh results for the current session.
  /// Call this when credentials change outside this config, including when a new
  /// session reuses the same authorization header and refresh callback.
  void invalidateAuthenticationSession() {
    _authenticationGeneration++;
    final previousRefresh = _refresh;
    _refresh = null;
    previousRefresh?.invalidated.completeError(const AuthenticationSessionChangedException());
  }

  void checkAuthenticationGeneration(int generation) {
    if (generation != _authenticationGeneration) {
      throw const AuthenticationSessionChangedException();
    }
  }

  /// Returns a mutable copy of the default headers for one request attempt.
  Map<String, String> snapshotHeaders() => _copyHeaders(_headerValues);

  /// Ensures the configured credential is current for this session.
  /// Clients sharing this config reuse the same in-flight refresh.
  Future<void> ensureValidAuthorization(int generation) async {
    checkAuthenticationGeneration(generation);
    final refreshToken = _refreshToken;
    if (!waitForTokenRefresh || refreshToken == null || !authorizationPresent()) {
      return;
    }

    final inFlight = _refresh;
    if (inFlight != null) return inFlight.future;
    if (!JwtDecoder.isExpired(getAuthorizationToken())) return;

    final invalidated = Completer<void>();
    final refresh = Future<void>.microtask(() async {
      checkAuthenticationGeneration(generation);
      const timeout = Duration(seconds: 20);
      final result = await refreshToken().timeout(
        timeout,
        onTimeout: () => throw TimeoutException('Token refresh timed out', timeout),
      );

      checkAuthenticationGeneration(generation);
      switch (result) {
        case Success(value: final token):
          // Rotation updates the credential without starting a new session.
          _headerValues[HttpHeaders.authorizationHeader] = 'Bearer $token';
          Logger.log('REFRESHING TOKEN SUCCESSFUL', type: LogType.api);
        case Failure(exception: final exception):
          throw exception;
      }
    });

    final future = Future.any([refresh, invalidated.future]).whenComplete(() {
      if (generation == _authenticationGeneration) _refresh = null;
    });
    _refresh = (future: future, invalidated: invalidated);
    return future;
  }

  void addHeaderParameters(Map<String, String> headers) {
    this.headers.addAll(headers);
  }

  void replaceHeaders(Map<String, String> headers) {
    this.headers = headers;
  }

  bool removeAuthorization() {
    final removed = headers.remove(HttpHeaders.authorizationHeader) != null;
    if (!removed) invalidateAuthenticationSession();
    return removed;
  }

  bool removeHeaderParameter(String headerName) {
    return headers.remove(headerName) != null;
  }

  bool authorizationPresent() {
    return headers.containsKey(HttpHeaders.authorizationHeader);
  }

  String? getAuthorizationToken() {
    String? authorizationToken = headers[HttpHeaders.authorizationHeader];
    if (authorizationToken != null) {
      authorizationToken = authorizationToken.replaceFirst("Bearer ", "");
    }
    return authorizationToken;
  }

  DfHttpClientConfig clone() {
    return DfHttpClientConfig(
      baseApiUrl: baseApiUrl,
      encoding: encoding,
      headers: {...headers},
      timeout: timeout,
      retryApiCall: retryApiCall,
      maxRetryAttempts: maxRetryAttempts,
      refreshToken: refreshToken,
      interceptors: interceptors,
      telemetryRoutes: telemetryRoutes,
    );
  }

  DfHttpClientConfig copyWith({
    String? baseApiUrl,
    Encoding? encoding,
    Map<String, String>? headers,
    int? timeout,
    bool? retryApiCall,
    bool? waitForTokenRefresh,
    int? maxRetryAttempts,
    Future<Result<String, Exception>> Function()? refreshToken,
    List<DfHttpInterceptor>? interceptors,
    Map<String, String>? telemetryRoutes,
  }) {
    return DfHttpClientConfig(
      baseApiUrl: baseApiUrl ?? this.baseApiUrl,
      encoding: encoding ?? this.encoding,
      headers: headers ?? {...this.headers},
      maxRetryAttempts: maxRetryAttempts ?? this.maxRetryAttempts,
      refreshToken: refreshToken ?? this.refreshToken,
      retryApiCall: retryApiCall ?? this.retryApiCall,
      timeout: timeout ?? this.timeout,
      waitForTokenRefresh: waitForTokenRefresh ?? this.waitForTokenRefresh,
      interceptors: [...?interceptors],
      telemetryRoutes: telemetryRoutes ?? this.telemetryRoutes,
    );
  }

  int calculateRetryWaitingPeriod(int retryCount) {
    // Exponential backoff with jitter
    final attemptsUsed = (maxRetryAttempts - retryCount);
    final baseMs = 500; // base delay in ms
    final cappedAttempts = min(attemptsUsed, 10); // prevents huge shifts
    final exponential =
        baseMs * (1 << cappedAttempts); // base * 2^cappedAttempts
    final jitter = _rand.nextInt(200); // 0..199 ms jitter
    var retryPauseDurationMs = exponential + jitter;

    //Prevents too long retry awaits
    if (retryPauseDurationMs > maxDelayMs) {
      retryPauseDurationMs = maxDelayMs;
    }

    return retryPauseDurationMs;
  }

  /// Checks whether the device currently has an active internet connection.
  ///
  /// Returns `true` if DNS lookup succeeds, otherwise `false`.
  static Future<bool> _hasInternetConnection() async {
    try {
      final result = await InternetAddress.lookup('example.com');

      return result.isNotEmpty && result[0].rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }
}

Map<String, String> _copyHeaders(Map<String, String> headers) {
  return LinkedHashMap<String, String>(
    equals: (a, b) => a.toLowerCase() == b.toLowerCase(),
    hashCode: (key) => key.toLowerCase().hashCode,
  )..addAll(headers);
}

/// Routes direct map mutations through the same session checks as config methods.
class _SessionHeaders extends MapBase<String, String> {
  _SessionHeaders(this._values, this._onAuthorizationChanged);

  final Map<String, String> _values;
  final void Function() _onAuthorizationChanged;

  @override
  Iterable<String> get keys => _values.keys;

  @override
  bool containsKey(Object? key) => _values.containsKey(key);

  @override
  String? operator [](Object? key) => _values[key];

  @override
  void operator []=(String key, String value) {
    final changed = _isAuthorization(key) && _values[key] != value;
    _values[key] = value;
    if (changed) _onAuthorizationChanged();
  }

  @override
  String? remove(Object? key) {
    final removed = _values.remove(key);
    if (removed != null && _isAuthorization(key)) _onAuthorizationChanged();
    return removed;
  }

  @override
  void clear() {
    final hadAuthorization = _values.containsKey(HttpHeaders.authorizationHeader);
    _values.clear();
    if (hadAuthorization) _onAuthorizationChanged();
  }

  bool _isAuthorization(Object? key) =>
      key is String && key.toLowerCase() == HttpHeaders.authorizationHeader;
}
