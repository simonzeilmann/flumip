import 'package:flumip_client/flumip_client.dart';
import 'package:http/http.dart' as http;

/// Turns a server error into something worth showing a person.
///
/// Every call site in the project UI used to interpolate the exception directly
/// (`'Failed to add gene: $e'`), which for a typed Serverpod exception yields its
/// `toString()` — class name, wrapper and all — rather than the message the
/// server actually wrote. That was tolerable while the only failures were
/// genuinely technical. It stops being tolerable with [ProjectAccessDeniedException],
/// which exists precisely to say one clear sentence to a user.
///
/// Unknown errors fall through to `'$error'`, i.e. exactly what the call sites
/// did before, so wrapping an existing message in this can only improve it.
String describeError(Object error) {
  if (error is ProjectAccessDeniedException) return error.message;
  if (error is FlumipFileNotFoundException) return error.message;
  if (error is ArgumentException) return error.message;
  if (error is BedCreationException) return error.message;
  if (error is http.ClientException) return _describeClientException(error);
  return '$error';
}

/// A failure of a plain `package:http` request — the `/auth/*` routes, chiefly,
/// whose errors reach a visitor on the entry notice before anything else works.
///
/// ⚠️ Its `toString()` is `ClientException: <message>, uri=<url>`: the class
/// name and the full URL, which is noise to a visitor. In a browser a network
/// failure arrives as the bare "XMLHttpRequest error." — the browser hides the
/// cause from scripts — so that one becomes a sentence a person can act on.
String _describeClientException(http.ClientException error) {
  final message = error.message.trim();
  if (message.isEmpty || message.contains('XMLHttpRequest error')) {
    return 'Could not reach the server.';
  }
  return message;
}

/// Whether this error means "signed in, but not allowed to touch that".
///
/// Distinct from a transient failure: retrying will not fix it, so the caller
/// should stop polling rather than re-reporting every ten seconds.
bool isAccessDenied(Object error) => error is ProjectAccessDeniedException;
