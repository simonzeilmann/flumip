import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../ui/error_banner.dart';
import '../ui/theme.dart';

/// The navigation half of the genome tab: pick a category, then a genome.
///
/// Replaces two panes that between them wasted most of the window. The old
/// layout gave categories and genomes an `Expanded` third each, then put a
/// `SizedBox(width: 220)` and a `SizedBox(width: 260)` inside them, centred — so
/// on a 1920px window roughly 770px was blank while the details pane, the only
/// one with substantial content, was squeezed into the remaining third.
///
/// ⚠️ **Pure by construction.** It takes its data and its callbacks and never
/// touches the top-level `client`, which is what makes it testable — every other
/// widget in this tab transitively imports `main.dart`, which builds a Serverpod
/// client and reads `web.window` at import time.
///
/// The accordion is flattened into a single `ListView` rather than built from
/// `ExpansionTile`. `ExpansionTile` owns its own expanded state, which would
/// fight the parent's — and it would nest a scroll view inside a scroll view.
/// One flat list keeps virtualisation and makes the row order obvious.
class GenomeRail extends StatelessWidget {
  const GenomeRail({
    super.key,
    required this.categories,
    required this.genomes,
    required this.expandedCategory,
    required this.selectedGenomeId,
    required this.onCategoryToggled,
    required this.onGenomeSelected,
    required this.onCollectGenomes,
    required this.onCollectCustomSnps,
    this.loadingCategory,
    this.error,
    this.onDismissError,
    this.canManage = true,
  });

  final List<String> categories;

  /// The genomes of [expandedCategory] only — the server is asked per category,
  /// so there is nothing else to hold.
  final List<Genome> genomes;

  final String? expandedCategory;
  final int? selectedGenomeId;

  /// Called with the category to open, or null to close the open one.
  final void Function(String?) onCategoryToggled;
  final void Function(Genome) onGenomeSelected;

  final VoidCallback onCollectGenomes;
  final VoidCallback onCollectCustomSnps;

  /// Whether the library actions are offered. False for a guest on a public
  /// instance, whom the server refuses them anyway.
  final bool canManage;

  /// Set while a category's genomes are on their way.
  final String? loadingCategory;

  /// Shown under the header, where it explains the list below it rather than
  /// sitting at the bottom of the window as it used to.
  final String? error;
  final VoidCallback? onDismissError;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(context),
        if (error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: ErrorBanner(error!, onDismiss: onDismissError),
          ),
        const Divider(height: 1),
        Expanded(child: _list(context)),
        if (canManage) ...[
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.all(12),
            // Outlined, not filled: scanning walks the whole genome tree with a
            // recursive size count — hundreds of gigabytes of stat calls on a
            // real install — so it is offered plainly but not urged. It was
            // behind the menu, where nobody found it.
            child: OutlinedButton.icon(
              onPressed: onCollectGenomes,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('Scan for new genomes'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _header(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 8, 12),
      child: Row(
        children: [
          Expanded(child: Text('Genomes', style: context.text.titleMedium)),
          // The rarer of the two library-wide actions. It acts on every genome's
          // custom sets, not the selected one's, so it stays here rather than in
          // the SNP card.
          if (canManage)
            PopupMenuButton<_LibraryAction>(
              icon: const Icon(Icons.more_vert),
              tooltip: 'Library actions',
              onSelected: (action) => switch (action) {
                _LibraryAction.collectSnps => onCollectCustomSnps(),
              },
              itemBuilder: (context) => const [
                PopupMenuItem(
                  value: _LibraryAction.collectSnps,
                  child: Text('Recheck custom SNP sets'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _list(BuildContext context) {
    if (categories.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          canManage
              ? 'No genomes yet. Use "Scan for new genomes" below once the '
                    'files are in place.'
              : 'No genomes yet.',
          style: context.text.bodySmall?.copyWith(
            color: context.colours.onSurfaceVariant,
          ),
        ),
      );
    }

    final rows = _rows();
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: rows.length,
      itemBuilder: (context, i) => rows[i].build(context, this),
    );
  }

  /// Flattens categories and the open category's genomes into one list.
  List<_Row> _rows() {
    final rows = <_Row>[];
    for (final (i, category) in categories.indexed) {
      rows.add(_CategoryRow(category, first: i == 0));
      if (category != expandedCategory) continue;

      if (loadingCategory == category) {
        rows.add(const _LoadingRow());
      } else if (genomes.isEmpty) {
        rows.add(const _EmptyRow());
      } else {
        rows.addAll(genomes.map(_GenomeRow.new));
      }
    }
    return rows;
  }
}

enum _LibraryAction { collectSnps }

/// Keeps a row's hover and selection shape off the card's edge.
Widget _inset(Widget row) =>
    Padding(padding: const EdgeInsets.symmetric(horizontal: 8), child: row);

sealed class _Row {
  const _Row();

  Widget build(BuildContext context, GenomeRail rail);
}

class _CategoryRow extends _Row {
  const _CategoryRow(this.category, {required this.first});

  final String category;

  /// The first category has the header's divider above it already.
  final bool first;

  @override
  Widget build(BuildContext context, GenomeRail rail) {
    final open = rail.expandedCategory == category;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // A hairline above each category, so an open one's genomes read as
        // belonging to it rather than running into the next category.
        if (!first)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: Divider(height: 1, indent: 16, endIndent: 16),
          ),
        _inset(
          ListTile(
            dense: true,
            shape: const StadiumBorder(),
            // Bold, against the genomes' regular weight: the two levels were
            // both medium-weight text a few pixels apart and hard to tell apart.
            title: Text(
              category,
              style: context.text.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            // The chevron is the only affordance here, so it stays where the
            // decorative per-row icons went.
            trailing: AnimatedRotation(
              turns: open ? 0.25 : 0,
              duration: const Duration(milliseconds: 150),
              child: const Icon(Icons.chevron_right, size: 20),
            ),
            onTap: () => rail.onCategoryToggled(open ? null : category),
          ),
        ),
      ],
    );
  }
}

/// Hangs a row under its category on a vertical guide line, like a tree.
///
/// Each row draws its own segment, and the segments of consecutive rows meet,
/// so the line runs the length of the open category without a wrapping widget
/// that would break the flat list.
Widget _child(BuildContext context, Widget row) => Padding(
  padding: const EdgeInsets.only(left: 24, right: 8),
  child: DecoratedBox(
    decoration: BoxDecoration(
      border: Border(
        left: BorderSide(color: context.colours.outlineVariant, width: 2),
      ),
    ),
    child: Padding(padding: const EdgeInsets.only(left: 8), child: row),
  ),
);

class _LoadingRow extends _Row {
  const _LoadingRow();

  @override
  Widget build(BuildContext context, GenomeRail rail) => _child(
    context,
    const Padding(
      padding: EdgeInsets.fromLTRB(12, 14, 8, 14),
      child: LinearProgressIndicator(minHeight: 2),
    ),
  );
}

class _EmptyRow extends _Row {
  const _EmptyRow();

  @override
  Widget build(BuildContext context, GenomeRail rail) => _child(
    context,
    Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Text(
        'No genomes in this category.',
        style: context.text.bodySmall?.copyWith(
          color: context.colours.onSurfaceVariant,
        ),
      ),
    ),
  );
}

class _GenomeRow extends _Row {
  const _GenomeRow(this.genome);

  final Genome genome;

  @override
  Widget build(BuildContext context, GenomeRail rail) {
    final selected = genome.id == rail.selectedGenomeId;
    return _child(
      context,
      ListTile(
        dense: true,
        // A rounded indicator inset from the card's edge, as in a navigation
        // drawer. It was a square bar the full width of the rail, which no other
        // selection in the app looks like.
        shape: const StadiumBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        title: Text(
          genome.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.text.bodyMedium,
        ),
        // The description used to be here, ellipsised inside a 260px column where
        // it was truncated to nothing useful. It belongs in the detail pane, which
        // now has room for it.
        subtitle: Text(
          formatBytes(genome.size),
          style: context.text.bodySmall?.copyWith(
            color: context.colours.onSurfaceVariant,
          ),
        ),
        selected: selected,
        selectedTileColor: context.colours.secondaryContainer,
        selectedColor: context.colours.onSecondaryContainer,
        onTap: () => rail.onGenomeSelected(genome),
      ),
    );
  }
}
