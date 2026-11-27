import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/settings/admin_settings_form.dart';
import 'package:flumip_flutter/settings/settings_form.dart';
import 'package:flumip_flutter/ui/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'settings_form_test.dart' show settingsFixture;

/// The five sections an administrator edits.
///
/// Reachable from a test only because it was lifted out of `settings_tab.dart`,
/// which imports `main.dart`. What it covers is the thing the tab cannot: which
/// fields are offered in which state.
Future<SettingsForm> pumpForm(
  WidgetTester tester, {
  bool mailActive = false,
  bool loginRequired = false,
  bool publicMode = false,
  bool smtpPasswordConfigured = false,
  bool settingsPasswordIsDefault = false,
  bool signedInAsAdmin = false,
  AuthAdminStatusDto? authStatus,
  VoidCallback? onSendTestMail,
}) async {
  final form = SettingsForm();
  addTearDown(form.dispose);
  form.load(
    settingsFixture(
      mailActive: mailActive,
      loginRequired: loginRequired,
      publicMode: publicMode,
    ),
  );

  tester.view.physicalSize = const Size(1200, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: AdminSettingsForm(
          form: form,
          authStatus: authStatus,
          smtpPasswordConfigured: smtpPasswordConfigured,
          settingsPasswordIsDefault: settingsPasswordIsDefault,
          signedInAsAdmin: signedInAsAdmin,
          onChanged: () {},
          onTestConnection: () {},
          onSendTestMail: onSendTestMail ?? () {},
        ),
      ),
    ),
  );
  return form;
}

void main() {
  testWidgets('all five sections are present, in order', (tester) async {
    await pumpForm(tester);

    for (final title in [
      'Storage',
      'External tools',
      'Mail',
      'Sign-in',
      'Security',
    ]) {
      expect(find.text(title), findsOneWidget, reason: 'missing: $title');
    }
  });

  group('mail collapses when it is off', () {
    testWidgets('off shows only the switch', (tester) async {
      await pumpForm(tester, mailActive: false);

      expect(find.text('Send email'), findsOneWidget);
      expect(find.text('SMTP server'), findsNothing);
      expect(find.text('Send test email'), findsNothing);
    });

    testWidgets('on shows the relay fields', (tester) async {
      await pumpForm(tester, mailActive: true);

      expect(find.text('SMTP server'), findsOneWidget);
      expect(find.text('Port'), findsOneWidget);
      expect(find.text('Start TLS'), findsOneWidget);
    });

    testWidgets('the test-mail button calls back', (tester) async {
      var sent = false;
      await pumpForm(
        tester,
        mailActive: true,
        onSendTestMail: () => sent = true,
      );

      await tester.tap(find.text('Send test email'));
      expect(sent, isTrue);
    });
  });

  group('the SMTP password box says what is stored', () {
    testWidgets('⚠️ a stored password is announced, never sent back', (
      tester,
    ) async {
      // Without this the empty box is indistinguishable from no password at
      // all, and an admin retypes one every time they touch a nearby setting.
      final form = await pumpForm(
        tester,
        mailActive: true,
        smtpPasswordConfigured: true,
      );

      expect(form.smtpPassword.text, isEmpty);
      expect(find.textContaining('A password is stored'), findsOneWidget);
    });

    testWidgets('no stored password says that instead', (tester) async {
      await pumpForm(tester, mailActive: true, smtpPasswordConfigured: false);
      expect(find.textContaining('No password stored'), findsOneWidget);
    });
  });

  group('sign-in', () {
    testWidgets('the SSO fields appear only when sign-in is required', (
      tester,
    ) async {
      await pumpForm(tester, loginRequired: false);
      expect(find.text('Require sign-in'), findsOneWidget);
      expect(find.text('OIDC issuer'), findsNothing);

      await pumpForm(tester, loginRequired: true);
      expect(find.text('OIDC issuer'), findsOneWidget);
    });
  });

  group('public instance', () {
    final secretStored = AuthAdminStatusDto(
      secretConfigured: true,
      envOverrides: const [],
    );

    SwitchListTile publicSwitch(WidgetTester tester) =>
        tester.widget(find.widgetWithText(SwitchListTile, 'Public mode'));

    testWidgets('the retention field appears only when public mode is on', (
      tester,
    ) async {
      await pumpForm(tester, publicMode: false);
      expect(find.text("Keep a visitor's project for (hours)"), findsNothing);

      await pumpForm(tester, publicMode: true);
      expect(find.text("Keep a visitor's project for (hours)"), findsOneWidget);
    });

    testWidgets('⚠️ it says which way the retention bites', (tester) async {
      // Raising it reprieves projects already queued for deletion; lowering it
      // cannot pull an existing deadline forward, because nothing wakes up
      // earlier than the time it was given.
      await pumpForm(tester, publicMode: true);
      expect(
        find.textContaining('Lowering it applies to new projects only'),
        findsOneWidget,
      );
    });

    testWidgets('there is no demo mode any more', (tester) async {
      await pumpForm(tester);
      expect(find.text('Demo mode'), findsNothing);
    });

    testWidgets('cannot be switched on with the settings password', (
      tester,
    ) async {
      // A public server refuses the password, so whoever switched it on that
      // way would be locked out of this tab.
      await pumpForm(tester, loginRequired: true, authStatus: secretStored);

      expect(publicSwitch(tester).onChanged, isNull);
      expect(
        find.textContaining('Sign in as an administrator'),
        findsOneWidget,
      );
    });

    testWidgets('cannot be switched on while sign-in is not set up', (
      tester,
    ) async {
      final form = await pumpForm(tester, signedInAsAdmin: true);
      form.oidcIssuer.clear();
      form.oidcClientId.clear();
      form.oidcAdminEmails.clear();
      await tester.pump();

      expect(publicSwitch(tester).onChanged, isNull);
      expect(
        find.textContaining(
          'Missing: the issuer URL, the client ID, the client secret, '
          'an administrator address.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('can be switched on once it is, as the fields are typed', (
      tester,
    ) async {
      // Rebuilt from the text fields, not only when a switch moves: the last
      // missing piece is typed, not toggled.
      final form = await pumpForm(
        tester,
        loginRequired: true,
        signedInAsAdmin: true,
        authStatus: secretStored,
      );
      form.oidcAdminEmails.clear();
      await tester.pump();
      expect(publicSwitch(tester).onChanged, isNull);
      expect(find.textContaining('an administrator address'), findsOneWidget);

      form.oidcAdminEmails.text = 'boss@example.com';
      await tester.pump();
      expect(publicSwitch(tester).onChanged, isNotNull);
      expect(find.textContaining('Missing:'), findsNothing);
    });

    testWidgets('a secret typed but not yet saved counts', (tester) async {
      // The save sends the secret before the settings, so the server sees it.
      final form = await pumpForm(tester, signedInAsAdmin: true);
      expect(publicSwitch(tester).onChanged, isNull);

      form.oidcClientSecret.text = 's3cret';
      await tester.pump();
      expect(publicSwitch(tester).onChanged, isNotNull);
    });

    testWidgets('can always be switched off', (tester) async {
      // The way out of a public instance whose sign-in has gone wrong.
      final form = await pumpForm(tester, publicMode: true);
      form.oidcClientId.clear();
      await tester.pump();

      expect(publicSwitch(tester).onChanged, isNotNull);
      expect(find.textContaining('Missing:'), findsNothing);
    });

    SwitchListTile signInSwitch(WidgetTester tester) =>
        tester.widget(find.widgetWithText(SwitchListTile, 'Require sign-in'));

    testWidgets('locks "Require sign-in" on while it is on', (tester) async {
      // Stored off, as a public instance set up before this rule may have it:
      // shown on, so the next save puts it right instead of being refused.
      await pumpForm(tester, loginRequired: false, publicMode: true);

      expect(signInSwitch(tester).value, isTrue);
      expect(signInSwitch(tester).onChanged, isNull);
      expect(find.text('OIDC issuer'), findsOneWidget);
    });

    testWidgets('"Require sign-in" is free again without it', (tester) async {
      await pumpForm(tester, loginRequired: true);
      expect(signInSwitch(tester).onChanged, isNotNull);
    });

    testWidgets('switching it on switches sign-in on too', (tester) async {
      final form = await pumpForm(
        tester,
        signedInAsAdmin: true,
        authStatus: secretStored,
      );
      form.loginRequired = false;
      form.newPassword.text = 'typed before';

      await tester.tap(find.widgetWithText(SwitchListTile, 'Public mode'));

      expect(form.publicMode, isTrue);
      expect(form.loginRequired, isTrue);
      expect(form.newPassword.text, isEmpty);
    });

    testWidgets('disables the settings password', (tester) async {
      // A public server refuses it, so changing it would do nothing.
      await pumpForm(tester, publicMode: true, settingsPasswordIsDefault: true);

      final field = tester.widget<TextField>(
        find.widgetWithText(TextField, 'Settings password'),
      );
      expect(field.enabled, isFalse);
      expect(find.textContaining('Not used on a public instance'), findsOne);
      expect(find.textContaining('default settings password'), findsNothing);
    });

    testWidgets('disables it when the environment makes the server public', (
      tester,
    ) async {
      await pumpForm(
        tester,
        authStatus: AuthAdminStatusDto(
          envOverrides: const ['FLUMIP_PUBLIC_MODE'],
        ),
      );

      final field = tester.widget<TextField>(
        find.widgetWithText(TextField, 'Settings password'),
      );
      expect(field.enabled, isFalse);
    });

    testWidgets('leaves the settings password alone elsewhere', (tester) async {
      await pumpForm(tester);

      final field = tester.widget<TextField>(
        find.widgetWithText(TextField, 'Settings password'),
      );
      expect(field.enabled, isNot(false));
    });
  });

  testWidgets('⚠️ the settings password is offered as write-only', (
    tester,
  ) async {
    // It used to be round-tripped — loaded with the stored password and sent
    // back verbatim — so the helper said the opposite of this. The server now
    // stores only a hash and has nothing to put in the box, which makes an empty
    // box mean "keep the current password".
    final form = await pumpForm(tester);

    expect(form.newPassword.text, isEmpty);
    expect(
      find.textContaining('leave empty to keep the current one'),
      findsOneWidget,
    );
  });

  testWidgets('says nothing about the password when it has been changed', (
    tester,
  ) async {
    await pumpForm(tester, settingsPasswordIsDefault: false);

    expect(find.textContaining('default settings password'), findsNothing);
  });

  testWidgets('⚠️ warns while the password is still the shipped default', (
    tester,
  ) async {
    // The whole point of `changeme` is that it gets changed, and the only thing
    // that used to make "it has not been" visible was the password sitting
    // readable in the box above.
    await pumpForm(tester, settingsPasswordIsDefault: true);

    expect(
      find.textContaining('still uses the default settings password'),
      findsOneWidget,
    );
  });
}
