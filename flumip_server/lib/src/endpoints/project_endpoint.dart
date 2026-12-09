import 'package:serverpod/server.dart';

import '../services/auth_service.dart';
import '../services/authorization_service.dart';
import '../services/project_service.dart';
import '../services/settings_service.dart';
import '../generated/protocol.dart';
import 'endpoint_logging.dart';
import 'flumip_endpoint.dart';

/// Endpoint for handling project-related operations.
class ProjectEndpoint extends FlumipEndpoint {
  ProjectService get projectService => ProjectService();

  /// Creates a new project.
  ///
  /// \param session The current session.
  /// \param name The name of the project.
  /// \param options The options for the project.
  /// \param description An optional description of the project.
  /// \returns The created [Project] object.
  Future<Project> createProject(
    Session session,
    String name,
    ProjectOptions options, [
    String? description,
  ]) => logFailures(
    session,
    start: "Creating project with name: $name",
    failure: "Error creating project with name: $name",
    () => projectService.createProject(session, name, options, description),
  );

  /// Creates a project with its genome, SNP set and genes already chosen.
  ///
  /// What the create-project form calls: one request that makes the whole
  /// project or nothing. Like [createProject] it needs no project access check —
  /// there is no project yet — and the SNP set is checked against the caller in
  /// the service.
  ///
  /// \param session The current session.
  /// \param draft What the form collected.
  /// \returns The created [Project] object.
  Future<Project> createConfiguredProject(
    Session session,
    ProjectDraftDto draft,
  ) => logFailures(
    session,
    start: "Creating configured project with name: ${draft.name}",
    failure: "Error creating configured project with name: ${draft.name}",
    () => projectService.createConfiguredProject(session, draft),
  );

  /// Deletes a project by ID.
  ///
  /// \param session The current session.
  /// \param id The ID of the project to delete.
  Future<void> deleteProject(Session session, int id) => logFailures(
    session,
    start: "Deleting project with ID: $id",
    failure: "Error deleting project with ID: $id",
    () async {
      await requireProject(session, id);
      return projectService.deleteProject(session, id);
    },
  );

  /// Pushes the project's automatic deletion back, up to the server's maximum.
  ///
  /// Returns the project with its new [Project.expires]; unchanged when it is
  /// already as late as it can go.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  Future<Project> extendProject(Session session, int id) => logFailures(
    session,
    start: "Extending project with ID: $id",
    failure: "Error extending project with ID: $id",
    () async {
      await requireProject(session, id);
      return projectService.extendProject(session, id);
    },
  );

  /// Exempts a project from automatic deletion, or puts it back under it with a
  /// fresh retention window.
  ///
  /// **Administrators only**, guarded like [setProjectOwner] by
  /// [AuthorizationService.requireAdmin] rather than `requireProject`: an owner
  /// may keep their project longer, up to the server's limit, but lifting the
  /// limit altogether is the operator's decision.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param kept Whether the project is kept indefinitely.
  Future<Project> setKeptIndefinitely(Session session, int id, bool kept) =>
      logFailures(
        session,
        failure: "Error setting keep-indefinitely on project with ID: $id",
        () async {
          await authz.requireAdmin(session);
          return projectService.setKeptIndefinitely(session, id, kept);
        },
      );

  /// The token for this project's share link, minted on first request.
  ///
  /// The app builds the link as `<site>/#/p/<token>`. Anyone who opens it gets
  /// the project in their own list, with the same access as its owner.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  Future<String> getShareToken(Session session, int id) => logFailures(
    session,
    failure: "Error getting the share link of project with ID: $id",
    () async {
      await requireProject(session, id);
      return projectService.ensureShareToken(session, id);
    },
  );

  /// Withdraws the project's share link and returns the new token.
  ///
  /// The old link stops working, and everybody who opened it loses access.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  Future<String> resetShareToken(Session session, int id) => logFailures(
    session,
    failure: "Error resetting the share link of project with ID: $id",
    () async {
      await requireProject(session, id);
      return projectService.resetShareToken(session, id);
    },
  );

  /// Opens a project from its share link and adds it to the caller's list.
  ///
  /// ⚠️ Deliberately **not** guarded by `requireProject`: holding the token is
  /// the permission, exactly as it is for `/ucsc_track/<token>`. It is still
  /// behind the endpoint's login gate, so on a public instance only somebody
  /// who accepted the entry notice gets this far.
  ///
  /// \param session The current session.
  /// \param token The token from the link.
  Future<Project> redeemShareToken(Session session, String token) =>
      logFailures(
        session,
        failure: "Error opening a project from its share link",
        isRefusal: (e) => e is FlumipFileNotFoundException,
        () async {
          final who = await authz.principal(session);
          return await projectService.redeemShareToken(
            session,
            token.trim(),
            authz.isEnforcing ? who.userId : null,
          );
        },
      );

  /// Retrieves all projects.
  ///
  /// \param session The current session.
  /// \returns A list of [Project] objects.
  Future<List<Project>> getProjects(Session session) => logFailures(
    session,
    start: "Retrieving all projects",
    failure: "Error retrieving all projects",
    // Filtered, not all of them. Foreign projects are dropped here rather than
    // refused on open, so a user simply never sees work that is not theirs and
    // ProjectAccessDeniedException stays a thing only a hand-built request can hit.
    () => authz.visibleProjects(session),
  );

  /// Retrieves a project by ID.
  ///
  /// \param session The current session.
  /// \param id The ID of the project to retrieve.
  /// \returns The retrieved [Project] object.
  Future<Project> getProject(Session session, int id) => logFailures(
    session,
    start: "Retrieving project with ID: $id",
    failure: "Error retrieving project with ID: $id",
    () async {
      await requireProject(session, id);
      return projectService.getProject(session, id);
    },
  );

  /// Adds a gene to a project.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param gene The gene to add.
  Future<void> addGeneToProject(Session session, int id, String gene) =>
      logFailures(
        session,
        start: "Adding gene to project with ID: $id",
        failure: "Error adding gene to project with ID: $id",
        () async {
          await requireProject(session, id);
          return projectService.addGeneToProject(session, id, gene);
        },
      );

  /// Removes a gene from a project.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param gene The gene to remove.
  Future<void> removeGeneFromProject(Session session, int id, String gene) =>
      logFailures(
        session,
        start: "Removing gene from project with ID: $id",
        failure: "Error removing gene from project with ID: $id",
        () async {
          await requireProject(session, id);
          return projectService.removeGeneFromProject(session, id, gene);
        },
      );

  /// Adds multiple genes to a project.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param genes The list of genes to add.
  Future<void> addGenesToProject(Session session, int id, List<String> genes) =>
      logFailures(
        session,
        start: "Adding genes to project with ID: $id",
        failure: "Error adding genes to project with ID: $id",
        () async {
          await requireProject(session, id);
          return projectService.addGenesToProject(session, id, genes);
        },
      );

  /// Sets the genome for a project by its ID.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param genomeId The ID of the genome to set.
  Future<void> setGeneById(Session session, int id, int genomeId) =>
      logFailures(
        session,
        start: "Setting gene to project with ID: $id",
        failure: "Error setting gene to project with ID: $id",
        () async {
          await requireProject(session, id);
          return projectService.setGenomeById(session, id, genomeId);
        },
      );

  /// Turns the finish notification on or off for a project.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param enabled Whether to email the project's owner when generation ends.
  Future<void> setEmailNotification(Session session, int id, bool enabled) =>
      logFailures(
        session,
        start:
            "Setting email notification to $enabled for project with ID: $id",
        failure: "Error setting email notification for project with ID: $id",
        () async {
          await requireProject(session, id);
          return projectService.setEmailNotification(session, id, enabled);
        },
      );

  /// Hands a project to a different owner, or to nobody.
  ///
  /// **Administrators only** — and note this is guarded by [AuthorizationService.requireAdmin]
  /// rather than `requireProject`. The two are not interchangeable: an owner
  /// passes `requireProject` for their own project, and being allowed to *use*
  /// something is not being allowed to give it away.
  ///
  /// A null [ownerId] releases the project to unowned, i.e. shared.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param ownerId The `flumip_user` id of the new owner, or null for unowned.
  Future<void> setProjectOwner(Session session, int id, int? ownerId) =>
      logFailures(
        session,
        start: "Setting owner of project $id to ${ownerId ?? 'nobody'}",
        failure: "Error setting owner of project with ID: $id",
        () async {
          await authz.requireAdmin(session);
          return projectService.setOwner(session, id, ownerId);
        },
      );

  /// Every user a project can be handed to.
  ///
  /// **Administrators only.** This is the only endpoint that exposes the user
  /// list, so the gate is the whole of its security: an ordinary user has no
  /// business enumerating everyone with an account.
  ///
  /// \param session The current session.
  Future<List<FlumipUserDto>> assignableOwners(Session session) => logFailures(
    session,
    failure: "Error listing assignable owners",
    () async {
      await authz.requireAdmin(session);
      final users = await projectService.assignableOwners(session);
      return users
          .map(
            (u) => FlumipUserDto(
              id: u.id!,
              email: u.email,
              displayName: u.displayName,
              isGuest: u.issuer == AuthService.guestIssuer,
            ),
          )
          .toList();
    },
  );

  /// Moves a project into a department, or out of every department with null.
  ///
  /// ⚠️ **Not admin-gated, unlike [setProjectOwner]** — the owner of a project
  /// decides which of *their own* groups it belongs to, and the service refuses
  /// a department the caller is not in. Requiring an admin would put a lab
  /// administrator in the loop for something the person who made the project
  /// already knows the answer to.
  ///
  /// \param session The current session.
  /// \param id The project.
  /// \param department The group name, or null to remove it.
  Future<void> setProjectDepartment(
    Session session,
    int id,
    String? department,
  ) => logFailures(
    session,
    start: "Setting department of project $id to ${department ?? 'none'}",
    failure: "Error setting department of project with ID: $id",
    isRefusal: (e) =>
        e is ArgumentException || e is ProjectAccessDeniedException,
    () async {
      await requireProject(session, id);
      return await projectService.setDepartment(session, id, department);
    },
  );

  /// The departments the caller may put a project into.
  ///
  /// Their own groups, as the identity provider reported them at sign-in.
  /// **Empty when no department claim is configured**, which is the default —
  /// the app hides the control entirely in that case rather than offering a
  /// picker with nothing in it.
  ///
  /// An administrator additionally gets every department already in use, so
  /// that they can tidy up after a group is renamed without being a member of
  /// it.
  ///
  /// Leaks nothing an ordinary caller did not already tell us: these are the
  /// groups the provider put in their own token.
  ///
  /// \param session The current session.
  Future<List<String>> assignableDepartments(Session session) => logFailures(
    session,
    failure: "Error listing assignable departments",
    () => projectService.assignableDepartments(session),
  );

  /// Whether an administrator has switched mail on for this install.
  ///
  /// The per-project notification switch is meaningless without it, so the app
  /// asks once and hides the control when this is false. **Advisory only** — the
  /// server decides what is actually sent, on the send path. Deliberately not
  /// part of [SettingsEndpoint]: every method there is admin-gated, and an
  /// ordinary user has to be able to read this to render their own switch.
  ///
  /// \param session The current session.
  ///
  /// False for a guest on a public instance, who has no address to send to.
  Future<bool> notificationsAvailable(Session session) async {
    final settings = await SettingsService().getSettings(session);
    if (!settings.mailActive) return false;
    return !(await authz.principal(session)).isGuest;
  }

  /// Sets the SNP for a project, or clears it.
  ///
  /// \param session The current session.
  /// \param id The ID of the project.
  /// \param snpId The ID of the SNP to set, or null for no SNP masking. Clearing
  ///   became necessary once an SNP set could be deleted or fail to import, which
  ///   can leave a project pointing at one it can no longer use.
  Future<void> setSnpById(Session session, int id, int? snpId) => logFailures(
    session,
    start: "Setting snp to project with ID: $id",
    failure: "Error setting snp to project with ID: $id",
    () async {
      await requireProject(session, id);
      return projectService.setSnpById(session, id, snpId);
    },
  );
}
