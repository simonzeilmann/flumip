import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:flutter/foundation.dart';

import '../error_text.dart';
import 'mipgen_progress.dart';
import 'project_inputs.dart';
import 'project_state.dart';

/// One project's own state: what it is, what it is doing, and everything that
/// changes it.
///
/// Every piece of I/O is a constructor parameter. This was the last widget in
/// the app reaching for `client` from inside a `State`, and the largest untested
/// surface left — the poll, the genome and SNP loading, and the whole run
/// lifecycle. Its *pieces* were already covered; the state driving them was not.
class ProjectTileController extends ChangeNotifier {
  ProjectTileController({
    required this._project,
    required this._expanded,
    required this._loadProject,
    required this._loadOptions,
    required this._loadGenome,
    required this._loadSnp,
    required this._loadProgress,
    required this._addGene,
    required this._removeGene,
    required this._createBedFile,
    required this._generateMips,
    required this._loadGenomeCategories,
    required this._loadGenomesInCategory,
    required this._loadSnpsForGenome,
    required this._setGenome,
    required this._setSnp,
    required this._setEmailNotification,
    this._extendProject,
    this._getShareToken,
    this._resetShareToken,
    this._setKeptIndefinitely,
  });

  final Future<Project> Function(int projectId) _loadProject;
  final Future<ProjectOptions> Function(int optionsId) _loadOptions;
  final Future<Genome> Function(int genomeId) _loadGenome;
  final Future<Snp> Function(int snpId) _loadSnp;
  final Future<List<String>> Function(int projectId) _loadProgress;
  final Future<void> Function(int projectId, String gene) _addGene;
  final Future<void> Function(int projectId, String gene) _removeGene;
  final Future<void> Function(int projectId) _createBedFile;
  final Future<void> Function(int projectId, bool deleteExcessFiles)
  _generateMips;
  final Future<List<String>> Function() _loadGenomeCategories;
  final Future<List<Genome>> Function(String category) _loadGenomesInCategory;
  final Future<List<Snp>> Function(int genomeId) _loadSnpsForGenome;
  final Future<void> Function(int projectId, int genomeId) _setGenome;
  final Future<void> Function(int projectId, int? snpId) _setSnp;
  final Future<void> Function(int projectId, bool enabled)
  _setEmailNotification;

  /// Optional, like the two below, so the many tests that build this
  /// controller for something else need not supply them. Without one the
  /// matching action reports that it is unavailable.
  final Future<Project> Function(int projectId)? _extendProject;
  final Future<String> Function(int projectId)? _getShareToken;
  final Future<String> Function(int projectId)? _resetShareToken;

  /// Administrators only — the server refuses anyone else.
  final Future<Project> Function(int projectId, bool kept)?
  _setKeptIndefinitely;

  Project _project;
  bool _expanded;
  // On by default: the intermediates (`.sai`, `.fq`) are bwa's working files,
  // nothing a user downloads or a track reads, and they are most of a project's
  // size. Keeping them is the exception, for debugging a design.
  bool _deleteExcessFiles = true;
  ProjectOptions _options = ProjectOptions();

  /// The project's genome, or null while it is still being fetched.
  ///
  /// ⚠️ Was a `Genome(name: 'default')` sentinel, which read as a loaded genome
  /// with no id — so the SNP query did `genome.id!` on it and threw during the
  /// frame between opening a tile and its genome arriving. A thrown build is the
  /// red error screen over the whole tab.
  Genome? _genome;

  /// The project's chosen SNP set, or null when it has none, while it is
  /// still being fetched, or when it could not be read — see [snpUnavailable].
  Snp? _snp;

  /// Whether the project names an SNP set this caller could not read: deleted,
  /// or no longer shared with them.
  bool _snpUnavailable = false;

  /// Bumped whenever a chosen SNP set was not taken, so the picker can drop the
  /// choice it is still showing; see [snpChoiceRevision].
  int _snpChoiceRevision = 0;

  /// Cached so the `FutureBuilder` does not fire a fresh query on every rebuild
  /// — and this tile rebuilds every few seconds while a design runs.
  Future<List<Snp>>? _snpsForGenome;

  String? _errorMessage;

  /// Whether [_errorMessage] is a failed reload, which the next good reload
  /// takes away — unlike an action's failure, which stays until dismissed.
  bool _errorIsReload = false;

  /// An action in flight, so a second click cannot send it again.
  bool _creatingBedFile = false;
  bool _generating = false;

  Timer? _timer;
  bool _disposed = false;

  /// Reloads started; see [refresh].
  int _reloads = 0;

  /// The run's progress file, re-read while the design is going.
  MipgenProgress _progress = const MipgenProgress.empty();

  final _messages = StreamController<String>.broadcast();

  Project get project => _project;
  ProjectOptions get options => _options;
  Genome? get genome => _genome;
  Snp? get snp => _snp;

  /// True when the project names an SNP set that could not be read — it was
  /// deleted, or its owner stopped sharing it. [snp] is null then.
  bool get snpUnavailable => _snpUnavailable;

  /// Changes whenever an SNP choice was refused, so the picker can go back to
  /// showing the project's own.
  int get snpChoiceRevision => _snpChoiceRevision;

  String? get errorMessage => _errorMessage;

  /// Whether "Create BED file" is waiting for the server.
  bool get creatingBedFile => _creatingBedFile;

  /// Whether "Generate MIPs" is waiting for the server to accept the run.
  bool get generating => _generating;
  MipgenProgress get progress => _progress;
  bool get expanded => _expanded;
  bool get deleteExcessFiles => _deleteExcessFiles;

  /// One-off reports — the tile turns these into snack bars.
  Stream<String> get messages => _messages.stream;

  /// Whether a tick is actually pending. For tests.
  @visibleForTesting
  bool get polling => _timer?.isActive ?? false;

  /// Takes the list's newer copy of this project.
  ///
  /// The tab refetches the whole list, and this is how a change made elsewhere —
  /// an owner reassignment, say — reaches an open tile.
  void adopt(Project project) {
    _project = project;
    _notify();
  }

  /// Takes a copy the server has just returned for an action here.
  ///
  /// ⚠️ Unlike [adopt], this supersedes every reload in flight: one sent before
  /// "Keep longer" would land after it and put the old expiry back until the
  /// next tick. Their timer goes with them, so the poll is re-armed here.
  void _adoptOwn(Project project) {
    ++_reloads;
    adopt(project);
    _rearm();
  }

  Future<void> toggleExpanded() async {
    _expanded = !_expanded;
    // The genome and SNP are reloaded on open; drop them so a stale one cannot
    // flash under the new heading.
    _genome = null;
    _snp = null;
    _snpUnavailable = false;
    _snpsForGenome = null;
    _notify();

    if (_expanded) {
      await refresh();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  /// Opens the tile if it is not already, for a project that has just been made.
  Future<void> openIfNeeded() => _expanded ? refresh() : Future.value();

  Future<void> refresh() async {
    // ⚠️ Only the newest reload may land. A poll tick sent just before
    // Generate was pressed answers "Failed"; if it arrives after the reload
    // Generate starts, the tile shows the failure again — and hands it to the
    // list, which then stops polling. Later-started wins, because it cannot
    // know less than an earlier one.
    final reload = ++_reloads;
    bool overtaken() => reload != _reloads || _disposed;
    try {
      // ⚠️ Every id below comes from the project just read, not from
      // `_project`, the copy from before it. Reading the old ids kept a cleared
      // SNP set on screen ("SNP set: X" under a run that used none), brought
      // the previous genome back after "Change", and asked for a set that may
      // be gone — and that answer was taken for the *project* being gone.
      final project = await _loadProject(_project.id!);
      final options = await _loadOptions(project.options);
      final genome = await _lookUp(project.genome, _loadGenome);
      final snp = await _lookUp(project.snp, _loadSnp);
      if (overtaken()) return;

      if (project.genome != _genome?.id) _snpsForGenome = null;
      _project = project;
      _options = options;
      // One that could not be read this time is kept only if the project
      // still names that same one — a blip should not blank it — and is
      // otherwise dropped rather than left showing the previous choice.
      _genome = genome ?? (project.genome == _genome?.id ? _genome : null);
      _snp = snp ?? (project.snp == _snp?.id ? _snp : null);
      _snpUnavailable = project.snp != null && _snp == null;
      if (_errorIsReload) {
        // Current again, so the banner saying it was not is no longer true.
        _errorMessage = null;
        _errorIsReload = false;
      }
      _notify();

      // Only while something is actually being written, so a finished project
      // does not re-read its log forever.
      if (ProjectState.of(project).isRunning) await _refreshProgress();
      _rearm();
    } catch (e) {
      if (overtaken()) return;
      // Stop the poll when the answer will not change. Without this, a project
      // that has stopped being ours mid-session — revoked session, ownership
      // reassigned — re-reports the same refusal for as long as the tile stays
      // expanded. A project that has been *deleted* is the same situation: it is
      // not coming back, so stop asking rather than reporting the same failure
      // six times a minute.
      if (isAccessDenied(e) || _isGone(e)) {
        _timer?.cancel();
        _timer = null;
      }
      // A deleted project needs no error at all — the row is on its way out.
      if (_isGone(e)) return;
      _showError(
        'Failed to reload project: ${describeError(e)}',
        isReload: true,
      );
      if (!isAccessDenied(e)) _rearm();
    }
  }

  /// Whether this error means the project no longer exists.
  ///
  /// The poll and the delete race by nature: a tick can be in flight when the
  /// row is removed, and the answer comes back as "not found".
  static bool _isGone(Object error) => error is FlumipFileNotFoundException;

  /// Reads the genome or SNP set [id] names, or null when there is none or it
  /// cannot be read.
  ///
  /// ⚠️ Never throws. The project itself was just read, so a refusal or a
  /// "not found" here is about the genome or the set — an SNP set deleted by an
  /// administrator, or no longer shared — and must not stop the poll or be
  /// taken by [_isGone] for the project having been deleted.
  static Future<T?> _lookUp<T>(int? id, Future<T> Function(int id) load) async {
    if (id == null) return null;
    try {
      return await load(id);
    } catch (_) {
      return null;
    }
  }

  void _showError(String message, {bool isReload = false}) {
    _errorMessage = message;
    _errorIsReload = isReload;
    _notify();
  }

  /// Reads the progress file, best-effort.
  ///
  /// Never surfaces its own failure: the run's state comes from the project row,
  /// and an unreadable progress file is not worth an error banner over a design
  /// that is going fine.
  Future<void> _refreshProgress() async {
    try {
      _progress = MipgenProgress(lines: await _loadProgress(_project.id!));
      _notify();
    } catch (_) {
      // Left as it was; the panel keeps showing the last line it had.
    }
  }

  /// Schedules the next refresh, or stops.
  ///
  /// Faster while a design is running, because that is the only time the project
  /// changes on its own — and it is exactly when somebody is watching it.
  ///
  /// ⚠️ Nothing is scheduled while the tile is shut. This was one
  /// `Timer.periodic(10s)` per tile in the list, so a hundred projects meant a
  /// hundred timers waking up to find the tile collapsed and do nothing.
  void _rearm() {
    _timer?.cancel();
    _timer = null;
    if (_disposed || !_expanded) return;

    final running = ProjectState.of(_project).isRunning;
    _timer = Timer(
      running ? const Duration(seconds: 3) : const Duration(seconds: 15),
      () {
        if (_disposed) return;
        refresh();
      },
    );
  }

  // ------------------------------------------------------------- actions ---

  Future<void> addGene(String gene) =>
      _run(() => _addGene(_project.id!, gene), failure: 'Failed to add gene');

  Future<void> removeGene(String gene) => _run(
    () => _removeGene(_project.id!, gene),
    failure: 'Failed to remove gene',
  );

  /// Builds the BED file.
  ///
  /// ⚠️ Ignored while one is already being built. The server rewrites the
  /// project's genes.txt for every request, so a double click ran two scripts
  /// on one file and could put "None of these genes were found" beside the
  /// success message.
  Future<void> createBedFile() async {
    if (_creatingBedFile) return;
    _creatingBedFile = true;
    _notify();
    try {
      await _createBedFile(_project.id!);
      await refresh();
      _say('BED file created successfully');
    } on BedCreationException catch (e) {
      _say(e.message);
    } on ArgumentException catch (e) {
      // ⚠️ Shown bare, like [generateMips] already does it. These messages are
      // written for the person who pressed the button — "This project has no
      // genes yet. Add at least one first." — so prefixing them with "Failed to
      // create BED file:" reports the failure twice and buries the instruction
      // behind a restatement of the button they just pressed.
      _say(e.message);
    } on FlumipFileNotFoundException catch (e) {
      _say(e.message);
    } catch (e) {
      _say('Failed to create BED file: ${describeError(e)}');
    } finally {
      _creatingBedFile = false;
      _notify();
    }
  }

  /// Starts the design.
  ///
  /// ⚠️ Ignored while a start is in flight, and the button stays disabled
  /// until the reload shows the run: a second click used to send a second
  /// request, whose "already running" refusal then sat beside the success.
  Future<void> generateMips() async {
    if (_generating) return;
    _generating = true;
    _notify();
    try {
      await _generateMips(_project.id!, _deleteExcessFiles);
      // ⚠️ Awaited only after the message. The refresh is what starts the
      // poll, and the message should appear the moment the run is accepted
      // rather than a round trip later.
      final reloaded = refresh();
      _say('MIPs generation started successfully');
      await reloaded;
    } on FlumipFileNotFoundException catch (e) {
      _say(e.message);
    } on ArgumentException catch (e) {
      _say(e.message);
    } catch (e) {
      _say('Failed to generate MIPs: ${describeError(e)}');
    } finally {
      _generating = false;
      _notify();
    }
  }

  /// Pushes the project's automatic deletion back as far as the server allows.
  Future<void> keepLonger() async {
    final extend = _extendProject;
    if (extend == null) return;
    try {
      _adoptOwn(await extend(_project.id!));
      _say('This project will be kept longer.');
    } catch (e) {
      _say('Could not keep the project longer: ${describeError(e)}');
    }
  }

  /// Exempts the project from automatic deletion, or puts it back under it.
  Future<void> setKeptIndefinitely(bool kept) async {
    final set = _setKeptIndefinitely;
    if (set == null) return;
    try {
      _adoptOwn(await set(_project.id!, kept));
      _say(
        kept
            ? 'This project is now kept indefinitely.'
            : 'This project will be deleted automatically again, starting '
                  'from today.',
      );
    } catch (e) {
      _say(
        'Could not change how long the project is kept: ${describeError(e)}',
      );
    }
  }

  /// The project's share link, or null — with a message — when it could not
  /// be fetched.
  Future<String?> shareLink(String siteUrl) =>
      _linkFrom(_getShareToken, siteUrl, failure: 'Could not get the link');

  /// Withdraws the share link and returns its replacement, or null.
  Future<String?> resetShareLink(String siteUrl) =>
      _linkFrom(_resetShareToken, siteUrl, failure: 'Could not reset the link');

  Future<String?> _linkFrom(
    Future<String> Function(int projectId)? fetch,
    String siteUrl, {
    required String failure,
  }) async {
    if (fetch == null) return null;
    try {
      return shareLinkFor(siteUrl, await fetch(_project.id!));
    } catch (e) {
      _say('$failure: ${describeError(e)}');
      return null;
    }
  }

  void setDeleteExcessFiles(bool value) {
    _deleteExcessFiles = value;
    _notify();
  }

  Future<void> setEmailNotification(bool enabled) async {
    try {
      await _setEmailNotification(_project.id!, enabled);
      await refresh();
    } catch (e) {
      _showError('Failed to change email notification: ${describeError(e)}');
    }
  }

  /// The categories the genome picker offers.
  Future<List<String>> genomeCategories() async {
    final categories = await _loadGenomeCategories();
    // Sorted on our own copy: the list belongs to the caller.
    return [...categories]..sort();
  }

  Future<List<Genome>> genomesInCategory(String category) =>
      _loadGenomesInCategory(category);

  /// Applies a genome chosen in the picker.
  Future<void> chooseGenome(Genome picked) async {
    _genome = picked;
    // The SNP list belongs to the old genome; drop it so the picker refetches.
    _snpsForGenome = null;
    _notify();

    try {
      await _setGenome(_project.id!, picked.id!);
    } catch (e) {
      _showError('Failed to set genome: ${describeError(e)}');
      return;
    }
    await refresh();
  }

  void reportGenomeLoadFailure(Object error) {
    _showError('Could not load genomes: ${describeError(error)}');
  }

  /// Sets the project's SNP set, or clears it when [snpId] is null.
  Future<void> setSnp(int? snpId) async {
    try {
      await _setSnp(_project.id!, snpId);
      await refresh();
    } catch (e) {
      // The picker still shows the refused choice; this makes it let go.
      _snpChoiceRevision++;
      _notify();
      _say('Could not set the SNP set: ${describeError(e)}');
    }
  }

  /// The SNP sets to offer, or null when they cannot be asked for yet.
  ///
  /// ⚠️ Only once the genome has actually loaded, and only while the project can
  /// still be edited — a finished project's SNP set is a fact about the run, not
  /// a choice, so listing the alternatives would be a query for nothing.
  Future<List<Snp>>? get snpChoices {
    final genomeId = _genome?.id;
    if (genomeId == null) return null;
    if (!ProjectInputsColumn.isEditable(_project)) return null;
    return _snpsForGenome ??= _loadSnpsForGenome(genomeId);
  }

  Future<void> _run(
    Future<void> Function() action, {
    required String failure,
  }) async {
    try {
      await action();
      await refresh();
    } catch (e) {
      _say('$failure: ${describeError(e)}');
    }
  }

  void dismissError() {
    _errorMessage = null;
    _errorIsReload = false;
    _notify();
  }

  void _say(String message) {
    if (_disposed) return;
    _messages.add(message);
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _messages.close();
    super.dispose();
  }
}

/// The share link for [token]: `<site>/#/p/<token>`.
///
/// ⚠️ In the **fragment**, not the path or the query. A browser never sends the
/// fragment to the server, so the token stays out of every access log and proxy
/// between here and there; the app reads it from `Uri.base` itself. See
/// `share_link.dart`.
String shareLinkFor(String siteUrl, String token) => '$siteUrl/#/p/$token';
