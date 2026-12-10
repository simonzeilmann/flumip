import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/auth/auth_config.dart';
import 'package:flumip_server/src/auth/auth_runtime.dart';
import 'package:flumip_server/src/auth/auth_tokens.dart';
import 'package:flumip_server/src/auth/claims.dart';
import 'package:flumip_server/src/auth/id_token.dart';
import 'package:flumip_server/src/auth/oidc_client.dart';
import 'package:flumip_server/src/auth/oidc_discovery.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/settings_service.dart';
import 'package:serverpod/serverpod.dart';

/// Raised when a sign-in cannot be completed. The message is shown to the
/// person signing in, so it must say what to do rather than what went wrong
/// internally.
class AuthFlowException implements Exception {
  AuthFlowException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() =>
      cause == null ? message : '$message (underlying cause: $cause)';
}

/// What `/auth/callback` needs in order to set the cookie and redirect.
class CompletedSignIn {
  const CompletedSignIn({required this.cookieValue, required this.session});

  /// The raw cookie value. Only ever exists in this object and in the
  /// `Set-Cookie` header — the database holds its sha256.
  final String cookieValue;
  final AuthSession session;
}

/// What `/auth/session` hands to the app.
class IssuedApiToken {
  const IssuedApiToken({
    required this.token,
    required this.expires,
    required this.email,
    required this.displayName,
    required this.isAdmin,
    this.isGuest = false,
    required this.sessionExpires,
  });

  final String token;
  final DateTime expires;
  final String email;
  final String displayName;
  final bool isAdmin;
  final bool isGuest;

  /// When the browser session behind the token ends. A guest's moves forward
  /// on every visit, and the route renews the cookie to match.
  final DateTime sessionExpires;
}

/// Raised by [AuthService.issueApiToken] for a guest who has not accepted the
/// current version of the entry notice — `Settings.termsVersion` was raised
/// since they last did. `/auth/session` turns it into `needsAcceptance`.
class TermsNotAcceptedException implements Exception {
  const TermsNotAcceptedException();
}

/// The database-facing half of authentication.
///
/// Owns the three tables and the rules about their lifetimes. The protocol
/// itself lives in [OidcClient] and the configuration in [AuthRuntime], so this
/// class is about persistence and policy only.
class AuthService {
  AuthService();

  /// How long an authorization request stays redeemable.
  ///
  /// Generous enough for someone to complete a real sign-in including a second
  /// factor, short enough that abandoned rows do not accumulate.
  static const flowLifetime = Duration(minutes: 15);

  /// How long a browser stays signed in without going back to the provider.
  static const sessionLifetime = Duration(hours: 12);

  /// How long an API bearer stays valid.
  ///
  /// Short because it is trivially re-minted from the cookie, and because it is
  /// the credential script can see — it lives in the app's memory, unlike the
  /// `HttpOnly` cookie.
  static const apiTokenLifetime = Duration(minutes: 30);

  /// The issuer recorded on a guest's `flumip_user` row. Not a URL, so it can
  /// never collide with a real identity provider's.
  static const guestIssuer = 'flumip:guest';

  /// What a guest's session and bearers carry as their email.
  ///
  /// Not an address, and not empty either: `AuthenticationInfo` rejects an empty
  /// identifier. The `flumip_user` row itself keeps an empty email, which is
  /// what keeps guests out of every mail path.
  static const guestEmail = 'guest';

  AuthRuntime get _runtime => sl<AuthRuntime>();
  OidcClient get _oidc => sl<OidcClient>();

  /// Starts a sign-in: records the flow and returns the URL to redirect to.
  ///
  /// Throws [AuthFlowException] when the provider is not configured or was not
  /// reachable, because there is nowhere to redirect to in that case.
  Future<Uri> beginFlow(Session session) async {
    final config = _runtime.config;
    final discovery = _runtime.discovery;

    // Checked before the configuration, so that an install where sign-in has
    // been switched off — including via the FLUMIP_AUTH_ENABLED break-glass
    // switch, which leaves the stored OIDC settings intact — says so, rather
    // than blaming the provider it is no longer talking to.
    if (!config.wantsSignIn) {
      throw AuthFlowException(
        'Single sign-on is switched off on this server, so there is nothing to '
        'sign in to. You should be able to use FLUMIP without signing in.',
      );
    }
    if (!config.isComplete) {
      throw AuthFlowException(
        'Single sign-on is not fully configured on this server. An '
        'administrator needs to set the issuer, client ID and client secret in '
        'Settings.',
      );
    }
    if (discovery == null) {
      throw AuthFlowException(
        'This server cannot currently reach the identity provider at '
                '${config.issuer}. ${_runtime.discoveryError ?? ''}'
            .trim(),
      );
    }
    if (config.redirectUri.isEmpty) {
      throw AuthFlowException(
        'This server does not know its own public URL, so it cannot build a '
        'redirect URI. An administrator needs to set the public URL in '
        'Settings or ${AuthEnv.publicUrl} in the environment.',
      );
    }

    final state = AuthTokens.newToken();
    final nonce = AuthTokens.newToken();
    final codeVerifier = AuthTokens.newCodeVerifier();

    await AuthFlow.db.insertRow(
      session,
      AuthFlow(
        state: state,
        codeVerifier: codeVerifier,
        nonce: nonce,
        redirectUri: config.redirectUri,
        expires: DateTime.now().toUtc().add(flowLifetime),
      ),
    );

    return _oidc.authorizationUrl(
      discovery: discovery,
      config: config,
      state: state,
      nonce: nonce,
      codeVerifier: codeVerifier,
    );
  }

  /// Redeems an authorization code and creates a signed-in session.
  ///
  /// The flow row is deleted before the exchange, which is what makes `state`
  /// and `nonce` single-use: a replayed callback finds no row and is refused,
  /// with no extra bookkeeping.
  Future<CompletedSignIn> completeCallback(
    Session session, {
    required String code,
    required String state,
  }) async {
    final config = _runtime.config;
    final discovery = _runtime.discovery;
    if (discovery == null || !config.isComplete) {
      throw AuthFlowException(
        'Single sign-on is not currently available on this server.',
      );
    }

    final flow = await _consumeFlow(session, state);

    final now = DateTime.now().toUtc();
    if (now.isAfter(flow.expires)) {
      throw AuthFlowException(
        'This sign-in took too long and has expired. Please start again.',
      );
    }

    final tokens = await _exchangeCode(
      session,
      discovery: discovery,
      config: config,
      code: code,
      flow: flow,
    );
    final claims = _validatedClaims(
      session,
      tokens.idToken,
      config: config,
      nonce: flow.nonce,
      now: now,
    );

    final (:email, :displayName, :emailVerified) = await _signInIdentity(
      session,
      claims,
      config: config,
      discovery: discovery,
      accessToken: tokens.accessToken,
    );
    _refuseUnacceptableEmail(
      session,
      email,
      config: config,
      emailVerified: emailVerified,
    );

    final departments = await _collectDepartments(
      session,
      claims,
      email: email,
      config: config,
      discovery: discovery,
      accessToken: tokens.accessToken,
    );
    final isAdmin = _grantsAdmin(
      session,
      email,
      config: config,
      emailVerified: emailVerified,
    );

    final user = await _upsertUser(
      session,
      issuer: claims.issuer,
      subject: claims.subject,
      email: email,
      displayName: displayName,
      departments: departments,
      now: now,
    );

    final cookieValue = AuthTokens.newToken();
    final authSession = await AuthSession.db.insertRow(
      session,
      AuthSession(
        userId: user.id!,
        cookieHash: AuthTokens.sha256Hex(cookieValue),
        email: email,
        isAdmin: isAdmin,
        // Null rather than an empty list, matching FlumipUser: "not collected"
        // and "collected, and they are in nothing" are different facts, and
        // only the first should look like the feature being off.
        departments: _storedDepartments(departments),
        expires: now.add(sessionLifetime),
      ),
    );

    session.log(
      'Signed in $email (admin: ${authSession.isAdmin}) via ${claims.issuer}',
      level: LogLevel.info,
    );
    return CompletedSignIn(cookieValue: cookieValue, session: authSession);
  }

  /// Deletes the flow [state] names and returns it, so it can be redeemed
  /// once. The expiry is the caller's to check.
  Future<AuthFlow> _consumeFlow(Session session, String state) async {
    // Consume it whether or not the rest succeeds.
    //
    // ⚠️ One `DELETE … RETURNING` rather than find-then-delete: of two copies of
    // the same callback arriving together (a double-click, a browser retrying),
    // exactly one gets the row back. With find-then-delete both found it, and
    // the second's `deleteRow` threw on deleting nothing — a 500, rather than
    // the "already used" page below.
    final consumed = await AuthFlow.db.deleteWhere(
      session,
      where: (t) => t.state.equals(state),
    );
    if (consumed.isEmpty) {
      throw AuthFlowException(
        'This sign-in link has already been used or was not issued by this '
        'server. Please start again.',
      );
    }
    return consumed.single;
  }

  /// [OidcClient.exchangeCode] for [flow], with any failure logged and turned
  /// into an [AuthFlowException] that points at the redirect URI.
  Future<TokenResponse> _exchangeCode(
    Session session, {
    required OidcDiscovery discovery,
    required AuthConfig config,
    required String code,
    required AuthFlow flow,
  }) async {
    try {
      return await _oidc.exchangeCode(
        discovery: discovery,
        config: config,
        code: code,
        codeVerifier: flow.codeVerifier,
        // The one this flow's authorization request carried, which the token
        // request has to repeat exactly — the configured one may have changed
        // since, if the public URL was edited while this person was signing in.
        redirectUri: flow.redirectUri,
      );
    } catch (e) {
      session.log(
        'The authorization code exchange failed: $e',
        level: LogLevel.error,
      );
      throw AuthFlowException(
        'The identity provider refused this sign-in. If this keeps happening, '
        'an administrator should check that the redirect URI registered with '
        'the provider is exactly "${flow.redirectUri}".',
        cause: e,
      );
    }
  }

  /// The claims of [idToken], checked against the issuer, the client and the
  /// flow's [nonce].
  ///
  /// Holds the only call to IdTokenClaims.parse. See the comment on that class:
  /// the signature is deliberately not verified, which is only sound because
  /// [idToken] came straight from the token endpoint over TLS just now —
  /// [completeCallback] passes the response of [_exchangeCode] and nothing
  /// else. Do not call this from anywhere a client can reach.
  IdTokenClaims _validatedClaims(
    Session session,
    String idToken, {
    required AuthConfig config,
    required String nonce,
    required DateTime now,
  }) {
    try {
      final claims = IdTokenClaims.parse(idToken);
      claims.validate(
        // Stored without its trailing slash; `validate` compares both sides
        // that way, so a provider whose `iss` ends in `/` is accepted.
        issuer: config.issuer,
        clientId: config.clientId,
        nonce: nonce,
        now: now,
      );
      return claims;
    } catch (e) {
      session.log('The ID token was rejected: $e', level: LogLevel.error);
      throw AuthFlowException(
        'The identity provider returned a token this server could not accept.',
        cause: e,
      );
    }
  }

  /// The lower-cased email, the display name and what the provider said about
  /// verifying the address, from the ID token and, where it is silent, from
  /// userinfo.
  ///
  /// Throws [AuthFlowException] when neither names an address.
  Future<({String email, String displayName, bool? emailVerified})>
  _signInIdentity(
    Session session,
    IdTokenClaims claims, {
    required AuthConfig config,
    required OidcDiscovery discovery,
    required String? accessToken,
  }) async {
    var email = claims.email ?? '';
    var displayName = claims.name ?? '';
    // Travels with the address it describes: an address read from userinfo is
    // vouched for (or not) by userinfo, never by a claim about some other
    // address in the ID token.
    var emailVerified = claims.emailVerified;
    if (email.isEmpty) {
      // Not every provider puts email in the ID token even when the scope was
      // granted, so fall back to userinfo before giving up.
      final info = await _fetchUserinfo(session, discovery, accessToken);
      email = (info?['email'] as String?)?.trim() ?? '';
      emailVerified = booleanClaim(info?['email_verified']);
      displayName = displayName.isNotEmpty
          ? displayName
          : ((info?['name'] ?? info?['preferred_username']) as String? ?? '');
    }
    if (email.isEmpty) {
      throw AuthFlowException(
        'The identity provider did not tell this server your email address. '
        'An administrator needs to grant the "email" scope to the FLUMIP '
        'client.',
      );
    }

    email = email.toLowerCase();

    // An administrator's address with no verdict in the ID token: ask
    // userinfo before withholding the admin scope, since some providers put
    // `email_verified` only there. Only for an address on the admin list —
    // nobody else's sign-in depends on the answer — and only when userinfo
    // describes the same address.
    if (emailVerified == null &&
        config.adminRequiresVerifiedEmail &&
        config.isAdminEmail(email)) {
      final info = await _fetchUserinfo(session, discovery, accessToken);
      final infoEmail = (info?['email'] as String?)?.trim().toLowerCase();
      if (infoEmail == email) {
        emailVerified = booleanClaim(info?['email_verified']);
      }
    }

    return (
      email: email,
      displayName: displayName,
      emailVerified: emailVerified,
    );
  }

  /// Throws [AuthFlowException] unless [email] may sign in: the provider must
  /// not call it unverified, and it must be in the allowed domains.
  void _refuseUnacceptableEmail(
    Session session,
    String email, {
    required AuthConfig config,
    required bool? emailVerified,
  }) {
    // ⚠️ OpenID Connect Core §5.7: `email` is not guaranteed unique and is not
    // guaranteed verified. Identity here is keyed on `iss` + `sub`, which is
    // correct — but **authorization** is keyed on the address: the domain
    // allowlist and the administrator list are both string matches on it. At a
    // provider that lets an account assert an address it does not own, that
    // would hand out the `admin` scope for the price of typing somebody else's
    // email.
    //
    // Explicit `false` is refused. **Absent is not**: `email_verified` is
    // optional, plenty of providers omit it entirely, and refusing those would
    // lock out installs that are working today. Absent means "the provider did
    // not say", and is logged so that it is at least visible. It does **not**
    // earn the admin scope, though: see [_grantsAdmin].
    if (emailVerified == false) {
      session.log(
        'Refused sign-in for $email: the identity provider reports the address '
        'as unverified.',
        level: LogLevel.warning,
      );
      throw AuthFlowException(
        'The identity provider has not verified the address $email, so this '
        'server will not sign you in with it.',
      );
    }
    if (emailVerified == null &&
        (config.adminEmails.isNotEmpty || config.allowedDomains.isNotEmpty)) {
      session.log(
        'The identity provider sent no "email_verified" claim for $email, and '
        'this install decides access by email address. Grant the "email" scope '
        'and check the provider emits email_verified.',
        level: LogLevel.warning,
      );
    }

    if (!config.isEmailAllowed(email)) {
      session.log(
        'Refused sign-in for $email: not in the allowed domains '
        '(${config.allowedDomains.join(', ')}).',
        level: LogLevel.warning,
      );
      throw AuthFlowException(
        'The account $email is not allowed to use this FLUMIP server.',
      );
    }
  }

  /// The groups [email] is in, or an empty list when this install collects
  /// none.
  ///
  /// Groups come from the ID token when the provider puts them there, and from
  /// userinfo when it does not — the same split as `email`, and for the same
  /// reason: which of the two carries a claim is a per-provider decision.
  /// Skipped entirely when no claim is configured, which is the default.
  Future<List<String>> _collectDepartments(
    Session session,
    IdTokenClaims claims, {
    required String email,
    required AuthConfig config,
    required OidcDiscovery discovery,
    required String? accessToken,
  }) async {
    if (!config.usesDepartments) return const <String>[];

    var departments = claimValues(claims.payload, config.departmentClaim);
    if (departments.isEmpty) {
      final info = await _fetchUserinfo(session, discovery, accessToken);
      departments = claimValues(info, config.departmentClaim);
    }
    if (departments.isEmpty) {
      session.log(
        'No "${config.departmentClaim}" claim for $email, in the ID token or '
        'at userinfo. Projects with a department will not be visible to them '
        'through it.',
        level: LogLevel.warning,
      );
    }
    return departments;
  }

  /// Whether a sign-in as [email] gets the admin scope, logging an address on
  /// the admin list that is refused it.
  ///
  /// ⚠️ The admin scope needs a *verified* address — absent is not enough,
  /// unlike the sign-in itself (see [_refuseUnacceptableEmail]). See
  /// `AuthConfig.grantsAdmin`.
  bool _grantsAdmin(
    Session session,
    String email, {
    required AuthConfig config,
    required bool? emailVerified,
  }) {
    final isAdmin = config.grantsAdmin(email, emailVerified: emailVerified);
    if (!isAdmin && config.isAdminEmail(email)) {
      session.log(
        'Signed in $email without the administrator scope, although the '
        'address is on the admin list: the identity provider did not report it '
        'as verified. Mark the address verified at the provider, or — for a '
        'provider that never sends "email_verified" — set '
        '${AuthEnv.adminRequireVerifiedEmail}=false.',
        level: LogLevel.warning,
      );
    }
    return isAdmin;
  }

  /// Mints a short-lived API bearer for the holder of [cookieValue].
  ///
  /// Returns null when the cookie is unknown or expired, which the route turns
  /// into a 401 and the app into "not signed in".
  Future<IssuedApiToken?> issueApiToken(
    Session session,
    String cookieValue,
  ) async {
    final authSession = await sessionForCookie(session, cookieValue);
    if (authSession == null) return null;

    final now = DateTime.now().toUtc();
    final user = await FlumipUser.db.findById(session, authSession.userId);

    if (authSession.isGuest) {
      // A guest exists only because this is a public instance. Once it is not,
      // their cookie must stop working — on an install that requires sign-in it
      // would otherwise get straight past the gate. `sessionForCookie` already
      // refuses it; repeated here because this is the check that matters most.
      if (!_runtime.config.publicMode) return null;

      final settings = await sl<SettingsService>().getSettings(session);
      if ((user?.termsVersion ?? 0) < settings.termsVersion) {
        throw const TermsNotAcceptedException();
      }

      // Sliding: the cookie is the only thing tying a visitor to their
      // projects, so every visit pushes its end back by the longest a project
      // can live. A visitor who comes back within that never loses them.
      authSession.expires = now.add(maxProjectLifetime(settings));
    }

    final token = AuthTokens.newToken();
    // Never outlive the browser session that authorised it.
    final expires = _earliest(now.add(apiTokenLifetime), authSession.expires);

    await AuthApiToken.db.insertRow(
      session,
      AuthApiToken(
        authSessionId: authSession.id!,
        tokenHash: AuthTokens.sha256Hex(token),
        email: authSession.email,
        isAdmin: authSession.isAdmin,
        isGuest: authSession.isGuest,
        expires: expires,
      ),
    );

    authSession.lastSeen = now;
    // Only what this method changed: `expires` slides for a guest, above.
    await AuthSession.db.updateRow(
      session,
      authSession,
      columns: (t) => [t.lastSeen, t.expires],
    );

    return IssuedApiToken(
      token: token,
      expires: expires,
      email: authSession.email,
      displayName: user?.displayName ?? '',
      isAdmin: authSession.isAdmin,
      isGuest: authSession.isGuest,
      sessionExpires: authSession.expires,
    );
  }

  /// Records that the holder of this browser accepted the entry notice, and
  /// returns the guest session to set the cookie for.
  ///
  /// The only place a guest is created. A browser that already holds a guest
  /// cookie keeps its identity — this is how a guest accepts a raised
  /// `Settings.termsVersion` without losing their projects. A browser holding a
  /// signed-in session keeps that, untouched: it never needed the notice.
  ///
  /// Throws [AuthFlowException] when this is not a public instance.
  Future<CompletedSignIn> acceptAsGuest(
    Session session, {
    String? cookieValue,
  }) async {
    if (!_runtime.config.publicMode) {
      throw AuthFlowException(
        'This server is not a public instance, so there is nothing to accept.',
      );
    }

    final settings = await sl<SettingsService>().getSettings(session);
    final now = DateTime.now().toUtc();
    final lifetime = maxProjectLifetime(settings);

    final existing = cookieValue == null
        ? null
        : await sessionForCookie(session, cookieValue);
    if (existing != null && !existing.isGuest) {
      return CompletedSignIn(cookieValue: cookieValue!, session: existing);
    }
    if (existing != null) {
      final user = await FlumipUser.db.findById(session, existing.userId);
      if (user != null) {
        user
          ..termsAcceptedAt = now
          ..termsVersion = settings.termsVersion
          ..lastLogin = now;
        await FlumipUser.db.updateRow(session, user);
        existing.expires = now.add(lifetime);
        final renewed = await AuthSession.db.updateRow(session, existing);
        return CompletedSignIn(cookieValue: cookieValue!, session: renewed);
      }
    }

    final user = await FlumipUser.db.insertRow(
      session,
      FlumipUser(
        email: '',
        subject: AuthTokens.newToken(),
        issuer: guestIssuer,
        termsAcceptedAt: now,
        termsVersion: settings.termsVersion,
        created: now,
        lastLogin: now,
      ),
    );

    final newCookie = AuthTokens.newToken();
    final guestSession = await AuthSession.db.insertRow(
      session,
      AuthSession(
        userId: user.id!,
        cookieHash: AuthTokens.sha256Hex(newCookie),
        email: guestEmail,
        isGuest: true,
        expires: now.add(lifetime),
      ),
    );

    session.log(
      'Guest ${user.id} accepted the entry notice (version '
      '${settings.termsVersion})',
      level: LogLevel.info,
    );
    return CompletedSignIn(cookieValue: newCookie, session: guestSession);
  }

  /// Ends every guest session, and returns how many.
  ///
  /// Used when an administrator switches public mode off. The identities stay,
  /// and so do their projects, until [pruneExpired] finds them without a
  /// session.
  Future<int> revokeGuestSessions(Session session) async {
    final sessions = await AuthSession.db.find(
      session,
      where: (t) => t.isGuest.equals(true),
    );
    for (final revoked in sessions) {
      await revokeSession(session, revoked.id!);
    }
    return sessions.length;
  }

  /// Looks up a bearer token, reading through a process-local cache.
  ///
  /// The cache turns an indexed query per authenticated request into a map
  /// lookup. It stays correct because [revokeSession] invalidates the group in
  /// the same process that holds the cache — see the note on [AuthRuntime] about
  /// what would change with several processes.
  ///
  /// Returns null rather than throwing for anything it cannot resolve; the
  /// authentication handler depends on that.
  Future<AuthApiToken?> resolveApiToken(Session session, String token) async {
    final hash = AuthTokens.sha256Hex(token);
    final key = cacheKeyForToken(hash);

    final cached = await session.caches.localPrio.get<AuthApiToken>(key);
    if (cached != null) {
      return DateTime.now().toUtc().isAfter(cached.expires) ? null : cached;
    }

    final row = await AuthApiToken.db.findFirstRow(
      session,
      where: (t) => t.tokenHash.equals(hash),
    );
    if (row == null) return null;

    final remaining = row.expires.difference(DateTime.now().toUtc());
    if (remaining.isNegative) return null;

    await session.caches.localPrio.put(
      key,
      row,
      lifetime: remaining,
      group: cacheGroupForSession(row.authSessionId),
    );
    return row;
  }

  /// Ends a signed-in session and every bearer minted from it.
  ///
  /// The cascade on `auth_api_token.authSessionId` deletes the tokens, and
  /// invalidating the cache group drops them from the lookup cache — so the very
  /// next request with one of those bearers is refused.
  Future<void> revokeSession(Session session, int authSessionId) async {
    await AuthSession.db.deleteWhere(
      session,
      where: (t) => t.id.equals(authSessionId),
    );
    await broadcastRevocation(session, authSessionId);
  }

  /// Ends **every** session on this server, and returns how many.
  ///
  /// Used when an administrator switches sign-in off. Leaving sessions alive
  /// would mean the app still shows people as signed in, and still treats an
  /// administrator as one, on an install that no longer authenticates anybody —
  /// their tokens would go on being accepted for as long as they last.
  ///
  /// ⚠️ **Deleting the rows is not sufficient**, which is why this loops rather
  /// than being one `deleteWhere`. The bearer lookup is a read-through
  /// `localPrio` cache, so a row deleted underneath it keeps answering until the
  /// entry ages out — up to the token lifetime. That is the documented trap with
  /// a manual `DELETE FROM auth_session`, and it would apply here in exactly the
  /// same way. Each session's cache group has to be invalidated by id.
  Future<int> revokeAllSessions(Session session) async {
    final sessions = await AuthSession.db.find(session);
    if (sessions.isEmpty) return 0;

    // Cascades to auth_api_token, so the bearers go with the sessions.
    await AuthSession.db.deleteWhere(session, where: (t) => t.id > 0);
    for (final revoked in sessions) {
      await broadcastRevocation(session, revoked.id!);
    }
    return sessions.length;
  }

  /// Ends the session identified by a cookie value. Used by `/auth/logout`.
  Future<void> revokeByCookie(Session session, String cookieValue) async {
    final authSession = await AuthSession.db.findFirstRow(
      session,
      where: (t) => t.cookieHash.equals(AuthTokens.sha256Hex(cookieValue)),
    );
    if (authSession == null) return;
    await revokeSession(session, authSession.id!);
  }

  /// The single propagation point for revocation.
  ///
  /// With several server processes this becomes
  /// `session.messages.authenticationRevoked(...)`; today the cache being
  /// invalidated is the only one there is.
  Future<void> broadcastRevocation(Session session, int authSessionId) =>
      session.caches.localPrio.invalidateGroup(
        cacheGroupForSession(authSessionId),
      );

  /// Deletes expired flows, sessions and tokens.
  ///
  /// Called opportunistically from `/auth/login` and from the refresh tick
  /// rather than from a scheduled future call: these tables are small, and one
  /// fewer moving part is worth more than precise timing.
  Future<void> pruneExpired(Session session) async {
    final now = DateTime.now().toUtc();
    try {
      await AuthFlow.db.deleteWhere(session, where: (t) => t.expires < now);
      await AuthApiToken.db.deleteWhere(session, where: (t) => t.expires < now);
      // Cascades to any remaining tokens of the session.
      await AuthSession.db.deleteWhere(session, where: (t) => t.expires < now);
      await _pruneGuests(session, now);
    } catch (e) {
      session.log(
        'Pruning expired authentication rows failed: $e',
        level: LogLevel.warning,
      );
    }
  }

  /// Deletes guest identities that no longer have a session.
  ///
  /// A guest has no way back once their cookie has expired — there is nothing
  /// to sign in with — so the row is dead weight. Their projects become unowned,
  /// which in public mode means administrators only (and anybody holding a
  /// grant from the share link), and they are deleted on schedule regardless.
  ///
  /// The hour of grace covers the gap between `acceptAsGuest` inserting the
  /// user and inserting its session.
  Future<void> _pruneGuests(Session session, DateTime now) async {
    final guests = await FlumipUser.db.find(
      session,
      where: (t) =>
          t.issuer.equals(guestIssuer) &
          (t.created < now.subtract(const Duration(hours: 1))),
    );
    if (guests.isEmpty) return;

    final ids = guests.map((u) => u.id!).toSet();
    final live = await AuthSession.db.find(
      session,
      where: (t) => t.userId.inSet(ids),
    );
    final dead = ids.difference(live.map((s) => s.userId).toSet());
    if (dead.isEmpty) return;

    await FlumipUser.db.deleteWhere(session, where: (t) => t.id.inSet(dead));
    session.log(
      'Deleted ${dead.length} guest identit${dead.length == 1 ? 'y' : 'ies'} '
      'with no session left',
      level: LogLevel.info,
    );
  }

  /// Cache key for a bearer token hash.
  static String cacheKeyForToken(String tokenHash) => 'auth:token:$tokenHash';

  /// Cache group holding every bearer minted from one browser session, so that
  /// revocation is a single invalidation.
  static String cacheGroupForSession(int authSessionId) =>
      'auth:session:$authSessionId';

  /// The live session a browser cookie names, or null.
  ///
  /// Public for the **web routes**, which are same-origin with the app and so
  /// receive the cookie, but are not endpoints and therefore have no
  /// `session.authenticated` to read. `/download/...` uses it to work out who is
  /// asking before deciding whether they may have the file.
  Future<AuthSession?> sessionForCookie(
    Session session,
    String cookieValue,
  ) async {
    if (cookieValue.isEmpty) return null;
    final authSession = await AuthSession.db.findFirstRow(
      session,
      where: (t) => t.cookieHash.equals(AuthTokens.sha256Hex(cookieValue)),
    );
    if (authSession == null) return null;
    if (DateTime.now().toUtc().isAfter(authSession.expires)) return null;
    // ⚠️ A guest exists only because this is a public instance, and a guest
    // cookie must stop working the moment it is not — however public mode was
    // switched off. Through Settings, the endpoint also revokes the sessions;
    // through FLUMIP_PUBLIC_MODE=false and a restart, nothing had, and a web
    // route that does not refuse guests itself (the SNP upload) went on
    // accepting the cookie. Checked here so that every caller is covered:
    // `acceptAsGuest` refuses outside public mode before it gets here anyway.
    if (authSession.isGuest && !_runtime.config.publicMode) return null;
    return authSession;
  }

  Future<Map<String, dynamic>?> _fetchUserinfo(
    Session session,
    OidcDiscovery discovery,
    String? accessToken,
  ) async {
    if (accessToken == null) return null;
    try {
      return await _oidc.userinfo(
        discovery: discovery,
        accessToken: accessToken,
      );
    } catch (e) {
      session.log('The userinfo request failed: $e', level: LogLevel.warning);
      return null;
    }
  }

  /// Finds or creates the identity record for `(issuer, subject)`.
  ///
  /// Keyed on that pair rather than on the email, because email is a mutable
  /// attribute: someone changing their name at an institution keeps the same
  /// subject and should keep the same record.
  Future<FlumipUser> _upsertUser(
    Session session, {
    required String issuer,
    required String subject,
    required String email,
    required String displayName,
    required List<String> departments,
    required DateTime now,
  }) async {
    // ⚠️ Either spelling of the issuer finds the record. `iss` is checked
    // without trailing slashes (see `IdTokenClaims.validate`), so a provider
    // that changes between `https://idp/x` and `https://idp/x/` — an upgrade, a
    // reconfiguration — still signs in the person it signed in before, rather
    // than giving them a second identity without their projects. The record
    // keeps the spelling it was created with; `_hasSignedInBefore` in
    // `AuthRuntime` matches both the same way.
    final base = OidcDiscovery.normaliseIssuer(issuer);
    Future<FlumipUser?> find() => FlumipUser.db.findFirstRow(
      session,
      where: (t) =>
          (t.issuer.equals(base) | t.issuer.equals('$base/')) &
          t.subject.equals(subject),
      orderBy: (t) => t.id,
    );

    var existing = await find();
    if (existing == null) {
      // ⚠️ Conflicts ignored, not thrown: two first sign-ins of the same person
      // at once (two tabs, a double-click on the provider's button) both find
      // nothing above, and the second insert used to hit the unique identity
      // index — a 500 after its flow was already consumed. The loser gets an
      // empty list back and updates the winner's row below instead.
      final inserted = await FlumipUser.db.insert(session, [
        FlumipUser(
          email: email,
          subject: subject,
          issuer: issuer,
          displayName: displayName,
          departments: _storedDepartments(departments),
          created: now,
          lastLogin: now,
        ),
      ], ignoreConflicts: true);
      if (inserted.isNotEmpty) return inserted.single;
      existing = await find();
      if (existing == null) {
        // Only if the conflicting row vanished in between — nothing deletes
        // identities from a provider, so this is not expected to happen.
        throw AuthFlowException(
          'Your sign-in collided with another one for the same account. '
          'Please try again.',
        );
      }
    }
    existing
      ..email = email
      ..lastLogin = now
      // Overwritten, not merged: the provider is the authority on who is in
      // what, so a group somebody was removed from has to disappear here too.
      // Null rather than an empty list when the feature is off, so "not
      // collected" stays distinguishable from "collected, and they are in
      // nothing".
      ..departments = _storedDepartments(departments);
    if (displayName.isNotEmpty) existing.displayName = displayName;
    return FlumipUser.db.updateRow(session, existing);
  }

  static DateTime _earliest(DateTime a, DateTime b) => a.isBefore(b) ? a : b;

  /// [departments] as `flumip_user` and `auth_session` store them: null rather
  /// than an empty list, so that "not collected" stays distinguishable from
  /// "collected, and they are in nothing".
  static List<String>? _storedDepartments(List<String> departments) =>
      departments.isEmpty ? null : departments;
}
