import 'dart:io';

import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/auth/auth_runtime.dart';
import 'package:flumip_server/src/future_calls/project_cleanup_future_call.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/project_service.dart';
import 'package:flumip_server/src/services/settings_service.dart';
import 'package:serverpod/serverpod.dart';
import 'package:test/test.dart';

import '../integration/test_tools/serverpod_test_tools.dart';
import '../support/fake_process_runner.dart';
import '../support/seed.dart';
import '../support/temp_dir.dart';

/// What [ProjectCleanupFutureCall] does when the scheduled time arrives.
///
/// Projects expire only on a public instance, and there only the ones with a
/// [Project.expires] — a guest's. Which projects get a date, and what owners and
/// "Keep longer" do to it, is in `public_instance_test.dart`; this is the call
/// itself, with the date set by hand.
void main() {
  withServerpod('ProjectCleanup', (sessionBuilder, endpoints) {
    final fake = FakeProcessRunner();
    setup(
      processRunner: fake,
      authRuntime: AuthRuntime(environment: const {}),
    );
    setUp(fake.reset);

    final session = sessionBuilder.build();
    final projectService = sl<ProjectService>();
    final cleanup = ProjectCleanupFutureCall();

    late Directory base;

    setUp(() async {
      base = createTempDir('projectcleanup');
      await session.caches.localPrio.clear();
      await overrideSettingsDirs(session, projectDir: base.path);
      await _setPublicMode(session, true);
    });

    Future<Project> makeProject(String name) async {
      final options = await seedOptions(session);
      return projectService.createProject(session, name, options);
    }

    /// A project with a date, as a guest's is given one: the end of the day
    /// the window ends in.
    Future<Project> makeExpiringProject(String name) async {
      final project = await makeProject(name);
      final settings = await SettingsService().getSettings(session);
      project.expires = endOfDay(
        project.created.add(projectRetention(settings)),
      );
      return Project.db.updateRow(session, project);
    }

    /// A project whose retention window has already elapsed — which is the only
    /// state the cleanup call is ever scheduled to run in. Backdating beats
    /// waiting a week.
    ///
    /// ⚠️ `expires` is backdated with `created`, because the cleanup obeys it:
    /// moving `created` alone leaves a project that is old but not yet due —
    /// which is exactly what "Keep longer" makes.
    Future<Project> makeExpiredProject(String name) async {
      final project = await makeProject(name);
      project.created = DateTime.now().toUtc().subtract(
        const Duration(days: 400),
      );
      project.expires = project.created.add(const Duration(days: 7));
      return Project.db.updateRow(session, project);
    }

    test('deletes an expired project on a public instance', () async {
      final project = await makeExpiredProject('expired');

      await cleanup.run(session, project);

      expect(await projectService.getProjects(session), isEmpty);
    }, tags: ['unit']);

    test('takes the project files with it', () async {
      final project = await makeExpiredProject('expired');
      final folder = Directory('${base.path}/${project.folderName}');
      await File('${folder.path}/result.txt').writeAsString('mips');

      await cleanup.run(session, project);

      expect(await folder.exists(), isFalse);
    }, tags: ['unit']);

    test('keeps a project without a date', () async {
      // A signed-in user's, on a public instance.
      final project = await makeProject('no-date');
      expect(project.expires, isNull);
      project.created = DateTime.now().toUtc().subtract(
        const Duration(days: 400),
      );
      await Project.db.updateRow(session, project);

      await cleanup.run(session, project);

      final remaining = await projectService.getProjects(session);
      expect(remaining.map((p) => p.name), ['no-date']);
    }, tags: ['unit']);

    test('deletes nothing once public mode is off', () async {
      // ⚠️ Read when the call *fires*, not when it was scheduled — which is what
      // makes switching public mode off stop the deletions, including for
      // projects created while it was on. It is also what makes the dates the
      // retired demo mode stamped on every project harmless.
      final project = await makeExpiredProject('keep-me');
      await _setPublicMode(session, false);

      await cleanup.run(session, project);

      final remaining = await projectService.getProjects(session);
      expect(remaining.map((p) => p.name), ['keep-me']);
    }, tags: ['unit']);

    test('a project made where nothing expires gets no date', () async {
      // Demo mode used to stamp one on every project, and schedule a call for
      // every project whether or not it would ever be due.
      await _setPublicMode(session, false);
      final project = await makeProject('internal');

      expect(project.expires, isNull);
      final queued = await session.db.unsafeQuery(
        'SELECT 1 FROM serverpod_future_call WHERE identifier = @id',
        parameters: QueryParameters.named({'id': project.folderName}),
      );
      expect(queued, isEmpty);
    }, tags: ['unit']);

    test('a project with a date gets a call', () async {
      // The other half of the test above, without which it would pass on a
      // test server that never queues anything.
      final project = await makeExpiringProject('guest-like');
      await projectService.setKeptIndefinitely(session, project.id!, false);

      final queued = await session.db.unsafeQuery(
        'SELECT 1 FROM serverpod_future_call WHERE identifier = @id',
        parameters: QueryParameters.named({'id': project.folderName}),
      );
      expect(queued, hasLength(1));
    }, tags: ['unit']);

    test('a project already deleted is not an error', () async {
      // Deleting a project cancels its cleanup, but the two can race: a call
      // already picked up for execution still runs.
      final project = await makeExpiredProject('gone-already');
      await projectService.deleteProject(session, project.id!);

      await expectLater(cleanup.run(session, project), completes);
    }, tags: ['unit']);

    test('spares a project younger than the configured window', () async {
      // ⚠️ The retention is re-read when the call fires. Without that, an admin
      // who noticed the window was too short could not rescue anything — every
      // existing project already had its deadline baked in at creation.
      final project = await makeProject('too-young');
      project.expires = DateTime.now().toUtc().subtract(
        const Duration(days: 1),
      );
      await Project.db.updateRow(session, project);
      await _setPublicMode(session, true, retentionHours: 24 * 30);

      await cleanup.run(session, project);

      final remaining = await projectService.getProjects(session);
      expect(remaining.map((p) => p.name), ['too-young']);
    }, tags: ['unit']);

    test('deletes once the project is older than the window', () async {
      await _setPublicMode(session, true, retentionHours: 1);
      final project = await makeProject('old-enough');
      // Backdated by two days, not just past the hour: a project goes when the
      // day its window ends in is over, so three hours ago could still be today.
      project.created = DateTime.now().toUtc().subtract(
        const Duration(days: 2),
      );
      project.expires = endOfDay(project.created.add(const Duration(hours: 1)));
      await Project.db.updateRow(session, project);

      await cleanup.run(session, project);

      expect(await projectService.getProjects(session), isEmpty);
    }, tags: ['unit']);

    test('a project is kept until its last day is over', () async {
      // Deleted at midnight, not at the minute it was created: one date, kept
      // all day.
      await _setPublicMode(session, true, retentionHours: 1);
      final project = await makeExpiringProject('today');

      await cleanup.run(session, project);

      final remaining = await projectService.getProjects(session);
      expect(remaining.map((p) => p.name), ['today']);
      final local = remaining.single.expires!.toLocal();
      expect([local.hour, local.minute, local.second], [0, 0, 0]);
    }, tags: ['unit']);

    test('the end of a day that is already midnight is itself', () {
      // Otherwise every pass over a stored deadline would push it a day on.
      final midnight = DateTime(2026, 11, 4);
      expect(endOfDay(midnight), midnight.toUtc());
      expect(
        endOfDay(DateTime(2026, 11, 4, 0, 0, 1)),
        DateTime(2026, 11, 5).toUtc(),
      );
    });

    test('a nonsense window is clamped rather than obeyed', () async {
      // Zero would delete a project the instant it was created — including the
      // one whose creation scheduled the call.
      final settings = await SettingsService().getSettings(session);
      settings.projectRetentionHours = 0;
      expect(projectRetention(settings), const Duration(hours: 1));

      settings.projectRetentionHours = -5;
      expect(projectRetention(settings), const Duration(hours: 1));

      settings.projectRetentionHours = 99999999;
      expect(projectRetention(settings), const Duration(hours: 24 * 365));
    }, tags: ['unit']);

    test('the default window is two days', () async {
      final settings = await SettingsService().getSettings(session);
      expect(settings.projectRetentionHours, 48);
      expect(projectRetention(settings), const Duration(days: 2));
    }, tags: ['unit']);

    test('the payload is non-nullable now the call is generated', () async {
      // ⚠️ The legacy API handed `invoke` a `Project?`, so a null payload had to
      // be survivable. The generated dispatcher types `run` as taking a
      // `Project`, which removes the case rather than handling it.
      await expectLater(
        cleanup.run(session, await makeExpiredProject('typed')),
        completes,
      );
    }, tags: ['unit']);
  });
}

/// Written straight to the row, as `public_instance_test.dart` does:
/// `SettingsEndpoint.updateSettings` refuses public mode without single
/// sign-on, which is beside the point here.
Future<void> _setPublicMode(
  Session session,
  bool value, {
  int? retentionHours,
}) async {
  final settings = await SettingsService().getSettings(session);
  settings.publicMode = value;
  if (retentionHours != null) {
    settings.projectRetentionHours = retentionHours;
  }
  await Settings.db.updateRow(session, settings);
  await sl<AuthRuntime>().refresh(session);
}
