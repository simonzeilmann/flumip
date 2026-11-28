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

/// One file system, and which of the storage directories live on it. No table.
///
/// Directories that share a file system share one entry, so a single disk is
/// never shown three times and its free space never counted three times.
abstract class DiskUsageDto
    implements _isc.SerializableModel, _isc.ProtocolSerialization {
  DiskUsageDto._({
    required this.mountPoint,
    required this.directories,
    required this.paths,
    required this.totalBytes,
    required this.usedBytes,
    required this.availableBytes,
    this.error,
  });

  factory DiskUsageDto({
    required String mountPoint,
    required List<String> directories,
    required List<String> paths,
    required int totalBytes,
    required int usedBytes,
    required int availableBytes,
    String? error,
  }) = _DiskUsageDtoImpl;

  factory DiskUsageDto.fromJson(Map<String, dynamic> jsonSerialization) {
    return DiskUsageDto(
      mountPoint: jsonSerialization['mountPoint'] as String,
      directories: _i2kzrgg5.Protocol().deserialize<List<String>>(
        jsonSerialization['directories'],
      ),
      paths: _i2kzrgg5.Protocol().deserialize<List<String>>(
        jsonSerialization['paths'],
      ),
      totalBytes: jsonSerialization['totalBytes'] as int,
      usedBytes: jsonSerialization['usedBytes'] as int,
      availableBytes: jsonSerialization['availableBytes'] as int,
      error: jsonSerialization['error'] as String?,
    );
  }

  /// Where the file system is mounted, e.g. `/` or `/opt/flumip/data`. Empty
  /// when [error] is set.
  String mountPoint;

  /// Names of the storage directories on it, e.g. "Projects", "Genomes".
  List<String> directories;

  /// The configured path of each directory in [directories], in the same order.
  List<String> paths;

  int totalBytes;

  int usedBytes;

  /// What an unprivileged process can still write, which is what the server
  /// is. Less than `totalBytes - usedBytes` on file systems that reserve
  /// blocks for root.
  int availableBytes;

  /// Why nothing could be measured, e.g. the directory does not exist.
  String? error;

  /// Returns a shallow copy of this [DiskUsageDto]
  /// with some or all fields replaced by the given arguments.
  @_isc.useResult
  DiskUsageDto copyWith({
    String? mountPoint,
    List<String>? directories,
    List<String>? paths,
    int? totalBytes,
    int? usedBytes,
    int? availableBytes,
    String? error,
  });
  @override
  Map<String, dynamic> toJson() {
    return {
      '__className__': 'DiskUsageDto',
      'mountPoint': mountPoint,
      'directories': directories.toJson(),
      'paths': paths.toJson(),
      'totalBytes': totalBytes,
      'usedBytes': usedBytes,
      'availableBytes': availableBytes,
      if (error != null) 'error': error,
    };
  }

  @override
  Map<String, dynamic> toJsonForProtocol() {
    return {
      '__className__': 'DiskUsageDto',
      'mountPoint': mountPoint,
      'directories': directories.toJson(),
      'paths': paths.toJson(),
      'totalBytes': totalBytes,
      'usedBytes': usedBytes,
      'availableBytes': availableBytes,
      if (error != null) 'error': error,
    };
  }

  @override
  String toString() {
    return _isc.SerializationManager.encode(this);
  }
}

class _Undefined {}

class _DiskUsageDtoImpl extends DiskUsageDto {
  _DiskUsageDtoImpl({
    required String mountPoint,
    required List<String> directories,
    required List<String> paths,
    required int totalBytes,
    required int usedBytes,
    required int availableBytes,
    String? error,
  }) : super._(
         mountPoint: mountPoint,
         directories: directories,
         paths: paths,
         totalBytes: totalBytes,
         usedBytes: usedBytes,
         availableBytes: availableBytes,
         error: error,
       );

  /// Returns a shallow copy of this [DiskUsageDto]
  /// with some or all fields replaced by the given arguments.
  @_isc.useResult
  @override
  DiskUsageDto copyWith({
    String? mountPoint,
    List<String>? directories,
    List<String>? paths,
    int? totalBytes,
    int? usedBytes,
    int? availableBytes,
    Object? error = _Undefined,
  }) {
    return DiskUsageDto(
      mountPoint: mountPoint ?? this.mountPoint,
      directories: directories ?? this.directories.map((e0) => e0).toList(),
      paths: paths ?? this.paths.map((e0) => e0).toList(),
      totalBytes: totalBytes ?? this.totalBytes,
      usedBytes: usedBytes ?? this.usedBytes,
      availableBytes: availableBytes ?? this.availableBytes,
      error: error is String? ? error : this.error,
    );
  }
}
