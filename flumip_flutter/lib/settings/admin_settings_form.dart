import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../ui/form_section.dart';
import '../ui/layout.dart';
import '../ui/responsive_row.dart';
import '../ui/theme.dart';
import 'settings_form.dart';
import 'sso_settings.dart';

/// The five sections an administrator edits: storage, tools, mail, sign-in,
/// security.
///
/// Takes the [SettingsForm] it writes into and calls [onChanged] whenever a
/// switch moves, because a switch changes which fields are shown — mail
/// collapses when it is off, and so do the SSO block and the public instance.
///
/// No `client` and no state of its own, so it can be pumped in a test. The tab
/// keeps everything that talks to the server.
class AdminSettingsForm extends StatelessWidget {
  const AdminSettingsForm({
    super.key,
    required this.form,
    required this.authStatus,
    required this.smtpPasswordConfigured,
    required this.settingsPasswordIsDefault,
    this.signedInAsAdmin = false,
    required this.onChanged,
    required this.onTestConnection,
    required this.onSendTestMail,
    this.header,
    this.saved,
  });

  /// The settings as last loaded or saved, or null where not known (most
  /// tests). Only the SSO block reads it: its "Test connection" probes the
  /// saved configuration, not the fields.
  final Settings? saved;

  /// Shown above the first section: the usage overview, in the app.
  final Widget? header;

  final SettingsForm form;

  /// What the server reports about the SSO setup that is not itself a setting:
  /// the computed redirect URI, whether a secret is stored, which fields an
  /// environment variable has taken over, and the discovery probe result.
  final AuthAdminStatusDto? authStatus;

  /// Whether the server holds an SMTP password.
  ///
  /// The password itself is never sent, so without this an empty box would be
  /// indistinguishable from no password at all — and an admin would retype one
  /// every time they touched an unrelated setting.
  final bool smtpPasswordConfigured;

  /// Whether the settings password is still the shipped `changeme`.
  ///
  /// Drives the warning under the password box. It has to be told, for the same
  /// reason as [smtpPasswordConfigured]: only a hash is stored, so the form
  /// cannot see the password and work it out.
  final bool settingsPasswordIsDefault;

  /// Whether this tab was opened by an administrator who signed in, rather than
  /// with the settings password. Public mode can only be switched on by one;
  /// see [publicModeBlocker].
  final bool signedInAsAdmin;

  final VoidCallback onChanged;
  final VoidCallback onTestConnection;
  final VoidCallback onSendTestMail;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: ContentWidth(
        maxWidth: ContentWidth.form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 20,
          children: [
            ?header,
            _storage(),
            _tools(),
            _mail(),
            _signIn(),
            _security(context),
            _publicInstance(context),
            _runLimits(),
          ],
        ),
      ),
    );
  }

  FormSection _storage() => FormSection(
    title: 'Storage',
    description: 'Where the server keeps projects, genomes and SNP sets.',
    children: [
      ResponsiveRow(
        minChildWidth: 280,
        children: [
          _path(form.baseDir, 'Base directory'),
          _path(form.projectDir, 'Project directory'),
        ],
      ),
      ResponsiveRow(
        minChildWidth: 280,
        children: [
          _path(form.genomeDir, 'Genome directory'),
          _path(form.customSnpDir, 'Custom SNP directory'),
        ],
      ),
      // Full width, and on its own: the helper runs to four lines, and pairing
      // it would set the height of whatever sat beside it.
      TextField(
        controller: form.snpSourceAllowedHosts,
        decoration: const InputDecoration(
          labelText: 'Allowed SNP download hosts',
          helperText:
              'Comma-separated, e.g. ftp.ncbi.nlm.nih.gov, '
              'hgdownload.soe.ucsc.edu. Subdomains match. Leave empty to '
              'allow any public address.\n'
              'Filling this in is what closes the DNS-rebinding gap the '
              'address checks cannot.',
          helperMaxLines: 4,
        ),
      ),
    ],
  );

  FormSection _tools() => FormSection(
    title: 'External tools',
    description: 'Absolute paths to MIPGEN and the scripts around it.',
    children: [
      ResponsiveRow(
        minChildWidth: 280,
        children: [
          _path(form.toolsDir, 'Tools directory'),
          _path(form.mipgenExecutable, 'MIPGEN executable'),
        ],
      ),
      ResponsiveRow(
        minChildWidth: 280,
        children: [
          _path(form.exonExtractScript, 'Exon extract script'),
          _path(
            form.bigGenePredToGenePred,
            'BigGenePred to GenePred executable',
          ),
        ],
      ),
    ],
  );

  FormSection _mail() => FormSection(
    title: 'Mail',
    description: 'Used for job notifications. Optional.',
    children: [
      SwitchListTile(
        value: form.mailActive,
        title: const Text('Send email'),
        subtitle: const Text(
          'Off means no notifications are sent, whatever a project asks for.',
        ),
        contentPadding: EdgeInsets.zero,
        onChanged: (value) {
          form.mailActive = value;
          onChanged();
        },
      ),
      if (form.mailActive) ...[
        ResponsiveRow(
          minChildWidth: 200,
          // A hostname wants the room; a five-digit port does not. Equal columns
          // would leave the port field 430px wide for four characters, which is
          // what it had before.
          flex: const [3, 1],
          children: [
            TextField(
              controller: form.smtpServer,
              decoration: const InputDecoration(labelText: 'SMTP server'),
            ),
            TextField(
              controller: form.smtpPort,
              decoration: const InputDecoration(labelText: 'Port'),
              keyboardType: TextInputType.number,
            ),
          ],
        ),
        ResponsiveRow(
          minChildWidth: 260,
          children: [
            TextField(
              controller: form.smtpUser,
              decoration: const InputDecoration(labelText: 'SMTP user'),
            ),
            TextField(
              controller: form.smtpFrom,
              decoration: const InputDecoration(labelText: 'From address'),
            ),
          ],
        ),
        // ⚠️ Write-only. The save path reads `.text`, sends it, then clears it —
        // so an empty field means "keep what is stored".
        TextField(
          controller: form.smtpPassword,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: 'SMTP password',
            helperMaxLines: 3,
            helperText: smtpPasswordConfigured
                ? 'A password is stored. Type here to replace it; leave '
                      'empty to keep it.'
                : 'No password stored. Leave empty for a relay that needs '
                      'no authentication.',
            suffixIcon: smtpPasswordConfigured
                ? const Tooltip(
                    message:
                        'A password is stored on the server. It is '
                        'never sent back to the browser.',
                    child: Icon(Icons.check, size: 18),
                  )
                : null,
          ),
        ),
        SwitchListTile(
          value: form.startTLS,
          title: const Text('Start TLS'),
          // What the server does with it (`SmtpMailSender.serverFor`): the
          // name alone suggests "off" means unencrypted, which it does not.
          subtitle: const Text(
            'On: mail is only sent over an encrypted connection with a valid '
            'certificate. Off: encryption is used when the mail server offers '
            'it, without checking its certificate. Port 465 is always '
            'encrypted.',
          ),
          contentPadding: EdgeInsets.zero,
          // ⚠️ The rebuild here is what the Checkbox this replaces omitted. That
          // was harmless only because it sat inside a ValueListenableBuilder and
          // nothing below it was conditional on the value. A SwitchListTile is
          // not, so without this the switch would not move.
          onChanged: (value) {
            form.startTLS = value;
            onChanged();
          },
        ),
        // Validates the SMTP configuration above without having to run a job.
        // Uses the currently saved settings, so save first after changing them.
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                controller: form.testMail,
                decoration: const InputDecoration(
                  labelText: 'Send test email to',
                  hintText: 'you@example.com',
                ),
                keyboardType: TextInputType.emailAddress,
                autocorrect: false,
              ),
            ),
            const SizedBox(width: 10),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: OutlinedButton(
                onPressed: onSendTestMail,
                child: const Text('Send test email'),
              ),
            ),
          ],
        ),
      ],
    ],
  );

  FormSection _signIn() => FormSection(
    title: 'Sign-in',
    description:
        'Single sign-on through an OpenID Connect provider. '
        'Off means anyone who can reach the server can use it.',
    children: [
      // ⚠️ Locked on while public mode is on, as the server insists. Visitors
      // are let in as guests either way; what this decides is how the server
      // behaves once public mode is switched off again, and off would open
      // every project to anybody.
      SwitchListTile(
        value: form.loginRequired,
        title: const Text('Require sign-in'),
        subtitle: form.publicMode
            ? const Text(
                'Stays on while public mode is on: it is how administrators '
                'get in, and it keeps projects private if public mode is '
                'switched off later.',
              )
            : null,
        contentPadding: EdgeInsets.zero,
        onChanged: form.publicMode
            ? null
            : (value) {
                form.loginRequired = value;
                onChanged();
              },
      ),
      if (form.loginRequired)
        // ⚠️ Not const: authStatus arrives asynchronously, and a const-elided
        // widget would never show the env-override markers.
        SsoSettings(
          issuerController: form.oidcIssuer,
          clientIdController: form.oidcClientId,
          clientSecretController: form.oidcClientSecret,
          publicUrlController: form.authPublicUrl,
          allowedDomainsController: form.oidcAllowedDomains,
          adminEmailsController: form.oidcAdminEmails,
          departmentClaimController: form.oidcDepartmentClaim,
          scopesController: form.oidcScopes,
          buttonLabelController: form.oidcButtonLabel,
          status: authStatus,
          onTestConnection: onTestConnection,
          saved: saved,
        ),
    ],
  );

  /// The settings password.
  ///
  /// It had no heading at all before — the password field sat between the
  /// sign-in block and a "Demo mode" checkbox (retired since; public mode
  /// replaced it), with nothing saying what either was for.
  ///
  /// Disabled on a public instance, which refuses the password: changing it
  /// there would look like it did something.
  FormSection _security(BuildContext context) {
    final public =
        form.publicMode ||
        (authStatus?.envOverrides.contains('FLUMIP_PUBLIC_MODE') ?? false);
    return FormSection(
      title: 'Security',
      children: [
        // ⚠️ Write-only, like the two secrets above. The save path reads `.text`,
        // sends it and clears it, so an empty field means "keep the current
        // password". The server stores only a hash and has nothing to show here.
        TextField(
          controller: form.newPassword,
          enabled: !public,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: 'Settings password',
            helperMaxLines: 3,
            helperText: public
                ? 'Not used on a public instance: only administrators who '
                      'sign in can open this tab. Switch public mode off to '
                      'change it.'
                : 'Opens this tab on an install without sign-in. Type here to '
                      'change it; leave empty to keep the current one.',
          ),
        ),
        // Shown instead of the password itself, which used to make this obvious
        // simply by sitting in the box above. Not on a public instance, where
        // nothing here could act on it.
        if (settingsPasswordIsDefault && !public)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 18,
                  color: Theme.of(context).colorScheme.error,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'This install still uses the default settings password. '
                    'Anyone who knows it can configure this server.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// Public mode, and everything a public instance needs that an internal one
  /// does not. See docs/public-instance.md.
  ///
  /// Rebuilt as the sign-in fields are typed into, not only when a switch
  /// moves: they decide whether the public mode switch can be turned on.
  Widget _publicInstance(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      form.oidcIssuer,
      form.oidcClientId,
      form.oidcClientSecret,
      form.oidcAdminEmails,
    ]),
    builder: (context, _) => _publicInstanceSection(context),
  );

  FormSection _publicInstanceSection(BuildContext context) {
    // Set in the environment: shown, but not editable, like the sign-in fields
    // the environment overrides — a value saved here would silently do nothing.
    final fromEnv =
        authStatus?.envOverrides.contains('FLUMIP_PUBLIC_MODE') ?? false;
    // Only ever stops it being switched *on*: switching off is the way out of
    // a public instance whose sign-in has gone wrong, and has to stay open.
    final blocker = fromEnv || form.publicMode
        ? null
        : publicModeBlocker(
            form: form,
            authStatus: authStatus,
            signedInAsAdmin: signedInAsAdmin,
          );
    return FormSection(
      title: 'Public instance',
      children: [
        SwitchListTile(
          value: form.publicMode,
          title: const Text('Public mode'),
          subtitle: Text(
            fromEnv
                ? 'Set by FLUMIP_PUBLIC_MODE in the environment.'
                : 'Anyone can use this server without an account. Visitors '
                      'accept a notice and see only their own projects, which '
                      'are deleted automatically. Administrators sign in: the '
                      'settings password no longer opens this tab.',
          ),
          isThreeLine: true,
          contentPadding: EdgeInsets.zero,
          onChanged: fromEnv || blocker != null
              ? null
              : (value) {
                  form.publicMode = value;
                  if (value) {
                    // Both follow from public mode: sign-in is locked on, and
                    // the password field is disabled — so a password typed
                    // into it before must not be sent with this save.
                    form.loginRequired = true;
                    form.newPassword.clear();
                  }
                  onChanged();
                },
        ),
        if (blocker != null)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.lock_outline,
                size: 18,
                color: context.colours.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  blocker,
                  style: context.text.bodySmall?.copyWith(
                    color: context.colours.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        if (form.publicMode) ...[
          ResponsiveRow(
            minChildWidth: 220,
            flex: const [1, 2],
            children: [
              TextField(
                controller: form.projectRetentionHours,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                  labelText: "Keep a visitor's project for (hours)",
                  helperMaxLines: 2,
                  helperText:
                      '48 is two days, 168 a week. Also what each "Keep longer" '
                      'adds.',
                ),
              ),
              // ⚠️ Says plainly which way the setting bites. Raising it
              // reprieves projects already queued for deletion; lowering it
              // cannot pull an existing deadline forward, because nothing wakes
              // up earlier than the time it was given.
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Raising this spares projects already scheduled for '
                  'deletion. Lowering it applies to new projects only.',
                  style: context.text.bodySmall?.copyWith(
                    color: context.colours.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          ResponsiveRow(
            minChildWidth: 220,
            children: [
              _number(
                form.maxProjectLifetimeDays,
                'Longest a project can be kept (days)',
                helper: 'How far "Keep longer" can go, from creation.',
              ),
              _number(
                form.guestMaxProjects,
                'Projects per visitor',
                helper: '0 means no limit.',
              ),
            ],
          ),
          // Visitors upload, never import from a URL: that would have the
          // server fetch whatever address an anonymous visitor typed.
          ResponsiveRow(
            minChildWidth: 220,
            children: [
              _number(
                form.guestSnpMaxMegabytes,
                'Largest SNP file a visitor can upload (MB)',
                helper: '0 means visitors cannot add SNP sets.',
              ),
              _number(
                form.guestMaxSnps,
                'SNP sets per visitor',
                helper: '0 means no limit.',
              ),
              _number(
                form.guestSnpRetentionDays,
                "Keep a visitor's SNP set for (days)",
                helper: 'Deleted when that day ends. It cannot be extended.',
              ),
            ],
          ),
          TextField(
            controller: form.publicNoticeText,
            minLines: 2,
            maxLines: 6,
            decoration: const InputDecoration(
              labelText: 'Terms of use on the entry notice',
              helperMaxLines: 3,
              helperText:
                  'Empty uses the default: non-commercial, academic research '
                  'use only. The cookie paragraph is always shown.',
            ),
          ),
          _number(
            form.termsVersion,
            'Terms version',
            helper:
                'Raise it after changing the terms: every visitor has to '
                'accept again. Their projects are kept.',
          ),
          ResponsiveRow(
            minChildWidth: 220,
            children: [
              _url(form.imprintUrl, 'Imprint (Impressum) URL'),
              _url(form.privacyUrl, 'Privacy policy URL'),
            ],
          ),
        ],
      ],
    );
  }

  /// Limits that keep one busy day from swamping the server. They apply to every
  /// install, and are off until set.
  FormSection _runLimits() => FormSection(
    title: 'Run limits',
    children: [
      ResponsiveRow(
        minChildWidth: 220,
        children: [
          _number(
            form.maxConcurrentRuns,
            'Designs running at once',
            helper: 'More wait in a queue. 0 means no limit.',
          ),
          _number(
            form.maxBwaThreads,
            'Most bwa threads per design',
            helper: '0 means no limit.',
          ),
        ],
      ),
    ],
  );

  TextField _number(
    TextEditingController controller,
    String label, {
    String? helper,
  }) => TextField(
    controller: controller,
    keyboardType: TextInputType.number,
    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
    decoration: InputDecoration(
      labelText: label,
      helperText: helper,
      helperMaxLines: 3,
    ),
  );

  TextField _url(TextEditingController controller, String label) => TextField(
    controller: controller,
    autocorrect: false,
    keyboardType: TextInputType.url,
    decoration: InputDecoration(labelText: label),
  );

  TextField _path(TextEditingController controller, String label) => TextField(
    controller: controller,
    autocorrect: false,
    decoration: InputDecoration(labelText: label),
  );
}

/// Why public mode cannot be switched on yet, or null when it can.
///
/// What the server refuses in `SettingsEndpoint.updateSettings`, said on the
/// switch rather than discovered at Save. A public server refuses the settings
/// password, so single sign-on is the only way back into Settings: the caller
/// has to have come in that way, and nothing an administrator needs to sign in
/// may be missing. A field an environment variable supplies counts as filled,
/// as it does on the server; a client secret counts once one is stored or typed.
///
/// The server still decides — this only spares the round trip.
String? publicModeBlocker({
  required SettingsForm form,
  required AuthAdminStatusDto? authStatus,
  required bool signedInAsAdmin,
}) {
  if (!signedInAsAdmin) {
    return 'Sign in as an administrator to switch this on. A public server '
        'no longer accepts the settings password, so signing in is the only '
        'way back into this tab.';
  }
  bool filled(TextEditingController field, String envName) =>
      field.text.trim().isNotEmpty ||
      (authStatus?.envOverrides.contains(envName) ?? false);
  final missing = [
    if (!filled(form.oidcIssuer, 'FLUMIP_OIDC_ISSUER')) 'the issuer URL',
    if (!filled(form.oidcClientId, 'FLUMIP_OIDC_CLIENT_ID')) 'the client ID',
    if (form.oidcClientSecret.text.trim().isEmpty &&
        !(authStatus?.secretConfigured ?? false))
      'the client secret',
    if (!filled(form.oidcAdminEmails, 'FLUMIP_OIDC_ADMIN_EMAILS'))
      'an administrator address',
  ];
  if (missing.isEmpty) return null;
  return 'Set up sign-in before switching this on, because it is how '
      'administrators get in. Missing: ${missing.join(', ')}.';
}
