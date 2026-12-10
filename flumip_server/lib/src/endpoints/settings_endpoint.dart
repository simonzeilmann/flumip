import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/auth/auth_config.dart';
import 'package:flumip_server/src/auth/auth_runtime.dart';
import 'package:flumip_server/src/auth/authentication_handler.dart';
import 'package:flumip_server/src/auth/oidc_client.dart';
import 'package:flumip_server/src/services/auth_service.dart';
import 'package:serverpod/protocol.dart';
import 'package:serverpod/server.dart';

import '../generated/protocol.dart';
import '../services/mail_service.dart';
import '../services/settings_service.dart';
import '../services/usage_service.dart';
import 'endpoint_logging.dart';

/// An [ArgumentException] is a refusal worded for the user, not a fault, so it
/// passes through [logFailures] without an error log.
bool _isRefusal(Object error) => error is ArgumentException;

/// Endpoint for handling settings-related operations.
///
/// Deliberately **not** a [FlumipEndpoint]: [userSettings] has to answer before
/// the app knows anything, and the password route below has to keep working on
/// an install with no identities at all.
///
/// Every method gates itself instead, on an authenticated admin session or — only
/// while sign-in is not being enforced — the settings password. See
/// `SettingsService._isAdmin` for what that trades away, and for the escape that
/// is left when the identity provider is the thing that broke.
class SettingsEndpoint extends Endpoint {
  /// The registered settings service.
  ///
  /// ⚠️ The singleton, never a fresh `SettingsService()`: the service owns the
  /// settings-password throttle, and a new instance per access came with a
  /// new throttle — ten free guesses on every call, and never a wait. On an
  /// install that does not enforce sign-in, that left the password guessable
  /// without limit by anyone who can reach `/api`.
  SettingsService get settingsService => sl<SettingsService>();

  /// Instance of the mail service.
  MailService get mailService => MailService();

  /// What the calling user may see, and how they may get in.
  ///
  /// Answered for **anyone**, signed in or not, and deliberately leaks nothing:
  /// two booleans the app needs before it can decide what to draw. Without it
  /// the Settings tab has to guess — which is what produced the behaviour this
  /// replaced, where an administrator was shown a password box for a password
  /// they did not need, and a user was shown one that would have worked.
  ///
  /// **The extension point for per-user settings**: see [UserSettingsDto].
  ///
  /// \param session The current session.
  Future<UserSettingsDto> userSettings(Session session) async {
    final isAdmin = isAdminSession(session);
    return UserSettingsDto(
      isAdmin: isAdmin,
      // Not simply !enforcing: an admin never needs the box, so saying the
      // password is accepted would offer them a route they have no use for.
      passwordAccepted: !isAdmin && !signInIsEnforcing(),
    );
  }

  /// Retrieves the settings.
  ///
  /// \param session The current session.
  /// \param password The settings password, or null to rely on an admin session.
  /// \returns The retrieved [Settings] object.
  Future<Settings> getSettings(Session session, String? password) =>
      logFailures(
        session,
        start: "Retrieving settings",
        failure: "Error retrieving settings",
        isRefusal: _isRefusal,
        () => settingsService.getSettingsExternal(session, password),
      );

  /// Updates the settings.
  ///
  /// Gated like [getSettings]: the settings hold the SMTP credentials and the
  /// settings password itself, so writing them must be authenticated.
  ///
  /// The authentication configuration is re-read afterwards, so switching single
  /// sign-on on or off takes effect immediately rather than on the next refresh
  /// tick.
  ///
  /// \param session The current session.
  /// \param password The settings password, or null to rely on an admin session.
  /// \param settings The [Settings] object to update.
  Future<void> updateSettings(
    Session session,
    String? password,
    Settings settings,
  ) => logFailures(
    session,
    start: "Updating settings",
    failure: "Error updating settings",
    isRefusal: _isRefusal,
    () async {
      // Validates the caller; throws ArgumentException('This password is not
      // correct.') when neither the password nor an admin session authorises
      // this.
      await settingsService.requireAdmin(session, password);

      final runtime = sl<AuthRuntime>();

      // Read before writing, so the transition can be detected rather than
      // inferred from the incoming object — which may not be what actually gets
      // stored, since updateSettings merges an explicit field list. The runtime
      // is re-resolved first so that the "before" includes the environment as
      // it is now.
      final stored = await settingsService.getSettings(session);
      await runtime.refresh(session);
      final before = runtime.config;

      _refusePublicModeLockouts(session, stored: stored, incoming: settings);

      // ⚠️ And a public instance needs single sign-on that can actually
      // sign an administrator in, checked on what this save would leave
      // behind rather than on the switch alone: blanking the client ID or the
      // administrator list while public mode stays on is the same lockout. The
      // admin session that _refusePublicModeLockouts asks for only proves the
      // provider worked *before* this save.
      // Checked on the resolved configuration, so the environment counts both
      // ways — it can supply what Settings leaves empty, or force public mode on.
      final proposed = runtime.resolveFor(
        session,
        settings.copyWith(oidcClientSecret: stored.oidcClientSecret),
      );
      _requireAdminSignInForPublicMode(proposed);
      await _requireProviderForPublicMode(session, before, proposed);

      await settingsService.updateSettings(session, settings);
      await runtime.broadcastConfigChange(session);
      await _endSessionsLeftBehind(session, before, runtime.config);
    },
  );

  /// Refuses the two public-mode changes that are judged on the settings as
  /// sent ([incoming]) and as [stored], rather than on the resolved
  /// configuration.
  void _refusePublicModeLockouts(
    Session session, {
    required Settings stored,
    required Settings incoming,
  }) {
    // ⚠️ Switching public mode on is the one change here that can lock the
    // person making it out. It enforces from the moment it is saved, and
    // enforcing refuses the settings password — so an administrator who
    // saved it with the password, never having signed in, would have no way
    // back into Settings short of the environment or the database. Having
    // them be signed in proves the way back works before they need it.
    if (incoming.publicMode && !stored.publicMode && !isAdminSession(session)) {
      throw ArgumentException(
        message:
            'Sign in as an administrator before switching public mode on. '
            'A public server no longer accepts the settings password, so '
            'signing in is the only way back into Settings afterwards. '
            'Switch "Require sign-in" on, sign in with an address on the '
            'administrator list, then switch public mode on.',
      );
    }

    // ⚠️ "Require sign-in" stays on for as long as public mode is. It does
    // not affect visitors — public mode lets them in as guests either way —
    // but it is what a public server falls back to when public mode is
    // switched off: with it off, that server would open every project to
    // anybody. Switching both off in one save is a deliberate choice and is
    // allowed. Checked on the two settings rather than the resolved
    // configuration, so an environment variable forcing either one cannot
    // make every save fail.
    if (incoming.publicMode && !incoming.loginRequired) {
      throw ArgumentException(
        message:
            '"Require sign-in" cannot be switched off while public mode is '
            'on: signing in is how administrators get in, and it is what '
            'keeps projects private if public mode is switched off later. '
            'Switch public mode off first.',
      );
    }
  }

  /// Ends the sessions that a change from [before] to [after] has left with
  /// nothing to be signed in to.
  Future<void> _endSessionsLeftBehind(
    Session session,
    AuthConfig before,
    AuthConfig after,
  ) async {
    if (before.wantsSignIn && !after.wantsSignIn) {
      // Switching sign-in off ends every session, the caller's included.
      // Otherwise the tokens issued while it was on stay valid for their full
      // lifetime, so the app goes on showing people as signed in — and an
      // administrator as an administrator — on a server that no longer
      // authenticates anyone. The admin who threw the switch is logged out
      // too, which is the point: there is nothing left to be signed in to.
      //
      // A public instance still wants sign-in — it is how administrators get
      // in — so switching "Require sign-in" off there ends nothing.
      final ended = await sl<AuthService>().revokeAllSessions(session);
      session.log(
        'Sign-in switched off; ended $ended session(s).',
        level: LogLevel.info,
      );
    } else if (before.publicMode && !after.publicMode) {
      // Guests exist only on a public instance. Their bearers are already
      // refused by the authentication handler once public mode is off; this
      // removes the sessions behind them too. The refresh behind
      // `broadcastConfigChange` in [updateSettings] has normally done it (see
      // `AuthRuntime._endGuestSessionsIfNotPublic`, which also covers
      // FLUMIP_PUBLIC_MODE=false); repeated here so a save never depends on
      // that.
      final ended = await sl<AuthService>().revokeGuestSessions(session);
      if (ended > 0) {
        session.log(
          'Public mode switched off; ended $ended guest session(s).',
          level: LogLevel.info,
        );
      }
    }
  }

  /// Refuses a configuration that is a public instance on which no
  /// administrator could sign in.
  ///
  /// Public mode refuses the settings password, so single sign-on is the only
  /// way back into Settings. Switching it on without that, or taking it away
  /// while public mode is on, leaves nobody able to administer the server
  /// short of the environment or the database.
  void _requireAdminSignInForPublicMode(AuthConfig config) {
    if (!config.publicMode) return;
    final missing = config.missingForAdminSignIn;
    if (missing.isEmpty) return;
    throw ArgumentException(
      message:
          'Public mode needs single sign-on set up, because signing in is the '
          'only way into Settings on a public server. Missing: '
          '${missing.join(', ')}. Fill in the sign-in section first, or switch '
          'public mode off.',
    );
  }

  /// Refuses switching public mode on, or pointing a public instance at a
  /// different issuer, when that provider does not answer discovery.
  ///
  /// Only on those two changes, not on every save: a provider having an outage
  /// must not stop an administrator correcting the terms text. The settings tab
  /// shows the current provider's state for that (`getAuthAdminStatus`).
  ///
  /// ⚠️ An answer proves the issuer, not the client: whether the client ID and
  /// secret are registered there only shows at the first sign-in, which is why
  /// the app warns before saving a change to them.
  Future<void> _requireProviderForPublicMode(
    Session session,
    AuthConfig before,
    AuthConfig proposed,
  ) async {
    if (!proposed.publicMode) return;
    if (before.publicMode && before.issuer == proposed.issuer) return;
    try {
      await sl<OidcClient>().discover(proposed.issuer);
    } catch (e) {
      session.log(
        'Refused a public-mode save: the identity provider at '
        '${proposed.issuer} did not answer discovery. $e',
        level: LogLevel.warning,
      );
      throw ArgumentException(
        message:
            'The identity provider at ${proposed.issuer} did not answer, so '
            'nobody could sign in to this public server as an administrator. '
            'Check the issuer URL. "Test connection" tests the saved '
            'settings, so save the sign-in section with public mode off, and '
            'switch public mode on once the test succeeds. ($e)',
      );
    }
  }

  /// Sets the OIDC client secret.
  ///
  /// Separate from [updateSettings] because the secret is write-only: it is a
  /// `serverOnly` field, so it never travels to the browser and cannot be part of
  /// the [Settings] object the settings tab sends back. Passing an empty string
  /// clears it.
  ///
  /// \param session The current session.
  /// \param password The settings password, or null to rely on an admin session.
  /// \param secret The new client secret.
  Future<void> setOidcClientSecret(
    Session session,
    String? password,
    String secret,
  ) => logFailures(
    session,
    start: "Setting the OIDC client secret",
    failure: "Error setting the OIDC client secret",
    isRefusal: _isRefusal,
    () async {
      await settingsService.requireAdmin(session, password);
      final settings = await settingsService.getSettings(session);
      settings.oidcClientSecret = secret.trim().isEmpty ? null : secret.trim();
      // Clearing the secret on a public instance is the lockout
      // [updateSettings] refuses for the other sign-in fields.
      _requireAdminSignInForPublicMode(
        sl<AuthRuntime>().resolveFor(session, settings),
      );
      // ⚠️ Only this column, as for the settings password. Writing the whole
      // row put back every other setting as this call had read it, so a save
      // by a second administrator landing in between was silently undone.
      await Settings.db.updateRow(
        session,
        settings,
        columns: (t) => [t.oidcClientSecret],
      );
      await sl<AuthRuntime>().broadcastConfigChange(session);
    },
  );

  /// Stores the SMTP password, which is never sent back.
  ///
  /// Write-only, exactly like [setOidcClientSecret] and for the same reason: an
  /// ordinary field is serialised on every `getSettings`, so the mail account's
  /// password travelled to the browser in cleartext for anyone with the settings
  /// screen open.
  ///
  /// An empty [secret] clears it, which is how a relay that needs no
  /// authentication is configured. To *keep* the stored one, do not call this —
  /// saving the rest of the settings leaves it alone.
  Future<void> setSmtpPassword(
    Session session,
    String? password,
    String secret,
  ) => logFailures(
    session,
    start: "Setting the SMTP password",
    failure: "Error setting the SMTP password",
    isRefusal: _isRefusal,
    () async {
      await settingsService.requireAdmin(session, password);
      final settings = await settingsService.getSettings(session);
      settings.smtpPassword = secret.isEmpty ? null : secret;
      // Only this column; see [setOidcClientSecret].
      await Settings.db.updateRow(
        session,
        settings,
        columns: (t) => [t.smtpPassword],
      );
    },
  );

  /// Whether an SMTP password is stored, without revealing it.
  ///
  /// Lets the settings tab say "a password is stored, type here to replace it"
  /// rather than showing an empty box that looks like nothing is configured.
  Future<bool> smtpPasswordConfigured(Session session, String? password) async {
    await settingsService.requireAdmin(session, password);
    final settings = await settingsService.getSettings(session);
    return settings.smtpPassword?.isNotEmpty ?? false;
  }

  /// Changes the settings password, which is stored hashed and never sent back.
  ///
  /// Write-only for the same reason as [setSmtpPassword] and
  /// [setOidcClientSecret] — an ordinary field is serialized on every
  /// `getSettings` — but with one difference that matters: an empty
  /// [newPassword] is **refused**, not treated as "clear it". See
  /// `SettingsService.setSettingsPassword`.
  ///
  /// ⚠️ Authenticated with the *old* password (or an admin session). The caller
  /// must then start using the new one for subsequent calls; nothing about this
  /// endpoint's result does that for it.
  ///
  /// \param session The current session.
  /// \param password The current settings password, or null for an admin session.
  /// \param newPassword The replacement. Must not be empty.
  Future<void> setSettingsPassword(
    Session session,
    String? password,
    String newPassword,
  ) => logFailures(
    session,
    start: "Changing the settings password",
    failure: "Error changing the settings password",
    isRefusal: _isRefusal,
    () async {
      await settingsService.requireAdmin(session, password);
      await settingsService.setSettingsPassword(session, newPassword);
    },
  );

  /// Whether the settings password is still the shipped default.
  ///
  /// Hashing removed the only thing that used to make that visible — the
  /// password sitting readable in its own box — so the tab asks instead and
  /// warns. See `SettingsService.settingsPasswordIsDefault`.
  Future<bool> settingsPasswordIsDefault(
    Session session,
    String? password,
  ) async {
    await settingsService.requireAdmin(session, password);
    return settingsService.settingsPasswordIsDefault(session);
  }

  /// Everything the settings tab needs to show about the SSO setup that is not
  /// itself a stored setting.
  ///
  /// Runs a live discovery probe, mirroring how [sendTestMail] validates the SMTP
  /// configuration — the point is to fail here, with a readable message, rather
  /// than at someone's first sign-in attempt.
  ///
  /// \param session The current session.
  /// \param password The settings password, or null to rely on an admin session.
  Future<AuthAdminStatusDto> getAuthAdminStatus(
    Session session,
    String? password,
  ) async {
    await settingsService.requireAdmin(session, password);
    final runtime = sl<AuthRuntime>();
    // Re-resolve so the answer reflects the environment as it is now, not as of
    // the last refresh tick.
    await runtime.refresh(session);
    final config = runtime.config;

    var discovery = runtime.discovery;
    var error = runtime.discoveryError;
    if (config.isComplete && discovery == null) {
      // refresh() only probes when login is required; probe anyway so an admin
      // can validate the configuration before switching it on.
      try {
        discovery = await sl<OidcClient>().discover(config.issuer);
        error = null;
      } catch (e) {
        error = '$e';
      }
    }

    return AuthAdminStatusDto(
      enabled: config.loginRequired,
      enforcing: runtime.isEnforcing,
      secretConfigured: config.clientSecret.isNotEmpty,
      envOverrides: config.envOverrides,
      redirectUri: config.redirectUri,
      discoveryOk: discovery != null,
      discoveryError: error,
      authorizationEndpoint: discovery?.authorizationEndpoint,
      tokenEndpoint: discovery?.tokenEndpoint,
    );
  }

  /// How many users, projects, SNP sets and genomes the server holds, and how
  /// full the disks under the storage directories are.
  ///
  /// Gated like everything else here: user counts and paths are nobody else's
  /// business.
  ///
  /// \param session The current session.
  /// \param password The settings password, or null to rely on an admin session.
  Future<UsageStatsDto> getUsageStats(Session session, String? password) async {
    await settingsService.requireAdmin(session, password);
    final settings = await settingsService.getSettings(session);
    return UsageService().collect(session, settings);
  }

  /// Sends a test email so the SMTP configuration can be validated.
  ///
  /// \param session The current session.
  /// \param password The settings password, or null to rely on an admin session.
  /// \param to The recipient address.
  Future<void> sendTestMail(Session session, String? password, String to) =>
      logFailures(
        session,
        start: "Sending test mail",
        failure: "Error sending test mail",
        isRefusal: _isRefusal,
        () async {
          await settingsService.requireAdmin(session, password);
          return await mailService.sendTestMail(session, to);
        },
      );
}
