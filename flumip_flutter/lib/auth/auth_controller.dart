import 'dart:async';
import 'dart:convert';

import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/auth/session_auth_key_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../error_text.dart';

/// Where the app is with respect to signing in.
enum AuthState {
  /// Before [AuthController.bootstrap] has finished.
  unknown,

  /// This server offers no sign-in. The default, and the case where the app
  /// behaves exactly as it did before any of this existed.
  disabled,

  /// A sign-in is offered and nobody is signed in.
  signedOut,

  /// Signed in, or — on a public instance — a guest who accepted the entry
  /// notice. [AuthController.user]'s `isGuest` tells the two apart.
  signedIn,

  /// A public instance, and this browser has not accepted the entry notice
  /// yet. Nothing on the server answers until it does.
  needsAcceptance,
}

/// Drives the app's sign-in state.
///
/// Its two pieces of I/O — asking the server whether sign-in is offered, and
/// fetching a bearer from `/auth/session` — are constructor parameters, so the
/// state machine is unit-testable without a browser or a server. See
/// `test/auth/auth_controller_test.dart`.
class AuthController extends ChangeNotifier {
  AuthController({
    required this._fetchConfig,
    required this._fetchSession,
    required this._navigate,
    this._acceptTerms,
    this._logOut,
  });

  /// Builds the controller the running app uses.
  ///
  /// [siteUrl] is the origin the app was served from, which is also the web
  /// server's — see `api_config.dart`. The `/auth/*` routes are there because
  /// that is where the session cookie lives.
  ///
  /// [navigate] performs a full-page navigation. It is supplied by the caller
  /// rather than done here so that this library imports nothing web-only and the
  /// state machine can be tested on the Dart VM.
  factory AuthController.forApp({
    required Client client,
    required String siteUrl,
    required void Function(String url) navigate,
  }) => AuthController(
    navigate: navigate,
    fetchConfig: () async {
      final config = await client.auth.config();
      return AuthConfigSnapshot(
        enabled: config.enabled,
        buttonLabel: config.buttonLabel,
        publicMode: config.publicMode,
        publicNoticeText: config.publicNoticeText,
        imprintUrl: config.imprintUrl,
        privacyUrl: config.privacyUrl,
        projectRetention: _hours(config.projectRetentionHours),
        maxProjectLifetime: _hours(config.maxProjectLifetimeHours),
        guestSnpMaxBytes: config.guestSnpMaxBytes,
        guestSnpRetention: config.guestSnpRetentionDays == null
            ? null
            : Duration(days: config.guestSnpRetentionDays!),
      );
    },
    fetchSession: () => fetchSessionToken(siteUrl),
    acceptTerms: () => acceptAsGuest(siteUrl),
    logOut: () => logOutOfSite(siteUrl),
  );

  static Duration? _hours(int? hours) =>
      hours == null ? null : Duration(hours: hours);

  final Future<AuthConfigSnapshot> Function() _fetchConfig;
  final Future<SessionTokenResponse?> Function() _fetchSession;
  final void Function(String url) _navigate;
  final Future<SessionTokenResponse> Function()? _acceptTerms;
  final Future<void> Function()? _logOut;

  AuthState _state = AuthState.unknown;
  AuthState get state => _state;

  String _buttonLabel = 'Sign in with SSO';
  String get buttonLabel => _buttonLabel;

  AuthConfigSnapshot _config = const AuthConfigSnapshot(
    enabled: false,
    buttonLabel: 'Sign in with SSO',
  );

  /// What the server said about itself at bootstrap: whether it is public,
  /// what the entry notice says, and how long projects are kept.
  AuthConfigSnapshot get config => _config;

  bool _accepting = false;

  /// Whether [accept] is waiting for the server.
  bool get accepting => _accepting;

  SessionTokenResponse? _user;

  /// The signed-in user, or null.
  SessionTokenResponse? get user => _user;

  String? _errorMessage;

  /// Why bootstrap could not determine the state, if it could not.
  String? get errorMessage => _errorMessage;

  MutexRefresherClientAuthKeyProvider? _authKeyProvider;

  /// The provider to install on the client, or null when there is nothing to
  /// authenticate with.
  MutexRefresherClientAuthKeyProvider? get authKeyProvider => _authKeyProvider;

  /// Determines whether a sign-in is needed and, if so, whether we have one.
  ///
  /// Never throws: a server that cannot answer must not stop the app from
  /// starting, because on a default install there is nothing to sign in to
  /// anyway.
  Future<void> bootstrap() async {
    try {
      final config = await _fetchConfig();
      _config = config;
      _buttonLabel = config.buttonLabel;

      if (!config.enabled && !config.publicMode) {
        // ⚠️ "Not enabled" means "nobody can start a sign-in right now", not
        // "nobody is signed in". The server reports `enabled` only once it has
        // fetched the provider's discovery document, yet keeps *enforcing*
        // sign-in when that provider is down after a restart, as long as it has
        // signed people in before (docs/authentication.md: "People already
        // signed in carry on"). Skipping `/auth/session` here locked exactly
        // those people out: no bearer, so every call was a 401.
        //
        // So ask once. On a default install there is no cookie and the answer
        // is a quick 401 — or anything else that fails — and this falls through
        // to `disabled` exactly as before, with authKeyProvider left null so not
        // a single API request carries an Authorization header.
        final session = await _sessionOrNull();
        if (session != null) {
          await _startSession(session);
          return;
        }
        _set(AuthState.disabled);
        return;
      }

      final session = await _fetchSession();
      if (session == null) {
        _set(_signedOutState);
        return;
      }
      await _startSession(session);
    } catch (e) {
      _errorMessage = describeError(e);
      _set(AuthState.disabled);
    }
  }

  /// Accepts the entry notice: the server creates this browser's guest
  /// identity, sets its cookie, and hands back a bearer.
  ///
  /// Never throws. A failure leaves the notice up with [errorMessage] set, so
  /// the visitor can try again.
  Future<void> accept() async {
    final acceptTerms = _acceptTerms;
    if (acceptTerms == null || _accepting) return;
    _accepting = true;
    _errorMessage = null;
    notifyListeners();
    try {
      await _startSession(await acceptTerms());
    } catch (e) {
      _errorMessage = describeError(e);
      notifyListeners();
    } finally {
      _accepting = false;
      notifyListeners();
    }
  }

  /// `/auth/session` where its failure must not count as one: anything that
  /// goes wrong is "no session".
  Future<SessionTokenResponse?> _sessionOrNull() async {
    try {
      return await _fetchSession();
    } catch (_) {
      return null;
    }
  }

  Future<void> _startSession(SessionTokenResponse session) async {
    _user = session;
    // Only installed once we know there is a session to refresh. Installing a
    // refreshing provider earlier risks a deadlock, because the header getter
    // triggers a refresh and the config call above is itself unauthenticated.
    _authKeyProvider = SessionAuthKeyProvider.wrapped(
      fetchSession: _fetchSession,
    );
    // Prime it so the first real request has a header rather than paying for a
    // round trip mid-flight.
    await _authKeyProvider!.refreshAuthKey(force: true);
    _errorMessage = null;
    _set(AuthState.signedIn);
  }

  /// Where a browser with no usable session lands: the entry notice on a
  /// public instance, the sign-in screen otherwise.
  AuthState get _signedOutState =>
      _config.publicMode ? AuthState.needsAcceptance : AuthState.signedOut;

  Future<void>? _revalidating;

  /// Re-checks whether the session is still good, after a 401 for instance.
  ///
  /// Only from [AuthState.signedIn]: there is nothing to re-check before
  /// bootstrap has finished, on an install with no sign-in, or once the
  /// sign-in screen is already up. That last one is also what keeps this from
  /// looping — swapping in the sign-in screen makes the access and settings
  /// controllers ask again, without a bearer, and those 401s land back here.
  ///
  /// One at a time: the app's polls tend to fail together, and a burst of 401s
  /// is one question for `/auth/session`, not one per poll.
  Future<void> revalidate() {
    if (_state != AuthState.signedIn) return Future.value();
    return _revalidating ??= _revalidate().whenComplete(
      () => _revalidating = null,
    );
  }

  Future<void> _revalidate() async {
    // Forced, because the provider remembers a dead session and would
    // otherwise answer from memory: a forced refresh clears that and asks
    // `/auth/session` again.
    final result = await _authKeyProvider?.refreshAuthKey(force: true);
    if (result == RefreshAuthKeyResult.success) return;
    // ⚠️ A network failure is not a lost session. `/auth/session` that cannot
    // be reached says nothing about the cookie, and throwing somebody out to
    // the sign-in screen over a blip would cost them whatever they had typed.
    if (result == RefreshAuthKeyResult.failedOther) return;
    _user = null;
    _authKeyProvider = null;
    // Asked again, because what ended the session may have changed the answer:
    // public mode switched off turns the entry notice into the sign-in screen.
    // Best effort — the answer from bootstrap stands if this fails.
    try {
      _config = await _fetchConfig();
      _buttonLabel = _config.buttonLabel;
    } catch (_) {}
    _set(_signedOutState);
  }

  /// Hooked to the client's `onFailedCall`: a 401 from any endpoint means the
  /// bearer is no longer accepted, so find out whether the session behind it
  /// still exists — and if not, bring back the sign-in screen.
  ///
  /// Without this the session could end under a running app — the twelve-hour
  /// limit, a raised terms version, a sign-out in another tab — and the app
  /// stayed "signed in" with every tab and poll showing errors until a reload.
  void onCallFailed(Object error) {
    if (error is ServerpodClientUnauthorized) unawaited(revalidate());
  }

  /// Starts a sign-in.
  ///
  /// A full-page navigation, not a popup or a new tab: the cookie has to be set
  /// in the browsing context the app is actually running in, and the redirect
  /// chain ends by loading the app again.
  void signIn(String siteUrl) => _navigate('$siteUrl/auth/login');

  /// Signs out: `POST /auth/logout`, then reloads the app.
  ///
  /// Only the server can clear the cookie, since it is `HttpOnly`. It used to
  /// be a plain navigation to `GET /auth/logout`, which meant any other site
  /// could sign a visitor out with an image tag; the server now does it only
  /// for a POST from the app's own origin. The reload afterwards is what makes
  /// the app bootstrap into the signed-out state.
  ///
  /// ⚠️ If the POST fails, or there is no way to send one, this goes to
  /// `GET /auth/logout` instead: a page with a single "Sign out" button. Simply
  /// reloading would leave the cookie in place and sign the visitor straight
  /// back in, which looks exactly like the button doing nothing.
  ///
  /// ⚠️ [user] is kept until the navigation, not dropped up front. The state
  /// stays [AuthState.signedIn] while the POST is out, and the app bar reads
  /// `user!` in that state — anything that rebuilt it in the meantime (a poll
  /// answering, a window resize) threw.
  Future<void> signOut(String siteUrl) async {
    _authKeyProvider = null;
    final logOut = _logOut;
    if (logOut == null) {
      _leave('$siteUrl/auth/logout');
      return;
    }
    try {
      await logOut();
    } catch (_) {
      _leave('$siteUrl/auth/logout');
      return;
    }
    _leave('$siteUrl/');
  }

  void _leave(String url) {
    _user = null;
    _navigate(url);
  }

  void _set(AuthState state) {
    _state = state;
    notifyListeners();
  }
}

/// The answer to "does this server want a sign-in?" — and, on a public
/// instance, what the entry notice says and how long projects are kept.
class AuthConfigSnapshot {
  const AuthConfigSnapshot({
    required this.enabled,
    required this.buttonLabel,
    this.publicMode = false,
    this.publicNoticeText = '',
    this.imprintUrl = '',
    this.privacyUrl = '',
    this.projectRetention,
    this.maxProjectLifetime,
    this.guestSnpMaxBytes,
    this.guestSnpRetention,
  });

  final bool enabled;
  final String buttonLabel;
  final bool publicMode;

  /// Replaces the notice's terms paragraph when not empty.
  final String publicNoticeText;
  final String imprintUrl;
  final String privacyUrl;

  /// How long a new project is kept, or null when nothing is deleted
  /// automatically.
  final Duration? projectRetention;

  /// The furthest "Keep longer" goes, measured from creation. Null exactly when
  /// [projectRetention] is.
  final Duration? maxProjectLifetime;

  /// The largest file a guest may upload as part of an SNP set, or null when
  /// guests cannot add SNP sets.
  final int? guestSnpMaxBytes;

  /// How long a guest's SNP set is kept. Null exactly when [guestSnpMaxBytes]
  /// is.
  final Duration? guestSnpRetention;
}

/// `POST /auth/guest`: accepts the entry notice on a public instance.
///
/// Same-origin, so the cookie it sets is stored without any further flag; the
/// answer is the same shape as `/auth/session`'s.
Future<SessionTokenResponse> acceptAsGuest(String siteUrl) async {
  final response = await http.post(
    Uri.parse('$siteUrl/auth/guest'),
    headers: const {'Accept': 'application/json'},
  );
  if (response.statusCode != 200) {
    throw http.ClientException(
      _serverError(response.body) ??
          'Unexpected status ${response.statusCode} from /auth/guest',
    );
  }
  return SessionTokenResponse.fromJson(
    jsonDecode(response.body) as Map<String, dynamic>,
  );
}

/// `POST /auth/logout`: ends this browser's session and clears its cookie.
///
/// Same-origin, so the browser sends the cookie and the `Origin` the server
/// checks, and stores the cleared cookie from the answer. The answer redirects
/// to the app, which `package:http` follows; anything that ends in an error
/// status is a failure.
Future<void> logOutOfSite(String siteUrl) async {
  final response = await http.post(Uri.parse('$siteUrl/auth/logout'));
  if (response.statusCode >= 400) {
    throw http.ClientException(
      'Unexpected status ${response.statusCode} from /auth/logout',
    );
  }
}

String? _serverError(String body) {
  try {
    final error = (jsonDecode(body) as Map<String, dynamic>)['error'];
    return error is String && error.isNotEmpty ? error : null;
  } catch (_) {
    return null;
  }
}

/// Fetches `/auth/session` from [siteUrl], returning null when not signed in.
///
/// Uses `package:http` directly rather than the Serverpod client because this is
/// a plain route on the web server, not an endpoint.
///
/// No `withCredentials` is needed even though the request must carry the session
/// cookie: [siteUrl] is the origin the app was served from, and browsers always
/// send cookies on same-origin requests. That flag only governs cross-origin
/// ones — which is precisely why the API calls, which *are* cross-origin, have to
/// use an `Authorization` header instead.
Future<SessionTokenResponse?> fetchSessionToken(String siteUrl) async {
  final response = await http.get(
    Uri.parse('$siteUrl/auth/session'),
    headers: const {'Accept': 'application/json'},
  );
  if (response.statusCode == 401) return null;
  if (response.statusCode != 200) {
    throw http.ClientException(
      'Unexpected status ${response.statusCode} from /auth/session',
    );
  }
  return SessionTokenResponse.fromJson(
    jsonDecode(response.body) as Map<String, dynamic>,
  );
}
