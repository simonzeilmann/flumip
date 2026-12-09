import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';

import '../services.dart';
import '../ui/error_banner.dart';
import '../ui/theme.dart';
import 'add_custom_snp_dialog.dart';
import 'delete_snp_dialogs.dart';
import 'edit_snp_dialog.dart';
import 'snp_section_controller.dart';
import 'snp_tile.dart';

/// The SNP sets available for one genome, with whatever a user may do to them.
///
/// Replaces the read-only listing that used to live inside `GenomeDetailsCard`.
/// Two things about that are worth not repeating: it called `fetchSnps()` from
/// inside `build`, so a query went out on every rebuild — and the genome tab
/// rebuilt every five seconds — and it was hidden entirely behind
/// `genome.snp != null`, which is the *scanned* id list, so a genome whose only
/// SNP sets were custom would have shown nothing and offered no way to add one.
///
/// Fetching and changing live in [SnpSectionController]. What stays here is the
/// part that needs a `BuildContext`: four dialogs, and the snack bars.
class SnpSection extends StatefulWidget {
  const SnpSection({
    super.key,
    required this.genome,
    this.controller,
    this.canAdd = true,
    this.guestLimits,
  });

  /// Whether the Add button is offered. False for a guest on a public instance
  /// whose server does not let guests add SNP sets.
  final bool canAdd;

  /// What a guest may upload, or null for anybody who is not a guest.
  final GuestSnpLimits? guestLimits;

  final Genome genome;

  /// The controller to use, or null to build one from the app-wide client.
  ///
  /// ⚠️ Owned by this widget when it builds its own, exactly like `GenomeTab`:
  /// it holds a poll for the sets on screen, and one shared instance would go on
  /// polling a genome nobody is looking at. A controller passed in belongs to the
  /// caller and is not disposed here.
  final SnpSectionController? controller;

  @override
  State<SnpSection> createState() => _SnpSectionState();
}

class _SnpSectionState extends State<SnpSection> {
  late final bool _ownsController = widget.controller == null;
  late final SnpSectionController _controller =
      widget.controller ?? createSnpSectionController(widget.genome.id!);
  StreamSubscription<String>? _messages;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _messages = _controller.messages.listen(_say);
    _controller.load();
  }

  @override
  void didUpdateWidget(SnpSection old) {
    super.didUpdateWidget(old);
    if (old.genome.id != widget.genome.id) {
      _controller.showGenome(widget.genome.id!);
    }
  }

  @override
  void dispose() {
    _messages?.cancel();
    _controller.removeListener(_onChanged);
    if (_ownsController) _controller.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _handle(Snp snp, SnpAction action) async {
    switch (action) {
      case SnpAction.rename:
        await _rename(snp);
      case SnpAction.share:
        await _controller.setShared(snp, true);
      case SnpAction.unshare:
        await _controller.setShared(snp, false);
      case SnpAction.retry:
        await _controller.retry(snp);
      case SnpAction.cancelUpload:
        await _controller.cancelUpload(snp);
      case SnpAction.delete:
        await _delete(snp);
      case SnpAction.adminDelete:
        await _adminDelete(snp);
    }
  }

  Future<void> _add() async {
    final draft = await showDialog<CustomSnpDraft>(
      context: context,
      builder: (_) => AddCustomSnpDialog(
        genome: widget.genome,
        pickFile: pickFile,
        // False during a `flutter run`, where the app and the web server are
        // different origins and the session cookie cannot travel with a PUT.
        uploadAvailable: uploadsAvailable,
        guestLimits: widget.guestLimits,
      ),
    );
    if (draft == null) return;

    final request = CustomSnpRequestDto(
      name: draft.name,
      description: draft.description,
      genomeId: draft.genomeId,
      private: !draft.shared,
      urls: draft.mode == AddSnpMode.url
          ? [draft.vcfUrl, if (draft.tbiUrl.isNotEmpty) draft.tbiUrl]
          : null,
    );

    if (draft.mode == AddSnpMode.url) {
      await _controller.importFromUrls(request, draft.name);
      return;
    }

    await _controller.startUpload(
      request,
      vcf: draft.vcfFile!,
      tbi: draft.tbiFile,
    );
  }

  Future<void> _rename(Snp snp) async {
    final edit = await showDialog<SnpEdit>(
      context: context,
      builder: (_) => EditSnpDialog(snp: snp),
    );
    if (edit == null) return;
    await _controller.rename(snp, edit.name, edit.description);
  }

  Future<void> _delete(Snp snp) async {
    final usage = await _controller.usage(snp);
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => DeleteCustomSnpDialog(
        snp: snp,
        usage: usage ?? const [],
        usageFailed: usage == null,
      ),
    );
    if (confirmed != true) return;
    await _controller.delete(snp);
  }

  Future<void> _adminDelete(Snp snp) async {
    final usage = await _controller.usage(snp);
    if (!mounted) return;
    final confirmation = await showDialog<AdminDeleteConfirmation>(
      context: context,
      builder: (_) => AdminDeleteSnpDialog(
        snp: snp,
        usage: usage ?? const [],
        usageFailed: usage == null,
        // A signed-in administrator needs no password and must not be shown a
        // box asking for one; on a no-auth install it is the only credential.
        needsPassword: !_controller.isAdmin,
      ),
    );
    if (confirmation == null) return;
    await _controller.deleteAsAdmin(
      snp,
      confirmation.settingsPassword,
      force: confirmation.force,
    );
  }

  @override
  Widget build(BuildContext context) {
    final snps = _controller.snps;
    final error = _controller.errorMessage;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // The heading of the card this sits in, padded like a `FormSection`
        // title so it lines up with the genome card above.
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
          child: Row(
            children: [
              // The count is part of the heading. It was a bare numeral floating
              // to the right of the title, which reads as nothing at all.
              Text(
                snps == null ? 'SNP sets' : 'SNP sets (${snps.length})',
                style: context.text.titleMedium,
              ),
              const Spacer(),
              if (widget.canAdd)
                OutlinedButton.icon(
                  onPressed: _add,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('Add SNP set'),
                ),
            ],
          ),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: ErrorBanner(error, onDismiss: _controller.dismissError),
          ),
        const Divider(height: 1),
        Expanded(
          child: switch (snps) {
            null => const Center(child: CircularProgressIndicator()),
            // Centred, to match the loading state it replaces. It used to be
            // left-aligned, so the pane visibly jumped when the load finished.
            [] => Center(
              child: Text(
                'No SNP sets for this genome yet.',
                style: context.text.bodyMedium?.copyWith(
                  color: context.colours.onSurfaceVariant,
                ),
              ),
            ),
            _ => _list(snps),
          },
        ),
      ],
    );
  }

  /// The sets in two groups, shared first, each under its own heading.
  ///
  /// Grouped because "can everybody use this?" is the first thing to know about
  /// a set, and it was a small chip among three or four others on each row.
  /// Global sets count as shared: everyone can use them too.
  ///
  /// Flat, like the genome rail, so the list stays virtualised.
  Widget _list(List<Snp> snps) {
    final shared = [
      for (final s in snps)
        if (!s.custom || !s.private) s,
    ];
    final private = [
      for (final s in snps)
        if (s.custom && s.private) s,
    ];
    final entries = <Object>[
      if (shared.isNotEmpty) ...[SnpVisibility.shared, ...shared],
      if (private.isNotEmpty) ...[SnpVisibility.private, ...private],
    ];

    return ListView.separated(
      itemCount: entries.length,
      // Hairlines between rows only. A heading is its own separator.
      separatorBuilder: (_, i) => entries[i] is Snp && entries[i + 1] is Snp
          ? const Divider(height: 1, indent: 20, endIndent: 20)
          : const SizedBox.shrink(),
      itemBuilder: (context, i) => switch (entries[i]) {
        final SnpVisibility group => SnpGroupHeading(
          group: group,
          count: group == SnpVisibility.shared ? shared.length : private.length,
        ),
        final Snp snp => SnpTile(
          // Keyed on the set's id. `SnpTile` is stateless, so nothing can be
          // handed to the wrong row the way it could in the projects list — but
          // a key still lets Flutter move an element rather than rebuild every
          // row below a deletion.
          key: ValueKey(snp.id),
          snp: snp,
          isMine: _controller.isMine(snp),
          isAdmin: _controller.isAdmin,
          mayAdminister: _controller.mayAdminister,
          upload: _controller.uploads[snp.id],
          onCancelUpload: () => _controller.uploads.cancel(snp.id!),
          onDismissUpload: () => _controller.uploads.dismiss(snp.id!),
          onAction: (a) => _handle(snp, a),
        ),
        _ => throw StateError('Unexpected entry ${entries[i]}'),
      },
    );
  }
}

/// Which of the two groups an SNP set is listed under.
enum SnpVisibility {
  shared('Shared', 'Everyone on this server can use these', Icons.public),
  private(
    'Private',
    'Only the person who added a set can use it',
    Icons.lock_outline,
  );

  const SnpVisibility(this.label, this.hint, this.icon);

  final String label;
  final String hint;
  final IconData icon;
}

/// The band that opens a group in the SNP list.
///
/// A tinted band across the card, not just a line of text, so the boundary
/// between the groups shows while scrolling past it.
class SnpGroupHeading extends StatelessWidget {
  const SnpGroupHeading({super.key, required this.group, required this.count});

  final SnpVisibility group;
  final int count;

  @override
  Widget build(BuildContext context) {
    final colours = context.colours;
    // The colours of the row chips for the same thing, so the two agree.
    final accent = group == SnpVisibility.shared
        ? context.status.info
        : colours.onSurfaceVariant;
    return Container(
      color: colours.surfaceContainerHigh,
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
      child: Row(
        spacing: 8,
        children: [
          Icon(group.icon, size: 18, color: accent),
          Text(
            '${group.label} ($count)',
            style: context.text.labelLarge?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          Expanded(
            child: Text(
              group.hint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodySmall?.copyWith(
                color: colours.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
