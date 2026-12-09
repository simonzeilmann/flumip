import 'package:flumip_server/src/generated/protocol.dart';
// Prefixed because the package's top-level `send` collides with
// [MailSender.send] below.
import 'package:mailer/mailer.dart' as mailer;
import 'package:mailer/smtp_server.dart';

/// Thin abstraction over SMTP delivery.
///
/// [MailService] depends on this instead of talking to the `mailer` package
/// directly so that tests can substitute a fake (see
/// `test/support/fake_mail_sender.dart`) and exercise the notification logic
/// without a real SMTP server.
abstract class MailSender {
  /// Sends a single message using the SMTP configuration held in
  /// [settings] ([Settings.smtpServer], [Settings.smtpPort],
  /// [Settings.smtpUser], [Settings.smtpPassword], [Settings.smtpFrom] and
  /// [Settings.startTLS]).
  ///
  /// [body] is the plain-text part and is always sent. [html], when given, is
  /// sent alongside it as `multipart/alternative`: clients that render HTML show
  /// that, the rest fall back to the text. Sending only HTML would leave the
  /// message blank for anyone reading plain text, which is why [body] stays
  /// required.
  ///
  /// Throws if delivery fails; callers decide whether that is fatal.
  Future<void> send({
    required Settings settings,
    required String to,
    required String subject,
    required String body,
    String? html,
  });
}

/// Default [MailSender] used in production; delegates to the `mailer` package.
class SmtpMailSender implements MailSender {
  const SmtpMailSender();

  @override
  Future<void> send({
    required Settings settings,
    required String to,
    required String subject,
    required String body,
    String? html,
  }) async {
    // An empty user means an unauthenticated relay; mailer expects null rather
    // than an empty string in that case.
    final user = settings.smtpUser.isEmpty ? null : settings.smtpUser;
    final password = (settings.smtpPassword?.isEmpty ?? true)
        ? null
        : settings.smtpPassword;

    final server = serverFor(settings, username: user, password: password);

    final message = mailer.Message()
      ..from = mailer.Address(settings.smtpFrom)
      ..recipients.add(to)
      ..subject = subject
      ..text = body;
    // Setting both makes mailer build multipart/alternative.
    if (html != null) message.html = html;

    await mailer.send(message, server);
  }

  /// The `mailer` server description for [settings]. Separate so the TLS
  /// decisions can be tested without an SMTP server.
  ///
  /// ⚠️ What mailer actually does, from its source (6.x `smtp_client.dart`,
  /// `connection.dart`), since its option names suggest otherwise:
  ///
  /// - It **always** upgrades with STARTTLS when the server offers it, and
  ///   verifies the certificate while doing so — whatever `allowInsecure` says.
  /// - `allowInsecure` only permits carrying on in plaintext when the server
  ///   offers no STARTTLS.
  /// - Implicit TLS (port 465, "SMTPS") needs `ssl: true`; without it mailer
  ///   speaks plaintext SMTP to a port expecting a TLS handshake, and times out
  ///   waiting for a greeting.
  ///
  /// So the "Start TLS" switch means "TLS is required, with a valid
  /// certificate" when on, and "TLS is used if the server offers it" when
  /// off. Off therefore also skips the certificate check: a relay that
  /// advertises STARTTLS with an internal-CA certificate failed the handshake
  /// before, although plaintext — strictly less secure — was already
  /// acceptable in that mode. Port 465 always means implicit TLS.
  static SmtpServer serverFor(
    Settings settings, {
    String? username,
    String? password,
  }) {
    final required = settings.startTLS;
    return SmtpServer(
      settings.smtpServer,
      port: settings.smtpPort,
      username: username,
      password: password,
      ssl: settings.smtpPort == 465,
      allowInsecure: !required,
      ignoreBadCertificate: !required,
    );
  }
}
