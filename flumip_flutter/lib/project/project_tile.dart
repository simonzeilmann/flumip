import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../auth/auth_controller.dart';
import '../format.dart';
import '../services.dart';
import '../ui/responsive_row.dart';
import '../ui/theme.dart';
import 'genome_picker_dialog.dart';
import 'department_picker.dart';
import 'expiry.dart';
import 'owner_picker.dart';
import 'project_inputs.dart';
import 'project_options_view.dart';
import 'project_result_actions.dart';
import 'project_run_panel.dart';
import 'project_state.dart';
import 'project_state_pill.dart';
import 'project_tile_controller.dart';

/// One project in the list: a row that says what it is doing, and — when opened —
/// its inputs, its design parameters and its results.
///
/// Loading, polling and every endpoint call live in [ProjectTileController].
/// What is left here is layout, two dialogs and the snack bars — the parts that
/// need a `BuildContext`. Everything it draws is a sibling widget that takes data
/// and callbacks:
///
///  * `project_inputs.dart` — genome, SNP set, genes
///  * `project_options_view.dart` — the design parameters
///  * `project_run_panel.dart` — the BED step, the run, the results
///  * `project_state_pill.dart` — the collapsed row's badge
///  * `project_result_actions.dart` — opening result files and downloads
///  * `ucsc_track.dart` — building the UCSC links
class ProjectTile extends StatefulWidget {
  const ProjectTile({
    super.key,
    required this.project,
    required this.onDelete,
    this.notificationsAvailable = false,
    this.assignableOwners,
    this.onOwnerChanged,
    this.assignableDepartments = const [],
    this.onDepartmentChanged,
    this.onProjectChanged,
    this.initiallyExpanded = false,
    this.revealSerial = 0,
    this.onToggled,
    this.controller,
    this.serverConfig,
    this.isAdmin,
  });

  /// ⚠️ `final` now, and the class is `const`-constructible again. It used to be
  /// a mutable field the tile wrote its own reload results back into, which is
  /// what the `must_be_immutable` suppression was hiding. The controller holds
  /// the project it is showing; this is only the list's copy.
  final Project project;

  /// Called with every newer copy of the project this tile loads, so the list
  /// can keep its own.
  ///
  /// ⚠️ This is what the old mutable [project] did by accident, and dropping
  /// it is what made the collapsed row lie. The list builds tiles from *its*
  /// copy — after a scroll, or on coming back to the tab — and only re-reads
  /// while its copy says something is running. So a failed project generated
  /// again from the open tile went back to reading "Failed" the next time its
  /// row was built, and stayed that way until somebody opened it.
  final ValueChanged<Project>? onProjectChanged;

  final VoidCallback onDelete;

  /// Whether an administrator has mail switched on for this install.
  ///
  /// Only controls whether the notification switch is offered — the server
  /// decides what is actually sent.
  final bool notificationsAvailable;

  /// The users this project can be handed to, or null when the viewer is not an
  /// administrator and the picker should not appear at all.
  final List<FlumipUserDto>? assignableOwners;

  /// Called with the new owner's id, or null to release the project to unowned.
  final void Function(int? ownerId)? onOwnerChanged;

  /// The groups this caller may put the project into.
  ///
  /// Empty on an install with no department claim configured, which is the
  /// default — the picker is then absent rather than empty. A plain list rather
  /// than a nullable one, unlike [assignableOwners]: there is no third state to
  /// distinguish here, because everybody who can see the tile can set this.
  final List<String> assignableDepartments;

  /// Called with the new department, or null to take the project out of one.
  final void Function(String? department)? onDepartmentChanged;

  /// Opens without a click: a project that has just been created, or one a search
  /// result revealed.
  ///
  /// Read on build *and* watched in `didUpdateWidget`, because a revealed project
  /// may already be on screen with a `State` of its own.
  final bool initiallyExpanded;

  /// Changes each time the list is asked to reveal a project. A tile that
  /// [initiallyExpanded] and sees this change opens, even if the flag itself
  /// did not change — the same project revealed twice, closed in between.
  final int revealSerial;

  /// Called when the user opens or closes the tile, so the list can honour
  /// that when it builds the row again.
  final ValueChanged<bool>? onToggled;

  /// The controller to use, or null to build one from the app-wide client.
  ///
  /// ⚠️ Owned by this widget when it builds its own: it holds a poll for one
  /// project, and there is one of these per row.
  final ProjectTileController? controller;

  /// How long this server keeps projects, or null for the app-wide
  /// `authController.config`. Only a test passes it.
  final AuthConfigSnapshot? serverConfig;

  /// Whether the viewer is an administrator, who may keep a project
  /// indefinitely. Null for the app-wide `authController`'s answer.
  final bool? isAdmin;

  @override
  State<ProjectTile> createState() => _ProjectTileState();
}

class _ProjectTileState extends State<ProjectTile> {
  late final bool _ownsController = widget.controller == null;
  late final ProjectTileController _controller =
      widget.controller ??
      createProjectTileController(
        widget.project,
        expanded: widget.initiallyExpanded,
      );
  StreamSubscription<String>? _messages;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _messages = _controller.messages.listen(_say);
    // A tile that opens itself still has to load what it is going to show.
    _controller.openIfNeeded();
  }

  @override
  void didUpdateWidget(ProjectTile old) {
    super.didUpdateWidget(old);
    // The tab refetched the list; take its newer copy.
    if (!identical(old.project, widget.project)) {
      // Not reported back: it came from the list.
      _reported = widget.project;
      _controller.adopt(widget.project);
    }
    // ⚠️ A search result asking for a row that is already on screen. This tile is
    // keyed `ValueKey(project.id)`, so a project that was already in the list
    // keeps its `State` and never re-reads [ProjectTile.initiallyExpanded] through
    // the constructor — without this the tab would scroll the revealed project to
    // the top and leave it shut. The flag now means "should be open", not only
    // "starts open".
    final asked =
        !old.initiallyExpanded || old.revealSerial != widget.revealSerial;
    if (widget.initiallyExpanded && asked && !_controller.expanded) {
      // Loads what the open tile shows, so nothing extra is needed here.
      _controller.toggleExpanded();
    }
  }

  @override
  void dispose() {
    _messages?.cancel();
    _controller.removeListener(_onChanged);
    if (_ownsController) _controller.dispose();
    super.dispose();
  }

  /// The copy last handed to [ProjectTile.onProjectChanged].
  late Project _reported = widget.project;

  void _onChanged() {
    final project = _controller.project;
    if (!identical(project, _reported)) {
      _reported = project;
      widget.onProjectChanged?.call(project);
    }
    if (mounted) setState(() {});
  }

  Future<void> _toggle() async {
    final opening = !_controller.expanded;
    widget.onToggled?.call(opening);
    await _controller.toggleExpanded();
  }

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  /// Opens the genome picker and applies the answer.
  ///
  /// One dialog. The old flow was a category `DropdownButton` whose `onChanged`
  /// fetched genomes and *then* opened a dialog — two controls for one decision,
  /// with the dropdown hard-coded to `null` so it never reflected the choice.
  Future<void> _pickGenome() async {
    final List<String> categories;
    try {
      categories = await _controller.genomeCategories();
    } catch (e) {
      _controller.reportGenomeLoadFailure(e);
      return;
    }
    if (!mounted) return;

    final picked = await showDialog<Genome>(
      context: context,
      builder: (_) => GenomePickerDialog(
        categories: categories,
        loadGenomes: _controller.genomesInCategory,
        initialCategory: _controller.genome?.category,
        selectedGenomeId: _controller.project.genome,
      ),
    );
    if (picked == null) return;
    await _controller.chooseGenome(picked);
  }

  void _confirmDelete() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Project'),
        content: const Text('Are you sure you want to delete this project?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              widget.onDelete();
              Navigator.of(context).pop();
            },
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  AuthConfigSnapshot get _serverConfig =>
      widget.serverConfig ?? authController.config;

  /// Copies the share link to the clipboard.
  Future<void> _copyLink({bool reset = false}) async {
    final link = reset
        ? await _controller.resetShareLink(siteUrl)
        : await _controller.shareLink(siteUrl);
    if (link == null || !mounted) return;
    try {
      await Clipboard.setData(ClipboardData(text: link));
    } catch (_) {
      // ⚠️ The write comes a round trip after the click, and a browser may no
      // longer count it as the user's (Safari; Firefox when the answer is
      // slow) and refuse it. For "Reset link" the old link is already
      // withdrawn, so failing quietly would leave the user with no link at
      // all: hand it over to be copied by hand instead.
      if (mounted) _showLink(link, reset: reset);
      return;
    }
    _say(
      reset
          ? 'The old link no longer works. The new one is on your clipboard.'
          : 'Link copied. Anyone who opens it can see and change this project.',
    );
  }

  /// Shows [link] for copying by hand, when the clipboard refused it.
  void _showLink(String link, {required bool reset}) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(reset ? 'New share link' : 'Share link'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            Text(
              '${reset ? 'The old link no longer works. ' : ''}'
              'The browser did not let FLUMIP use the clipboard; copy the '
              'link from here. Anyone who opens it can see and change this '
              'project.',
            ),
            SelectableText(link),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _confirmResetLink() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset share link'),
        content: const Text(
          'The current link stops working, and everybody who opened it loses '
          'access to this project — in your other browsers too. You get a new '
          'link to share again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              _copyLink(reset: true);
            },
            child: const Text('Reset link'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final project = _controller.project;
    final deletion = deletionDate(project, _serverConfig);
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: context.colours.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        children: [
          _header(project, deletion),
          if (_controller.expanded) ...[
            _ProjectLifetimeRow(
              deletion: deletion,
              // Only where this project expires at all: on a server that keeps
              // everything, or for a signed-in user's project on a public
              // one, there is nothing to exempt it from.
              keptIndefinitely:
                  _serverConfig.projectRetention == null ||
                      (deletion == null && !project.keptIndefinitely)
                  ? null
                  : project.keptIndefinitely,
              onKeptIndefinitelyChanged:
                  (widget.isAdmin ?? authController.user?.isAdmin ?? false)
                  ? _controller.setKeptIndefinitely
                  : null,
              canExtend: canExtend(project, _serverConfig),
              onKeepLonger: _controller.keepLonger,
              onCopyLink: _copyLink,
              onResetLink: _confirmResetLink,
            ),
            // Full width, above the three columns, so it appears once in both
            // layouts — ownership is a property of the project, not of any one
            // of them.
            if (widget.assignableOwners != null)
              OwnerPicker(
                owners: widget.assignableOwners!,
                ownerId: project.owner,
                onChanged: (id) => widget.onOwnerChanged?.call(id),
                publicMode: _serverConfig.publicMode,
              ),
            if (widget.assignableDepartments.isNotEmpty)
              DepartmentPicker(
                departments: widget.assignableDepartments,
                department: project.department,
                onChanged: (name) => widget.onDepartmentChanged?.call(name),
              ),
            Padding(
              // ⚠️ A bottom inset, not just horizontal. The columns used to run
              // flush into the tile's own border, so the last row of the design
              // options sat on the line.
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
              child: ResponsiveRow(
                // Was `MediaQuery.sizeOf(context).width >= 795`, i.e. about
                // 265px a column. ResponsiveRow measures the tile rather than
                // the window, which is what keeps this honest now that the list
                // is capped: a wide monitor no longer implies a wide tile.
                minChildWidth: 260,
                spacing: 10,
                stackSpacing: 25,
                // ⚠️ One `SelectionArea` per column, nested inside the app-wide
                // one. Without them a drag across the design options runs on
                // into the results beside it, so copying the parameters gets you
                // the parameters *and* whatever sat to their right. A nested
                // SelectionArea claims its subtree, which scopes the drag to the
                // column it started in.
                children: [
                  SelectionArea(child: _inputs()),
                  SelectionArea(
                    child: ProjectOptionsView(options: _controller.options),
                  ),
                  SelectionArea(child: _runPanel()),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Below this tile width the facts move under the name instead of beside it.
  ///
  /// ⚠️ Beside it, they are a `ListTile.trailing` of five items that is about
  /// 450px wide and never shrinks — `ListTile` gives the title whatever is
  /// left. On a 375px phone that was nothing, and the project name wrapped one
  /// letter per line down the screen. 720 keeps a tablet in portrait (a ~736px
  /// tile) on the one-line layout, where the title still gets ~200px.
  static const double _compactHeaderWidth = 720;

  /// The collapsed row: open/close, name and description, and what the
  /// project is doing — beside the name on a wide tile, under it on a narrow
  /// one.
  Widget _header(Project project, DateTime? deletion) {
    final open = IconButton(
      icon: Icon(
        _controller.expanded ? Icons.arrow_drop_up : Icons.arrow_drop_down,
      ),
      tooltip: _controller.expanded ? 'Close project' : 'Open project',
      onPressed: _toggle,
    );
    // ⚠️ SelectableText, not Text. A project name is something people copy
    // into a lab notebook or an email, and in a Flutter web build ordinary
    // text cannot be selected at all.
    final title = SelectableText(project.name, style: context.text.titleMedium);
    final description = project.description.isEmpty
        ? null
        : SelectableText(
            project.description,
            style: context.text.bodySmall,
            // ⚠️ `minLines` matters: a `SelectableText` with only `maxLines: 2`
            // is always two lines tall, so a one-line description left a blank
            // line under it.
            minLines: 1,
            maxLines: 2,
          );
    final facts = _facts(project, deletion);
    final delete = IconButton(
      icon: const Icon(Icons.delete),
      tooltip: 'Delete project',
      onPressed: _confirmDelete,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= _compactHeaderWidth) {
          return ListTile(
            leading: open,
            title: title,
            subtitle: description,
            trailing: Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [...facts, delete],
            ),
          );
        }
        return ListTile(
          // Tighter than the default 16 a side: on a phone every pixel the
          // padding keeps is one the name does not get.
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          horizontalTitleGap: 4,
          leading: open,
          title: title,
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6,
              children: [
                ?description,
                Wrap(
                  spacing: 12,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: facts,
                ),
              ],
            ),
          ),
          trailing: delete,
        );
      },
    );
  }

  /// The collapsed row's facts: state, creation date, how long it is kept,
  /// and size.
  List<Widget> _facts(Project project, DateTime? deletion) => [
    // What this project is doing, without having to open it.
    ProjectStatePill(state: ProjectState.of(project)),
    Text(formatDay(project.created)),
    if (project.keptIndefinitely && _serverConfig.projectRetention != null)
      const Tooltip(
        message: 'Kept indefinitely by an administrator',
        child: Icon(Icons.all_inclusive, size: 16),
      ),
    if (deletion != null)
      Tooltip(
        message: 'Kept until the end of this day',
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4,
          children: [
            const Icon(Icons.auto_delete_outlined, size: 16),
            Text(formatDay(lastDayKept(deletion))),
          ],
        ),
      ),
    Text(formatBytes(project.size)),
  ];

  Widget _inputs() => ProjectInputsColumn(
    project: _controller.project,
    genome: _controller.genome,
    snp: _controller.snp,
    snpUnavailable: _controller.snpUnavailable,
    snpChoiceRevision: _controller.snpChoiceRevision,
    snpsForGenome: _controller.snpChoices,
    errorMessage: _controller.errorMessage,
    onDismissError: _controller.dismissError,
    onPickGenome: _pickGenome,
    onSnpChanged: _controller.setSnp,
    onAddGene: _controller.addGene,
    onRemoveGene: _controller.removeGene,
  );

  Widget _runPanel() {
    final project = _controller.project;
    return ProjectRunPanel(
      project: project,
      progress: _controller.progress,
      notificationsAvailable: widget.notificationsAvailable,
      deleteExcessFiles: _controller.deleteExcessFiles,
      onDeleteExcessFilesChanged: _controller.setDeleteExcessFiles,
      onEmailNotificationChanged: _controller.setEmailNotification,
      onCreateBedFile: _controller.createBedFile,
      onGenerateMips: _controller.generateMips,
      creatingBedFile: _controller.creatingBedFile,
      generating: _controller.generating,
      onShowMipsResult: () => showMipsResultDialog(context, project.id!),
      onShowSnpMipsResult: () => showSnpMipsResultDialog(context, project.id!),
      onShowUcscTrack: () => openUcscTrack(
        context,
        projectId: project.id!,
        // Unknown, or not yet loaded, means hg38 — which is what the app
        // installs by default and what `ucscTrackUrls` falls back to.
        genomeName: _controller.genome?.name ?? '',
      ),
      onShowUcscTrackFile: () => showUcscTrackFileDialog(context, project.id!),
      onShowDesignLog: () => showDesignLogDialog(context, project.id!),
      onShowDownloads: () => showProjectDownloadsDialog(context, project.id!),
      onDownloadRunLog: () => downloadRunLog(context, project.id!),
    );
  }
}

/// When the project will be deleted, the way to keep it longer, and its share
/// link.
///
/// One row because they answer one question — "how do I keep hold of this?" —
/// which on a public instance is the first thing a visitor needs to know.
class _ProjectLifetimeRow extends StatelessWidget {
  const _ProjectLifetimeRow({
    required this.deletion,
    required this.keptIndefinitely,
    required this.onKeptIndefinitelyChanged,
    required this.canExtend,
    required this.onKeepLonger,
    required this.onCopyLink,
    required this.onResetLink,
  });

  /// Null when this server keeps projects indefinitely, or this project is.
  final DateTime? deletion;

  /// Whether an administrator exempted this project, or null where it would
  /// not be deleted anyway: on a server that deletes nothing, or for a
  /// signed-in user's project on a public instance.
  final bool? keptIndefinitely;

  /// Toggles [keptIndefinitely]. Null unless the viewer is an administrator.
  final void Function(bool kept)? onKeptIndefinitelyChanged;
  final bool canExtend;
  final VoidCallback onKeepLonger;
  final VoidCallback onCopyLink;
  final VoidCallback onResetLink;

  @override
  Widget build(BuildContext context) {
    final deletion = this.deletion;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (keptIndefinitely == true)
            Text(
              'Kept indefinitely by an administrator.',
              style: context.text.bodySmall,
            ),
          if (deletion != null) ...[
            Text(
              'Kept until the end of '
              '${formatDay(lastDayKept(deletion))}, '
              'then deleted automatically.',
              style: context.text.bodySmall,
            ),
            Tooltip(
              message: canExtend
                  ? ''
                  : 'Already kept as long as this server allows',
              child: TextButton.icon(
                onPressed: canExtend ? onKeepLonger : null,
                icon: const Icon(Icons.update),
                label: const Text('Keep longer'),
              ),
            ),
          ],
          if (keptIndefinitely != null && onKeptIndefinitelyChanged != null)
            FilterChip(
              label: const Text('Keep indefinitely'),
              tooltip: 'Exempt this project from automatic deletion',
              selected: keptIndefinitely!,
              onSelected: onKeptIndefinitelyChanged,
            ),
          TextButton.icon(
            onPressed: onCopyLink,
            icon: const Icon(Icons.link),
            label: const Text('Copy link'),
          ),
          TextButton.icon(
            onPressed: onResetLink,
            icon: const Icon(Icons.link_off),
            label: const Text('Reset link'),
          ),
        ],
      ),
    );
  }
}
