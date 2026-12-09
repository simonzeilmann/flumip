import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/generated/project.dart';
import 'package:flumip_server/src/services/mipgen_service.dart';
import 'package:flumip_server/src/services/process_service.dart';
import 'package:serverpod/serverpod.dart';

/// Polls the MIP generation process for a project. Registered automatically by
/// the generated future-call scheduler; scheduling lives in
/// [MipgenService.scheduleMipgenProgressCheck].
class CheckMipgenProgressFutureCall extends FutureCall<Project> {
  final processService = sl<ProcessService>();
  final mipgenService = sl<MipgenService>();

  Future<void> run(Session session, Project object) async {
    // ⚠️ Serverpod 4 runs future calls *at least* once, so this can arrive twice
    // for the same project — and the finish path is destructive on a project
    // that has already finished. [MipgenService.mipgenIsFinished] sends a second
    // completion email (`MailService.notifyProjectFinished` has no
    // already-notified flag, and it is called *after* the `finally` that marks
    // the project inactive), recomputes `completedIn` from the wall clock so the
    // reported duration inflates, rebuilds the UCSC track, and
    // deletes byproducts again.
    //
    // A redelivery would reach all of that, too. Once the first pass has set
    // `pid = 0`, `checkIfMipgenProcessIsRunning` shells out `ps -p 0`, which
    // exits 1 — so the second delivery goes straight down the "finished" branch.
    //
    // `active` is the flag to test, and *only* `active`. It is persisted before
    // the first check is ever scheduled and cleared in `mipgenIsFinished`'s
    // `finally`, so it means exactly "this run is still the one being polled".
    //
    // ⚠️ Do **not** also gate on `pid == 0`. A stored pid of 0 is legitimate: it
    // is what the launch records when mipgen died before it could be found (see
    // `MipgenService._findMipgenPid`), and that case is *rescued* by the
    // finished branch: the poll finds nothing running and `mipgenIsFinished`
    // records the failure and clears `active`. Refusing pid 0 here would leave
    // the project active forever with nothing polling it — stuck in the UI, and
    // only ever on runs that had already gone wrong.
    final project = await Project.db.findById(session, object.id!);
    if (project == null) {
      session.log(
        'MIP progress check for project ${object.id} abandoned: the row is gone.',
        level: LogLevel.info,
      );
      return;
    }
    if (!project.active) {
      session.log(
        'MIP progress check for project ${project.id} skipped: the run has '
        'already finished.',
        level: LogLevel.info,
      );
      return;
    }

    // The reloaded row, never `object`: the serialised copy is a snapshot from
    // scheduling time. The finish path once wrote the project back wholesale,
    // so passing the snapshot reverted anything edited while mipgen was
    // running; it writes only its own columns now, but the current row is still
    // the one to act on.
    session.log(
      "Checking MIP generation progress for project ID: ${project.id}",
      level: LogLevel.info,
    );
    // ⚠️ Nothing below may end the chain by throwing. Serverpod 4.1 does not
    // retry a future call that throws: the manager logs it and deletes the
    // entry (`FutureCallManager._runFutureCall`). So a `ps` that timed out, a
    // database blip, a finish path that failed before its `finally` — any of
    // them left the project `active` with nothing polling it, holding a run
    // slot until somebody noticed. Try again later instead; the guards above
    // make that safe once the run has been finalised after all.
    try {
      if (await processService.checkIfMipgenProcessIsRunning(
        session,
        project,
      )) {
        session.log(
          "MIP generation process is still running for project ID: "
          "${project.id}",
          level: LogLevel.info,
        );
        await mipgenService.scheduleMipgenProgressCheck(session, project);
      } else {
        session.log(
          "MIP generation process has finished for project ID: ${project.id}",
          level: LogLevel.info,
        );
        await mipgenService.mipgenIsFinished(session, project);
      }
    } catch (e, stackTrace) {
      session.log(
        "MIP progress check for project ${project.id} failed; trying again in "
        "${progressCheckRetryDelay.inSeconds} s.",
        level: LogLevel.error,
        exception: e,
        stackTrace: stackTrace,
      );
      // If this throws too, the database is gone; startup recovery
      // (`MipgenService.recoverRuns`) is the backstop.
      await mipgenService.scheduleMipgenProgressCheck(
        session,
        project,
        delay: progressCheckRetryDelay,
      );
    }
  }
}

/// How long a progress check that failed waits before trying again. Longer
/// than the normal interval, so a fault that persists is logged once a minute
/// rather than every ten seconds.
const progressCheckRetryDelay = Duration(minutes: 1);
