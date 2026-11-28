import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../ui/error_banner.dart';
import '../ui/status_pill.dart';
import '../ui/theme.dart';

/// Which of the three index states a genome is in.
///
/// A named thing, rather than two booleans read at the point of display, because
/// the display used to interpolate them directly: `'Indexing: ${genome.indexing}
/// ...'` and `'Indexed: ${genome.indexed}'` rendered on screen as **"Indexing:
/// true..."** and **"Indexed: false"**. Raw Dart booleans, shown to biologists.
enum IndexState {
  none,
  building,
  built;

  static IndexState of(Genome genome) {
    if (genome.indexing) return IndexState.building;
    return genome.indexed ? IndexState.built : IndexState.none;
  }

  String get label => switch (this) {
    IndexState.none => 'Not indexed',
    IndexState.building => 'Indexing…',
    IndexState.built => 'Indexed',
  };

  IconData get icon => switch (this) {
    IndexState.none => Icons.remove_circle_outline,
    IndexState.building => Icons.build,
    IndexState.built => Icons.check_circle,
  };
}

/// Everything about the selected genome, and its SNP sets.
///
/// Was `GenomeDetailsCard`, an elevated white `Card` inside the narrowest of
/// three equal columns. Now two outlined cards, like the sections of the
/// settings tab: the genome itself, and its SNP sets below.
///
/// ⚠️ **The header is fixed and only the SNP list scrolls**, deliberately. If the
/// whole pane scrolled, `SnpSection`'s `ListView` would need `shrinkWrap: true`
/// inside a `SingleChildScrollView`, which destroys virtualisation — and this
/// subtree rebuilds on every upload progress callback, so a genome with forty
/// SNP sets would rebuild all forty on each one. The 'SNP sets (n) / Add' bar
/// also has to stay reachable, especially in the empty state where it holds the
/// only useful control.
class GenomeDetailPane extends StatelessWidget {
  const GenomeDetailPane({
    super.key,
    required this.genome,
    required this.snpSection,
    required this.onDeleteIndex,
    required this.onIndexGenome,
    required this.onToggleGenomeActive,
    this.onBack,
    this.error,
    this.onDismissError,
    this.canManage = true,
    this.canAdminister = true,
  });

  final Genome genome;

  /// Injected rather than constructed here, so this pane can be pumped in a test
  /// without dragging in the SNP list — and with it the top-level `client`.
  final Widget snpSection;

  final VoidCallback onDeleteIndex;
  final VoidCallback onIndexGenome;

  /// Whether an index can be built from here. False for a guest on a public
  /// instance: it acts on the whole server.
  final bool canManage;

  /// Whether the index can be removed and the genome switched on or off.
  ///
  /// Narrower than [canManage]: a signed-in user may add to the shared library,
  /// and only an administrator may take from it. The server refuses the rest
  /// whatever is drawn here; this only stops offering what would fail.
  final bool canAdminister;
  final void Function(bool) onToggleGenomeActive;

  /// Only set on a narrow window, where this pane replaces the rail entirely.
  final VoidCallback? onBack;

  final String? error;
  final VoidCallback? onDismissError;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (error != null) ...[
                  ErrorBanner(error!, onDismiss: onDismissError),
                  const SizedBox(height: 12),
                ],
                _title(context),
                if (genome.description.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    genome.description,
                    style: context.text.bodyMedium?.copyWith(
                      color: context.colours.onSurfaceVariant,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                const SizedBox(height: 16),
                _facts(context),
              ],
            ),
          ),
        ),
        Expanded(
          child: Card(clipBehavior: Clip.antiAlias, child: snpSection),
        ),
      ],
    );
  }

  /// The name, with what can be done to the index at the far end.
  Widget _title(BuildContext context) {
    final state = IndexState.of(genome);
    return Row(
      spacing: 12,
      children: [
        if (onBack != null)
          IconButton(
            icon: const Icon(Icons.arrow_back),
            tooltip: 'Back to the genome list',
            onPressed: onBack,
          ),
        // ⚠️ Expanded, which the original was not: a long genome name in a Row
        // with no flex overflows, and the old layout gave this a third of the
        // window to overflow in.
        Expanded(
          child: Tooltip(
            message: genome.name,
            child: Text(
              genome.name,
              style: context.text.headlineSmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        if (canManage && state == IndexState.none)
          FilledButton.icon(
            onPressed: onIndexGenome,
            icon: const Icon(Icons.build, size: 18),
            label: const Text('Build index'),
          ),
        if (canAdminister && state == IndexState.built)
          // Outlined rather than a filled redAccent button. It is already behind
          // a confirmation dialog, and a destructive action should not be the
          // loudest thing on the screen.
          OutlinedButton.icon(
            onPressed: onDeleteIndex,
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('Delete index'),
            style: OutlinedButton.styleFrom(
              foregroundColor: context.colours.error,
            ),
          ),
      ],
    );
  }

  /// Category, size, index state, Active and id, each under a small label.
  ///
  /// Labelled because they now sit apart in a row rather than run together on
  /// one subdued line ("human · 10.8 GB · ID 1"), and a bare "1" needs saying
  /// what it is. Still not one field per line: that stacking, with `ID: 3` on a
  /// full row beside a fingerprint icon, is what the first redesign removed.
  ///
  /// A `Wrap`, so a narrow pane breaks the row instead of overflowing it.
  Widget _facts(BuildContext context) {
    final state = IndexState.of(genome);
    final status = context.status;
    final colour = switch (state) {
      IndexState.none => context.colours.outline,
      IndexState.building => status.warning,
      IndexState.built => status.success,
    };
    final category = genome.category;

    return Wrap(
      spacing: 40,
      runSpacing: 12,
      children: [
        // Nullable on the model, and empty for a genome sitting outside any
        // category directory.
        if (category != null && category.isNotEmpty)
          _Fact('Category', Text(category, style: context.text.bodyMedium)),
        _Fact(
          'Size',
          Text(formatBytes(genome.size), style: context.text.bodyMedium),
        ),
        _Fact(
          'Index',
          StatusPill(label: state.label, icon: state.icon, colour: colour),
        ),
        _Fact(
          'Active',
          // Shown to everybody, because it is also how the state is read. The
          // tooltip is for the signed-in user who can otherwise do things in
          // this pane and would take a dead switch for a fault.
          Tooltip(
            message: canAdminister
                ? ''
                : 'Only an administrator can switch a genome on or off.',
            child: Switch(
              value: genome.active,
              onChanged: canAdminister ? onToggleGenomeActive : null,
              // Its 32px track, not a 48px tap target, so it lines up with the
              // text values beside it.
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ),
        _Fact('ID', Text('${genome.id}', style: context.text.bodyMedium)),
      ],
    );
  }
}

/// One labelled value in the detail header.
///
/// Every value sits in the same 32px box, the height of the Active switch, so
/// a pill, a switch and plain text share one baseline row.
class _Fact extends StatelessWidget {
  const _Fact(this.label, this.value);

  final String label;
  final Widget value;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: context.text.labelMedium?.copyWith(
            color: context.colours.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        SizedBox(
          height: 32,
          // ⚠️ `widthFactor: 1`: a plain `Align` fills the width it is offered,
          // and inside a `Wrap` that is the whole row — one fact per line.
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            child: value,
          ),
        ),
      ],
    );
  }
}
