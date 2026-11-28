/* AUTOMATICALLY GENERATED CODE DO NOT MODIFY */
/*   To generate run: "serverpod generate"    */

// ignore_for_file: implementation_imports
// ignore_for_file: library_private_types_in_public_api
// ignore_for_file: non_constant_identifier_names
// ignore_for_file: public_member_api_docs
// ignore_for_file: type_literal_in_constant_pattern
// ignore_for_file: use_super_parameters
// ignore_for_file: invalid_use_of_internal_member

// ignore_for_file: no_leading_underscores_for_library_prefixes
import 'package:flumip_client/src/protocol/protocol.dart' as _i2kzrgg5;
import 'package:serverpod_client/serverpod_client.dart' as _isc;
import 'disk_usage_dto.dart' as _itfzuhb7;

/// What the server holds and how full its disks are, for the overview at the
/// top of the settings tab. No table — transport only. Administrators only, via
/// `SettingsEndpoint.getUsageStats`.
///
/// Byte totals come from the `size` columns, not a walk of the disk, so the
/// panel opens instantly. They lag reality by design: a project's size is only
/// written when its run finishes.
abstract class UsageStatsDto
    implements _isc.SerializableModel, _isc.ProtocolSerialization {
  UsageStatsDto._({
    required this.signedInUsers,
    required this.guestUsers,
    required this.activeUsers,
    required this.openSessions,
    required this.projects,
    required this.runningProjects,
    required this.queuedProjects,
    required this.failedProjects,
    required this.expiringProjects,
    required this.projectBytes,
    required this.snpSets,
    required this.globalSnpSets,
    required this.customSnpSets,
    required this.guestSnpSets,
    required this.customSnpBytes,
    required this.genomes,
    required this.genomeBytes,
    required this.disks,
    required this.collectedAt,
  });

  factory UsageStatsDto({
    required int signedInUsers,
    required int guestUsers,
    required int activeUsers,
    required int openSessions,
    required int projects,
    required int runningProjects,
    required int queuedProjects,
    required int failedProjects,
    required int expiringProjects,
    required int projectBytes,
    required int snpSets,
    required int globalSnpSets,
    required int customSnpSets,
    required int guestSnpSets,
    required int customSnpBytes,
    required int genomes,
    required int genomeBytes,
    required List<_itfzuhb7.DiskUsageDto> disks,
    required DateTime collectedAt,
  }) = _UsageStatsDtoImpl;

  factory UsageStatsDto.fromJson(Map<String, dynamic> jsonSerialization) {
    return UsageStatsDto(
      signedInUsers: jsonSerialization['signedInUsers'] as int,
      guestUsers: jsonSerialization['guestUsers'] as int,
      activeUsers: jsonSerialization['activeUsers'] as int,
      openSessions: jsonSerialization['openSessions'] as int,
      projects: jsonSerialization['projects'] as int,
      runningProjects: jsonSerialization['runningProjects'] as int,
      queuedProjects: jsonSerialization['queuedProjects'] as int,
      failedProjects: jsonSerialization['failedProjects'] as int,
      expiringProjects: jsonSerialization['expiringProjects'] as int,
      projectBytes: jsonSerialization['projectBytes'] as int,
      snpSets: jsonSerialization['snpSets'] as int,
      globalSnpSets: jsonSerialization['globalSnpSets'] as int,
      customSnpSets: jsonSerialization['customSnpSets'] as int,
      guestSnpSets: jsonSerialization['guestSnpSets'] as int,
      customSnpBytes: jsonSerialization['customSnpBytes'] as int,
      genomes: jsonSerialization['genomes'] as int,
      genomeBytes: jsonSerialization['genomeBytes'] as int,
      disks: _i2kzrgg5.Protocol().deserialize<List<_itfzuhb7.DiskUsageDto>>(
        jsonSerialization['disks'],
      ),
      collectedAt: _isc.DateTimeJsonExtension.fromJson(
        jsonSerialization['collectedAt'],
      ),
    );
  }

  /// Identities that signed in through the identity provider.
  int signedInUsers;

  /// Visitors to a public instance (`AuthService.guestIssuer`).
  int guestUsers;

  /// Signed-in users and guests seen in the last 30 days.
  int activeUsers;

  /// Browser sessions that have not expired.
  int openSessions;

  int projects;

  /// Runs going right now, and runs waiting for a free slot.
  int runningProjects;

  int queuedProjects;

  int failedProjects;

  /// Projects a public instance will delete automatically.
  int expiringProjects;

  int projectBytes;

  /// Every SNP set, then split by where it came from.
  int snpSets;

  int globalSnpSets;

  int customSnpSets;

  /// Custom sets belonging to guests, which expire.
  int guestSnpSets;

  int customSnpBytes;

  int genomes;

  int genomeBytes;

  /// One entry per file system the storage directories live on.
  List<_itfzuhb7.DiskUsageDto> disks;

  DateTime collectedAt;

  /// Returns a shallow copy of this [UsageStatsDto]
  /// with some or all fields replaced by the given arguments.
  @_isc.useResult
  UsageStatsDto copyWith({
    int? signedInUsers,
    int? guestUsers,
    int? activeUsers,
    int? openSessions,
    int? projects,
    int? runningProjects,
    int? queuedProjects,
    int? failedProjects,
    int? expiringProjects,
    int? projectBytes,
    int? snpSets,
    int? globalSnpSets,
    int? customSnpSets,
    int? guestSnpSets,
    int? customSnpBytes,
    int? genomes,
    int? genomeBytes,
    List<_itfzuhb7.DiskUsageDto>? disks,
    DateTime? collectedAt,
  });
  @override
  Map<String, dynamic> toJson() {
    return {
      '__className__': 'UsageStatsDto',
      'signedInUsers': signedInUsers,
      'guestUsers': guestUsers,
      'activeUsers': activeUsers,
      'openSessions': openSessions,
      'projects': projects,
      'runningProjects': runningProjects,
      'queuedProjects': queuedProjects,
      'failedProjects': failedProjects,
      'expiringProjects': expiringProjects,
      'projectBytes': projectBytes,
      'snpSets': snpSets,
      'globalSnpSets': globalSnpSets,
      'customSnpSets': customSnpSets,
      'guestSnpSets': guestSnpSets,
      'customSnpBytes': customSnpBytes,
      'genomes': genomes,
      'genomeBytes': genomeBytes,
      'disks': disks.toJson(valueToJson: (v) => v.toJson()),
      'collectedAt': collectedAt.toJson(),
    };
  }

  @override
  Map<String, dynamic> toJsonForProtocol() {
    return {
      '__className__': 'UsageStatsDto',
      'signedInUsers': signedInUsers,
      'guestUsers': guestUsers,
      'activeUsers': activeUsers,
      'openSessions': openSessions,
      'projects': projects,
      'runningProjects': runningProjects,
      'queuedProjects': queuedProjects,
      'failedProjects': failedProjects,
      'expiringProjects': expiringProjects,
      'projectBytes': projectBytes,
      'snpSets': snpSets,
      'globalSnpSets': globalSnpSets,
      'customSnpSets': customSnpSets,
      'guestSnpSets': guestSnpSets,
      'customSnpBytes': customSnpBytes,
      'genomes': genomes,
      'genomeBytes': genomeBytes,
      'disks': disks.toJson(valueToJson: (v) => v.toJsonForProtocol()),
      'collectedAt': collectedAt.toJson(),
    };
  }

  @override
  String toString() {
    return _isc.SerializationManager.encode(this);
  }
}

class _UsageStatsDtoImpl extends UsageStatsDto {
  _UsageStatsDtoImpl({
    required int signedInUsers,
    required int guestUsers,
    required int activeUsers,
    required int openSessions,
    required int projects,
    required int runningProjects,
    required int queuedProjects,
    required int failedProjects,
    required int expiringProjects,
    required int projectBytes,
    required int snpSets,
    required int globalSnpSets,
    required int customSnpSets,
    required int guestSnpSets,
    required int customSnpBytes,
    required int genomes,
    required int genomeBytes,
    required List<_itfzuhb7.DiskUsageDto> disks,
    required DateTime collectedAt,
  }) : super._(
         signedInUsers: signedInUsers,
         guestUsers: guestUsers,
         activeUsers: activeUsers,
         openSessions: openSessions,
         projects: projects,
         runningProjects: runningProjects,
         queuedProjects: queuedProjects,
         failedProjects: failedProjects,
         expiringProjects: expiringProjects,
         projectBytes: projectBytes,
         snpSets: snpSets,
         globalSnpSets: globalSnpSets,
         customSnpSets: customSnpSets,
         guestSnpSets: guestSnpSets,
         customSnpBytes: customSnpBytes,
         genomes: genomes,
         genomeBytes: genomeBytes,
         disks: disks,
         collectedAt: collectedAt,
       );

  /// Returns a shallow copy of this [UsageStatsDto]
  /// with some or all fields replaced by the given arguments.
  @_isc.useResult
  @override
  UsageStatsDto copyWith({
    int? signedInUsers,
    int? guestUsers,
    int? activeUsers,
    int? openSessions,
    int? projects,
    int? runningProjects,
    int? queuedProjects,
    int? failedProjects,
    int? expiringProjects,
    int? projectBytes,
    int? snpSets,
    int? globalSnpSets,
    int? customSnpSets,
    int? guestSnpSets,
    int? customSnpBytes,
    int? genomes,
    int? genomeBytes,
    List<_itfzuhb7.DiskUsageDto>? disks,
    DateTime? collectedAt,
  }) {
    return UsageStatsDto(
      signedInUsers: signedInUsers ?? this.signedInUsers,
      guestUsers: guestUsers ?? this.guestUsers,
      activeUsers: activeUsers ?? this.activeUsers,
      openSessions: openSessions ?? this.openSessions,
      projects: projects ?? this.projects,
      runningProjects: runningProjects ?? this.runningProjects,
      queuedProjects: queuedProjects ?? this.queuedProjects,
      failedProjects: failedProjects ?? this.failedProjects,
      expiringProjects: expiringProjects ?? this.expiringProjects,
      projectBytes: projectBytes ?? this.projectBytes,
      snpSets: snpSets ?? this.snpSets,
      globalSnpSets: globalSnpSets ?? this.globalSnpSets,
      customSnpSets: customSnpSets ?? this.customSnpSets,
      guestSnpSets: guestSnpSets ?? this.guestSnpSets,
      customSnpBytes: customSnpBytes ?? this.customSnpBytes,
      genomes: genomes ?? this.genomes,
      genomeBytes: genomeBytes ?? this.genomeBytes,
      disks: disks ?? this.disks.map((e0) => e0.copyWith()).toList(),
      collectedAt: collectedAt ?? this.collectedAt,
    );
  }
}
