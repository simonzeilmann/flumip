import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:flutter/foundation.dart';

import '../error_text.dart';
import 'settings_form.dart';

/// Which of the five things the settings tab can be showing.
///
/// ⚠️ **The order these are decided in is the whole point**, and getting it
/// wrong produced the two bugs this replaced: an administrator shown a password
/// box for a password they did not need, and an ordinary user shown one that
/// worked. Derived once, here, where a test can check every branch.
enum SettingsView {
  /// The access question has not been answered yet.
  loading,

  /// The access question itself failed. Offers a retry, never a password box.
  retry,

  /// Sign-in is not being enforced, so the settings password still opens this.
  passwordGate,

  /// A signed-in non-administrator. There is nothing here for them.
  noSettings,

  /// The real thing.
  adminForm,
}

/// Server configuration: who may see it, what it currently is, and what happens
/// when it is saved.
///
/// Every piece of I/O is a constructor parameter, so this runs on the Dart VM
/// with no server. It owns the [SettingsForm] as well, because the read half and
/// the write half only mean anything together — see the warnings there.
class SettingsController extends ChangeNotifier {
  SettingsController({
    required this._loadAccess,
    required this._loadSettings,
    required this._saveSettings,
    required this._setSmtpPassword,
    required this._setOidcClientSecret,
    required this._setSettingsPassword,
    required this._smtpPasswordConfigured,
    required this._settingsPasswordIsDefault,
    required this._loadAuthStatus,
    required this._sendTestMail,
    required this._signOut,
    this._auth,
    this._loadUsage,
  }) {
    // ⚠️ Asked again whenever sign-in state changes, not just once.
    //
    // TabBarView builds all three tabs when the app starts, so the first answer
    // describes an anonymous caller — `isAdmin: false`, and on an install that is
    // not enforcing, `passwordAccepted: true`. Caching that was the bug: an
    // administrator was shown a password box, and so was everyone else, because
    // the question had been asked before there was anybody to ask about.
    _auth?.addListener(_onAuthChanged);
  }

  final Future<UserSettingsDto> Function() _loadAccess;
  final Future<Settings> Function(String password) _loadSettings;
  final Future<void> Function(String password, Settings settings) _saveSettings;
  final Future<void> Function(String password, String smtpPassword)
  _setSmtpPassword;
  final Future<void> Function(String password, String secret)
  _setOidcClientSecret;
  final Future<void> Function(String password, String newPassword)
  _setSettingsPassword;
  final Future<bool> Function(String password) _smtpPasswordConfigured;
  final Future<bool> Function(String password) _settingsPasswordIsDefault;
  final Future<AuthAdminStatusDto> Function(String password) _loadAuthStatus;
  final Future<void> Function(String password, String to) _sendTestMail;
  final void Function() _signOut;
  final Listenable? _auth;

  /// The usage overview, or null where nothing provides one (most tests).
  final Future<UsageStatsDto> Function(String password)? _loadUsage;

  /// ⚠️ Created once and never rebuilt — every warning on [SettingsForm] depends
  /// on that, and all three of them fail *silently*.
  final form = SettingsForm();

  UserSettingsDto? _access;
  bool _accessFailed = false;
  Settings? _settings;
  AuthAdminStatusDto? _authStatus;
  bool _smtpConfigured = false;
  bool _passwordIsDefault = false;
  String? _errorMessage;
  bool _disposed = false;
  UsageStatsDto? _usage;
  String? _usageError;
  bool _usageLoading = false;

  final _messages = StreamController<String>.broadcast();

  Settings? get settings => _settings;
  AuthAdminStatusDto? get authStatus => _authStatus;

  /// Whether the caller came in as a signed-in administrator rather than with
  /// the settings password — the only way public mode can be switched on.
  bool get signedInAsAdmin => _access?.isAdmin ?? false;
  bool get smtpPasswordConfigured => _smtpConfigured;

  /// Whether the settings password is still the shipped `changeme`.
  ///
  /// The tab warns when it is. Nothing used to warn, because the password was
  /// visible in its own box and an administrator could see for themselves; now
  /// that only a hash is stored, this is what replaces that.
  bool get settingsPasswordIsDefault => _passwordIsDefault;
  String? get errorMessage => _errorMessage;

  /// Counts and disk space for the overview, null until the first answer.
  UsageStatsDto? get usage => _usage;

  /// Why the overview could not be loaded. Shown inside the overview only:
  /// the rest of the tab works without it.
  String? get usageError => _usageError;
  bool get usageLoading => _usageLoading;

  /// Whether this tab shows the overview at all.
  bool get hasUsage => _loadUsage != null;

  /// One-off reports — the tab turns these into snack bars.
  Stream<String> get messages => _messages.stream;

  /// What the tab should be showing.
  ///
  /// ⚠️ The order of these tests is load-bearing; see [SettingsView].
  SettingsView get view {
    if (_settings != null) return SettingsView.adminForm;
    if (_accessFailed) return SettingsView.retry;
    if (_access == null) return SettingsView.loading;
    // Only reachable when sign-in is not being enforced. Once it is, the server
    // stops accepting the password, so offering the box would be offering
    // something that cannot work.
    if (_access!.passwordAccepted) return SettingsView.passwordGate;
    return SettingsView.noSettings;
  }

  Future<void> load() => loadAccess();

  Future<void> loadAccess() async {
    try {
      final access = await _loadAccess();
      final wasAdmin = _access?.isAdmin ?? false;
      _access = access;
      _accessFailed = false;
      // An administrator who is one no longer must not keep the form on screen.
      // Signing out is handled in [_onAuthChanged]; this is the same identity
      // losing the role.
      if (wasAdmin && !access.isAdmin) _settings = null;
      _notify();
      // An administrator needs no password, so there is nothing to ask for: load
      // straight away rather than making them click through a box that would
      // have accepted an empty string.
      //
      // ⚠️ Only when nothing is loaded yet. This runs every time the tab is
      // mounted — `TabBarView` disposes the pages it is not showing — and
      // reloading refilled every field and cleared the typed secrets: an
      // administrator who glanced at another tab lost their edits. The
      // controller is app-wide precisely so that a tab switch keeps them, as it
      // always did for somebody who came in through the password gate. A
      // change of identity drops [_settings] first, so that still reloads.
      if (access.isAdmin && _settings == null) await loadSettings();
    } catch (e) {
      // ⚠️ Deliberately NOT falling back to the password form. Doing that turns
      // every transient failure into "type a password" — indistinguishable from
      // a real prompt, and the reason the earlier bug was so hard to read.
      _accessFailed = true;
      _errorMessage = 'Could not determine your access: ${describeError(e)}';
      _notify();
    }
  }

  Future<void> loadSettings() async {
    try {
      final loaded = await _loadSettings(form.password.text);
      _errorMessage = null;
      _settings = loaded;
      form.load(loaded);
      _notify();
      await _refreshStatuses();
      // Last: `df` on a slow mount can take seconds, and nothing above should
      // wait for it.
      await refreshUsage();
    } catch (e) {
      // ⚠️ `describeError`, never `'$e'`. A typed Serverpod exception stringifies
      // as `ArgumentException(message: …)` — the class name, the wrapper and the
      // sentence the server wrote, all shown to whoever typed the password. This
      // tab was the last place still doing that; the rest of the app has gone
      // through `describeError` since the project banners were written.
      _errorMessage = describeError(e);
      _notify();
    }
  }

  bool _saving = false;

  /// Whether [save] is waiting for the server. The tab disables its button.
  bool get saving => _saving;

  /// ⚠️ Ignored while a save is running. A double click with a new settings
  /// password typed sent `setSettingsPassword(old, new)` twice: the second
  /// arrived after the first had replaced the password, was refused with "This
  /// password is not correct." although the change had gone through, and
  /// counted as a failed attempt towards the throttle.
  Future<void> save() async {
    if (_saving) return;
    _saving = true;
    _notify();
    try {
      await _save();
    } finally {
      _saving = false;
      _notify();
    }
  }

  Future<void> _save() async {
    try {
      final updated = form.toSettings(id: _settings!.id);

      // Authenticated with the password the settings were loaded with; a new
      // password in [SettingsForm.newPassword] only takes over once the server
      // has accepted it, below.
      //
      // ⚠️ Both secrets are sent *before* the settings, so that switching SSO on
      // in the same save finds the secret already in place rather than refusing
      // as incomplete. Neither can travel in the Settings object: both are
      // serverOnly with no client-side counterpart. Typing something replaces
      // what is stored; leaving the box empty keeps it, which is why an
      // unrelated save cannot blank either by accident.
      if (form.smtpPassword.text.isNotEmpty) {
        await _setSmtpPassword(form.password.text, form.smtpPassword.text);
        form.smtpPassword.clear();
        _smtpConfigured = true;
      }

      if (form.oidcClientSecret.text.isNotEmpty) {
        await _setOidcClientSecret(
          form.password.text,
          form.oidcClientSecret.text,
        );
        form.oidcClientSecret.clear();
      }

      // ⚠️ Before the settings save, not after, and for two reasons.
      //
      // The credential this whole method authenticates with is
      // `form.password.text`, so the moment the server accepts a new one this
      // has to move over — the settings save immediately below is the first
      // thing that would otherwise present a password that no longer works.
      //
      // And the save has an early return: turning sign-in off ends every
      // session, including this one, and gives up on everything after it.
      // Changing the password at the end would mean an administrator who did
      // both in one save silently got only one.
      if (form.newPassword.text.isNotEmpty) {
        await _setSettingsPassword(form.password.text, form.newPassword.text);
        form.password.text = form.newPassword.text;
        form.newPassword.clear();
      }

      // Captured before the save, because that is what makes this a transition
      // rather than just a value.
      final wasRequiringLogin = _settings!.loginRequired;

      await _saveSettings(form.password.text, updated);

      if (wasRequiringLogin && !updated.loginRequired) {
        // ⚠️ The server has just ended every session, this one included — there
        // is nothing left to be signed in to. Navigating to /auth/logout clears
        // the HttpOnly cookie (only the server can) and reloads the app, which
        // then bootstraps into the no-authentication state it has now got.
        //
        // Returning here on purpose: everything below assumes a session that no
        // longer exists, and the status re-reads would simply fail.
        _signOut();
        return;
      }

      _errorMessage = null;
      _settings = updated;
      _notify();

      await _refreshStatuses();
      _say('Settings updated successfully');
    } catch (e) {
      _errorMessage = describeError(e);
      _notify();
    }
  }

  Future<void> sendTestMail() async {
    final to = form.testMail.text.trim();
    if (to.isEmpty) {
      _errorMessage = 'Enter an address to send the test email to.';
      _notify();
      return;
    }
    try {
      await _sendTestMail(form.password.text, to);
      _errorMessage = null;
      _notify();
      _say('Test email sent to $to');
    } catch (e) {
      _errorMessage = describeError(e);
      _notify();
    }
  }

  /// Re-reads the SSO status, including a live discovery probe.
  ///
  /// Failure is not fatal — the rest of the tab still works — so this only
  /// clears the panel rather than showing an error banner.
  Future<void> refreshAuthStatus() => _refreshAuthStatus();

  /// Re-reads what the server reports beside the settings themselves: the SSO
  /// status, and whether an SMTP password is stored and the settings password
  /// is the default. One after the other, each notifying as it lands.
  Future<void> _refreshStatuses() async {
    await _refreshAuthStatus();
    await _refreshSmtpPasswordStatus();
    await _refreshSettingsPasswordStatus();
  }

  Future<void> _refreshAuthStatus() async {
    try {
      _authStatus = await _loadAuthStatus(form.password.text);
    } catch (_) {
      _authStatus = null;
    }
    _notify();
  }

  /// Re-reads the usage overview. The previous numbers stay on screen while
  /// it runs, so the refresh button does not make the panel jump.
  Future<void> refreshUsage() async {
    final load = _loadUsage;
    if (load == null || _usageLoading) return;
    _usageLoading = true;
    _notify();
    try {
      _usage = await load(form.password.text);
      _usageError = null;
    } catch (e) {
      _usageError = describeError(e);
    } finally {
      _usageLoading = false;
      _notify();
    }
  }

  Future<void> _refreshSmtpPasswordStatus() async {
    try {
      _smtpConfigured = await _smtpPasswordConfigured(form.password.text);
    } catch (_) {
      // Not knowing is not the same as knowing there is none, but the only cost
      // of guessing low here is slightly more cautious wording.
      _smtpConfigured = false;
    }
    _notify();
  }

  Future<void> _refreshSettingsPasswordStatus() async {
    try {
      _passwordIsDefault = await _settingsPasswordIsDefault(form.password.text);
    } catch (_) {
      // Failing quiet, the same way as the SMTP status: a warning nobody can act
      // on because the call behind it failed is worse than no warning.
      _passwordIsDefault = false;
    }
    _notify();
  }

  /// Whatever was decided for the previous identity no longer applies.
  ///
  /// ⚠️ Drops the loaded settings too: signing out must not leave an
  /// administrator's configuration on screen.
  ///
  /// That includes a failed look-up: left set, [_accessFailed] kept the tab on
  /// its retry view — with the message already cleared — while the new
  /// identity's access was being asked for, instead of the spinner.
  void _onAuthChanged() {
    _access = null;
    _accessFailed = false;
    _settings = null;
    _errorMessage = null;
    _usage = null;
    _usageError = null;
    _notify();
    loadAccess();
  }

  void dismissError() {
    _errorMessage = null;
    _notify();
  }

  void _say(String message) {
    if (_disposed) return;
    _messages.add(message);
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _auth?.removeListener(_onAuthChanged);
    _messages.close();
    form.dispose();
    super.dispose();
  }
}
