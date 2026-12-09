import 'dart:io';

import 'package:flumip_server/service_locator.dart';
import 'package:serverpod/serverpod.dart';

import '../generated/protocol.dart';
import 'auth_service.dart';
import 'process_runner.dart';
import 'project_service.dart' show projectsExpire;

/// One line of `df -P -k`, in bytes.
typedef DfLine = ({
  String filesystem,
  int totalBytes,
  int usedBytes,
  int availableBytes,
  String mountPoint,
});

/// The data line of `df -P -k <path>`, or null when there is none.
///
/// POSIX output (`-P`) never wraps a long device name onto its own line, and
/// `-k` fixes the unit at 1024 bytes on every platform. The mount point is
/// everything after the capacity column, so one with a space in it survives.
DfLine? parseDf(String stdout) {
  final pattern = RegExp(r'^(.+?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+|-)%?\s+(.+)$');
  for (final line in stdout.split('\n').skip(1)) {
    final match = pattern.firstMatch(line.trim());
    if (match == null) continue;
    return (
      filesystem: match.group(1)!,
      totalBytes: int.parse(match.group(2)!) * 1024,
      usedBytes: int.parse(match.group(3)!) * 1024,
      availableBytes: int.parse(match.group(4)!) * 1024,
      mountPoint: match.group(6)!,
    );
  }
  return null;
}

/// Counts and disk space for the overview in the settings tab.
///
/// Cheap on purpose, because the tab opens it every time: row counts, one
/// `SUM` per table, and one `df` per storage directory. Nothing walks a
/// directory tree — the sizes the services already store stand in for that.
class UsageService {
  UsageService({this._runner, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final ProcessRunner? _runner;
  final DateTime Function() _now;

  /// How long `df` may take. A hung network mount would otherwise hold the
  /// request open forever; past this, that directory is reported as unknown.
  static const dfTimeout = Duration(seconds: 5);

  /// Who counts as active.
  static const activeWindow = Duration(days: 30);

  ProcessRunner get _processes => _runner ?? sl<ProcessRunner>();

  Future<UsageStatsDto> collect(Session session, Settings settings) async {
    final now = _now().toUtc();
    const guest = AuthService.guestIssuer;

    final guestUsers = await FlumipUser.db.count(
      session,
      where: (t) => t.issuer.equals(guest),
    );
    final allUsers = await FlumipUser.db.count(session);
    final activeUsers = await FlumipUser.db.count(
      session,
      where: (t) => t.lastLogin > now.subtract(activeWindow),
    );
    final openSessions = await AuthSession.db.count(
      session,
      where: (t) => t.expires > now,
    );

    final projects = await Project.db.count(session);
    final running = await Project.db.count(
      session,
      where: (t) => t.active.equals(true),
    );
    final queued = await Project.db.count(
      session,
      where: (t) => t.queuedAt.notEquals(null),
    );
    final failed = await Project.db.count(
      session,
      where: (t) => t.error.notEquals(''),
    );
    // ⚠️ Nothing expires on an instance that is not public, whatever the
    // column says — the retired demo mode left dates there (see
    // `projectExpires`, which is the rule this follows).
    final expiring = projectsExpire
        ? await Project.db.count(
            session,
            where: (t) =>
                t.expires.notEquals(null) & t.keptIndefinitely.equals(false),
          )
        : 0;

    final snps = await Snp.db.count(session);
    final customSnps = await Snp.db.count(
      session,
      where: (t) => t.custom.equals(true),
    );
    final guestSnps = await Snp.db.count(
      session,
      where: (t) => t.expires.notEquals(null),
    );
    final genomes = await Genome.db.count(session);

    return UsageStatsDto(
      signedInUsers: allUsers - guestUsers,
      guestUsers: guestUsers,
      activeUsers: activeUsers,
      openSessions: openSessions,
      projects: projects,
      runningProjects: running,
      queuedProjects: queued,
      failedProjects: failed,
      expiringProjects: expiring,
      projectBytes: await _sum(session, 'project'),
      snpSets: snps,
      globalSnpSets: snps - customSnps,
      customSnpSets: customSnps,
      guestSnpSets: guestSnps,
      customSnpBytes: await _sum(session, 'snp', where: '"custom" = true'),
      genomes: genomes,
      genomeBytes: await _sum(session, 'genome'),
      disks: await diskUsage({
        'Projects': settings.projectDir,
        'Genomes': settings.genomeDir,
        'Custom SNP sets': settings.customSnpDir,
        'Base directory': settings.baseDir,
      }),
      collectedAt: now,
    );
  }

  /// `SUM("size")` over [table]. The ORM has no aggregates beyond count.
  ///
  /// ⚠️ [table] and [where] are constants from this file, never user input.
  Future<int> _sum(Session session, String table, {String? where}) async {
    final filter = where == null ? '' : ' WHERE $where';
    final result = await session.db.unsafeQuery(
      'SELECT COALESCE(SUM("size"), 0)::bigint FROM "$table"$filter',
    );
    final value = result.first.first;
    return value is int ? value : int.tryParse('$value') ?? 0;
  }

  /// One entry per file system, with the directories on it in the order given.
  ///
  /// A directory that does not exist, or that `df` cannot measure, gets an
  /// entry of its own with [DiskUsageDto.error] set, so the tab can say which
  /// path is wrong instead of leaving it out.
  Future<List<DiskUsageDto>> diskUsage(Map<String, String> directories) async {
    final byMount = <String, DiskUsageDto>{};
    final failures = <DiskUsageDto>[];

    for (final MapEntry(key: name, value: path) in directories.entries) {
      final (line, error) = await _df(path);
      if (line == null) {
        failures.add(
          DiskUsageDto(
            mountPoint: '',
            directories: [name],
            paths: [path],
            totalBytes: 0,
            usedBytes: 0,
            availableBytes: 0,
            error: error,
          ),
        );
        continue;
      }
      final key = '${line.filesystem}\u0000${line.mountPoint}';
      final known = byMount[key];
      if (known != null) {
        known.directories.add(name);
        known.paths.add(path);
        continue;
      }
      byMount[key] = DiskUsageDto(
        mountPoint: line.mountPoint,
        directories: [name],
        paths: [path],
        totalBytes: line.totalBytes,
        usedBytes: line.usedBytes,
        availableBytes: line.availableBytes,
      );
    }
    return [...byMount.values, ...failures];
  }

  Future<(DfLine?, String?)> _df(String path) async {
    if (path.trim().isEmpty) return (null, 'No directory is configured.');
    if (!await Directory(path).exists()) {
      return (null, 'The directory does not exist.');
    }
    try {
      final result = await _processes.run('df', [
        '-P',
        '-k',
        path,
      ], timeout: dfTimeout);
      if (result.exitCode != 0) {
        return (null, firstLineOf('${result.stderr}').ifEmpty('df failed.'));
      }
      final line = parseDf('${result.stdout}');
      if (line == null) {
        return (null, 'df gave an answer that was not understood.');
      }
      return (line, null);
    } on ProcessTimeoutException {
      return (
        null,
        'Measuring took longer than ${dfTimeout.inSeconds} seconds. A network '
            'mount may be hanging.',
      );
    } on ToolUnavailableException {
      return (null, 'The df program is not installed on the server.');
    }
  }
}

extension on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
