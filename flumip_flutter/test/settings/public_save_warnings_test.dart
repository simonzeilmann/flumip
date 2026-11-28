import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/settings/public_save_warnings.dart';
import 'package:flumip_flutter/settings/settings_form.dart';
import 'package:flumip_flutter/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'settings_form_test.dart' show settingsFixture;

/// The sign-in changes the server cannot check on a public instance, which the
/// settings tab asks about before saving.
void main() {
  late SettingsForm form;
  late Settings stored;

  setUp(() {
    form = SettingsForm();
    stored = settingsFixture(publicMode: true)
      ..oidcAdminEmails = 'admin@example.com, colleague@example.com';
    form.load(stored);
  });
  tearDown(() => form.dispose());

  List<String> warnings({
    String? me = 'admin@example.com',
    List<String> env = const [],
  }) => publicSaveWarnings(
    form: form,
    stored: stored,
    authStatus: AuthAdminStatusDto(envOverrides: env),
    myEmail: me,
  );

  test('nothing to say about an unchanged form', () {
    expect(warnings(), isEmpty);
  });

  test('nothing to say on an instance that is not public', () {
    form.publicMode = false;
    form.oidcClientId.text = 'other';
    form.oidcAdminEmails.text = 'colleague@example.com';
    expect(warnings(), isEmpty);
  });

  group('the provider credentials', () {
    test('a new client ID is warned about', () {
      form.oidcClientId.text = 'flumip-new';
      final said = warnings();
      expect(said, hasLength(1));
      expect(said.single, contains('changing the client ID'));
      expect(said.single, contains('private window'));
      expect(said.single, contains('12 hours'));
    });

    test('a typed secret is warned about, all changes in one sentence', () {
      form.oidcIssuer.text = 'https://id2.example';
      form.oidcClientSecret.text = 'rotated';
      expect(
        warnings().single,
        contains('changing the issuer URL and client secret'),
      );
    });

    test('whitespace alone is not a change', () {
      // The form trims these on save, so the server would see no change.
      form.oidcClientId.text = ' ${stored.oidcClientId} ';
      expect(warnings(), isEmpty);
    });

    test('a field the environment sets is left out', () {
      form.oidcClientId.text = 'ignored';
      expect(warnings(env: ['FLUMIP_OIDC_CLIENT_ID']), isEmpty);
    });
  });

  group('the administrator list', () {
    test('taking yourself off it is warned about', () {
      form.oidcAdminEmails.text = 'colleague@example.com';
      final said = warnings();
      expect(said, hasLength(1));
      expect(said.single, contains('taking yourself (admin@example.com) off'));
      expect(said.single, contains('only colleague@example.com can open'));
    });

    test('matched as the server matches it', () {
      // Case-insensitive, and split on commas, spaces or semicolons.
      form.oidcAdminEmails.text = 'Colleague@example.com; ADMIN@example.com';
      expect(warnings(me: 'Admin@Example.com'), isEmpty);
    });

    test('adding or removing somebody else is not', () {
      form.oidcAdminEmails.text = 'admin@example.com, third@example.com';
      expect(warnings(), isEmpty);
    });

    test('says nothing when you were never on it', () {
      // An administrator by token, say: nothing of theirs is being removed.
      form.oidcAdminEmails.text = 'colleague@example.com';
      expect(warnings(me: 'someone@example.com'), isEmpty);
      expect(warnings(me: null), isEmpty);
    });

    test('an emptied list is left to the server, which refuses it', () {
      form.oidcAdminEmails.text = '';
      expect(warnings(), isEmpty);
    });

    test('a list the environment sets is left out', () {
      form.oidcAdminEmails.text = 'colleague@example.com';
      expect(warnings(env: ['FLUMIP_OIDC_ADMIN_EMAILS']), isEmpty);
    });
  });

  test('both at once are both said', () {
    form.oidcClientId.text = 'flumip-new';
    form.oidcAdminEmails.text = 'colleague@example.com';
    expect(warnings(), hasLength(2));
  });

  group('the dialog', () {
    Future<Future<bool>> open(WidgetTester tester) async {
      late Future<bool> result;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => result = confirmPublicSave(context, [
                'First warning.',
                'Second warning.',
              ]),
              child: const Text('save'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('save'));
      await tester.pumpAndSettle();
      return result;
    }

    testWidgets('shows every warning', (tester) async {
      await open(tester);
      expect(find.text('First warning.'), findsOneWidget);
      expect(find.text('Second warning.'), findsOneWidget);
    });

    testWidgets('Save anyway goes ahead', (tester) async {
      final result = await open(tester);
      await tester.tap(find.text('Save anyway'));
      await tester.pumpAndSettle();
      expect(await result, isTrue);
    });

    testWidgets('Cancel does not', (tester) async {
      final result = await open(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await result, isFalse);
    });
  });
}
