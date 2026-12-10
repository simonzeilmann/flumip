import 'dart:convert';

import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/auth/auth_runtime.dart';
import 'package:flumip_server/src/services/auth_service.dart';
import 'package:flumip_server/src/services/password_hash.dart';
import 'package:flumip_server/src/web/origin_guard.dart';
import 'package:serverpod/serverpod.dart';

/// Name of the session cookie.
///
/// Prefixed so it cannot collide with anything else served from the same host,
/// which matters when FLUMIP shares a domain with another application behind the
/// same reverse proxy.
const authCookieName = 'flumip_auth';

/// Name of the cookie binding a sign-in to the browser that started it.
///
/// Holds the flow's `state`, scoped to `/auth/callback` and living only as long
/// as the flow does. See [AuthLoginRoute] for why it exists.
const authFlowCookieName = 'flumip_auth_flow';

/// The only path [authFlowCookieName] is sent to. Setting and clearing it have
/// to name the same one, or the browser treats them as two cookies.
const _flowCookiePath = '/auth/callback';

/// The routes that make up the sign-in flow, run by the *web* server.
///
/// Doing the whole OIDC round trip here rather than in the Flutter app is what
/// keeps the client secret on the server, keeps the ID token out of the browser,
/// and lets the durable credential be an `HttpOnly` cookie instead of something
/// in `localStorage`. The app never sees a provider token; it trades the cookie
/// for a short-lived bearer at [AuthSessionRoute].
///
/// This works because the app is always same-origin with the web server — every
/// build is published into `web/app` and served by `FlutterRoute`, and the API
/// is answered there too, under `/api`. API calls nonetheless authenticate with
/// an `Authorization` header rather than the cookie; see `AuthApiToken` for why.

/// Reads the session cookie from a request, tolerating a malformed header.
///
/// `CookieHeader.parse` throws on, for example, duplicate cookie names — which
/// can be caused by an unrelated cookie set elsewhere on the domain. That must
/// not break signing in, a download or an upload, so parse failures are
/// treated as "no cookie".
///
/// Shared with the download and SNP upload routes, which authenticate by the
/// same cookie.
String? readAuthCookie(Request request) => _readCookie(request, authCookieName);

String? _readCookie(Request request, String name) {
  final header = _cookieHeaderOrNull(request);
  return header?.getCookie(name)?.value;
}

/// The parsed `Cookie` header, or null when it is absent or does not parse.
///
/// Relic 2.0.0-rc.3 dropped `getValueFrom(orElse:)`; `headers(accessor)` throws
/// an `InvalidHeaderException` on a header it cannot decode.
CookieHeader? _cookieHeaderOrNull(Request request) {
  try {
    return request.headers(Headers.cookie);
  } on Exception {
    return null;
  }
}

Headers _cookieHeaders({
  required String value,
  required bool secure,
  required Duration maxAge,
  String name = authCookieName,
  String path = '/',
}) => Headers.build(
  (h) => h.setCookie = _setCookie(
    value: value,
    secure: secure,
    maxAge: maxAge,
    name: name,
    path: path,
  ),
);

SetCookieHeader _setCookie({
  required String value,
  required bool secure,
  required Duration maxAge,
  String name = authCookieName,
  String path = '/',
}) {
  // Relic 2 split the type: `SetCookie` is one cookie, `SetCookieHeader` is the
  // list of them the response header carries — one `Set-Cookie` line each. This
  // must stay a single-element list; two lines would have the second parsed as a
  // nameless cookie, and an empty list would emit no header at all, which looks
  // exactly like a cancelled sign-in. `path` also went from `Uri` to `String`,
  // which is what it always was — `Uri.parse('/')` was a round trip for nothing.
  return SetCookieHeader([
    SetCookie(
      name: name,
      value: value,
      path: path,
      httpOnly: true,
      // Never readable from JavaScript, so an XSS in the app cannot exfiltrate
      // the durable credential.
      secure: secure,
      // Lax rather than Strict: the cookie is set on the redirect back from the
      // identity provider, which is a cross-site navigation. Strict would drop
      // it and sign-in would silently do nothing.
      sameSite: SameSite.lax,
      maxAge: maxAge.inSeconds,
    ),
  ]);
}

/// [message] as a `text/plain` body, for answers a person reads on screen.
Body _plainText(String message) =>
    Body.fromString(message, mimeType: MimeType.plainText);

/// [value] encoded as a JSON body, for answers the app reads.
Body _json(Object value) =>
    Body.fromString(jsonEncode(value), mimeType: MimeType.json);

/// `GET /auth/login` — starts the flow and redirects to the provider.
///
/// Also sets [authFlowCookieName] to the flow's `state`, which
/// [AuthCallbackRoute] insists on seeing again. Without it a flow was bound to
/// nothing but its URL: somebody could start a sign-in in their own browser,
/// stop at the redirect back, and send the callback link to a colleague, who
/// would then be signed in **as them** — and whatever that colleague uploaded
/// would land in the other person's account ("login CSRF"). With it, a callback
/// only completes in the browser that started the flow.
///
/// ⚠️ It first moves the browser to the public URL when it was reached under
/// another name: see [loginRelayTarget].
///
/// A GET, and safe as one: it signs nobody in and changes nothing but a
/// short-lived row and cookie.
class AuthLoginRoute extends Route {
  AuthLoginRoute() : super(methods: {Method.get});

  @override
  Future<Result> handleCall(Session session, Request request) async {
    final relay = loginRelayTarget(
      appOrigin: sl<AuthRuntime>().config.appOrigin,
      addressedToApp: OriginGuard.current.addressedToApp(request),
      relayed: request.url.queryParameters.containsKey(loginRelayedParameter),
    );
    if (relay != null) return Response.seeOther(relay);

    final authService = sl<AuthService>();
    // Opportunistic housekeeping: cheap, and it keeps the flow table from
    // accumulating abandoned rows without needing a scheduled job.
    await authService.pruneExpired(session);

    try {
      final url = await authService.beginFlow(session);
      final state = url.queryParameters['state'];
      if (state == null || state.isEmpty) return Response.seeOther(url);
      return Response.seeOther(
        url,
        headers: _cookieHeaders(
          name: authFlowCookieName,
          value: state,
          // Scoped to the callback, so it is not sent anywhere else.
          path: _flowCookiePath,
          secure: sl<AuthRuntime>().config.cookieSecure,
          maxAge: AuthService.flowLifetime,
        ),
      );
    } on AuthFlowException catch (e) {
      session.log(
        'Could not start a sign-in: ${e.message}',
        level: LogLevel.warning,
      );
      // 503 rather than 500: this is "not available", and the message is written
      // for whoever is looking at the screen.
      return Response(503, body: _plainText(e.message));
    }
  }
}

/// `GET /auth/callback` — completes the flow, sets the cookie, returns to the app.
class AuthCallbackRoute extends Route {
  AuthCallbackRoute() : super(methods: {Method.get});

  @override
  Future<Result> handleCall(Session session, Request request) async {
    final query = request.url.queryParameters;

    // The provider reports refusals here, e.g. access_denied when someone
    // cancels at the consent screen.
    final error = query['error'];
    if (error != null) {
      final description = query['error_description'] ?? '';
      session.log(
        'The identity provider refused the sign-in: $error '
        '$description',
      );
      return Response.badRequest(
        body: _plainText(
          'The identity provider refused this sign-in: $error'
          '${description.isEmpty ? '' : '\n$description'}',
        ),
      );
    }

    final code = query['code'];
    final state = query['state'];
    if (code == null || state == null) {
      return Response.badRequest(
        body: _plainText(
          'This callback URL is missing the code or state parameter. It is not '
          'meant to be opened directly — start at /auth/login.',
        ),
      );
    }

    final config = sl<AuthRuntime>().config;

    // See AuthLoginRoute. Checked before the flow is looked up, so a callback
    // opened in the wrong browser does not use up the flow it names.
    if (!flowCookieMatches(_readCookie(request, authFlowCookieName), state)) {
      session.log(
        'Refused a sign-in callback that this browser did not start.',
        level: LogLevel.warning,
      );
      return Response.forbidden(
        body: _plainText(
          'This sign-in was not started in this browser, or it took too long. '
          'Start again from the sign-in button.',
        ),
      );
    }

    try {
      final result = await sl<AuthService>().completeCallback(
        session,
        code: code,
        state: state,
      );
      // Redirect to the app rather than rendering anything, so the browser ends
      // up on a clean URL with no code or state left in the address bar or in
      // the session history.
      return Response.seeOther(
        Uri.parse('/'),
        headers: Headers.build(
          (h) => h.setCookie =
              _setCookie(
                value: result.cookieValue,
                // Derived from the public scheme, never hard-coded: a Secure
                // cookie on a plain-HTTP install is silently dropped by the
                // browser and sign-in looks like a no-op with no error
                // anywhere.
                secure: config.cookieSecure,
                maxAge: AuthService.sessionLifetime,
              ).add(
                // The flow is used up, so its cookie goes too rather than
                // riding along on every later visit to this path until it
                // expires. Same name, path and flags as it was set with;
                // Max-Age=0 drops it.
                _setCookie(
                  name: authFlowCookieName,
                  value: '',
                  path: _flowCookiePath,
                  secure: config.cookieSecure,
                  maxAge: Duration.zero,
                ).cookies.single,
              ),
        ),
      );
    } on AuthFlowException catch (e) {
      session.log(
        'A sign-in could not be completed: ${e.message}',
        level: LogLevel.warning,
      );
      return Response.forbidden(body: _plainText(e.message));
    }
  }
}

/// `GET /auth/session` — trades the cookie for a short-lived API bearer.
///
/// Same-origin with the app, so the browser sends the cookie automatically and
/// the app never has to hold the durable credential itself.
class AuthSessionRoute extends Route {
  AuthSessionRoute() : super(methods: {Method.get});

  @override
  Future<Result> handleCall(Session session, Request request) async {
    final cookie = readAuthCookie(request);
    if (cookie == null) {
      return _noSession('There is no sign-in cookie on this request.');
    }

    final runtime = sl<AuthRuntime>();
    if (!honoursSessionCookies(
      enforcing: runtime.isEnforcing,
      canSignIn: runtime.canSignIn,
      publicMode: runtime.config.publicMode,
    )) {
      return _noSession('Sign-in is switched off on this server.');
    }

    final IssuedApiToken? issued;
    try {
      issued = await sl<AuthService>().issueApiToken(session, cookie);
    } on TermsNotAcceptedException {
      return _noSession(
        'The terms of use have changed since you last accepted them.',
      );
    }
    if (issued == null) {
      return _noSession('This sign-in has expired or was signed out.');
    }
    return _tokenResponse(issued, renewCookie: issued.isGuest ? cookie : null);
  }

  /// A 401 that, on a public instance, also tells the app to show the entry
  /// notice. Nothing is created and no cookie is set until it is accepted.
  Response _noSession(String message) => Response.unauthorized(
    body: _json({
      'error': message,
      'needsAcceptance': sl<AuthRuntime>().config.publicMode,
    }),
  );
}

/// `POST /auth/guest` — the entry notice's "Accept and continue" button.
///
/// The only way a guest comes into existence: records the acceptance, starts the
/// guest session, sets the cookie, and answers exactly like `/auth/session` so
/// the app can carry straight on. Since nothing else issues a guest cookie, a
/// visitor who has not accepted the notice cannot reach a single endpoint.
///
/// A POST, never a GET: `SameSite=Lax` sends the cookie on a cross-site
/// top-level GET, so a link on another site could otherwise accept the terms on
/// a visitor's behalf.
///
/// ⚠️ Being a POST is not enough on its own. A form on another site can still
/// POST here as a top-level navigation, and the browser stores the `Set-Cookie`
/// of the answer — so the terms would be accepted and a guest session forced
/// onto the visitor without them ever seeing the notice. Hence the origin check:
/// only the app's own page (or a client that is no browser at all) gets in.
class AuthGuestRoute extends Route {
  AuthGuestRoute() : super(methods: {Method.post});

  @override
  Future<Result> handleCall(Session session, Request request) async {
    final refusal = OriginGuard.current.refuseUnlessSameOrigin(request);
    if (refusal != null) return refusal;

    final auth = sl<AuthService>();
    final CompletedSignIn accepted;
    try {
      accepted = await auth.acceptAsGuest(
        session,
        cookieValue: readAuthCookie(request),
      );
    } on AuthFlowException catch (e) {
      return Response.notFound(body: _json({'error': e.message}));
    }

    final issued = await auth.issueApiToken(session, accepted.cookieValue);
    if (issued == null) {
      return Response.unauthorized(
        body: _json({'error': 'This session could not be started.'}),
      );
    }
    return _tokenResponse(issued, renewCookie: accepted.cookieValue);
  }
}

/// The JSON both `/auth/session` and `/auth/guest` answer with.
///
/// [renewCookie] re-sends the cookie with a fresh `Max-Age`. Only ever for a
/// guest, whose session slides forward on every visit: without it the browser
/// would drop the cookie at its original expiry while the session it names was
/// still alive.
Response _tokenResponse(IssuedApiToken issued, {String? renewCookie}) {
  final now = DateTime.now().toUtc();
  return Response.ok(
    body: _json({
      'token': issued.token,
      'expiresIn': issued.expires.difference(now).inSeconds,
      'email': issued.email,
      'displayName': issued.displayName,
      'isAdmin': issued.isAdmin,
      'isGuest': issued.isGuest,
    }),
    headers: Headers.build((h) {
      // A bearer token must never be cached by a proxy or by the browser.
      h['cache-control'] = ['no-store'];
      if (renewCookie != null) {
        h.setCookie = _setCookie(
          value: renewCookie,
          secure: sl<AuthRuntime>().config.cookieSecure,
          maxAge: issued.sessionExpires.difference(now),
        );
      }
    }),
  );
}

/// `/auth/logout` — revokes the session, clears the cookie, returns to the app.
///
/// `POST` does the work. It used to be a GET, reached by a plain navigation —
/// which meant any page on any site could sign a visitor out with an
/// `<img src=".../auth/logout">`, since `SameSite=Lax` still sends the cookie
/// on a cross-site GET. A POST additionally has to come from the app's own
/// origin, so a cross-site form cannot do it either.
///
/// The app posts with `fetch` and then reloads itself. The answer is a redirect
/// to the app either way, so a plain HTML form posting here works too.
///
/// `GET` answers with a page holding a single "Sign out" button that posts back
/// here. That keeps an old app bundle (one still cached by the service worker)
/// and a bookmarked link working, while needing a real click — which cannot be
/// faked from another site, since the page refuses to be framed.
class AuthLogoutRoute extends Route {
  AuthLogoutRoute() : super(methods: {Method.get, Method.post});

  @override
  Future<Result> handleCall(Session session, Request request) async {
    if (request.method == Method.get) return _confirmationPage();

    final refusal = OriginGuard.current.refuseUnlessSameOrigin(request);
    if (refusal != null) return refusal;

    final cookie = readAuthCookie(request);
    if (cookie != null) {
      await sl<AuthService>().revokeByCookie(session, cookie);
    }

    return Response.seeOther(
      Uri.parse('/'),
      headers: _cookieHeaders(
        value: '',
        secure: sl<AuthRuntime>().config.cookieSecure,
        // Max-Age=0 tells the browser to drop it immediately.
        maxAge: Duration.zero,
      ),
    );
  }

  static Response _confirmationPage() => Response.ok(
    body: Body.fromString(
      '<!doctype html>\n'
      '<html lang="en"><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<title>Sign out of FLUMIP</title></head>'
      '<body style="font-family: sans-serif; margin: 3rem auto; '
      'max-width: 30rem; padding: 0 1rem;">'
      '<h1>Sign out of FLUMIP?</h1>'
      '<form method="post" action="/auth/logout">'
      '<button type="submit">Sign out</button> '
      '<a href="/">Back to FLUMIP</a>'
      '</form></body></html>\n',
      mimeType: MimeType.html,
    ),
    headers: Headers.build((h) => h['cache-control'] = ['no-store']),
  );
}

/// Query parameter `/auth/login` adds when it moves the browser to the public
/// URL, so that it moves it only once. See [loginRelayTarget].
const loginRelayedParameter = 'relayed';

/// Where `/auth/login` must send the browser before it starts a sign-in, or
/// null to start it right here.
///
/// The provider sends the browser back to `<appOrigin>/auth/callback`, and that
/// is where the flow cookie is checked. A cookie belongs to the host that set
/// it, so a sign-in started under any other name for the same server — the
/// short name beside `app.`, an IP address — came back without it and was
/// refused as "not started in this browser". Seen on staging, 2026-11-27.
/// Moving first sets the cookie on the host that will read it, and leaves the
/// signed-in browser on the public URL, where the session cookie then is too.
///
/// [addressedToApp] is [OriginGuard.addressedToApp]: only a definite "no" moves.
/// Unknown (no public URL, no `Host`) starts the flow here, as before.
///
/// ⚠️ Only once: the target carries [loginRelayedParameter], and a request
/// with it is never moved again. Behind a proxy that passes neither `Host` nor
/// `X-Forwarded-Host` on, every request looks addressed to another name, and
/// without this the browser would bounce between the two until it gave up.
Uri? loginRelayTarget({
  required String appOrigin,
  required bool? addressedToApp,
  required bool relayed,
}) {
  if (relayed || appOrigin.isEmpty || addressedToApp != false) return null;
  return Uri.parse('$appOrigin/auth/login?$loginRelayedParameter=1');
}

/// Whether the sign-in flow cookie [cookie] belongs to the callback's [state].
///
/// Compared in constant time: the cookie is a secret of the same kind as the
/// state itself.
bool flowCookieMatches(String? cookie, String state) {
  if (cookie == null || cookie.isEmpty || state.isEmpty) return false;
  return constantTimeEquals(utf8.encode(cookie), utf8.encode(state));
}

/// Whether `/auth/session` may trade a session cookie for a bearer at all.
///
/// ⚠️ Not when the server offers no sign-in, is not public and enforces
/// nothing — which is where `FLUMIP_AUTH_ENABLED=false` and a restart (the
/// documented escape) leave it. Switching sign-in off that way revokes nothing,
/// so the sessions from before stay in the table for up to
/// [AuthService.sessionLifetime], and the app, which asks this route once at
/// startup whatever `auth/config` says, would come up signed in as that
/// identity — administrator included — on a server that authenticates nobody.
///
/// Every other state honours them: while enforcing (including
/// `AuthRuntime`'s enforcing-without-discovery after a restart during a
/// provider outage, which is why the app asks at all), whenever a sign-in is
/// possible, and on a public instance, whose guests live on cookies. There is
/// no "sign-in optional" state this closes: with sign-in and public mode off
/// the runtime does not fetch discovery, so `canSignIn` is false there anyway.
bool honoursSessionCookies({
  required bool enforcing,
  required bool canSignIn,
  required bool publicMode,
}) => enforcing || canSignIn || publicMode;
