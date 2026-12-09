import 'dart:async';

import 'package:flumip_flutter/auth/auth_controller.dart';
import 'package:flumip_flutter/auth/session_auth_key_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:serverpod_client/serverpod_client.dart';

/// [AuthController]'s two pieces of I/O are constructor parameters, so this runs
/// on the Dart VM with no browser, no server and no widget tree.
void main() {
  const anySession = SessionTokenResponse(
    token: 'a-token',
    expiresIn: Duration(minutes: 30),
    email: 'a@uni.example',
    displayName: 'Ada Lovelace',
  );

  /// Records where a sign-in or sign-out navigation went.
  late List<String> navigations;

  AuthController controllerFor({
    AuthConfigSnapshot config = const AuthConfigSnapshot(
      enabled: false,
      buttonLabel: 'Sign in',
    ),
    Object? configError,
    SessionTokenResponse? session,
    Object? sessionError,
    int? sessionNullAfter,
    Future<void> Function()? logOut,
  }) {
    var sessionCalls = 0;
    return AuthController(
      navigate: navigations.add,
      logOut: logOut,
      fetchConfig: () async {
        if (configError != null) throw configError;
        return config;
      },
      fetchSession: () async {
        if (sessionError != null) throw sessionError;
        sessionCalls++;
        if (sessionNullAfter != null && sessionCalls > sessionNullAfter) {
          return null;
        }
        return session;
      },
    );
  }

  setUp(() => navigations = []);

  group('sign-in disabled — the default install', () {
    test('bootstrap reports disabled', () async {
      final controller = controllerFor();
      await controller.bootstrap();
      expect(controller.state, AuthState.disabled);
    });

    test('no auth key provider is installed', () async {
      // The load-bearing assertion for "running without authentication is the
      // standard case": with no provider, not one request carries an
      // Authorization header, so the server's handler is never even reached.
      final controller = controllerFor();
      await controller.bootstrap();
      expect(controller.authKeyProvider, isNull);
    });

    test(
      'the session endpoint is asked once, and its 401 means disabled',
      () async {
        // ⚠️ It used to be not asked at all, which locked out everyone with a
        // live session while the server enforced sign-in with its provider
        // down (see the next group). One plain same-origin GET that answers 401
        // is what a default install pays for that; no API request carries an
        // Authorization header either way.
        var asked = 0;
        final controller = AuthController(
          navigate: navigations.add,
          fetchConfig: () async =>
              const AuthConfigSnapshot(enabled: false, buttonLabel: 'x'),
          fetchSession: () async {
            asked++;
            return null;
          },
        );
        await controller.bootstrap();
        expect(asked, 1);
        expect(controller.state, AuthState.disabled);
        expect(controller.authKeyProvider, isNull);
      },
    );

    test(
      'a session endpoint that fails outright still means disabled',
      () async {
        // E.g. a 404 behind a proxy that does not forward /auth/*: not an error
        // worth showing anybody on an install with no sign-in.
        final controller = controllerFor(sessionError: Exception('404'));
        await expectLater(controller.bootstrap(), completes);
        expect(controller.state, AuthState.disabled);
        expect(controller.authKeyProvider, isNull);
        expect(controller.errorMessage, isNull);
      },
    );
  });

  group('provider down after a restart — config says not enabled', () {
    // The server reports `enabled` only once discovery has been fetched, but
    // keeps enforcing for an issuer that has signed people in before. Those
    // people must carry on.
    test('disabled config but a live cookie session → signedIn', () async {
      final controller = controllerFor(session: anySession);
      await controller.bootstrap();
      expect(controller.state, AuthState.signedIn);
      expect(controller.authKeyProvider, isNotNull);
      expect(
        await controller.authKeyProvider!.authHeaderValue,
        wrapAsBearerAuthHeaderValue('a-token'),
      );
      expect(controller.user!.email, 'a@uni.example');
    });

    test('disabled config and no session → disabled, no provider', () async {
      final controller = controllerFor();
      await controller.bootstrap();
      expect(controller.state, AuthState.disabled);
      expect(controller.authKeyProvider, isNull);
    });
  });

  group('sign-in enabled', () {
    const enabled = AuthConfigSnapshot(enabled: true, buttonLabel: 'Uni login');

    test('with no session, the state is signedOut', () async {
      final controller = controllerFor(config: enabled);
      await controller.bootstrap();
      expect(controller.state, AuthState.signedOut);
      expect(controller.authKeyProvider, isNull);
      expect(controller.buttonLabel, 'Uni login');
    });

    test('with a session, the state is signedIn', () async {
      final controller = controllerFor(config: enabled, session: anySession);
      await controller.bootstrap();
      expect(controller.state, AuthState.signedIn);
      expect(controller.authKeyProvider, isNotNull);
      expect(controller.user!.email, 'a@uni.example');
      expect(controller.user!.displayName, 'Ada Lovelace');
    });

    test('the provider yields a Bearer authorization header', () async {
      final controller = controllerFor(config: enabled, session: anySession);
      await controller.bootstrap();
      final header = await controller.authKeyProvider!.authHeaderValue;
      expect(header, isNotNull);
      expect(header, wrapAsBearerAuthHeaderValue('a-token'));
    });

    test('listeners are notified of the state change', () async {
      final controller = controllerFor(config: enabled, session: anySession);
      var notifications = 0;
      controller.addListener(() => notifications++);
      await controller.bootstrap();
      expect(notifications, greaterThan(0));
    });
  });

  group('failure handling', () {
    test('a server that cannot answer still yields a usable app', () async {
      // A blank screen would be the worst outcome: on a default install there is
      // nothing to sign in to anyway, so degrade to "no authentication".
      final controller = controllerFor(configError: Exception('offline'));
      await controller.bootstrap();
      expect(controller.state, AuthState.disabled);
      expect(controller.errorMessage, contains('offline'));
      expect(controller.authKeyProvider, isNull);
    });

    test('a failing session fetch does not throw out of bootstrap', () async {
      final controller = controllerFor(
        config: const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        sessionError: Exception('network down'),
      );
      await expectLater(controller.bootstrap(), completes);
      expect(controller.state, AuthState.disabled);
    });
  });

  group('revalidate', () {
    test('a session that has gone away moves the app to signedOut', () async {
      final controller = controllerFor(
        config: const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        session: anySession,
        // The bootstrap fetch and the provider's priming refresh succeed; the
        // next one finds the session gone.
        sessionNullAfter: 2,
      );
      await controller.bootstrap();
      expect(controller.state, AuthState.signedIn);

      await controller.revalidate();
      expect(controller.state, AuthState.signedOut);
      expect(controller.authKeyProvider, isNull);
      expect(controller.user, isNull);
    });

    test('does nothing when sign-in is disabled', () async {
      final controller = controllerFor();
      await controller.bootstrap();
      await controller.revalidate();
      expect(controller.state, AuthState.disabled);
    });

    test('a network failure while checking is not a lost session', () async {
      var calls = 0;
      final controller = AuthController(
        navigate: navigations.add,
        fetchConfig: () async =>
            const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        fetchSession: () async {
          if (++calls > 2) throw Exception('offline');
          return anySession;
        },
      );
      await controller.bootstrap();
      await controller.revalidate();
      expect(controller.state, AuthState.signedIn);
      expect(controller.user, isNotNull);
    });

    test('picks up a config that changed with the session', () async {
      // Public mode switched off: the session ends, and the visitor belongs on
      // the sign-in screen rather than an entry notice that cannot work.
      var config = const AuthConfigSnapshot(
        enabled: true,
        buttonLabel: 'x',
        publicMode: true,
      );
      SessionTokenResponse? session = anySession;
      final controller = AuthController(
        navigate: navigations.add,
        fetchConfig: () async => config,
        fetchSession: () async => session,
      );
      await controller.bootstrap();
      expect(controller.state, AuthState.signedIn);

      config = const AuthConfigSnapshot(enabled: true, buttonLabel: 'Uni');
      session = null;
      await controller.revalidate();
      expect(controller.state, AuthState.signedOut);
      expect(controller.buttonLabel, 'Uni');
    });
  });

  group('a 401 from the API — onCallFailed', () {
    const enabled = AuthConfigSnapshot(enabled: true, buttonLabel: 'x');

    /// A controller signed in through [fetch], which counts its calls.
    Future<(AuthController, List<int>)> signedIn(
      Future<SessionTokenResponse?> Function(int call) fetch,
    ) async {
      final calls = <int>[];
      final controller = AuthController(
        navigate: navigations.add,
        fetchConfig: () async => enabled,
        fetchSession: () {
          calls.add(calls.length + 1);
          return fetch(calls.length);
        },
      );
      await controller.bootstrap();
      return (controller, calls);
    }

    test('a lost session brings back the sign-in screen', () async {
      // Bootstrap and the priming refresh succeed; then the session is gone.
      final (controller, _) = await signedIn(
        (call) async => call <= 2 ? anySession : null,
      );
      expect(controller.state, AuthState.signedIn);

      controller.onCallFailed(ServerpodClientUnauthorized());
      await pumpEventQueue();

      expect(controller.state, AuthState.signedOut);
      expect(controller.authKeyProvider, isNull);
      expect(controller.user, isNull);
    });

    test('a provider that already gave up still asks again', () async {
      // The 401 that ended the session also made the provider remember it as
      // dead; only a forced refresh gets past that memory.
      final (controller, calls) = await signedIn(
        (call) async => call <= 2 ? anySession : null,
      );
      final provider = controller.authKeyProvider!;
      expect(
        await provider.refreshAuthKey(force: true),
        isNot(RefreshAuthKeyResult.success),
      );
      expect(
        await provider.refreshAuthKey(),
        RefreshAuthKeyResult.failedUnauthorized,
      );
      final before = calls.length;

      controller.onCallFailed(ServerpodClientUnauthorized());
      await pumpEventQueue();

      expect(calls.length, before + 1);
      expect(controller.state, AuthState.signedOut);
    });

    test('a session that is still good keeps the app', () async {
      final (controller, _) = await signedIn((_) async => anySession);
      controller.onCallFailed(ServerpodClientUnauthorized());
      await pumpEventQueue();
      expect(controller.state, AuthState.signedIn);
    });

    test('a burst of failing polls is one question', () async {
      final gate = Completer<void>();
      final (controller, calls) = await signedIn((call) async {
        if (call <= 2) return anySession;
        await gate.future;
        return null;
      });
      final before = calls.length;

      for (var i = 0; i < 5; i++) {
        controller.onCallFailed(ServerpodClientUnauthorized());
      }
      gate.complete();
      await pumpEventQueue();

      expect(calls.length, before + 1);
      expect(controller.state, AuthState.signedOut);

      // The sign-in screen's own 401s — the access and settings controllers
      // asking again without a bearer — must not start another round.
      controller.onCallFailed(ServerpodClientUnauthorized());
      await pumpEventQueue();
      expect(calls.length, before + 1);
    });

    test('other failures are not a reason to ask', () async {
      final (controller, calls) = await signedIn((_) async => anySession);
      final before = calls.length;
      controller.onCallFailed(Exception('timeout'));
      controller.onCallFailed(ServerpodClientInternalServerError());
      await pumpEventQueue();
      expect(calls.length, before);
    });

    test(
      'ignored before bootstrap and on an install with no sign-in',
      () async {
        var asked = 0;
        final controller = AuthController(
          navigate: navigations.add,
          fetchConfig: () async =>
              const AuthConfigSnapshot(enabled: false, buttonLabel: 'x'),
          fetchSession: () async {
            asked++;
            return null;
          },
        );
        controller.onCallFailed(ServerpodClientUnauthorized());
        await pumpEventQueue();
        expect(asked, 0);
        expect(controller.state, AuthState.unknown);

        await controller.bootstrap();
        final afterBootstrap = asked;
        controller.onCallFailed(ServerpodClientUnauthorized());
        await pumpEventQueue();
        expect(asked, afterBootstrap);
        expect(controller.state, AuthState.disabled);
      },
    );
  });

  group('navigation', () {
    test('signIn goes to /auth/login on the site origin', () async {
      final controller = controllerFor();
      controller.signIn('https://flumip.example');
      // A full-page navigation, not a popup: the cookie has to be set in the
      // browsing context the app runs in.
      expect(navigations, ['https://flumip.example/auth/login']);
    });

    test('signOut posts the logout, then reloads the app', () async {
      final order = <String>[];
      final controller = controllerFor(
        config: const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        session: anySession,
        logOut: () async => order.add('logOut'),
      );
      await controller.bootstrap();

      await controller.signOut('https://flumip.example');
      // The POST has to have finished before the page goes away, or the
      // navigation aborts it and the cookie survives.
      expect(order, ['logOut']);
      expect(navigations, ['https://flumip.example/']);
      // Only the server can clear an HttpOnly cookie, but the in-memory bearer
      // goes immediately.
      expect(controller.authKeyProvider, isNull);
      expect(controller.user, isNull);
    });

    test('the user stays while the logout POST is out', () async {
      // The state stays signedIn until the page goes away, and the app bar
      // reads `user!` in that state: a rebuild mid-POST used to throw.
      final posted = Completer<void>();
      final controller = controllerFor(
        config: const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        session: anySession,
        logOut: () => posted.future,
      );
      await controller.bootstrap();

      final signingOut = controller.signOut('https://flumip.example');
      await pumpEventQueue();
      expect(controller.state, AuthState.signedIn);
      expect(controller.user, isNotNull);
      expect(navigations, isEmpty);

      posted.complete();
      await signingOut;
      expect(navigations, ['https://flumip.example/']);
    });

    test('a failed logout lands on the sign-out page, not back in', () async {
      final controller = controllerFor(
        config: const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        session: anySession,
        logOut: () async => throw Exception('offline'),
      );
      await controller.bootstrap();

      await controller.signOut('https://flumip.example');
      // Reloading would keep the cookie and sign the visitor straight back in.
      expect(navigations, ['https://flumip.example/auth/logout']);
      expect(controller.user, isNull);
    });

    test('with no way to post, signOut goes to the sign-out page', () async {
      final controller = controllerFor(
        config: const AuthConfigSnapshot(enabled: true, buttonLabel: 'x'),
        session: anySession,
      );
      await controller.bootstrap();

      await controller.signOut('https://flumip.example');
      expect(navigations, ['https://flumip.example/auth/logout']);
      expect(controller.authKeyProvider, isNull);
    });
  });
}
