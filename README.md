# df_http

A robust, production-ready HTTP client wrapper for Dart and Flutter. Built on top of the `http` package, `df_http` simplifies complex networking tasks like **automated token refreshing**, **exponential backoff retries**, and **connectivity-aware recovery**.

## 🚀 Features

- **Single-Flight Token Refresh** — Clients that share a `DfHttpClientConfig` share its credentials and any in-flight refresh. Callback failures propagate as their original exceptions. A refresh that exceeds the 20-second deadline completes with a `TimeoutException`.
- **Exponential Backoff with Jitter**: Retry logic for gateway/server errors (502, 503, 504) to reduce server strain and increase success rates.
- **Decoupled Connectivity Logic**: Inject your own internet connection checks, making the client highly testable and adaptable to custom VPN or firewall environments.
- **Stream-Based Status**: Real-time broadcast stream (`onConnectivityChanged`) to notify your UI when the device goes offline or comes back online.
- **Firebase Crashlytics Integration**: Built-in non-fatal error reporting.
- **Test-First Design**: Fully injectable dependencies (`http.Client`, `Random`, `internetConnectionCheck`) for deterministic unit testing.
- **Custom Request Interceptors**: Easily inject auth tokens, headers, or logging globally.

## Request retries and timeouts

Set `retryApiCall: false` to disable automatic retries. With retries enabled, idempotent HTTP methods can retry automatically. Set `retrySafe: true` on a `post`, `patch`, or `multipart` call only when the server guarantees safe replay, for example by deduplicating attempts with the same idempotency key. If an interceptor supplies that key, it must reuse the same key on each attempt. Multipart requests with prebuilt files are single-use. Supply `filesFactory` to recreate equivalent file bodies for each attempt. [HTTP idempotency](https://www.rfc-editor.org/rfc/rfc9110.html#section-9.2.2)

The timeout covers sending the request and reading its response body. On timeout the client signals a per-request abort and waits up to one additional second for the attempt to finish or confirm cancellation. If cancellation stays unconfirmed, the call throws `TimeoutException` without replaying the request. Aborting the client request does not roll back work the server has already started. [Abortable requests in `package:http`](https://pub.dev/packages/http/versions/1.6.0#aborting-requests)

Injected `http.Client` implementations receive all calls through `send()` with an abortable request. Implement `send()` when supplying a client or test double. The default IO and browser clients support the abort trigger.

## HTTP telemetry

Logs, Crashlytics reports, and `onErrorRecorded` receive a fixed event name, an optional allowlisted route identifier, and an optional HTTP status. Configure `telemetryRoutes` with static names and URI path templates, including any base URL path prefix. A `{name}` placeholder matches one path segment, and the first matching template wins. Unmatched routes omit the route field.

```dart
final config = DfHttpClientConfig(
  baseApiUrl: 'https://api.example.com/v1',
  telemetryRoutes: const {'/v1/orders/{id}': 'orders.detail'},
);
```

For `/v1/orders/123?token=secret`, the route field is `orders.detail`. The client drops raw URLs, path values, headers, request and response bodies, exception messages, and caller-supplied stacks from telemetry. `onErrorRecorded` receives the formatted event and a null stack. Direct callers still receive response bodies and request errors to handle in their application code. [Firebase guidance on confidential data in logs](https://firebase.google.com/docs/crashlytics/flutter/customize-crash-reports#add_custom_log_messages)

## Getting Started

### 1. Add Dependency

Add the package to your `pubspec.yaml`:

```yaml
dependencies:
  df_http: latest_version
```

### 2. Basic Configuration
Create a DfHttpClientConfig instance. This object holds all your API settings, retry logic, and authentication callbacks.

```dart
import 'package:df_http/df_http.dart';

final config = DfHttpClientConfig(
  baseApiUrl: 'https://api.example.com',
  timeout: 15, // seconds
  maxRetryAttempts: 3,
  headers: {
    'Accept': 'application/json',
  },
  // Called when the configured bearer JWT has expired
  refreshToken: () async {
    final result = await myAuthService.refresh();
    return Success(result.accessToken);
  },
);
```

### 3. Initialize the Client
Pass the configuration to the DfApiClient. You can also inject a custom http.Client for testing.

```dart
final apiClient = DfApiClient(httpApiConfig: config);
```

Use one config per authentication session and share it across clients that use the same credentials. Update `config.headers` or call `config.removeAuthorization()` to change or clear the default credential. The config owns its header map. If authentication changes in an external store while the header and callback stay the same, call `config.invalidateAuthenticationSession()`. Requests still waiting to send or retry under the old session fail with `AuthenticationSessionChangedException`. The refresh callback owns any writes it makes to an external token store.

Interceptors edit a header snapshot for each request attempt. If an interceptor supplies its own authorization value, it manages that credential’s refresh.

### 4. Make Your First Call
Use the built-in HTTP methods. df_http handles JSON encoding and common error retries under the hood.

```dart
Future<String?> fetchUserData() async {
  final response = await apiClient.get('/v1/profile');

  if (response?.statusCode == 200) {
    return response?.body;
  }
  return null;
}
```

### 5. Listen for Connectivity Changes
If you want to update your UI when the connection drops or recovers, listen to the broadcast stream:

```dart
DfApiClient.onConnectivityChanged.listen((isConnected) {
  if (isConnected) {
    showSnackBar("Back Online!");
  } else {
    showSnackBar("Connection Lost. Retrying...");
  }
});
```

## Pro-Tip: Custom Internet Checks
By default, the package pings example.com. For custom environments (like internal corporate networks), provide your own check logic in the config:

```dart
internetConnectionCheck: () async {
  // Use your own heartbeat endpoint
  final res = await http.get(Uri.parse('https://my-status-page.com'));
  return res.statusCode == 200;
},
```
