import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/settings/usage_overview.dart';
import 'package:flumip_flutter/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _gb = 1000 * 1000 * 1000;

DiskUsageDto diskFixture({
  String mountPoint = '/',
  List<String>? directories,
  List<String>? paths,
  int totalBytes = 1000 * _gb,
  int usedBytes = 500 * _gb,
  int? availableBytes,
  String? error,
}) => DiskUsageDto(
  mountPoint: mountPoint,
  directories: directories ?? ['Projects', 'Genomes'],
  paths: paths ?? ['/opt/flumip/projects', '/opt/flumip/data/genomes'],
  totalBytes: totalBytes,
  usedBytes: usedBytes,
  availableBytes: availableBytes ?? totalBytes - usedBytes,
  error: error,
);

UsageStatsDto usageFixture({int projects = 12, List<DiskUsageDto>? disks}) =>
    UsageStatsDto(
      signedInUsers: 7,
      guestUsers: 1204,
      activeUsers: 30,
      openSessions: 3,
      projects: projects,
      runningProjects: 2,
      queuedProjects: 1,
      failedProjects: 4,
      expiringProjects: 0,
      projectBytes: 6 * _gb,
      snpSets: 5,
      globalSnpSets: 3,
      customSnpSets: 2,
      guestSnpSets: 1,
      customSnpBytes: 150 * 1000 * 1000,
      genomes: 2,
      genomeBytes: 21 * _gb,
      disks: disks ?? [diskFixture()],
      collectedAt: DateTime.utc(2026, 11, 28, 9, 30),
    );

Future<List<int>> pumpOverview(
  WidgetTester tester, {
  UsageStatsDto? usage,
  bool loading = false,
  String? error,
  double width = 1200,
}) async {
  final refreshes = <int>[];
  tester.view.physicalSize = Size(width, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: UsageOverview(
            usage: usage,
            loading: loading,
            error: error,
            onRefresh: () => refreshes.add(1),
          ),
        ),
      ),
    ),
  );
  return refreshes;
}

void main() {
  group('how worried to be about a disk', () {
    test('half full is fine', () {
      expect(diskLevel(diskFixture()), DiskLevel.ok);
    });

    test('from 80 % it is getting full', () {
      expect(diskLevel(diskFixture(usedBytes: 800 * _gb)), DiskLevel.warning);
      expect(diskLevel(diskFixture(usedBytes: 799 * _gb)), DiskLevel.ok);
    });

    test('from 90 % it is almost full', () {
      expect(diskLevel(diskFixture(usedBytes: 900 * _gb)), DiskLevel.critical);
    });

    test('under 5 GB free is critical on any disk', () {
      // A genome with its index is about 10 GB: a large disk at 60 % can
      // have room, a small one at 60 % cannot.
      final small = diskFixture(totalBytes: 10 * _gb, usedBytes: 6 * _gb);
      expect(diskUsedFraction(small), closeTo(0.6, 0.001));
      expect(diskLevel(small), DiskLevel.critical);
    });

    test('⚠️ space reserved for root counts as used', () {
      // df's own arithmetic: 950 used + 0 available is a full disk even
      // though 50 GB of the raw size is not in either.
      final disk = diskFixture(usedBytes: 950 * _gb, availableBytes: 0);
      expect(diskUsedFraction(disk), 1.0);
      expect(diskLevel(disk), DiskLevel.critical);
    });

    test('a directory that could not be measured is unknown, with why', () {
      final disk = diskFixture(
        totalBytes: 0,
        usedBytes: 0,
        error: 'The directory does not exist.',
      );
      expect(diskLevel(disk), DiskLevel.unknown);
      expect(diskAdvice(disk), 'The directory does not exist.');
    });

    test('nothing to advise on a healthy disk', () {
      expect(diskAdvice(diskFixture()), isNull);
    });
  });

  test('counts are grouped, never abbreviated', () {
    expect(formatCount(0), '0');
    expect(formatCount(999), '999');
    expect(formatCount(1000), '1,000');
    expect(formatCount(1234567), '1,234,567');
    expect(formatCount(-1204), '-1,204');
  });

  group('the panel', () {
    testWidgets('shows the four counts and what is behind them', (
      tester,
    ) async {
      await pumpOverview(tester, usage: usageFixture());

      expect(find.text('1,211'), findsOneWidget, reason: '7 + 1,204 users');
      expect(find.text('7 signed in · 1,204 guests'), findsOneWidget);
      expect(find.text('12'), findsOneWidget);
      expect(find.text('2 running'), findsOneWidget);
      expect(find.text('1 queued'), findsOneWidget);
      expect(find.text('4 failed'), findsOneWidget);
      expect(find.text('expiring'), findsNothing, reason: 'zero is left out');
      expect(find.text('3 shared · 2 added by users'), findsOneWidget);
      expect(find.text('1 from guests'), findsOneWidget);
      expect(find.text('6.00 GB of results'), findsOneWidget);
    });

    testWidgets('a healthy disk says so, with what FLUMIP keeps there', (
      tester,
    ) async {
      await pumpOverview(tester, usage: usageFixture());

      expect(find.text('500 GB free'), findsOneWidget);
      expect(find.text('of 1.00 TB'), findsOneWidget);
      expect(find.text('50 % used · Plenty of room'), findsOneWidget);
      expect(
        find.text('FLUMIP data here: projects 6.00 GB · genomes 21.0 GB'),
        findsOneWidget,
      );
    });

    testWidgets('an almost full disk warns and says what to do', (
      tester,
    ) async {
      await pumpOverview(
        tester,
        usage: usageFixture(
          disks: [diskFixture(totalBytes: 72 * _gb, usedBytes: 69 * _gb)],
        ),
      );

      expect(find.text('96 % used · Almost full'), findsOneWidget);
      expect(find.textContaining('may fail part-way'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsWidgets);
    });

    testWidgets('a getting-full disk warns more gently', (tester) async {
      await pumpOverview(
        tester,
        usage: usageFixture(disks: [diskFixture(usedBytes: 850 * _gb)]),
      );

      expect(find.text('85 % used · Getting full'), findsOneWidget);
    });

    testWidgets('a directory that could not be measured names its path', (
      tester,
    ) async {
      await pumpOverview(
        tester,
        usage: usageFixture(
          disks: [
            diskFixture(
              mountPoint: '',
              directories: ['Custom SNP sets'],
              paths: ['/srv/missing'],
              totalBytes: 0,
              usedBytes: 0,
              error: 'The directory does not exist.',
            ),
          ],
        ),
      );

      expect(find.text('/srv/missing'), findsOneWidget);
      expect(find.text('Not measured'), findsOneWidget);
      expect(find.text('The directory does not exist.'), findsOneWidget);
    });

    testWidgets('the refresh button asks for new numbers', (tester) async {
      final refreshes = await pumpOverview(tester, usage: usageFixture());

      await tester.tap(find.byTooltip('Refresh usage'));

      expect(refreshes, hasLength(1));
    });

    testWidgets('a first load shows progress, not empty tiles', (tester) async {
      await pumpOverview(tester, loading: true);

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('Users'), findsNothing);
    });

    testWidgets('a failure is shown inside the panel', (tester) async {
      await pumpOverview(tester, error: 'Connection refused');

      expect(
        find.text('Usage could not be loaded: Connection refused'),
        findsOneWidget,
      );
    });

    testWidgets('fits a phone without overflowing', (tester) async {
      await pumpOverview(
        tester,
        width: 375,
        usage: usageFixture(
          disks: [
            diskFixture(totalBytes: 72 * _gb, usedBytes: 69 * _gb),
            diskFixture(
              mountPoint: '',
              directories: ['Custom SNP sets'],
              paths: ['/a/rather/long/path/to/custom_snp'],
              totalBytes: 0,
              usedBytes: 0,
              error: 'The directory does not exist.',
            ),
          ],
        ),
      );

      expect(tester.takeException(), isNull);
    });
  });
}
