import 'dart:convert';

import 'package:flumip_server/src/auth/claims.dart';
import 'package:flumip_server/src/auth/oidc_discovery.dart';

/// The claims of an ID token received from the token endpoint.
///
/// ## Why there is no signature verification here
///
/// This server obtains the ID token by POSTing directly to the provider's token
/// endpoint over TLS, authenticating itself with its client secret. OpenID
/// Connect Core §3.1.3.7 item 6 says exactly this case may skip signature
/// validation:
///
/// > If the ID Token is received via direct communication between the Client and
/// > the Token Endpoint (which it is in this flow), the TLS server validation
/// > MAY be used to validate the issuer in place of checking the token
/// > signature.
///
/// TLS already establishes that the bytes came from the provider, so a signature
/// check would re-verify the same fact using a key fetched over the same
/// channel. Skipping it removes a JWKS cache, key rotation handling and four
/// signature algorithms from this codebase.
///
/// **The precondition is structural and must stay that way**: [parse] has
/// exactly one caller, `AuthService` completing the `/auth/callback` route,
/// acting on a response body it just received from [OidcClient.exchangeCode].
/// Never add an endpoint, route or service method that accepts an ID token
/// from a client — an unsigned token is trivially forged, and this comment is
/// the only thing standing between that and a full authentication bypass.
class IdTokenClaims {
  const IdTokenClaims({
    required this.issuer,
    required this.subject,
    required this.audiences,
    required this.expires,
    this.authorizedParty,
    this.issuedAt,
    this.nonce,
    this.email,
    this.emailVerified,
    this.name,
    this.payload = const {},
  });

  final String issuer;
  final String subject;
  final List<String> audiences;
  final DateTime expires;

  /// `azp`, the party the token was actually issued **to**.
  ///
  /// Distinct from [audiences], and the distinction is the point: a provider may
  /// issue a token to client A and list client B as an additional audience, so
  /// "our id appears in `aud`" does not mean "this token is ours". See
  /// [validate].
  final String? authorizedParty;

  final DateTime? issuedAt;
  final String? nonce;

  /// May be absent: `email` is in the `email` scope but not every provider
  /// returns it in the ID token even when granted. The callback falls back to
  /// the userinfo endpoint in that case.
  final String? email;

  /// `email_verified`. **Null means the provider did not say**, which is not
  /// the same as false and is treated differently — see `AuthService`. Read
  /// with [booleanClaim], so a provider that sends the string `"true"` is
  /// understood rather than failing the whole sign-in on a cast.
  final bool? emailVerified;
  final String? name;

  /// The decoded payload, kept so a configured claim can be read out of it.
  ///
  /// Which claim carries group membership is a per-provider setting, so it
  /// cannot be a field on this class — there is no standard name for it. See
  /// `claims.dart`.
  final Map<String, dynamic> payload;

  /// Decodes the payload of [idToken] without verifying its signature.
  ///
  /// See the class comment for why that is correct here, and for the one rule
  /// that keeps it correct.
  static IdTokenClaims parse(String idToken) {
    final parts = idToken.split('.');
    if (parts.length != 3) {
      throw FormatException(
        'The ID token is not a JWT: expected three dot-separated parts, '
        'found ${parts.length}.',
      );
    }

    final Map<String, dynamic> payload;
    try {
      payload =
          jsonDecode(utf8.decode(_decodeSegment(parts[1])))
              as Map<String, dynamic>;
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('The ID token payload is not valid JSON: $e');
    }

    final expires = _requireTimestamp(payload, 'exp');
    final issuedAt = payload['iat'] == null ? null : _timestamp(payload['iat']);

    return IdTokenClaims(
      issuer: _requireString(payload, 'iss'),
      subject: _requireString(payload, 'sub'),
      audiences: _audiences(payload['aud']),
      expires: expires,
      authorizedParty: payload['azp'] as String?,
      issuedAt: issuedAt,
      nonce: payload['nonce'] as String?,
      email: (payload['email'] as String?)?.trim(),
      emailVerified: booleanClaim(payload['email_verified']),
      name: (payload['name'] ?? payload['preferred_username']) as String?,
      payload: payload,
    );
  }

  /// Checks the claims against what we asked for.
  ///
  /// Throws [FormatException] with a message meant to be readable in a server
  /// log by whoever is setting this up, since every one of these failures is a
  /// configuration problem rather than an attack in practice.
  void validate({
    required String issuer,
    required String clientId,
    required String nonce,
    required DateTime now,
    Duration skew = const Duration(minutes: 5),
  }) {
    // ⚠️ Compared without trailing slashes. The configured issuer is stored
    // stripped, and a provider that declares `https://idp/application/o/x/`
    // sends exactly that in `iss`; an exact comparison refused every sign-in
    // there. Discovery has already checked the provider's own issuer against
    // the configured one the same way, so this accepts what discovery accepted
    // and nothing more.
    if (OidcDiscovery.normaliseIssuer(this.issuer) !=
        OidcDiscovery.normaliseIssuer(issuer)) {
      throw FormatException(
        'The ID token was issued by "${this.issuer}" but "$issuer" was '
        'expected.',
      );
    }
    if (!audiences.contains(clientId)) {
      throw FormatException(
        'The ID token is addressed to ${audiences.join(', ')} rather than to '
        'this client ("$clientId").',
      );
    }
    // OpenID Connect Core §3.1.3.7 items 4 and 5.
    //
    // ⚠️ `aud` containing our client id is **not** enough on its own. A provider
    // may issue a token to client A and list client B as an extra audience, so
    // without this a token minted for a different client of the same provider
    // would be accepted here. `azp` names the party it was actually issued to.
    //
    // Only required when there is more than one audience; a single-audience
    // token that omits `azp` is the ordinary case and entirely correct.
    if (audiences.length > 1 && authorizedParty == null) {
      throw const FormatException(
        'The ID token names several audiences but no "azp" claim, so there is '
        'no way to tell which client it was issued to.',
      );
    }
    if (authorizedParty != null && authorizedParty != clientId) {
      throw FormatException(
        'The ID token was issued to "$authorizedParty" rather than to this '
        'client ("$clientId").',
      );
    }
    if (this.nonce != nonce) {
      // Guards against replaying an ID token from an unrelated sign-in.
      throw const FormatException(
        'The ID token nonce does not match the one sent with the '
        'authorization request.',
      );
    }
    if (now.isAfter(expires.add(skew))) {
      throw FormatException(
        'The ID token expired at $expires (now $now). If this is not a stale '
        'request, check that the clocks on this server and the identity '
        'provider agree.',
      );
    }
    if (subject.isEmpty) {
      throw const FormatException('The ID token has an empty subject.');
    }
  }

  /// `aud` is a string or an array of strings (RFC 7519 §4.1.3). Getting only
  /// the string case right is a common way to break against providers that
  /// always send an array.
  static List<String> _audiences(Object? aud) {
    if (aud is String) return [aud];
    if (aud is List) return aud.whereType<String>().toList();
    throw const FormatException('The ID token has no "aud" claim.');
  }

  /// JWT segments are base64url without padding; [base64Url.decode] requires
  /// the padding, so it has to be added back.
  static List<int> _decodeSegment(String segment) {
    final padded = segment.padRight((segment.length + 3) & ~3, '=');
    return base64Url.decode(padded);
  }

  static String _requireString(Map<String, dynamic> payload, String key) {
    final value = payload[key];
    if (value is! String || value.isEmpty) {
      throw FormatException('The ID token is missing the "$key" claim.');
    }
    return value;
  }

  static DateTime _requireTimestamp(Map<String, dynamic> payload, String key) {
    final value = payload[key];
    if (value == null) {
      throw FormatException('The ID token is missing the "$key" claim.');
    }
    return _timestamp(value);
  }

  /// NumericDate: seconds since the epoch, UTC (RFC 7519 §2).
  static DateTime _timestamp(Object? value) {
    if (value is int) {
      return DateTime.fromMillisecondsSinceEpoch(value * 1000, isUtc: true);
    }
    if (value is num) {
      return DateTime.fromMillisecondsSinceEpoch(
        (value * 1000).round(),
        isUtc: true,
      );
    }
    throw FormatException('Expected a numeric timestamp, found "$value".');
  }
}
