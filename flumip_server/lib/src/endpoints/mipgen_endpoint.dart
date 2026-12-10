import 'package:flumip_server/src/generated/exceptions/GenomeExceptions/bed_creation_exception.dart';
import 'package:flumip_server/src/generated/exceptions/argument_exception.dart';
import 'package:flumip_server/src/generated/exceptions/flumip_file_not_found_exception.dart';
import 'package:flumip_server/src/services/mipgen_service.dart';
import 'package:flumip_server/src/endpoints/endpoint_logging.dart';
import 'package:flumip_server/src/endpoints/flumip_endpoint.dart';
import 'package:serverpod/serverpod.dart';

/// Endpoint for handling MIP generation-related operations.
class MipgenEndpoint extends FlumipEndpoint {
  final mipgenService = MipgenService();

  /// Creates a BED file for the specified project.
  ///
  /// \param session The current session.
  /// \param projectID The ID of the project.
  Future<void> createBedFile(Session session, int projectID) => logFailures(
    session,
    start: "Creating BED file for project ID: $projectID",
    failure: "Unexpected error creating BED file for project ID: $projectID",
    isRefusal: (e) => e is BedCreationException || e is ArgumentException,
    () async {
      await requireProject(session, projectID);
      return await mipgenService.createBedFile(session, projectID);
    },
  );

  /// Generates MIPs for the specified project.
  ///
  /// \param session The current session.
  /// \param projectID The ID of the project.
  /// \param deleteExcessFiles Whether to delete intermediate files after generating MIPs.
  Future<void> generateMips(
    Session session,
    int projectID,
    bool deleteExcessFiles,
  ) => logFailures(
    session,
    start: "Generating MIPs for project ID: $projectID",
    failure: "Error generating MIPs for project ID: $projectID",
    // ⚠️ `FlumipFileNotFoundException`, the one the service throws for a
    // missing BED file or genome. This used to name Serverpod's own
    // `FileNotFoundException`, which nothing here throws, so those two
    // refusals were logged as server errors.
    isRefusal: (e) =>
        e is ArgumentException || e is FlumipFileNotFoundException,
    () async {
      await requireProject(session, projectID);
      return await mipgenService.generateMips(
        session,
        projectID,
        deleteExcessFiles,
      );
    },
  );
}
