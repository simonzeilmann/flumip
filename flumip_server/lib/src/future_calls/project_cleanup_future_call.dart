import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/project_service.dart';
import 'package:flumip_server/src/services/settings_service.dart';
import 'package:flumip_server/src/generated/future_calls.dart';
import 'package:serverpod/serverpod.dart';

/// Deletes a guest's project on a public instance once its window has elapsed.
///
/// Was `DemoModeCleanupFutureCall`, from when a separate demo mode deleted
/// every project. Migration `20261127210430547` renames the calls already
/// queued under the old name, as `20260806200647661` did for the one before.
///
/// ⚠️ Registered by the **generated** scheduler, like every other future call
/// here. It used to be the one holdout on Serverpod's legacy identifier-based
/// API — `registerFutureCall` in `server.dart` plus `futureCallWithDelay` and
/// `cancelFutureCall` — all three of which are deprecated. The generated API
/// covers what the legacy one was kept for: `callWithDelay` takes an
/// `identifier`, and `futureCalls.cancel(identifier)` removes it again, which is
/// what stops a deleted project's cleanup from firing against a row that is
/// already gone.
/// Safe to run more than once under Serverpod 4's at-least-once delivery, and
/// deliberately left unguarded: `run` re-reads the settings, re-derives the
/// retention window, and wraps the project reload in a try/catch, so a second
/// delivery finds the project already gone and returns after logging.
class ProjectCleanupFutureCall extends FutureCall<Project> {
  final projectService = sl<ProjectService>();
  final settingsService = sl<SettingsService>();

  Future<void> run(Session session, Project object) async {
    session.log(
      "Deleting project if it is still due for deletion: ${object.id}",
      level: LogLevel.info,
    );
    // Public mode switched off since this was scheduled: nothing is deleted
    // automatically any more. Not rescheduled — the project would only be kept
    // again if public mode came back, and `setKeptIndefinitely` or `setOwner`
    // schedule a fresh call whenever a project gains a deadline.
    if (!projectsExpire) return;
    final settings = await settingsService.getSettings(session);

    final Project project;
    try {
      project = await projectService.getProject(session, object.id!);
    } catch (e) {
      session.log(
        "Project not found, nothing to delete for project ID: ${object.id}",
        level: LogLevel.info,
      );
      return;
    }

    // An administrator exempted it. Not rescheduled: nothing will ever be due,
    // and `setKeptIndefinitely` schedules a new call if the flag is cleared.
    if (project.keptIndefinitely) {
      session.log(
        "Project ${project.id} is kept indefinitely; not deleting it.",
        level: LogLevel.info,
      );
      return;
    }

    // A signed-in user's project; see `projectExpires`.
    // Not rescheduled either: `setOwner` schedules a new call if it is handed
    // to a guest.
    if (!projectExpires(project)) {
      session.log(
        "Project ${project.id} is not deleted automatically; not deleting it.",
        level: LogLevel.info,
      );
      return;
    }

    // ⚠️ The deadline is re-derived here, not just when the call was
    // scheduled. That is what lets "Keep longer" work without cancelling
    // anything — the call fires at the old time, finds `expires` has moved, and
    // puts itself back for the rest. It is also why raising the retention
    // setting spares projects already queued: `deletionDeadline` never goes
    // below `created` plus the window as it is *now*.
    //
    // The reverse does not hold: *lowering* the setting cannot pull a scheduled
    // deletion earlier, because nothing wakes up before the time it was given.
    // Those projects keep the window they were created with.
    final deadline = deletionDeadline(project, settings);
    final remaining = deadline.difference(DateTime.now().toUtc());
    if (remaining > Duration.zero) {
      session.log(
        "Project ${project.id} is due for deletion at "
        "${deadline.toIso8601String()}; re-checking in ${remaining.inHours}h.",
        level: LogLevel.info,
      );
      await _reschedule(session, project, remaining);
      return;
    }

    await projectService.deleteProject(session, object.id!);
    session.log("Deleted expired project: ${object.id}", level: LogLevel.info);
  }

  /// Puts the call back for the remaining window.
  Future<void> _reschedule(
    Session session,
    Project project,
    Duration remaining,
  ) async {
    await session.serverpod.futureCalls
        .callWithDelay(remaining, identifier: project.folderName)
        .projectCleanup
        .run(project);
  }
}
