import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/auth/authentication_handler.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/auth_service.dart';
import 'package:flumip_server/src/services/authorization_service.dart';
import 'package:flumip_server/src/services/settings_service.dart';
import 'package:flumip_server/src/services/usage_service.dart';
import 'package:serverpod/serverpod.dart';
import 'package:test/test.dart';

import '../support/fake_process_runner.dart';
import '../support/seed.dart';
import '../support/temp_dir.dart';
import 'test_tools/serverpod_test_tools.dart';

/// A public instance, without the sign-in configuration one needs.
class _Public extends AuthorizationService {
  @override
  bool get isPublic => true;
}

/// The overview at the top of the settings tab: what it counts, and who may
/// see it.
void main() {
  final runner = FakeProcessRunner();

  withServerpod('Usage stats', (sessionBuilder, endpoints) {
    setup(processRunner: runner);
    final session = sessionBuilder.build();

    setUp(() {
      runner.reset();
      runner.stubRun(
        'df',
        stdout:
            'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
            '/dev/sda1 1000 900 100 90% /\n',
      );
    });

    final admin = sessionBuilder.copyWith(
      authentication: AuthenticationOverride.authenticationInfo('boss@x', {
        adminScope,
      }),
    );

    test('counts what the server holds', () async {
      final now = DateTime.now().toUtc();
      final dir = createTempDir().path;
      await overrideSettingsDirs(
        session,
        baseDir: dir,
        projectDir: dir,
        genomeDir: dir,
        customSnpDir: dir,
      );

      // Two signed-in users, one with an open session; one guest who has not
      // been seen for two months.
      await seedSignedInUser(session, email: 'alice@x');
      await FlumipUser.db.insertRow(
        session,
        FlumipUser(email: 'bob@x', subject: 'bob', issuer: 'https://idp'),
      );
      await FlumipUser.db.insertRow(
        session,
        FlumipUser(
          email: '',
          subject: 'guest-1',
          issuer: AuthService.guestIssuer,
          lastLogin: now.subtract(const Duration(days: 60)),
        ),
      );

      final genome = await seedGenome(session);
      await Genome.db.updateRow(session, genome..size = 10000);
      await seedSnp(session, genome: genome.id);
      await seedSnp(session, name: 'mine', custom: true, size: 300);
      await seedSnp(
        session,
        name: 'guest',
        custom: true,
        size: 200,
        expires: now.add(const Duration(days: 7)),
      );

      final options = await seedOptions(session);
      Future<void> project(void Function(Project p) change) async {
        final p = await seedProject(session, options: options.id!);
        change(p);
        await Project.db.updateRow(session, p);
      }

      await project((p) => p.size = 1000);
      await project((p) => p.active = true);
      await project((p) => p.queuedAt = now);
      await project((p) => p..error = 'boom');
      await project((p) => p.expires = now.add(const Duration(days: 2)));
      await project(
        (p) => p
          ..expires = now.add(const Duration(days: 2))
          ..keptIndefinitely = true,
      );

      final usage = await endpoints.settings.getUsageStats(admin, null);

      expect(usage.signedInUsers, 2);
      expect(usage.guestUsers, 1);
      expect(usage.activeUsers, 2, reason: 'the guest is two months old');
      expect(usage.openSessions, 1);

      expect(usage.projects, 6);
      expect(usage.runningProjects, 1);
      expect(usage.queuedProjects, 1);
      expect(usage.failedProjects, 1);
      // ⚠️ Not a public instance, so the date on the fifth project means
      // nothing: it is kept, like every project here.
      expect(usage.expiringProjects, 0, reason: 'nothing expires here');
      expect(usage.projectBytes, 1000);

      expect(usage.snpSets, 3);
      expect(usage.globalSnpSets, 1);
      expect(usage.customSnpSets, 2);
      expect(usage.guestSnpSets, 1);
      expect(usage.customSnpBytes, 500);

      expect(usage.genomes, 1);
      expect(usage.genomeBytes, 10000);

      expect(usage.disks, hasLength(1));
      expect(usage.disks.single.directories, [
        'Projects',
        'Genomes',
        'Custom SNP sets',
        'Base directory',
      ]);
      expect(usage.disks.single.availableBytes, 100 * 1024);
    }, tags: ['integration']);

    test('⚠️ a public instance counts what will expire', () async {
      // Only there do dates mean anything (`projectExpires`); kept ones still
      // do not count.
      sl.registerSingleton<AuthorizationService>(_Public());
      addTearDown(
        () =>
            sl.registerSingleton<AuthorizationService>(AuthorizationService()),
      );
      final now = DateTime.now().toUtc();
      final options = await seedOptions(session);
      Future<void> project(void Function(Project p) change) async {
        final p = await seedProject(session, options: options.id!);
        change(p);
        await Project.db.updateRow(session, p);
      }

      await project((p) => p.size = 1000);
      await project((p) => p.expires = now.add(const Duration(days: 2)));
      await project(
        (p) => p
          ..expires = now.add(const Duration(days: 2))
          ..keptIndefinitely = true,
      );

      final usage = await UsageService(
        runner: runner,
      ).collect(session, await SettingsService().getSettings(session));

      expect(usage.expiringProjects, 1, reason: 'kept ones do not expire');
    }, tags: ['integration']);

    test('an empty server counts zero, not null', () async {
      final usage = await endpoints.settings.getUsageStats(admin, null);

      expect(usage.projects, 0);
      expect(usage.projectBytes, 0);
      expect(usage.customSnpBytes, 0);
    }, tags: ['integration']);

    test('the settings password opens it while sign-in is off', () async {
      final usage = await endpoints.settings.getUsageStats(
        sessionBuilder,
        'changeme',
      );
      expect(usage.projects, 0);
    }, tags: ['integration']);

    test('a wrong password is refused', () async {
      await expectLater(
        endpoints.settings.getUsageStats(sessionBuilder, 'wrong'),
        throwsA(isA<ArgumentException>()),
      );
    }, tags: ['integration']);

    test('a signed-in non-administrator is refused', () async {
      final user = sessionBuilder.copyWith(
        authentication: AuthenticationOverride.authenticationInfo(
          'alice@x',
          const <Scope>{},
        ),
      );
      await expectLater(
        endpoints.settings.getUsageStats(user, null),
        throwsA(isA<ArgumentException>()),
      );
    }, tags: ['integration']);
  });
}
