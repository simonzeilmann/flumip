import 'package:material_ui/material_ui.dart';

import '../services.dart';
import '../ui/error_banner.dart';
import '../ui/info_banner.dart';
import '../ui/layout.dart';
import 'create_project_widget.dart';
import 'expiry.dart';
import 'new_project_controller.dart';
import 'project_tile.dart';
import 'projects_controller.dart';

/// The projects list.
///
/// Everything that fetches or changes anything lives in [ProjectsController],
/// which takes its I/O as parameters — so this file is layout, and the tab can be
/// pumped in a test by handing it a controller built from fakes.
class ProjectsTab extends StatefulWidget {
  const ProjectsTab({super.key, this.controller, this.newProjectController});

  /// The controller to use, or null to take the app-wide one.
  ///
  /// ⚠️ A test passes its own; nothing else should. The default is resolved in
  /// [State.initState] rather than here, because `services.dart`'s controller is
  /// `late` and reading it in a `const` constructor's default would run before
  /// `main()` has installed it.
  final ProjectsController? controller;

  /// Builds the create form's controller, or null for one on the app-wide
  /// client. Only a test passes it, and owns what it returns.
  final NewProjectController Function()? newProjectController;

  @override
  State<ProjectsTab> createState() => _ProjectsTabState();
}

class _ProjectsTabState extends State<ProjectsTab> {
  late final ProjectsController _controller =
      widget.controller ?? projectsController;

  bool _showCreateProject = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _controller.load();
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    // ⚠️ Never disposed here. The app-wide controller outlives this tab —
    // `TabBarView` can rebuild it — and a test owns the one it passed in.
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _toggleCreateProject() {
    setState(() => _showCreateProject = !_showCreateProject);
  }

  /// The form stored a project: open it in the list, and say what became of
  /// "Save and start" — a plain "Save" needs no message, the open tile is one.
  ///
  /// ⚠️ The save may land after this tab was left: `TabBarView` disposes the
  /// page, and toggling the form then threw before the message was shown —
  /// and `startError` is the only place the user learns the project was saved
  /// but not started. So the list is told first, the form is closed only if
  /// it is still there, and the message goes through the app-wide messenger,
  /// which needs no context of this page.
  void _onProjectSaved(NewProjectResult result) {
    _controller.projectCreated(result.project);
    if (mounted) _toggleCreateProject();

    final message =
        result.startError ??
        (result.started ? 'MIPs generation started successfully' : null);
    if (message != null) showAppMessage(message);
  }

  @override
  Widget build(BuildContext context) {
    // The create form replaces the list rather than sitting above it, and it is
    // given the full width so its own pinned action bar can span the window the
    // way the settings one does. It caps its fields itself.
    if (_showCreateProject) {
      return CreateProjectWidget(
        controller: widget.newProjectController?.call(),
        onSaved: _onProjectSaved,
        onAbort: _toggleCreateProject,
        notificationsAvailable: _controller.notificationsAvailable,
        // The server stamps an owner exactly when somebody is signed in.
        willHaveOwner: authController.user != null,
      );
    }

    final projects = _controller.projects;
    final error = _controller.errorMessage;
    final config = authController.config;
    // Not for a signed-in user on a public instance: only guests' projects
    // expire there, and any of those this user opened from a link carry their
    // own date.
    final retention = config.publicMode && authController.user?.isGuest == false
        ? null
        : config.projectRetention;

    // ⚠️ The button and the retention notice scroll away with the list rather
    // than sitting pinned above it. Pinned, they kept ~140px of a phone screen
    // (the notice is four lines at 375px) on top of the app bar, the tabs and the
    // footer, and the projects got what was left. Only the error stays put: it
    // is the one thing here that must not scroll out of sight.
    final header = <Widget>[
      Center(
        child: FilledButton.icon(
          onPressed: _toggleCreateProject,
          icon: const Icon(Icons.add),
          label: const Text('Create project'),
        ),
      ),
      // On a public server, said once up front rather than left to be
      // discovered from a date on each tile.
      if (retention != null)
        InfoBanner(
          'Projects on this server are kept for '
          '${describeRetention(retention)} and deleted automatically when '
          'their last day ends. Use '
          '"Keep longer" on a project to extend that, and "Copy link" to '
          'open it in another browser.',
          icon: Icons.auto_delete_outlined,
        ),
    ];
    final count = projects?.length ?? 0;
    final loading = _controller.loading;

    return ContentWidth(
      child: Column(
        // ⚠️ ContentWidth gives a tight width, but a Column still centres its
        // children on the cross axis by default — which would leave the error
        // banner shrink-wrapped to its text in the middle of a 1400px band.
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: ErrorBanner(
                error,
                // ⚠️ Dismissible only when there is a list behind it.
                // `ErrorBanner` says it in its own doc — "one that explains why
                // a screen is empty has to stay, or the screen is just empty" —
                // and here the consequence is worse than empty: `loading` is
                // "no projects and no error", so dismissing the *only* thing on
                // a failed first load put the tab back into a spinner that never
                // stops, with nothing left to say why.
                onDismiss: projects == null ? null : _controller.dismissError,
              ),
            ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 16),
              itemCount: header.length + count + (loading ? 1 : 0),
              itemBuilder: (context, index) {
                if (index < header.length) {
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: header[index],
                  );
                }
                if (index - header.length >= count) {
                  // Centred explicitly: under the list's full width it would
                  // otherwise draw its spinner against the left edge.
                  return const Center(child: CircularProgressIndicator());
                }
                final project = projects![index - header.length];
                return ProjectTile(
                  // ⚠️ Keyed on the project id, and this is load-bearing.
                  // Without a key Flutter matches children by position, so
                  // deleting one project hands its `State` — its expanded
                  // flag, its poll, its loaded genome and SNP, and the copy of
                  // the project it reports back to the list — to whichever
                  // project shuffles up into that slot. That is the "zombie"
                  // row: a tile showing one project's details under another
                  // project's name.
                  key: ValueKey(project.id),
                  project: project,
                  // A project created a moment ago opens straight away — there
                  // is nothing in it yet, and setting it up is the only reason
                  // it exists.
                  initiallyExpanded: _controller.shouldOpen(project.id!),
                  revealSerial: _controller.revealSerial,
                  onToggled: (open) =>
                      _controller.tileToggled(project.id!, open: open),
                  onDelete: () => _controller.delete(project.id!),
                  notificationsAvailable: _controller.notificationsAvailable,
                  assignableOwners: _controller.assignableOwners,
                  assignableDepartments: _controller.assignableDepartments,
                  onDepartmentChanged: (department) =>
                      _controller.setDepartment(project.id!, department),
                  onOwnerChanged: (ownerId) =>
                      _controller.setOwner(project.id!, ownerId),
                  onProjectChanged: _controller.replace,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
