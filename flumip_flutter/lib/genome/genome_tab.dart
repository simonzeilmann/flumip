import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';

import '../access_controller.dart';
import '../search/reveal.dart';
import '../services.dart';
import '../snp/add_custom_snp_dialog.dart';
import '../snp/snp_section.dart';
import '../ui/layout.dart';
import 'genome_controller.dart';
import 'genome_detail_pane.dart';
import 'genome_rail.dart';

/// Genomes and their SNP sets, as a two-pane master–detail.
///
/// The rail on the left holds both levels of the hierarchy — categories, and the
/// genomes inside the open one — and the detail pane takes everything else. That
/// replaces three equal columns whose first two contained fixed-width lists
/// floating in empty thirds.
///
/// Both panes are outlined cards inside the same centred column as the projects
/// tab, so the three tabs share one frame. On a wide window the first genome is
/// opened straight away rather than leaving the detail empty.
///
/// Everything that fetches or changes anything is in [GenomeController]; this
/// file is layout plus the two things that genuinely need a `BuildContext`: the
/// confirm dialog and the snack bars.
class GenomeTab extends StatefulWidget {
  const GenomeTab({
    super.key,
    this.controller,
    this.reveals,
    this.access,
    this.snpSection,
  });

  /// The controller to use, or null to build one from the app-wide client.
  ///
  /// ⚠️ Unlike the projects tab, this one **owns** its controller. The controller
  /// holds a poll timer for the genome on screen, and one app-wide instance would
  /// go on polling an index being built while somebody is reading another tab. A
  /// controller passed in belongs to the caller and is not disposed here.
  final GenomeController? controller;

  /// Where requests to show a particular genome arrive from, or null for the
  /// app-wide one. Because this tab owns its controller, asking it is the only way
  /// a search result in the app bar can reach a genome; see [GenomeReveals].
  final GenomeReveals? reveals;

  /// Whether this caller administers the server, or null for the app-wide
  /// answer. Decides whether removing an index and the Active switch are
  /// offered.
  final AccessController? access;

  /// Builds the SNP list for a genome, or null for the real [SnpSection].
  ///
  /// ⚠️ Tests only. `SnpSection` builds its controller from the app-wide client,
  /// and a wide tab now opens the first genome by itself — so without a stand-in
  /// every tab test that has a genome would reach for the network.
  final Widget Function(Genome genome)? snpSection;

  @override
  State<GenomeTab> createState() => _GenomeTabState();
}

class _GenomeTabState extends State<GenomeTab> {
  late final bool _ownsController = widget.controller == null;
  late final GenomeController _controller =
      widget.controller ?? createGenomeController();
  late final GenomeReveals _reveals = widget.reveals ?? genomeReveals;
  late final AccessController _access = widget.access ?? accessController;
  StreamSubscription<String>? _messages;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    // The answer arrives after the first frame, and again whenever somebody
    // signs in or out.
    _access.addListener(_onChanged);
    _messages = _controller.messages.listen(_say);
    // `TabBarView` builds all three tabs eagerly, so this is listening from the
    // start and a request made from another tab simply waits to be taken.
    _reveals.addListener(_onReveal);
    _controller.load();
    // A request made before this tab existed at all — the app-wide notifier keeps
    // it, so take it now rather than losing it.
    _onReveal();
  }

  @override
  void dispose() {
    _messages?.cancel();
    _reveals.removeListener(_onReveal);
    _access.removeListener(_onChanged);
    _controller.removeListener(_onChanged);
    if (_ownsController) _controller.dispose();
    super.dispose();
  }

  void _onReveal() {
    final target = _reveals.take();
    if (target == null) return;
    _controller.revealGenome(target.genomeId, target.category);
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

  void _confirmDeleteIndex() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete index for ${_controller.selectedGenome!.name}?'),
        content: const Text(
          'The genome stays; only its index is removed. Building it again takes '
          'a while.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(context).pop();
              _controller.deleteIndex();
            },
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final genome = _controller.selectedGenome;

    final rail = GenomeRail(
      categories: _controller.categories,
      genomes: _controller.genomes,
      expandedCategory: _controller.expandedCategory,
      selectedGenomeId: genome?.id,
      loadingCategory: _controller.loadingCategory,
      onCategoryToggled: _controller.toggleCategory,
      onGenomeSelected: _controller.selectGenome,
      onCollectGenomes: _controller.scanForGenomes,
      onCollectCustomSnps: _controller.recheckSnpSets,
      canManage: !_isGuest,
      error: _controller.railError,
      onDismissError: _controller.dismissRailError,
    );

    // Framed like the other two tabs: a centred column with a margin, and every
    // region an outlined card. This tab used to run edge to edge with the rail
    // flush against the window, which read as a different app.
    return ContentWidth(
      padding: const EdgeInsets.all(16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= kSplitWidth;

          if (!wide) {
            // One pane at a time. A plain conditional rather than an
            // IndexedStack: an offscreen SnpSection would go on polling.
            //
            // Nothing is picked for the reader here: on a narrow window the
            // detail *replaces* the rail, so choosing for them would skip the
            // list they came to read.
            return genome == null
                ? _framed(rail)
                : _detail(genome, onBack: _controller.clearSelection);
          }

          if (genome == null) _selectFirstGenomeOnce();

          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16,
            children: [
              SizedBox(width: 320, child: _framed(rail)),
              Expanded(
                child: genome == null
                    ? _framed(_placeholder(context))
                    : _detail(genome),
              ),
            ],
          );
        },
      ),
    );
  }

  /// One outlined card around [child], clipped so a list scrolling inside it
  /// stays inside the rounded corners.
  Widget _framed(Widget child) =>
      Card(clipBehavior: Clip.antiAlias, child: child);

  bool _askedForFirstGenome = false;

  /// Opens the first genome once, on a wide window, so the tab never lands on an
  /// empty pane saying "Select a genome." while the list beside it has one.
  ///
  /// Once per tab: after that an empty detail is the reader's own doing. The
  /// controller also stands down if a search result or a click got there first.
  void _selectFirstGenomeOnce() {
    if (_askedForFirstGenome || _controller.categories.isEmpty) return;
    _askedForFirstGenome = true;
    // Not during build: selecting notifies, and notifying rebuilds this.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _controller.selectFirstGenome();
    });
  }

  /// A guest on a public instance: browses the library, manages none of it,
  /// and may upload small SNP sets of their own if [_guestSnpLimits] allows.
  bool get _isGuest => authController.user?.isGuest ?? false;

  /// What a guest may upload, or null when they cannot add SNP sets (or this
  /// is not a guest).
  GuestSnpLimits? get _guestSnpLimits {
    final config = authController.config;
    final maxBytes = config.guestSnpMaxBytes;
    final retention = config.guestSnpRetention;
    if (!_isGuest || maxBytes == null || retention == null) return null;
    return GuestSnpLimits(maxBytes: maxBytes, retention: retention);
  }

  Widget _detail(Genome genome, {VoidCallback? onBack}) => GenomeDetailPane(
    genome: genome,
    snpSection:
        widget.snpSection?.call(genome) ??
        SnpSection(
          genome: genome,
          canAdd: !_isGuest || _guestSnpLimits != null,
          guestLimits: _guestSnpLimits,
        ),
    canManage: !_isGuest,
    // ⚠️ `mayAdminister`, not `isAdmin`: an install without sign-in has no
    // administrators and refuses nobody, and `isAdmin` alone would take these
    // two away from everyone on it.
    canAdminister: _access.mayAdminister,
    onDeleteIndex: _confirmDeleteIndex,
    onIndexGenome: _controller.indexGenome,
    onToggleGenomeActive: _controller.toggleActive,
    onBack: onBack,
    error: _controller.detailError,
    onDismissError: _controller.dismissDetailError,
  );

  Widget _placeholder(BuildContext context) => Center(
    child: Text(
      'Select a genome.',
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );
}
