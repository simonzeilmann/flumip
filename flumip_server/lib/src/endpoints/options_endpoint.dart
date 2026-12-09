import 'package:serverpod/protocol.dart';
import 'package:serverpod/server.dart';

import '../generated/project_options.dart';
import '../services/authorization_service.dart';
import '../services/options_service.dart';
import 'endpoint_logging.dart';
import 'flumip_endpoint.dart';

/// Endpoint for handling project options-related operations.
class OptionsEndpoint extends FlumipEndpoint {
  OptionsService get optionsService => OptionsService();

  /// Creates project options.
  ///
  /// \param session The current session.
  /// \returns The created [ProjectOptions] object.
  Future<ProjectOptions> createProjectOptions(Session session) async {
    session.log("Creating project options", level: LogLevel.info);
    try {
      return await optionsService.createProjectOptions(session);
    } catch (e) {
      session.log("Error creating project options - $e", level: LogLevel.error);
      rethrow;
    }
  }

  /// Inserts project options.
  ///
  /// \param session The current session.
  /// \param options The [ProjectOptions] object to insert.
  /// \returns The inserted [ProjectOptions] object.
  Future<ProjectOptions> insertProjectOptions(
    Session session,
    ProjectOptions options,
  ) async {
    session.log("Inserting project options", level: LogLevel.info);
    try {
      return await optionsService.insertProjectOptions(session, options);
    } catch (e) {
      session.log(
        "Error inserting project options - $e",
        level: LogLevel.error,
      );
      rethrow;
    }
  }

  /// Retrieves project options by ID.
  ///
  /// \param session The current session.
  /// \param id The ID of the project options to retrieve.
  /// \returns The retrieved [ProjectOptions] object.
  Future<ProjectOptions> getProjectOptions(Session session, int id) =>
      logFailures(
        session,
        start: "Retrieving project options for ID: $id",
        failure: "Error retrieving project options for ID: $id",
        () async {
          await authz.requireOptionsAccessForAll(session, id);
          return await optionsService.getProjectOptions(session, id);
        },
      );

  /// Updates project options.
  ///
  /// Writes the row named by [id] — never the one `options.id` names — and
  /// only after checking the caller may touch every project using it.
  ///
  /// \param session The current session.
  /// \param id The ID of the project options to update.
  /// \param options The [ProjectOptions] object to update.
  Future<void> updateProjectOptions(
    Session session,
    int id,
    ProjectOptions options,
  ) => logFailures(
    session,
    start: "Updating project options for ID: $id",
    failure: "Error updating project options for ID: $id",
    () async {
      await authz.requireOptionsAccessForAll(session, id);
      return await optionsService.updateProjectOptions(session, id, options);
    },
  );

  /// Deletes project options by ID.
  ///
  /// \param session The current session.
  /// \param id The ID of the project options to delete.
  Future<void> deleteProjectOptions(Session session, int id) => logFailures(
    session,
    start: "Deleting project options for ID: $id",
    failure: "Error deleting project options for ID: $id",
    () async {
      await authz.requireOptionsAccessForAll(session, id);
      return await optionsService.deleteProjectOptions(session, id);
    },
  );
}
