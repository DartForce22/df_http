import 'dart:developer' as developer;

enum HttpTelemetryKind {
  request,
  checkingConnectivity,
  networkUnavailable,
  networkFailure,
  requestFailure,
  retry,
  response,
  reportedError,
  reportingFailure,
  clientCloseFailure,
}

/// Builds telemetry from a fixed event kind, a configured route, and a status.
class HttpTelemetry {
  HttpTelemetry(Map<String, String> routeTemplates)
    : _routes = [for (final entry in routeTemplates.entries) _TelemetryRoute(entry.key, entry.value)];

  final List<_TelemetryRoute> _routes;

  HttpTelemetryEvent event(HttpTelemetryKind kind, {Uri? uri, int? statusCode}) {
    return HttpTelemetryEvent._(
      kind,
      _routeIdentifier(uri),
      statusCode != null && statusCode >= 100 && statusCode <= 599 ? statusCode : null,
    );
  }

  String? _routeIdentifier(Uri? uri) {
    if (uri == null || _routes.isEmpty) return null;
    try {
      final segments = uri.pathSegments;
      for (final route in _routes) {
        if (route.matches(segments)) return route.identifier;
      }
    } on FormatException {
      // A malformed path cannot identify an allowlisted route.
    }
    return null;
  }
}

/// The only data passed to an HTTP log or error reporting sink.
class HttpTelemetryEvent implements Exception {
  const HttpTelemetryEvent._(this.kind, this.route, this.statusCode);

  final HttpTelemetryKind kind;
  final String? route;
  final int? statusCode;

  void log() => developer.log(toString(), name: 'df_http');

  @override
  String toString() => [
    kind.name,
    if (route != null) 'route=$route',
    if (statusCode != null) 'status=$statusCode',
  ].join(' ');
}

class _TelemetryRoute {
  _TelemetryRoute(String template, this.identifier) : _segments = _parseTemplate(template) {
    if (_identifierPattern.stringMatch(identifier) != identifier) {
      throw ArgumentError('Use a static telemetry identifier of up to 64 lowercase letters, digits, dots, dashes or underscores, starting with a letter.');
    }
  }

  static final _identifierPattern = RegExp(r'^[a-z][a-z0-9_.-]{0,63}$');
  static final _parameterPattern = RegExp(r'^\{[a-zA-Z_][a-zA-Z0-9_]*\}$');
  static final _invalidTemplateCharacters = RegExp(r'[?#\\\s]');

  final String identifier;
  final List<String?> _segments;

  static List<String?> _parseTemplate(String template) {
    if (!template.startsWith('/') || _invalidTemplateCharacters.hasMatch(template)) {
      throw ArgumentError('Use a leading slash and path segments in telemetry route templates.');
    }
    return [
      for (final segment in Uri(path: template).pathSegments)
        _parameterPattern.stringMatch(segment) == segment ? null : segment,
    ];
  }

  bool matches(List<String> segments) {
    if (_segments.length != segments.length) return false;
    for (var index = 0; index < _segments.length; index++) {
      final expected = _segments[index];
      if (expected == null ? segments[index].isEmpty : expected != segments[index]) return false;
    }
    return true;
  }
}
