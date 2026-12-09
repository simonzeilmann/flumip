import 'package:flumip_client/flumip_client.dart';

import 'auth/auth_controller.dart';
import 'error_text.dart';

/// The share-link token in [uri], or null when the page was opened normally.
///
/// A share link is `<site>/#/p/<token>` — see `shareLinkFor`. The token lives in
/// the fragment so that it never reaches a server log; that also means only the
/// app itself can read it, which is what this is for.
String? shareTokenFrom(Uri uri) {
  final match = RegExp(r'^/?p/([A-Za-z0-9_-]+)/?$').firstMatch(uri.fragment);
  return match?.group(1);
}

/// Keeps a share-link token across a sign-in.
///
/// Signing in is a full-page round trip through the identity provider, and the
/// server's callback lands on `/`: the `#/p/<token>` fragment does not survive
/// it. Somebody who opened a share link while signed out used to sign in and
/// find the shared project never opened.
///
/// So the token is also put in the tab's `sessionStorage` — same tab, survives
/// the redirect, gone with the tab, and never sent anywhere, which keeps the
/// fragment-only promise above. [take] reads it back when the address bar has
/// no token; [clear] drops it once the link has been tried.
///
/// The storage is three callbacks so this runs on the Dart VM; `main.dart`
/// hands in the browser's.
class ShareTokenStash {
  ShareTokenStash({
    required this._read,
    required this._write,
    required this._remove,
  });

  final String? Function() _read;
  final void Function(String token) _write;
  final void Function() _remove;

  static final _token = RegExp(r'^[A-Za-z0-9_-]+$');

  /// The token to open: the one in [uri], stashed for the way back, or else
  /// one stashed by an earlier load of this tab.
  ///
  /// ⚠️ Storage that refuses (a sandboxed frame, a privacy mode) costs only the
  /// round trip, never the link in front of us — hence the swallowed errors.
  String? take(Uri uri) {
    final fromUrl = shareTokenFrom(uri);
    if (fromUrl != null) {
      try {
        _write(fromUrl);
      } catch (_) {}
      return fromUrl;
    }
    try {
      final stashed = _read();
      // Only ever something this wrote, but it is storage a script could
      // touch: anything that is not token-shaped is not one.
      if (stashed != null && _token.hasMatch(stashed)) return stashed;
    } catch (_) {}
    return null;
  }

  /// Forgets the stashed token, once it has been redeemed or has failed.
  void clear() {
    try {
      _remove();
    } catch (_) {}
  }
}

/// Opens the project a share link points at, once there is a session to open it
/// with.
///
/// On a public instance that is only after the entry notice has been accepted —
/// before then the server answers nothing — so this waits on [AuthController]
/// rather than acting at start-up. On an install with no sign-in it goes ahead
/// at once.
///
/// Browser-free, like everything outside `main.dart`: reading the address bar
/// and rewriting it are handed in as callbacks.
class ShareLinkOpener {
  ShareLinkOpener({
    required this._auth,
    required this._redeem,
    required this._reveal,
    required this._clearLink,
    required this._report,
  });

  final AuthController _auth;
  final Future<Project> Function(String token) _redeem;

  /// Puts the project in front of the user: refresh the list, open its tile.
  final Future<void> Function(Project project) _reveal;

  /// Takes the token out of the address bar, so a reload or a bookmark does
  /// not redeem it again and the link is not left on screen to be copied.
  final void Function() _clearLink;

  /// Shows a message — why the link could not be opened.
  final void Function(String message) _report;

  String? _token;

  /// Begins waiting to open [token]. Does nothing for a null token.
  void start(String? token) {
    if (token == null) return;
    _token = token;
    _auth.addListener(_check);
    _check();
  }

  Future<void> _check() async {
    final token = _token;
    if (token == null) return;
    final state = _auth.state;
    if (state != AuthState.signedIn && state != AuthState.disabled) return;

    _token = null;
    _auth.removeListener(_check);
    _clearLink();
    try {
      await _reveal(await _redeem(token));
    } on FlumipFileNotFoundException catch (e) {
      _report(e.message);
    } catch (e) {
      _report('Could not open the shared project: ${describeError(e)}');
    }
  }
}
