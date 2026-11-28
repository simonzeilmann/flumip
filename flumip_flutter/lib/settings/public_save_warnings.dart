import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';

import '../ui/dialog_body.dart';
import 'settings_form.dart';

/// How long the server keeps a sign-in session (`AuthService.sessionLifetime`).
///
/// The window an administrator has to find out that a change to single sign-on
/// broke it: their own session survives the change, so a mistake can still be
/// put right from this tab until it ends.
const sessionLifetimeHours = 12;

/// What an administrator should be told before saving the form on a public
/// instance, one paragraph per risk; empty when there is nothing to say.
///
/// Warnings rather than refusals, because each of these has a legitimate use:
/// providers rotate secrets, and administrators hand over to colleagues. What
/// the server *can* check it refuses on its own — a blank field, a provider that
/// does not answer (`SettingsEndpoint.updateSettings`). These are what it
/// cannot: whether the provider accepts this client, and whether the addresses
/// left on the list belong to people who can sign in.
///
/// Fields an environment variable has taken over are left out: the form's value
/// for them is not what the server uses, so changing it changes nothing.
List<String> publicSaveWarnings({
  required SettingsForm form,
  required Settings stored,
  required AuthAdminStatusDto? authStatus,
  required String? myEmail,
}) {
  if (!form.publicMode) return const [];
  bool fromEnv(String name) => authStatus?.envOverrides.contains(name) ?? false;

  final warnings = <String>[];

  final changed = [
    if (!fromEnv('FLUMIP_OIDC_ISSUER') &&
        form.oidcIssuer.text.trim() != stored.oidcIssuer.trim())
      'issuer URL',
    if (!fromEnv('FLUMIP_OIDC_CLIENT_ID') &&
        form.oidcClientId.text.trim() != stored.oidcClientId.trim())
      'client ID',
    if (!fromEnv('FLUMIP_OIDC_CLIENT_SECRET') &&
        form.oidcClientSecret.text.trim().isNotEmpty)
      'client secret',
  ];
  if (changed.isNotEmpty) {
    warnings.add(
      'You are changing the ${_join(changed)} of a public server. Whether the '
      'identity provider accepts ${changed.length == 1 ? 'it' : 'them'} only '
      'shows when somebody signs in. You stay signed in here for up to '
      '$sessionLifetimeHours hours: before then, sign in once in a private '
      'window to make sure an administrator still can.',
    );
  }

  final me = myEmail?.trim().toLowerCase() ?? '';
  if (me.isNotEmpty && !fromEnv('FLUMIP_OIDC_ADMIN_EMAILS')) {
    final before = _addresses(stored.oidcAdminEmails);
    final after = _addresses(form.oidcAdminEmails.text);
    // An empty list is refused by the server, with its own message.
    if (before.contains(me) && !after.contains(me) && after.isNotEmpty) {
      warnings.add(
        'You are taking yourself ($me) off the administrator list. Afterwards '
        'only ${_join(after)} can open Settings on this public server, and '
        'FLUMIP cannot check that ${after.length == 1 ? 'this address' : 'any of them'} '
        'can sign in. Make sure one of them can within the next '
        '$sessionLifetimeHours hours, while your own session still works.',
      );
    }
  }
  return warnings;
}

/// Asks before a save [publicSaveWarnings] has something to say about. True
/// to go ahead.
Future<bool> confirmPublicSave(
  BuildContext context,
  List<String> warnings,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Save sign-in changes?'),
      content: DialogBody(
        width: 480,
        child: SingleChildScrollView(
          child: ListBody(
            children: [
              for (final warning in warnings)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(warning),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Save anyway'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Split as the server splits the list (`AuthConfig._splitList`).
List<String> _addresses(String raw) => raw
    .split(RegExp(r'[,\s;]+'))
    .map((e) => e.trim().toLowerCase())
    .where((e) => e.isNotEmpty)
    .toList();

String _join(List<String> items) => switch (items.length) {
  1 => items.single,
  2 => '${items[0]} and ${items[1]}',
  _ => '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}',
};
