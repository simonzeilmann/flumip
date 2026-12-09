import 'package:serverpod/serverpod.dart';

/// Logs [start], runs [action], and if it throws, logs [failure] with the
/// exception before passing the exception on unchanged.
///
/// The shape of nearly every endpoint method: the guard (`requireProject`,
/// `authz.requireAdmin`, …) belongs inside [action], so that a refused guard is
/// logged like any other failure.
///
/// [isRefusal] picks out the exceptions that are an answer worded for the user
/// rather than a fault — an `ArgumentException`, say — and those are rethrown
/// without the error log.
///
/// A top-level function rather than a method so that the endpoint generator,
/// which publishes methods taking a [Session], never sees it — and so that
/// `SettingsEndpoint`, which is not a `FlumipEndpoint`, can use it too.
Future<T> logFailures<T>(
  Session session,
  Future<T> Function() action, {
  String? start,
  required String failure,
  bool Function(Object error)? isRefusal,
}) async {
  if (start != null) session.log(start, level: LogLevel.info);
  try {
    return await action();
  } catch (e) {
    if (!(isRefusal?.call(e) ?? false)) {
      session.log(failure, level: LogLevel.error, exception: e);
    }
    rethrow;
  }
}
