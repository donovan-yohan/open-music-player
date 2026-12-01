import 'dart:convert';

class AuthTokens {
  final String accessToken;
  final String refreshToken;

  const AuthTokens({required this.accessToken, required this.refreshToken});
}

AuthTokens parseAuthTokens(dynamic payload) {
  if (payload is! Map) {
    throw const FormatException('Auth response must be a JSON object');
  }

  final accessToken = payload['accessToken'] ?? payload['access_token'];
  final refreshToken = payload['refreshToken'] ?? payload['refresh_token'];

  if (accessToken is! String || refreshToken is! String) {
    throw const FormatException('Auth response is missing token fields');
  }

  return AuthTokens(accessToken: accessToken, refreshToken: refreshToken);
}

Map<String, String> refreshTokenPayload(String token) {
  return {'refreshToken': token};
}

/// Reads the stable backend user id from an OMP access token for local
/// account-scoping only. Authentication still belongs to the backend.
String? accountIdFromAccessToken(String? token) {
  if (token == null) return null;
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    final payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    if (payload is! Map) return null;
    final accountId = payload['user_id'];
    return accountId is String && accountId.isNotEmpty ? accountId : null;
  } catch (_) {
    return null;
  }
}
