import 'dart:convert';
import 'dart:io';
import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/generated/future_calls.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/process_runner.dart';
import 'package:flumip_server/src/services/file_service.dart';
import 'package:flumip_server/src/services/authorization_service.dart';
import 'package:flumip_server/src/services/genome_service.dart';
import 'package:flumip_server/src/services/mail_service.dart';
import 'package:flumip_server/src/services/options_service.dart';
import 'package:flumip_server/src/services/process_service.dart';
import 'package:flumip_server/src/services/project_service.dart';
import 'package:flumip_server/src/services/settings_service.dart';
import 'package:flumip_server/src/services/ucsc_track.dart';
import 'package:serverpod/protocol.dart';
import 'package:serverpod/server.dart';

/// Where mipgen's own output is kept, inside the project directory.
///
/// A normal project file, so it is listed and downloadable alongside the
/// results — which is the right place for it: when a run fails, this is the file
/// somebody needs to send you.
const mipgenLogName = 'mipgen.log';

/// How long a helper tool gets before it is treated as wedged.
///
/// The exon-extraction script reads a gene list and writes a file; minutes,
/// not hours.
const helperToolTimeout = Duration(minutes: 15);

/// The suffix mipgen gives the design itself, after the project name.
const pickedMipsSuffix = 'picked_mips.txt';

/// How many tab-separated fields a row of the design carries.
///
/// The number is mipgen's, not ours: its header names twenty columns,
/// `>mip_key` first and `mip_name` last, and every data row matches. It is also
/// exactly where the UCSC track reads the MIP name — the last field — which is
/// why a row a single field short was enough to crash MIPGEN's track script.
const pickedMipsFieldCount = 20;

/// mipgen's own statement, in its progress file, that it finished picking.
///
/// Written once all four output files are closed, so a progress file without it
/// describes a run that stopped somewhere earlier
/// (`mipgen.cpp`: `PROGRESS << "mip picking complete:\n" ...`).
const mipPickingCompleteMarker = 'mip picking complete:';

/// Whether mipgen said, in its own progress file, that it got to the end.
///
/// ⚠️ Anywhere in the file, not at the end of it. mipgen appends a
/// `WARNING: There are N gaps in covering supplied regions` after this marker
/// whenever a design has gaps, which is common — so testing the last line would
/// call most healthy runs unfinished.
bool progressSaysComplete(Iterable<String> progress) =>
    progress.any((line) => line.contains(mipPickingCompleteMarker));

/// Whether [line] is a row of the design that was cut short.
///
/// Blank lines are not rows: mipgen's last write ends in a newline, so a
/// trailing empty line is what a *complete* file looks like. The header is
/// measured like any other row, because it carries the same twenty fields.
bool isShortPickedMipsRow(String line) =>
    line.trim().isNotEmpty && line.split('\t').length < pickedMipsFieldCount;

/// The longest prefix [mipgenPrefixOf] returns.
///
/// mipgen appends suffixes of its own (`.oligo_copy_count.sam` is the longest),
/// and the whole thing has to stay a legal file name.
const mipgenPrefixMaxLength = 60;

/// What [mipgenPrefixOf] returns for a name with nothing usable in it.
const mipgenPrefixFallback = 'project';

final _notPrefixSafe = RegExp(r'[^A-Za-z0-9_-]+');
final _prefixEdges = RegExp(r'^[_-]+|_+$');

/// The value of mipgen's `-project_name` for a project called [name]: its
/// output files are `<prefix>.picked_mips.txt`, `<prefix>.progress.txt`, and so
/// on.
///
/// ⚠️ Security boundary, not tidiness. A project's name is free text typed by
/// whoever created it — an anonymous guest, on a public instance — and mipgen
/// pastes `-project_name` **unquoted into shell command lines**
/// (`mipgen.cpp`: `system(("rm -f " + project_name + ".feature_sequences.fa")`,
/// and the bwa, tabix, trf and samtools calls). Passing the name itself meant a
/// project called `x;id;#` ran `id` as the service user, and one called
/// `../../x` wrote its results outside the project folder. Dart quoting the
/// argument on the way *to* mipgen does not help: the shell that matters is the
/// one mipgen starts.
///
/// So the name never reaches mipgen. What does is the name with every run of
/// anything but `A-Z a-z 0-9 _ -` turned into one `_`:
///
/// - no shell metacharacter, space or quote survives;
/// - no `/` or `.`, so the prefix cannot leave the project folder;
/// - no leading `-`, which mipgen's own parser would read as an option;
/// - never empty, and never long enough to overflow a file name.
///
/// A name that was already safe is its own prefix, so the files of every
/// project that could ever have run keep their names. (One with a space in it
/// never produced a design: the same unquoted commands fell apart.) Names are
/// set once, at creation, so the prefix of a project does not change.
String mipgenPrefixOf(String name) {
  var prefix = name
      .replaceAll(_notPrefixSafe, '_')
      .replaceAll(_prefixEdges, '');
  if (prefix.length > mipgenPrefixMaxLength) {
    prefix = prefix
        .substring(0, mipgenPrefixMaxLength)
        .replaceAll(_prefixEdges, '');
  }
  return prefix.isEmpty ? mipgenPrefixFallback : prefix;
}

/// What a path may consist of before it is handed to mipgen.
///
/// The same reason as [mipgenPrefixOf]: mipgen puts the reference, the SNP file
/// and the TRF helper into shell command lines without quoting them. These
/// come from the server's own directories rather than from a user, so this is
/// the second lock, not the first — but a genome folder with a space or a `;`
/// in its name should be a refusal somebody can read, not a command.
final _mipgenSafePath = RegExp(r'^[A-Za-z0-9_./+:@%,=][A-Za-z0-9_./+:@%,=-]*$');

/// Whether [path] can go on mipgen's command line as it is.
bool isMipgenSafePath(String path) => _mipgenSafePath.hasMatch(path);

/// The largest whole number or decimal a project option may hold.
///
/// Far beyond anything a sensible design uses (capture sizes are in the low
/// hundreds), and far below what overflows the C `int` mipgen parses every
/// option into — a value past 2^31 makes `boost::lexical_cast` throw, and
/// mipgen adds these numbers to genome coordinates before it does.
const mipgenOptionMax = 1000000;

final _armLengthsFormat = RegExp(r'^\d{1,4}:\d{1,4}(,\d{1,4}:\d{1,4})*$');
final _armLengthSumsFormat = RegExp(r'^\d{1,4}(,\d{1,4})*$');
final _tagSizesFormat = RegExp(r'^\d{1,3}(,\d{1,3})?$');
final _whitespace = RegExp(r'\s+');

/// [value] with the spaces people type after commas taken out.
///
/// mipgen cannot parse `40, 41` either, so this changes no design that ever
/// worked; it only turns a typing habit into a run rather than a refusal.
String compactMipgenList(String value) => value.replaceAll(_whitespace, '');

/// Why [options] cannot be handed to mipgen, or null when they can.
///
/// ⚠️ Security boundary, the same one as [mipgenPrefixOf]. Every one of these
/// values arrives from the client — anybody on a public instance — and the
/// app's input filters are no defence against somebody calling the API
/// directly. Two things in unmodified mipgen make an unchecked value dangerous:
///
/// - Its argument parser treats **any** argv entry starting with `-` as an
///   option name and the next entry as its value. A negative number, or an arm
///   length list of `-bwa`, therefore re-binds whichever option follows it —
///   `-bwa`, `-trf` and `-tabix` are command strings mipgen hands straight to
///   `system()`, and `-file_of_parameters` reads more options from any file.
/// - Several values end up unquoted in `/bin/sh` command lines, so a string
///   option is only safe when it cannot hold anything but digits and the
///   separators mipgen's own parser expects.
///
/// So the rule is a whitelist per field, not a blacklist of characters: whole
/// numbers and decimals are finite, never negative and at most
/// [mipgenOptionMax]; the three list options are digits, commas and (for arm
/// lengths) colons. Called by `OptionsService` when options are saved, so the
/// user hears about it early, and again by `_prepareRun` right before the
/// launch, because that is the only check that holds whatever wrote the row.
///
/// `genomeDir` is not checked here because it is never passed at all: see
/// `_prepareRun`. `bwaThreads` is not checked because it is clamped instead.
String? mipgenOptionsProblem(ProjectOptions options) {
  final whole = <String, int>{
    'Min capture size': options.minCaptureSize,
    'Max capture size': options.maxCaptureSize,
    'Ext min length': options.extMinLength,
    'Ext max length': options.extMaxLength,
    'Lig min length': options.ligMinLength,
    'Target arm copy': options.targetArmCopy,
    'Max arm copy product': options.maxArmCopyProduct,
    'Feature flank': options.featureFlank,
    'Capture increment': options.captureIncrement,
    'Max MIP overlap': options.maxMipOverlap,
    'Starting MIP overlap': options.startingMipOverlap,
  };
  for (final MapEntry(key: label, value: value) in whole.entries) {
    if (value < 0 || value > mipgenOptionMax) {
      return '"$label" must be a whole number from 0 to $mipgenOptionMax.';
    }
  }

  final decimal = <String, double>{
    'Masked arm threshold': options.maskedArmThreshold,
    'Logistic optimal score': options.logisticOptimalScore,
    'SVR optimal score': options.svrOptimalScore,
    'Logistic priority score': options.logisticPriorityScore,
    'SVR priority score': options.svrPriorityScore,
  };
  for (final MapEntry(key: label, value: value) in decimal.entries) {
    // `!(x >= 0)` rather than `x < 0`, so NaN is refused too.
    if (!value.isFinite || !(value >= 0) || value > mipgenOptionMax) {
      return '"$label" must be a number from 0 to $mipgenOptionMax.';
    }
  }

  final armLengths = compactMipgenList(options.armLengths ?? '');
  if (armLengths.isNotEmpty && !_armLengthsFormat.hasMatch(armLengths)) {
    return '"Arm lengths" must be pairs like 16:24,16:25, or left empty.';
  }
  if (!_armLengthSumsFormat.hasMatch(
    compactMipgenList(options.armLengthSums),
  )) {
    return '"Arm length sums" must be whole numbers separated by commas, '
        'like 40,41,42.';
  }
  if (!_tagSizesFormat.hasMatch(compactMipgenList(options.tagSizes))) {
    return '"Tag sizes" must be two whole numbers separated by a comma, '
        'like 5,0.';
  }
  return null;
}

/// Where mipgen writes the design for [project].
///
/// One definition, because two things read it — the completeness check and the
/// UCSC track writer — and a path built twice is a path that drifts.
String pickedMipsPathOf(Settings settings, Project project) =>
    '${settings.projectDir}/${project.folderName}/'
    '${mipgenPrefixOf(project.name)}.$pickedMipsSuffix';

/// Service class for handling MIP generation related operations.
class MipgenService {
  MipgenService();

  /// Creates a BED file for the specified project.
  ///
  /// Throws an [ArgumentException] if the project cannot have one yet (no
  /// genome, no annotation, no genes) or changed while it was being built, and
  /// a [BedCreationException] if the gene lookup failed or found nothing.
  ///
  /// \param session The current session.
  /// \param projectID The ID of the project for which to create the BED file.
  Future<void> createBedFile(Session session, int projectID) async {
    SettingsService settingsService = sl<SettingsService>();
    FileService fileService = sl<FileService>();

    session.log(
      "Starting createBedFile for project ID: $projectID",
      level: LogLevel.info,
    );
    final (:project, :genome) = await _bedInputsOf(session, projectID);

    var settings = await settingsService.getSettings(session);

    String geneFile = "${settings.projectDir}/${project.folderName}/genes.txt";
    String bedFile = "${settings.projectDir}/${project.folderName}/genes.bed";
    if (await File(geneFile).exists()) {
      session.log(
        "Gene file exists, deleting: $geneFile",
        level: LogLevel.warning,
      );
      await fileService.deleteGeneFile(session, projectID);
    }
    session.log("Creating gene file: $geneFile", level: LogLevel.info);
    await fileService.createGeneFile(session, projectID, project.genes!);
    final arg = [geneFile, genome.refPath!];

    session.log(
      "Running exon extract script with arguments: $arg",
      level: LogLevel.info,
    );
    var process = await sl<ProcessRunner>().run(
      settings.exonExtractScript,
      arg,
      // Called straight from a request: without a deadline a wedged script
      // holds the connection open until something else gives up.
      timeout: helperToolTimeout,
    );

    // ⚠️ Two failures, two messages. These used to share one — "Error: The
    // supplied genes cannot be found" — which is right for an empty result and
    // simply wrong for a script that never ran, and sent whoever read it off
    // checking gene symbols when the actual problem was a path in Settings.
    if (process.exitCode != 0) {
      session.log(
        "Exon extract script failed for project ID: $projectID "
        "(exit ${process.exitCode})",
        level: LogLevel.error,
      );
      throw BedCreationException(
        message:
            'The gene lookup did not run. Ask your administrator to check the '
            'exon extract script in Settings.',
      );
    }

    if (process.stdout == "") {
      session.log(
        "No genes matched for project ID: $projectID",
        level: LogLevel.error,
      );
      throw BedCreationException(
        message:
            'None of these genes were found in the annotation for '
            '"${genome.name}". Check the spelling, and that they are symbols '
            'this genome build uses.',
      );
    }

    session.log("Writing BED file: $bedFile", level: LogLevel.info);
    await fileService.writeStringToFile(session, bedFile, process.stdout);

    await _markBedFileCreated(session, projectID, project);
    session.log(
      "BED file created successfully for project ID: $projectID",
      level: LogLevel.info,
    );
  }

  /// [projectID]'s project and its genome, once both are known to have what a
  /// BED file is built from: a genome with a gene annotation file, and genes.
  ///
  /// Throws the reason they do not, as something the user can act on.
  Future<({Project project, Genome genome})> _bedInputsOf(
    Session session,
    int projectID,
  ) async {
    ProjectService projectService = sl<ProjectService>();
    GenomeService genomeService = sl<GenomeService>();

    var project = await projectService.getProject(session, projectID);
    if (project.id == null) {
      session.log(
        "Project ID does not exist: $projectID",
        level: LogLevel.error,
      );
      throw ArgumentException(message: 'This project no longer exists.');
    }
    if (project.genome == null) {
      session.log(
        "No genome found in project ID: $projectID",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message: 'This project has no genome yet. Choose one first.',
      );
    }
    var genome = await genomeService.getGenome(session, project.genome!);
    if (genome.refPath == null || genome.refPath!.isEmpty) {
      session.log(
        "No reference path found in genome ID: ${project.genome}",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message:
            'The genome "${genome.name}" has no gene annotation file on this '
            'server, so the target regions cannot be worked out. Ask your '
            'administrator to re-scan the genome library.',
      );
    }
    if (project.genes == null || project.genes!.isEmpty) {
      session.log(
        "No genes found in project ID: $projectID",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message: 'This project has no genes yet. Add at least one first.',
      );
    }

    return (project: project, genome: genome);
  }

  /// Records that project [projectID]'s BED file is built — unless its genome
  /// or genes differ from [project], the row the BED was built from, which
  /// throws instead.
  Future<void> _markBedFileCreated(
    Session session,
    int projectID,
    Project project,
  ) async {
    // ⚠️ Only if the project still has the genome and the genes this BED was
    // cut from. `project` was read before a script that may run for minutes;
    // a genome changed meanwhile has just reset `bedFileCreated` (see
    // `ProjectService.setGenomeById`), and setting it again here would mark a
    // BED from the old genome's annotation as ready for the new one — a design
    // on the wrong coordinates that nothing reports.
    const changed =
        'The genome or the genes of this project were changed while the BED '
        'file was being built. Create it again.';
    final current = await Project.db.findById(session, projectID);
    if (current == null) {
      throw ArgumentException(message: 'This project no longer exists.');
    }
    final sameGenes =
        (current.genes ?? const <String>[]).join('\n') ==
        (project.genes ?? const <String>[]).join('\n');
    if (current.genome != project.genome || !sameGenes) {
      session.log(
        "Project ID: $projectID changed while its BED file was being built; "
        "not marking it as created.",
        level: LogLevel.warning,
      );
      throw ArgumentException(message: changed);
    }
    // Only this column, and only where the genome is still the one used: the
    // whole row written back reverted anything the user changed meanwhile.
    final updated = await Project.db.updateWhere(
      session,
      columnValues: (t) => [t.bedFileCreated(true)],
      where: (t) => t.id.equals(projectID) & t.genome.equals(project.genome),
    );
    if (updated.isEmpty) throw ArgumentException(message: changed);
  }

  /// Generates MIPs for the specified project.
  ///
  /// \param session The current session.
  /// \param projectID The ID of the project for which to generate MIPs.
  /// \param deleteExcessFiles Whether to delete intermediate files after MIP generation.
  ///
  /// Starts the run straight away, or — when `Settings.maxConcurrentRuns` runs
  /// are already going, or others are already waiting — puts the project in the
  /// queue ([Project.queuedAt]). [startNextQueued] picks it up when a slot
  /// frees. Everything that can be checked is checked first either way, so a
  /// project that cannot run says so now rather than when its turn comes.
  Future<void> generateMips(
    Session session,
    int projectID,
    bool deleteExcessFiles,
  ) async {
    ProjectService projectService = sl<ProjectService>();

    session.log(
      "Starting generateMips for project ID: $projectID",
      level: LogLevel.info,
    );

    // ⚠️ Claimed *before* the row is read, and released only once this call
    // has written its outcome (`active`, or `queuedAt`). Checking the row alone
    // was not enough: `active` is only written after `_prepareRun`, the process
    // start and the pid lookup, so two requests from a double click both read
    // an idle row and both started mipgen in the same folder. Claiming first
    // means a second request either finds the claim taken, or — once it is
    // released — reads a row that already says what the first one did.
    final claims = <String>[];
    if (!_claim(claims, 'project:$projectID')) {
      throw ArgumentException(
        message: 'MIP generation is already running for this project.',
      );
    }
    var queued = false;
    var alreadyWaiting = false;
    try {
      var project = await projectService.getProject(session, projectID);

      // ⚠️ Nothing used to stop a second start: `active` was written and never
      // read, so a double click ran mipgen twice in the same directory, each
      // run overwriting the other's files.
      if (project.active || project.queuedAt != null) {
        alreadyWaiting = !project.active;
        throw ArgumentException(
          message: project.active
              ? 'MIP generation is already running for this project.'
              : 'This project is already waiting for its turn to run.',
        );
      }
      await _requireGuestRunSlot(session, project, claims);

      final run = await _prepareRun(session, project);

      final limit = run.settings.maxConcurrentRuns;
      if (limit > 0) {
        final running = await _runningCount(session);
        final waiting = await Project.db.count(
          session,
          where: (t) => t.queuedAt.notEquals(null),
        );
        // Behind anyone already waiting, even when a slot happens to be free
        // this instant: first come, first served.
        if (running >= limit || waiting > 0) {
          project.queuedAt = DateTime.now().toUtc();
          project.cleanup = deleteExcessFiles;
          // Cleared now rather than at the start, so the tile stops showing the
          // last run's verdict while this one waits.
          _clearLastVerdict(project);
          await Project.db.updateRow(
            session,
            project,
            columns: (t) => [
              t.queuedAt,
              t.cleanup,
              t.error,
              t.warning,
              t.completedIn,
            ],
          );
          queued = true;
          session.log(
            "Queued MIP generation for project ID: $projectID "
            "($running of $limit running, $waiting waiting)",
            level: LogLevel.info,
          );
          return;
        }
      }

      await _launch(session, project, run, deleteExcessFiles);
    } finally {
      claims.forEach(_starting.remove);
      // ⚠️ Kick the queue after queueing, and only once the claim is released
      // (startNextQueued claims the project it starts). The counts above are
      // a snapshot: the run that held the last slot can finish — and find
      // nothing queued — between them and the `queuedAt` write. This project
      // then waited with nothing running, every later request queued behind
      // it, and nothing was ever going to call startNextQueued again. It is
      // limit-aware and FIFO, so when the slot really is taken it does
      // nothing.
      //
      // A refusal because the project is *already waiting* kicks it too: our
      // claim may be exactly what made a concurrent startNextQueued pass this
      // project over. Never throws, so it cannot replace the refusal.
      if (queued || alreadyWaiting) await startNextQueued(session);
    }
  }

  /// Projects — and guests — whose run is being started by a request in this
  /// server process right now. See [generateMips].
  ///
  /// ⚠️ In-process, because FLUMIP runs as one server process; the same holds
  /// for the run limit and the poll chain. A second process would need a
  /// database claim instead.
  static final _starting = <String>{};

  /// Takes [key] and records it in [held], or returns false when another
  /// request already holds it. Synchronous, so check-and-take cannot interleave.
  static bool _claim(List<String> held, String key) {
    if (!_starting.add(key)) return false;
    held.add(key);
    return true;
  }

  /// Starts queued runs while there are free slots, oldest first.
  ///
  /// Called when a run finishes and when a running project is deleted. Never
  /// throws: a queued project that can no longer run — its SNP set deleted while
  /// it waited, say — gets the reason as its error and the next one is tried.
  ///
  /// ⚠️ Two runs finishing in the same instant can both see the same free slot,
  /// so the limit can be overshot by one. Accepted: the alternative is a lock
  /// around process start-up, for a limit whose job is to keep the server from
  /// being swamped, not to be exact.
  Future<void> startNextQueued(Session session) async {
    try {
      final settings = await sl<SettingsService>().getSettings(session);
      while (true) {
        final limit = settings.maxConcurrentRuns;
        if (limit > 0 && await _runningCount(session) >= limit) return;

        final first = await Project.db.findFirstRow(
          session,
          where: (t) => t.queuedAt.notEquals(null),
          orderBy: (t) => t.queuedAt,
        );
        if (first == null) return;

        // The same claim as [generateMips], so a Generate click cannot start
        // this project between `queuedAt` being cleared and `active` being
        // set. Taken means a request is looking at the project right now; it
        // will refuse it (it is queued) and call this again once it lets go.
        final claims = <String>[];
        if (!_claim(claims, 'project:${first.id}')) return;
        try {
          // Re-read under the claim: the row above may be stale by now.
          final next = await Project.db.findById(session, first.id!);
          if (next == null || next.queuedAt == null) continue;

          next.queuedAt = null;
          await Project.db.updateRow(
            session,
            next,
            columns: (t) => [t.queuedAt],
          );
          if (next.active) continue;
          try {
            final run = await _prepareRun(session, next);
            await _launch(session, next, run, next.cleanup);
          } catch (e) {
            session.log(
              "Could not start the queued run for project ID: ${next.id}",
              level: LogLevel.warning,
              exception: e,
            );
            // ⚠️ `active`/`pid` from the row as it was before the launch, never
            // from what `_launch` set on `next` in memory: this used to write
            // `next` back whole, so a launch that failed after mipgen started
            // stored `active = true` with an error and nothing polling it.
            // `_launch` has already stopped such a run (see there).
            next
              ..active = false
              ..pid = 0
              ..error = "MIP generation could not start: ${_short(e)}";
            await Project.db.updateRow(
              session,
              next,
              columns: (t) => [t.active, t.pid, t.error],
            );
          }
        } finally {
          claims.forEach(_starting.remove);
        }
      }
    } catch (e, stackTrace) {
      session.log(
        "Starting the next queued MIP generation failed",
        level: LogLevel.error,
        exception: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// How many projects have a run going, across the whole server.
  static Future<int> _runningCount(Session session) =>
      Project.db.count(session, where: (t) => t.active.equals(true));

  /// Forgets how [project]'s last run ended — its error, warning and duration —
  /// in memory only; the caller writes the columns.
  static void _clearLastVerdict(Project project) {
    project.error = '';
    project.warning = '';
    project.completedIn = null;
  }

  /// Refuses a guest who already has a run going or waiting.
  ///
  /// One at a time per visitor, so that a single guest cannot fill the queue
  /// ahead of everybody else. Administrators and signed-in users are not
  /// limited.
  ///
  /// Claims the guest (see [generateMips]) before counting, so two of their
  /// projects started in the same instant cannot both find the count at zero.
  Future<void> _requireGuestRunSlot(
    Session session,
    Project project,
    List<String> claims,
  ) async {
    final who = await authz.principal(session);
    final userId = who.userId;
    if (!who.isGuest || userId == null) return;

    final busy = !_claim(claims, 'guest:$userId')
        ? 1
        : await Project.db.count(
            session,
            where: (t) =>
                t.owner.equals(userId) &
                (t.active.equals(true) | t.queuedAt.notEquals(null)),
          );
    if (busy == 0) return;

    throw ArgumentException(
      message:
          'You already have a design running or waiting on this public '
          'server. Wait for it to finish, then start this one.',
    );
  }

  /// Checks that [project] can run and builds mipgen's command line.
  ///
  /// Throws the reason it cannot, as something the user can act on.
  Future<({Settings settings, List<String> args})> _prepareRun(
    Session session,
    Project project,
  ) async {
    GenomeService genomeService = sl<GenomeService>();
    SettingsService settingsService = sl<SettingsService>();
    OptionsService optionsService = sl<OptionsService>();
    final projectID = project.id;

    var options = await optionsService.getProjectOptions(
      session,
      project.options,
    );

    var settings = await settingsService.getSettings(session);

    // Checked rather than assumed, the way createBedFile already does it. A
    // project with no genome otherwise died on the null-check below and reached
    // the user as a 500 instead of a sentence.
    if (project.genome == null) {
      session.log(
        "No genome found in project ID: $projectID",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message: 'This project has no genome yet. Choose one first.',
      );
    }

    var genome = await genomeService.getGenome(session, project.genome!);
    if (genome.fastaPath == null || genome.fastaPath!.isEmpty) {
      session.log(
        "No fasta path found in genome ID: ${project.genome}",
        level: LogLevel.error,
      );
      throw FlumipFileNotFoundException(
        message:
            'The genome "${genome.name}" has no sequence file on this server. '
            'Ask your administrator to re-scan the genome library.',
      );
    }
    final snp = await _usableSnpOf(session, project);

    // MIPGEN is given FLUMIP's wrapper rather than trf itself (see
    // deployment/mipgen-trf for why). Checked here because when it is missing,
    // all MIPGEN says is "unable to tile sequences due to circumstance 3".
    final trfWrapper = "${settings.toolsDir}/mipgen-trf";
    if (options.trf == true && !await File(trfWrapper).exists()) {
      session.log(
        "Refusing to run project ${project.id}: TRF is on and $trfWrapper "
        "does not exist.",
        level: LogLevel.error,
      );
      throw FlumipFileNotFoundException(
        message:
            'Tandem Repeats Finder is switched on, but its helper '
            '$trfWrapper is not installed. Ask your administrator to run '
            'setup-mipgen.sh again, or switch TRF off for this project.',
      );
    }

    // The paths mipgen puts into shell command lines unquoted (see
    // [isMipgenSafePath]). Checked at the last moment before the launch, so it
    // holds whatever wrote the row.
    final shellBound = <String, String>{
      'The genome "${genome.name}"': genome.fastaPath!,
      if (snp != null) 'The SNP set "${snp.name}"': snp.vcfPath,
      if (options.trf == true) 'The Tandem Repeats Finder helper': trfWrapper,
    };
    // The client-supplied values, for the reasons on [mipgenOptionsProblem].
    // `OptionsService` refuses these on the way in as well; this is the check
    // that holds for a row written before it did, or by anything else.
    final optionsProblem = mipgenOptionsProblem(options);
    if (optionsProblem != null) {
      session.log(
        "Refusing to run project ${project.id}: options ${options.id} "
        "cannot be given to mipgen: $optionsProblem",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message: 'This project\'s options cannot be used. $optionsProblem',
      );
    }

    for (final MapEntry(key: what, value: path) in shellBound.entries) {
      if (isMipgenSafePath(path)) continue;
      session.log(
        "Refusing to run project ${project.id}: $path cannot be given to "
        "mipgen, which puts it into a shell command unquoted.",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message:
            '$what is stored under a path with spaces or special characters '
            'in it, which MIPGEN cannot use. Ask your administrator to rename '
            'the folder or file and re-scan.',
      );
    }

    return (
      settings: settings,
      args: _mipgenArguments(
        settings: settings,
        project: project,
        genome: genome,
        snp: snp,
        options: options,
        trfWrapper: trfWrapper,
      ),
    );
  }

  /// mipgen's command line for [project], from values [_prepareRun] has
  /// already checked.
  static List<String> _mipgenArguments({
    required Settings settings,
    required Project project,
    required Genome genome,
    required Snp? snp,
    required ProjectOptions options,
    required String trfWrapper,
  }) {
    return [
      "-regions_to_scan",
      "${settings.projectDir}/${project.folderName}/genes.bed",
      // ⚠️ Never `project.name`: see [mipgenPrefixOf].
      "-project_name",
      mipgenPrefixOf(project.name),
      "-bwa_genome_index",
      genome.fastaPath!,
      // Only the VCF goes on the command line; mipgen finds the tabix index
      // beside it by convention. The guard above has already established that
      // both are present.
      if (snp != null) ...["-snp_file", snp.vcfPath],
      "-min_capture_size",
      options.minCaptureSize.toString(),
      "-max_capture_size",
      options.maxCaptureSize.toString(),
      // Nullable on the model, and a null used to take the whole run down here.
      // The test seed helper carries a comment about working around it, which is
      // a fair sign it was a trap rather than an invariant.
      if (compactMipgenList(options.armLengths ?? '').isNotEmpty) ...[
        "-arm_lengths",
        compactMipgenList(options.armLengths!),
      ],
      "-arm_length_sums",
      compactMipgenList(options.armLengthSums),
      "-ext_min_length",
      options.extMinLength.toString(),
      "-lig_min_length",
      options.ligMinLength.toString(),
      "-tag_sizes",
      compactMipgenList(options.tagSizes),
      "-masked_arm_threshold",
      options.maskedArmThreshold.toString(),
      "-target_arm_copy",
      options.targetArmCopy.toString(),
      "-max_arm_copy_product",
      options.maxArmCopyProduct.toString(),
      "-trf",
      options.trf == true ? trfWrapper : "off",
      // ⚠️ No `-genome_dir`, whatever the options row says. It was passed
      // straight from `ProjectOptions.genomeDir`, which the client sets: a
      // path of the caller's choosing that mipgen opens as `<dir>/chrN.fa`
      // and reads into the design, and with a leading `-` an option name of
      // the caller's choosing. Nothing in the app ever set it, and there is
      // no server-side setting for a per-chromosome directory to take its
      // place, so it is gone rather than checked. `OptionsService` clears it
      // on the way in, too.
      "-feature_flank",
      options.featureFlank.toString(),
      "-capture_increment",
      options.captureIncrement.toString(),
      "-logistic_heuristic",
      options.logisticHeuristic == true ? "on" : "off",
      "-max_mip_overlap",
      options.maxMipOverlap.toString(),
      "-starting_mip_overlap",
      options.startingMipOverlap.toString(),
      "-check_copy_number",
      options.checkCopyNumber == true ? "on" : "off",
      "-seal_both_strands",
      options.sealBothStrands == true ? "on" : "off",
      "-half_seal_both_strands",
      options.halfSealBothStrands == true ? "on" : "off",
      "-double_tile_strand_unaware",
      options.doubleTileStrandUnaware == true ? "on" : "off",
      "-double_tile_strands_separately",
      options.doubleTileStrandsSeparately == true ? "on" : "off",
      "-score_method",
      options.scoreMethod.name,
      "-logistic_optimal_score",
      options.logisticOptimalScore.toString(),
      "-svr_optimal_score",
      options.svrOptimalScore.toString(),
      "-logistic_priority_score",
      options.logisticPriorityScore.toString(),
      "-svr_priority_score",
      options.svrPriorityScore.toString(),
      "-silent_mode",
      options.silentMode == true ? "on" : "off",
      "-bwa_threads",
      _cappedThreads(options.bwaThreads, settings.maxBwaThreads).toString(),
    ];
  }

  /// [project]'s SNP set, or null when it has none.
  ///
  /// Throws, as something the user can act on, when it has one that cannot be
  /// used for this run.
  Future<Snp?> _usableSnpOf(Session session, Project project) async {
    if (project.snp == null) return null;
    final snp = await sl<GenomeService>().getSnp(session, project.snp!);

    // ⚠️ Loud rather than quiet, and this is a change in behaviour. The old
    // code simply left `-snp_file` off the command line when the paths were
    // empty, so a project whose SNP had gone bad still ran — and produced a
    // perfectly plausible set of MIPs designed without the masking the user
    // asked for. Nothing about the result would have said so. Now that an SNP
    // can fail to import or be deleted out from under a project, that failure
    // mode is reachable in normal use, and a refusal somebody has to read is
    // the only honest answer.
    if (snp.status != SnpImportStatus.ready ||
        snp.vcfPath.isEmpty ||
        snp.tbiPath.isEmpty) {
      session.log(
        "Refusing to run project ${project.id}: SNP ${snp.id} is "
        "${snp.status.name} and cannot be used.",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message:
            'The SNP set "${snp.name}" is not usable '
            '(${snp.status.name}). Pick another one, or none, and try again.',
      );
    }

    // Variants on another build's coordinates mask the wrong bases, and the
    // design would look perfectly normal. The setter refuses this pairing
    // now, but rows written before it did can still hold one. A null genome
    // is an SNP set from before the link existed, which boot backfills.
    if (snp.genome != null && snp.genome != project.genome) {
      session.log(
        "Refusing to run project ${project.id}: SNP ${snp.id} is for genome "
        "${snp.genome}, the project for ${project.genome}.",
        level: LogLevel.error,
      );
      throw ArgumentException(
        message:
            'The SNP set "${snp.name}" is for a different genome build. '
            'Pick another one, or none, and try again.',
      );
    }
    return snp;
  }

  /// [requested] bwa threads, held to [cap] when the server sets one.
  static int _cappedThreads(int requested, int cap) {
    final atLeastOne = requested < 1 ? 1 : requested;
    return cap > 0 && atLeastOne > cap ? cap : atLeastOne;
  }

  /// How long [_launch] waits between looks for the pid of the mipgen it just
  /// started, and how many looks it takes. About two seconds in all.
  ///
  /// Fields rather than constants so tests can take the wait out.
  Duration pidLookupInterval = const Duration(milliseconds: 200);
  int pidLookupAttempts = 10;

  /// The columns a launch writes. Only these: the project object was read
  /// before `_prepareRun` and the process start, and writing it back whole
  /// reverted whatever the user changed in the meantime.
  static List<Column> _launchColumns(ProjectTable t) => [
    t.started,
    t.active,
    t.queuedAt,
    t.error,
    t.warning,
    t.completedIn,
    t.pid,
    t.cleanup,
  ];

  /// The suffixes of mipgen's output files that the finish path reads (by
  /// suffix, through [FileService]) to decide how a run ended.
  static const _runOutputSuffixes = [
    '.progress.txt',
    '.$pickedMipsSuffix',
    '.snp_mips.txt',
    ucscTrackSuffix,
  ];

  /// Deletes the previous run's outputs from [projectDir], before a new run.
  ///
  /// ⚠️ mipgen only truncates its progress file once it gets past its own
  /// start-up checks. A run that died before that — a bad argument, bwa not on
  /// `PATH`, sh exiting 127 on a wrong executable — left the *previous* run's
  /// files in place, and the finish path read those: the user was told the run
  /// "was interrupted" instead of seeing mipgen's own last words, or the project
  /// was marked complete with the old design. `mipgen.log` needs nothing: the
  /// process start truncates it.
  ///
  /// By suffix, top level only, because that is exactly how the finish path
  /// finds them. A file that is not there is fine; one that cannot be deleted
  /// stops the launch, since running on would bring back the bug above.
  Future<void> _clearPreviousOutputs(Session session, String projectDir) async {
    final dir = Directory(projectDir);
    if (!await dir.exists()) return;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!_runOutputSuffixes.any(entity.path.endsWith)) continue;
      session.log(
        "Deleting the previous run's ${entity.path}",
        level: LogLevel.info,
      );
      try {
        await entity.delete();
      } on PathNotFoundException {
        // Gone already, which is the point.
      }
    }
  }

  /// The pid of [project]'s mipgen, looked for for up to about two seconds.
  ///
  /// ⚠️ Not just once. mipgen is started through `/bin/sh`, and a lookup made
  /// before the shell has exec'd it finds nothing. That stored pid 0, and the
  /// first poll fifteen seconds later read pid 0 as "finished": the project was
  /// marked failed, its slot freed and a failure email sent — while mipgen went
  /// on running with nothing tracking it. Still 0 after every look means it
  /// really is gone (it died at once), which the poll then reports as such.
  Future<int> _findMipgenPid(Session session, Project project) async {
    final processService = sl<ProcessService>();
    // By folder, not by `-project_name`: names are free text and need not be
    // unique, so the name could pick up another project's run. The same marker
    // is what every later liveness check holds the pid to (isMipgenRunOf).
    final marker = mipgenRunMarker("${project.folderName}");
    for (var attempt = 1; ; attempt++) {
      final pid = await processService.getProcessPID(session, "mipgen", marker);
      if (pid > 0 || attempt >= pidLookupAttempts) return pid;
      await Future<void>.delayed(pidLookupInterval);
    }
  }

  /// Starts mipgen for a prepared run and begins polling it.
  ///
  /// Throws if it could not. When it throws after mipgen was started, the run
  /// has been stopped and [project] reset to idle with the reason in `error`.
  Future<void> _launch(
    Session session,
    Project project,
    ({Settings settings, List<String> args}) run,
    bool deleteExcessFiles,
  ) async {
    final settings = run.settings;
    final arg = run.args;
    final projectID = project.id;

    session.log(
      "Starting MIP generation process with arguments: $arg",
      level: LogLevel.info,
    );
    final projectDir = "${settings.projectDir}/${project.folderName}";
    await _clearPreviousOutputs(session, projectDir);
    await sl<ProcessRunner>().start(
      settings.mipgenExecutable,
      arg,
      workingDirectory: projectDir,
      runInShell: true,
      // ⚠️ Without this, mipgen's own explanation of what went wrong goes into a
      // pipe nobody reads, and every failure reaches the user as the single
      // string "MIP generation failed". It lands in the project directory, so it
      // is listed and downloadable like any other result file.
      outputPath: "$projectDir/$mipgenLogName",
    );

    // ⚠️ From here on mipgen is running, so a failure must not leave the
    // project the way it used to: `active = true` stored (or about to be, by a
    // caller writing the object back) with no poll scheduled, holding a run
    // slot for good. Of the two ways out — schedule the poll anyway, or stop
    // the run — only stopping holds in every case: the poll cannot help when
    // the failure was the database write or the scheduling itself, and a
    // poll of pid 0 would just report the still-running mipgen as failed.
    var mipgenPID = 0;
    try {
      mipgenPID = await _findMipgenPid(session, project);
      project.started = DateTime.now();
      project.active = true;
      project.queuedAt = null;
      // ⚠️ Clear the last run's verdict. None of these were reset when a run
      // started, so re-running a project that had failed left the old `error`
      // in place — and the moment the new run finished successfully the
      // project went straight back to reading "failed", with a message about
      // something that had already been fixed.
      _clearLastVerdict(project);
      project.pid = mipgenPID;
      project.cleanup = deleteExcessFiles;
      await Project.db.updateRow(session, project, columns: _launchColumns);
      session.log(
        "MIP generation started with PID: $mipgenPID for project ID: $projectID",
        level: LogLevel.info,
      );

      await scheduleMipgenProgressCheck(
        session,
        project,
        delay: const Duration(seconds: 15),
      );
    } catch (e, stackTrace) {
      session.log(
        "MIP generation for project ID: $projectID started but could not be "
        "tracked; stopping it.",
        level: LogLevel.error,
        exception: e,
        stackTrace: stackTrace,
      );
      await _abandonLaunch(session, project, mipgenPID, e);
      rethrow;
    }
  }

  /// Stops a run [_launch] started but could not track, and puts [project]
  /// back to idle with [cause] as its error. Best effort throughout: it runs
  /// on the way out of a failure, and must not replace that failure.
  Future<void> _abandonLaunch(
    Session session,
    Project project,
    int knownPid,
    Object cause,
  ) async {
    final processService = sl<ProcessService>();
    try {
      final pid = knownPid > 0
          ? knownPid
          : await processService.getProcessPID(
              session,
              "mipgen",
              mipgenRunMarker("${project.folderName}"),
            );
      if (pid > 0) {
        // Held to this project's run (isMipgenRunOf) before anything is killed.
        await processService.terminateMipgenRun(session, project..pid = pid);
      } else {
        session.log(
          "Could not find the mipgen of project ID: ${project.id} to stop it.",
          level: LogLevel.warning,
        );
      }
    } catch (e) {
      session.log(
        "Could not stop the untracked mipgen of project ID: ${project.id}",
        level: LogLevel.error,
        exception: e,
      );
    }

    project
      ..active = false
      ..pid = 0
      ..error = "MIP generation could not start: ${_short(cause)}";
    try {
      await Project.db.updateRow(
        session,
        project,
        columns: (t) => [t.active, t.pid, t.error],
      );
    } catch (e) {
      session.log(
        "Could not record the failed start of project ID: ${project.id}",
        level: LogLevel.error,
        exception: e,
      );
    }
  }

  /// One readable line out of an exception, for a message a person will read.
  static String _short(Object error) {
    final text = error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }

  /// The last thing mipgen said before it stopped, or an empty string.
  ///
  /// Only the tail is used: mipgen echoes its whole configuration on startup,
  /// which is a screenful of noise, and the useful part is always at the end.
  /// Blank lines and its own progress chatter are dropped so the message is the
  /// error rather than the last `[mipgen] feature #N`.
  Future<String> _lastWordsOf(Settings settings, Project project) async {
    try {
      final log = File(
        "${settings.projectDir}/${project.folderName}/$mipgenLogName",
      );
      if (!await log.exists()) return '';

      final lines = (await log.readAsLines())
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && !l.startsWith('[mipgen] feature #'))
          .toList();
      if (lines.isEmpty) return '';

      final tail = lines.length > 3 ? lines.sublist(lines.length - 3) : lines;
      final joined = tail.join(' — ');
      return joined.length > 400 ? '${joined.substring(0, 400)}…' : joined;
    } catch (_) {
      // A diagnosis is a nicety; failing to read it must not stop the project
      // being marked finished.
      return '';
    }
  }

  /// Why a run that looks finished cannot be trusted, or null when it can.
  ///
  /// ⚠️ **Something has to check this, and nothing did.** A project whose
  /// design was cut short was marked **Complete**: mipgen had written *a*
  /// progress file, and a non-empty progress file was the entire success test.
  /// The only symptom was a confusing message about the UCSC *track* — while
  /// the design itself, the thing the project exists to produce, was
  /// incomplete. A truncated design presented as a finished one is worse than a
  /// failed run, because nobody goes looking.
  ///
  /// ⚠️ **Its output is the only evidence there is.** Nothing here ever sees
  /// mipgen's exit code: it is started detached and polled with
  /// `ps -p <pid>` ([ProcessService.checkIfMipgenProcessIsRunning]), so a run
  /// that was killed and one that returned 0 look identical from outside. That
  /// is why this reads the files rather than a status.
  ///
  /// Two things are checked, and they catch different endings:
  ///
  /// 1. mipgen's own completion marker in the progress file — it stopped early.
  /// 2. the field count of every row of the design — it was cut short mid-write.
  ///
  /// ⚠️ **`bwa copy number analysis finished` is *not* a third check**, though
  /// it looks like the obvious one when bwa is what died. mipgen's `find_copy`
  /// calls `system()` twice and ignores both return codes, then prints that
  /// line unconditionally — so it is written just the same when bwa was killed
  /// and its `.sam` came back empty. It records that mipgen reached the step,
  /// never that the step worked.
  ///
  /// Follows [SnpService.vcfProblem]: null when there is nothing wrong,
  /// otherwise one sentence a person can act on.
  ///
  /// ⚠️ **Written for whoever clicked Generate, not for whoever maintains the
  /// server.** These strings are the whole of what reaches the project tile and
  /// the failure email, and the person reading them is running a MIP design,
  /// not debugging mipgen. So each one says what happened, what it means for
  /// their results, and — via the caller — what to do next; none of them
  /// mentions progress files, markers or field layouts, which name nothing the
  /// reader can act on. The caller logs the same sentence server-side, so the
  /// specific check that fired is still recoverable.
  ///
  /// ⚠️ The project tile prefixes these with `The design failed: `, and the
  /// email shows them on their own. They have to read correctly both ways —
  /// which is why none of them starts by repeating that it failed.
  ///
  /// ⚠️ **And none of them guesses at a cause.** An earlier version ended "on
  /// this server that is most often the machine running out of memory", which
  /// was this box's history dressed up as a general fact: FLUMIP runs on hosts
  /// nobody here has seen, "this server" means nothing to somebody using a web
  /// app, and an administrator gains nothing from a guess. What was actually
  /// interrupted is in `$mipgenLogName`, which the advice points at.
  Future<String?> designProblem(File pickedMips, List<String> progress) async {
    final name = pickedMips.uri.pathSegments.last;

    if (!progressSaysComplete(progress)) {
      return 'MIP generation was interrupted before it finished designing the '
          'MIPs, so the results are incomplete and should not be used.';
    }

    if (!await pickedMips.exists()) {
      return 'MIP generation reported that it had finished, but its results '
          'file ($name) is missing from this project, so there are no MIPs to '
          'use.';
    }

    // Streamed, not read whole: this is the largest file a project produces,
    // and the answer is known at the first short row.
    var row = 0;
    // ⚠️ `allowMalformed`, so a stray byte cannot make *this* the thing that
    // fails a good run. The file is fixed-format ASCII, so it should never
    // matter — and a completeness check that throws on its own input would be a
    // worse bug than the one it exists to catch.
    final lines = pickedMips
        .openRead()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
    await for (final line in lines) {
      if (line.trim().isEmpty) continue;
      row++;
      if (isShortPickedMipsRow(line)) {
        return 'MIP generation was interrupted while writing its results, so '
            'they are incomplete and should not be used: $name breaks off '
            'part-way through row $row, which has ${line.split('\t').length} of '
            'the $pickedMipsFieldCount values a MIP needs.';
      }
    }

    if (row == 0) {
      return 'MIP generation produced no results at all — its results file '
          '($name) is empty.';
    }

    return null;
  }

  /// Schedules a delayed future call that polls the MIP generation progress for
  /// [project]. Used both to start polling and to reschedule the next check.
  Future<void> scheduleMipgenProgressCheck(
    Session session,
    Project project, {
    Duration delay = const Duration(seconds: 10),
  }) async {
    await session.serverpod.futureCalls
        .callWithDelay(delay)
        .checkMipgenProgress
        .run(project);
  }

  /// The name Serverpod stores a scheduled [scheduleMipgenProgressCheck] under
  /// (`FutureCallEntry.name`), from the generated `future_calls.dart`.
  static const progressCheckCallName = 'CheckMipgenProgressRunFutureCall';

  /// Picks the runs back up after a restart. Called once at startup.
  ///
  /// ⚠️ Without this nothing recovered a project left `active` with no poll
  /// chain — a poll that threw before it was made robust, a launch that died
  /// half-way — not even a restart: it held a run slot for good. Every active
  /// project gets a progress check, and a finished or dead mipgen is then
  /// finalised by the normal path. Projects that still have one pending are
  /// skipped: pending checks survive a restart in the database, and a second
  /// chain would mean two polls racing to finish the same run (two emails).
  ///
  /// Then the queue, once, so one left waiting with free slots gets going.
  /// Never throws.
  Future<void> recoverRuns(Session session) async {
    try {
      final active = await Project.db.find(
        session,
        where: (t) => t.active.equals(true),
      );
      if (active.isNotEmpty) {
        final polled = <int>{};
        final pending = await FutureCallEntry.db.find(
          session,
          where: (t) => t.name.equals(progressCheckCallName),
        );
        for (final entry in pending) {
          try {
            final id = (jsonDecode(entry.serializedObject ?? '') as Map)['id'];
            if (id is int) polled.add(id);
          } catch (_) {
            // Not ours to judge; the scheduler reports broken entries itself.
          }
        }
        for (final project in active) {
          if (polled.contains(project.id)) continue;
          session.log(
            "Project ID: ${project.id} is active with nothing polling it; "
            "scheduling a progress check.",
            level: LogLevel.warning,
          );
          await scheduleMipgenProgressCheck(
            session,
            project,
            delay: const Duration(seconds: 5),
          );
        }
      }
    } catch (e, stackTrace) {
      session.log(
        "Could not recover active MIP generation runs",
        level: LogLevel.error,
        exception: e,
        stackTrace: stackTrace,
      );
    }
    await startNextQueued(session);
  }

  /// Marks the MIP generation process as finished for the specified project.
  ///
  /// \param session The current session.
  /// \param projectModel The project model to update.
  Future<void> mipgenIsFinished(Session session, Project projectModel) async {
    ProjectService projectService = sl<ProjectService>();
    SettingsService settingsService = sl<SettingsService>();

    final settings = await settingsService.getSettings(session);
    session.log(
      "Finishing MIP generation for project ID: ${projectModel.id}",
      level: LogLevel.info,
    );
    var project = await projectService.getProject(session, projectModel.id!);
    if (project.id == null) {
      session.log(
        "Project ID does not exist: ${projectModel.id}",
        level: LogLevel.error,
      );
      throw ArgumentException(message: 'This project no longer exists.');
    }

    // Finalize the project. Any failure while cleaning up, reading progress,
    // sizing the output, or generating the UCSC track must not leave the
    // project stuck in the active state, so the terminal bookkeeping (clearing
    // the pid, marking the project inactive, and persisting it) always runs in
    // `finally`.
    try {
      // ⚠️ Inside the `try`, and with its own catch. It sat in front of it, so
      // a project folder that had gone, or a `.sai` that would not delete,
      // threw past the `finally`: the project stayed `active` with nothing
      // polling it, holding a run slot for good. Leftover intermediates cost
      // disk space, not a result, so this is logged rather than reported as
      // a failed design.
      await _deleteByproductsIfAsked(session, project);

      await _recordOutcome(session, settings, project);
    } catch (e, stackTrace) {
      session.log(
        "Error finalizing MIP generation for project ID: ${project.id}: $e",
        level: LogLevel.error,
        stackTrace: stackTrace,
      );
      project.error = "MIP generation failed: $e";
    } finally {
      // ⚠️ Every ending gets a duration, a failed one included. It used to be
      // set only once a progress file had been found, so a run that died
      // early (no progress file) or threw while being finalized was stored
      // with an `error` but no `completedIn`. The app reads `completedIn` as
      // "this run has ended", so that project showed as "Ready to run" again:
      // no failure, no message, as if Generate had never been pressed. The
      // failure email's "Ran for" line wants it too.
      if (project.started != null) {
        project.completedIn = DateTime.now().difference(project.started!);
      }
      project.pid = 0;
      project.active = false;
      // ⚠️ Only what this path sets. `project` was read before the cleanup,
      // the size count and the completeness check, and writing it back whole
      // reverted any change a user made meanwhile — Keep longer, a share
      // link, the notification switch.
      await Project.db.updateRow(
        session,
        project,
        columns: (t) => [
          t.completedIn,
          t.pid,
          t.active,
          t.error,
          t.warning,
          t.size,
        ],
      );
    }

    // A slot is free. Never throws, so it cannot disturb the notification.
    await startNextQueued(session);

    // Notify after the project has been persisted, so the email reflects the
    // final state (size, duration, error). Guarded independently: finalization
    // has already completed at this point and must never be affected by mail.
    try {
      await sl<MailService>().notifyProjectFinished(
        session,
        project,
        failed: project.error.isNotEmpty,
      );
    } catch (e, stackTrace) {
      session.log(
        "Error notifying about MIP generation for project ID: ${project.id}: $e",
        level: LogLevel.error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Deletes [project]'s intermediate files when its run asked for that.
  ///
  /// Never throws: a failure is logged, because leftover intermediates cost
  /// disk space, not a result.
  Future<void> _deleteByproductsIfAsked(
    Session session,
    Project project,
  ) async {
    if (!project.cleanup) return;
    session.log(
      "Deleting byproducts for project ID: ${project.id}",
      level: LogLevel.info,
    );
    try {
      await sl<FileService>().deleteByproducts(session, project.id!);
    } catch (e, stackTrace) {
      session.log(
        "Could not delete the byproducts of project ID: ${project.id}",
        level: LogLevel.warning,
        exception: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Judges how [project]'s run ended from what it left on disk, and records
  /// the verdict on [project] in memory: `error` when it failed, otherwise
  /// `size`, and `warning` when only the UCSC track could not be built.
  Future<void> _recordOutcome(
    Session session,
    Settings settings,
    Project project,
  ) async {
    FileService fileService = sl<FileService>();
    var progress = await fileService.showMipsProgress(session, project.id!);
    if (progress.isEmpty) {
      session.log(
        "MIP generation failed for project ID: ${project.id}",
        level: LogLevel.warning,
      );
      // Say *why*, if mipgen said anything. Its last words are almost always
      // the actual cause — a missing index, an unreadable file, a region that
      // is not in the genome — and they used to be thrown away.
      final reason = await _lastWordsOf(settings, project);
      project.error = reason.isEmpty
          ? "MIP generation failed, and mipgen said nothing about why. "
                "Download $mipgenLogName from this project to see what happened."
          : "MIP generation failed: $reason";
      return;
    }

    project.size = await fileService.getDirSize(
      "${settings.projectDir}/${project.folderName!}",
    );

    // ⚠️ A progress file is not a finished design. Ask [designProblem]
    // before calling this a success — a run cut short leaves one behind
    // just as a completed run does, and until this check existed the
    // difference was invisible until somebody read their results.
    final problem = await designProblem(
      File(pickedMipsPathOf(settings, project)),
      progress,
    );
    if (problem != null) {
      session.log(
        "MIP generation did not complete for project ID: ${project.id}: "
        "$problem",
        level: LogLevel.error,
      );
      // ⚠️ The advice lives here, once, rather than in each message:
      // it is the same whichever check fired, because all four mean the
      // run broke rather than the input being wrong.
      project.error =
          "$problem Generate the MIPs again; if it fails the same way, "
          "download $mipgenLogName from this project and send it to your "
          "administrator.";
      return;
    }

    // ⚠️ Its own try, and that is the whole point. The MIPs are on disk by
    // now — this is decoration on top of a run that succeeded. It used to
    // sit inside the outer catch, so a UCSC track that could not be written
    // set `project.error` and the interface reported "MIP generation
    // failed" for a project whose MIPs had designed perfectly well.
    try {
      await _generateUCSCTrack(session, project);
    } catch (e, stackTrace) {
      session.log(
        "Could not generate the UCSC track for project ID: ${project.id}",
        level: LogLevel.warning,
        exception: e,
        stackTrace: stackTrace,
      );
      project.warning =
          "The MIPs were designed, but the UCSC track could not be built: "
          "${_short(e)}";
    }

    session.log(
      "MIP generation finished for project ID: ${project.id}",
      level: LogLevel.info,
    );
  }

  /// Writes the UCSC track for [project]'s design, in-process.
  ///
  /// Throws if it cannot be written or the design was incomplete; the caller
  /// turns that into a warning, because the MIPs themselves are fine.
  Future<void> _generateUCSCTrack(Session session, Project project) async {
    var settings = await sl<SettingsService>().getSettings(session);
    final pickedMips = pickedMipsPathOf(settings, project);
    session.log(
      "Writing UCSC track for project ID: ${project.id} from $pickedMips",
      level: LogLevel.info,
    );
    // The prefix, not the name: the track's `track name=` lines are read by
    // UCSC, and a name with a space or a line break in it would end or forge
    // one.
    await writeUcscTrack(
      pickedMips,
      "${mipgenPrefixOf(project.name)}_ucsc_track",
    );
  }
}
