import 'dart:io';

import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/auth/auth_runtime.dart';
import 'package:flumip_server/src/auth/authentication_handler.dart';
import 'package:flumip_server/src/services/mipgen_service.dart';
import 'package:flumip_server/src/services/snp_service.dart';
import 'package:serverpod/serverpod.dart';

import 'package:flumip_server/src/web/origin_guard.dart';
import 'package:flumip_server/src/web/routes/api_route.dart';
import 'package:flumip_server/src/web/routes/app_route.dart';
import 'package:flumip_server/src/web/routes/auth_routes.dart';
import 'package:flumip_server/src/web/routes/download.dart';
import 'package:flumip_server/src/web/routes/snp_upload.dart';
import 'package:flumip_server/src/web/routes/ucsc_track.dart';

import 'src/generated/protocol.dart';
import 'src/generated/endpoints.dart';

// This is the starting point of your Serverpod server. In most cases, you will
// only need to make additions to this file if you add future calls,  are
// configuring Relic (Serverpod's web-server), or need custom setup work.

void run(List<String> args) async {
  // Initialize Serverpod and connect it with your generated code.
  //
  // ⚠️ httpResponseHeaders replaces Serverpod's default, which answered every
  // API response with `Access-Control-Allow-Origin: *` — letting any web page a
  // user opened read the API through their browser. The CORS answer is now
  // made per request, for allowed origins only; see origin_guard.dart.
  final pod = Serverpod(
    args,
    Protocol(),
    Endpoints(),
    httpResponseHeaders: Headers.build((h) {
      h.accessControlAllowMethods = AccessControlAllowMethodsHeader.methods([
        Method.post,
      ]);
    }),
  );

  // Configured before any route is added, and before the server starts.
  _installOriginGuard(pod);

  // Lets the OIDC client secret be supplied as FLUMIP_OIDC_CLIENT_SECRET in the
  // environment, or as `oidcClientSecret` in config/passwords.yaml, rather than
  // being stored in the database. Must come before anything reads it.
  pod.loadCustomPasswords([
    (envName: 'FLUMIP_OIDC_CLIENT_SECRET', alias: 'oidcClientSecret'),
  ]);

  // Installed unconditionally, even when single sign-on is switched off.
  //
  // Serverpod's default handler throws UnimplementedError, and the framework
  // calls the handler whenever a request carries an `authorization` header. A
  // browser holding a token from before SSO was turned off would therefore get a
  // 500 on every call to every endpoint — including the settings endpoint needed
  // to fix it. Ours resolves an unknown token to null, which comes out as a
  // clean 401 that the client can recover from.
  pod.authenticationHandler = flumipAuthenticationHandler;

  _addWebRoutes(pod);

  final authRuntime = sl<AuthRuntime>();

  // Read the configuration before the server accepts a single request, so there
  // is no window in which the gate is unenforced. This is possible because the
  // database pool is started in the Serverpod constructor, not in start().
  //
  // On a fresh database the settings table does not exist yet — migrations are
  // applied inside start() — so this read fails. refresh() is total and handles
  // that itself: until a read succeeds the gate refuses requests (unless the
  // environment alone switches sign-in and public mode off), and the refresh
  // after start() picks up the stored settings. A brand-new install therefore
  // answers 401 for the moment between the two, which is the price of never
  // starting open on a database blip.
  await pod.withSession(authRuntime.refresh, enableLogging: false);

  // Start the server.
  await pod.start();

  // Re-read now that any migrations have been applied, then keep it current. The
  // periodic refresh doubles as the self-heal for "the identity provider was
  // unreachable at boot", and prunes expired sessions on the same tick.
  await pod.withSession(authRuntime.refresh, enableLogging: false);
  authRuntime.startPeriodicRefresh(pod);

  // Reconcile the SNP tree once the database is migrated. This is what heals an
  // import that was cut off by the restart we just performed — the row would
  // otherwise sit at `downloading` forever, since the thing that was updating it
  // no longer exists. It also backfills the genome link on every SNP predating
  // custom SNPs, without which the pickers would come up empty after upgrading.
  //
  // Deliberately not on the periodic tick: this walks only `customSnpDir`, but
  // `collectGenomes` — which also calls it — walks the whole genome tree with a
  // recursive size count, and that is hundreds of gigabytes of stat calls for
  // data that changes only when somebody puts a file there.
  //
  // Never fatal. A server that will not start because a data directory is
  // missing is far worse than one whose SNP list is briefly stale, and the
  // "Collect" button re-runs exactly this.
  await _runStartupStep(
    pod,
    (session) => sl<SnpService>().collectCustomSnps(session, atBoot: true),
    failure:
        'Could not reconcile SNPs at startup; the server is running anyway.',
  );

  // Pick up MIP generation runs the restart left behind: a project still
  // `active` with nothing polling it is checked (and finalised if its mipgen
  // is gone), and a queue left waiting is started. See recoverRuns.
  //
  // Never fatal, for the same reason as above. recoverRuns does not throw;
  // this is for whatever it calls that one day might.
  await _runStartupStep(
    pod,
    (session) => sl<MipgenService>().recoverRuns(session),
    failure:
        'Could not recover MIP generation runs at startup; the server is '
        'running anyway.',
  );
}

/// Decides who may call the API from a browser, and the method rules that go
/// with it, and installs that on both ports together with the security
/// headers.
void _installOriginGuard(Serverpod pod) {
  final rejectedOrigins = <String>[];
  OriginGuard.current = OriginGuard(
    OriginPolicy.fromEnvironment(
      Platform.environment,
      runMode: pod.runMode,
      rejected: rejectedOrigins,
    ),
  );
  if (rejectedOrigins.isNotEmpty) {
    print(
      'Warning: ignoring entries in ${OriginPolicy.allowedOriginsEnv} that are '
      'not origins (scheme://host[:port]): ${rejectedOrigins.join(', ')}',
    );
  }
  // Serverpod's own API port is bound to every interface too; same rules.
  pod.server.addMiddleware(OriginGuard.current.apiPortMiddleware);
  // nosniff, no framing, no referrer to other sites — on every web response.
  pod.webServer.addMiddleware(securityHeadersMiddleware, '/');
}

/// Adds every route of the web server: the Flutter app, the track, download
/// and upload routes, the sign-in flow, and the API under `/api`.
void _addWebRoutes(Serverpod pod) {
  // Setup the flutter project server.
  final flutterAppDir = Directory('web/app');

  if (!flutterAppDir.existsSync()) {
    print('Warning: Flutter web app not found at ${flutterAppDir.path}');
    print('Build your Flutter app and copy it to web/app/');
  } else {
    // The app is served with no caching, in every run mode.
    //
    // Up to Serverpod 3 this was a development-only override, because
    // FlutterRoute's default cached everything outside a short list
    // (index.html, flutter_bootstrap.js, …) for a **day** — and `main.dart.js`,
    // which is the entire app, is not on that list and is referenced with no
    // version query. So after a rebuild a browser that had visited before kept
    // running the *old* app for up to 24 hours. That is invisible and actively
    // misleading: the UI behaves as it did before the change, which reads as
    // "the fix did not work" rather than as a stale asset. It cost a full
    // debugging round already.
    //
    // Serverpod 4 makes `private, no-cache` the default for all Flutter assets,
    // so the override is gone and production gets the same treatment. That is
    // the right trade here — this is an internal tool where a deploy landing
    // correctly matters more than re-fetching the bundle — but it *is* a change:
    // production no longer caches `main.dart.js` for a day. If that bandwidth
    // ever matters, set `SERVERPOD_WEB_SERVER_FLUTTER_CACHE_CONTROL` in the
    // unit's EnvironmentFile rather than reinstating a branch here; caching then
    // becomes a deploy-time decision instead of a compiled-in one.
    //
    // ⚠️ This is only half of the staleness problem. The service worker sits in
    // front of the HTTP cache and can keep an old build alive regardless — see
    // "The service worker is ON" in HANDOFF.md.
    //
    // AppRoute, not FlutterRoute directly: FlutterRoute's index.html fallback
    // would otherwise swallow every other route's 404. See AppRoute.
    pod.webServer.addRoute(AppRoute(flutterAppDir));
  }

  // Keyed on the project's track token, not its id: the route is unauthenticated
  // by necessity (genome.ucsc.edu is the fetcher) so an unguessable path is what
  // keeps tracks from being enumerable. See UCSCTrackRoute.
  pod.webServer.addRoute(UCSCTrackRoute(), '/ucsc_track/:token');

  // Result files. Keyed on the project id and authorized against the caller's
  // cookie — see DownloadRoute for why this is a web route and not an endpoint.
  pod.webServer.addRoute(DownloadRoute(), '/download/:projectId/:fileName');

  // Uploaded SNP files, the same shape in reverse: the file is the whole request
  // body, so a gigabyte goes socket-to-disk without the process holding it, and
  // the browser's own session cookie authorizes it. See SnpUploadRoute.
  pod.webServer.addRoute(SnpUploadRoute(), '/snp_upload/:snpId/:fileName');

  // The sign-in flow runs on the web server, which is the origin the app itself
  // is served from — so the session cookie is set and read where the browser
  // actually is. API calls authenticate with a short-lived bearer minted from
  // that cookie at /auth/session, not with the cookie itself.
  pod.webServer.addRoute(AuthLoginRoute(), '/auth/login');
  pod.webServer.addRoute(AuthCallbackRoute(), '/auth/callback');
  pod.webServer.addRoute(AuthSessionRoute(), '/auth/session');
  // Public instances only: the entry notice's Accept button. See AuthGuestRoute.
  pod.webServer.addRoute(AuthGuestRoute(), '/auth/guest');
  pod.webServer.addRoute(AuthLogoutRoute(), '/auth/logout');

  // The API, under /api on the web port, so an install is one origin and a
  // TLS-terminating proxy needs a single upstream. Every build calls it here;
  // the API port itself is internal. Must be built before pod.start() — see
  // ApiRoute.
  pod.webServer.addRoute(
    ApiRoute(ApiRoute.forServer(pod.server)),
    '${ApiRoute.prefix}/**',
  );
}

/// Runs one start-up [step] in its own session, logging a failure as
/// [failure] instead of letting it stop the server.
Future<void> _runStartupStep(
  Serverpod pod,
  Future<void> Function(Session session) step, {
  required String failure,
}) => pod.withSession(enableLogging: false, (session) async {
  try {
    await step(session);
  } catch (e, stackTrace) {
    session.log(
      failure,
      level: LogLevel.error,
      exception: e,
      stackTrace: stackTrace,
    );
  }
});

// The hand-rolled `_withSession` helper that used to live here is gone:
// Serverpod 4 provides `Serverpod.withSession`, which does the same thing and
// additionally attaches the error and stack trace to the session when the
// callback throws, so a failure at startup reaches the logs instead of being
// swallowed by a bare `finally`.
