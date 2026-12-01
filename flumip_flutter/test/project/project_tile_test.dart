import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/auth/auth_controller.dart';
import 'package:flumip_flutter/project/project_options_view.dart';
import 'package:flumip_flutter/project/project_run_panel.dart';
import 'package:flumip_flutter/project/project_tile.dart';
import 'package:flumip_flutter/ui/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'project_run_panel_test.dart' show projectFixture;
import 'project_tile_controller_test.dart' show Harness, snpFixture;

/// ⚠️ **An expanded project tile, pumped whole** — which nothing could do until
/// the tile stopped reaching for `client` from inside its `State`. It is the
/// widest surface in the app: three columns, a poll, and every action a project
/// has.
Future<Harness> pumpTile(WidgetTester tester, Harness harness) async {
  tester.view.physicalSize = const Size(1400, 1200);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProjectTile(
            project: harness.project,
            onDelete: () => harness.calls.add('delete'),
            controller: harness.controller,
          ),
        ),
      ),
    ),
  );
  return harness;
}

void main() {
  testWidgets('⚠️ a newer copy the tile loads is handed to the list', (
    tester,
  ) async {
    // The overview rebuilds rows from the list's copy. Without this hand-off
    // a failed project generated again from its tile went back to reading
    // "Failed" whenever its row was rebuilt.
    final h = Harness(
      project: projectFixture(
        bedFileCreated: true,
        completedIn: const Duration(minutes: 2),
        error: 'mipgen exited with 1',
      ),
    );
    final reported = <Project>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProjectTile(
              project: h.project,
              onDelete: () {},
              controller: h.controller,
              onProjectChanged: reported.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(reported, isEmpty);

    final queued = projectFixture(bedFileCreated: true)
      ..queuedAt = DateTime.utc(2026, 12, 1);
    h.project = queued;
    await h.controller.refresh();
    await tester.pump();

    expect(reported.length, 1);
    expect(identical(reported.single, queued), isTrue);
    expect(find.text('Queued'), findsOneWidget);
    h.controller.dispose();
  });

  testWidgets('a collapsed row says what the project is doing', (tester) async {
    final h = Harness();
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    expect(find.text('panel'), findsOneWidget);
    expect(find.text('Draft'), findsOneWidget);
    expect(find.byType(ProjectOptionsView), findsNothing);
    h.controller.dispose();
  });

  testWidgets('opening it shows all three columns', (tester) async {
    final h = Harness(
      project: projectFixture(genes: ['BRCA1'], genome: 3, snp: 9),
    );
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.arrow_drop_down));
    await tester.pumpAndSettle();

    expect(find.byType(ProjectOptionsView), findsOneWidget);
    expect(find.byType(ProjectRunPanel), findsOneWidget);
    expect(find.text('Genome'), findsOneWidget);
    expect(find.text('SNP set'), findsOneWidget);
    expect(find.text('Genes'), findsOneWidget);
    h.controller.dispose();
  });

  testWidgets('the genome and SNP set arrive and are shown', (tester) async {
    final h = Harness(
      project: projectFixture(genes: ['BRCA1'], genome: 3, snp: 9),
      expanded: true,
    )..snps = [snpFixture()];
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    expect(find.text('hg38'), findsOneWidget);
    expect(find.text('dbSNP common'), findsWidgets);
    h.controller.dispose();
  });

  testWidgets('a gene can be added from the field', (tester) async {
    final h = Harness(project: projectFixture(genome: 3), expanded: true);
    await pumpTile(tester, h);
    await tester.pumpAndSettle();
    h.calls.clear();

    await tester.enterText(
      find.widgetWithText(TextField, 'Add a gene'),
      'TP53',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(h.calls.first, 'addGene TP53');
    h.controller.dispose();
  });

  testWidgets('the BED step is offered once there is something to build from', (
    tester,
  ) async {
    final h = Harness(
      project: projectFixture(genes: ['BRCA1'], genome: 3),
      expanded: true,
    );
    await pumpTile(tester, h);
    await tester.pumpAndSettle();
    h.calls.clear();

    await tester.tap(find.text('Create BED file'));
    await tester.pumpAndSettle();

    expect(h.calls.first, 'createBed 1');
    h.controller.dispose();
  });

  testWidgets('a running design shows the live panel, not the start controls', (
    tester,
  ) async {
    final h = Harness(
      project: projectFixture(
        genes: ['BRCA1'],
        genome: 3,
        bedFileCreated: true,
        active: true,
        started: DateTime.utc(2026),
      ),
      expanded: true,
    );
    await pumpTile(tester, h);
    // ⚠️ `pump`, never `pumpAndSettle`: the live panel holds an indeterminate
    // spinner, so nothing ever settles while a design is going.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Designing MIPs'), findsOneWidget);
    expect(find.text('designing MIPs for BRCA1'), findsOneWidget);
    expect(find.text('Generate MIPs'), findsNothing);
    h.controller.dispose();
  });

  testWidgets('a message from the controller becomes a snack bar', (
    tester,
  ) async {
    final h = Harness(expanded: true);
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    await h.controller.createBedFile();
    await tester.pump();

    expect(find.text('BED file created successfully'), findsOneWidget);
    h.controller.dispose();
  });

  testWidgets('deleting asks first, and only then calls back', (tester) async {
    final h = Harness();
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Delete project'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(h.calls, isNot(contains('delete')));

    await tester.tap(find.byTooltip('Delete project'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(h.calls, contains('delete'));
    h.controller.dispose();
  });

  testWidgets('⚠️ a failed reload explains itself in the inputs column', (
    tester,
  ) async {
    // Beside the thing it explains, rather than at the bottom of the tile.
    final h = Harness(expanded: true)..loadThrows = Exception('no route');
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    expect(find.textContaining('Failed to reload project'), findsOneWidget);
    h.controller.dispose();
  });

  testWidgets('⚠️ a tile already on screen opens when it is revealed', (
    tester,
  ) async {
    // A search result for a project that is already in the list. The tile is keyed
    // `ValueKey(project.id)`, so it keeps the `State` it had and never re-reads
    // `initiallyExpanded` through the constructor — without the didUpdateWidget
    // clause the tab would hoist the row to the top and leave it shut.
    final h = Harness();

    Widget tile({required bool expanded}) => MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProjectTile(
            key: ValueKey(h.project.id),
            project: h.project,
            onDelete: () => h.calls.add('delete'),
            initiallyExpanded: expanded,
            controller: h.controller,
          ),
        ),
      ),
    );

    tester.view.physicalSize = const Size(1400, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(tile(expanded: false));
    await tester.pumpAndSettle();
    expect(find.byType(ProjectOptionsView), findsNothing);

    await tester.pumpWidget(tile(expanded: true));
    await tester.pumpAndSettle();

    expect(find.byType(ProjectOptionsView), findsOneWidget);
    h.controller.dispose();
  });

  testWidgets('⚠️ on a public instance the tile says unowned is admins only', (
    tester,
  ) async {
    // The picker cannot know what kind of install it is on; the tile tells it.
    // Left out, the label falls back to "shared with everyone", which on a
    // public instance is the opposite of what the server does.
    final h = Harness();

    Widget tile({required bool publicMode}) => MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProjectTile(
            project: h.project,
            onDelete: () {},
            controller: h.controller,
            assignableOwners: const [],
            serverConfig: AuthConfigSnapshot(
              enabled: true,
              buttonLabel: 'Sign in',
              publicMode: publicMode,
            ),
          ),
        ),
      ),
    );

    tester.view.physicalSize = const Size(1400, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(tile(publicMode: true));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_drop_down));
    await tester.pumpAndSettle();
    expect(find.text('Unowned — administrators only'), findsOneWidget);

    await tester.pumpWidget(tile(publicMode: false));
    await tester.pumpAndSettle();
    expect(find.text('Unowned — shared with everyone'), findsOneWidget);
    h.controller.dispose();
  });

  group('⚠️ on a phone', () {
    // The header used to put its five facts in `ListTile.trailing`, ~450px that
    // never shrink, and `ListTile` gave the name what was left — on a 375px
    // screen, so little that it wrapped one letter per line.
    Future<Harness> pumpPhone(WidgetTester tester, {double width = 375}) async {
      tester.view.physicalSize = Size(width, 812);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final created = DateTime.utc(2026, 11, 20);
      final h = Harness(
        project: projectFixture(size: 1288490188).copyWith(
          name: 'MIPs on FLT4, ANKRD11, KAT2B (11/2026)',
          description: 'special-character title check',
          created: created,
          expires: created.add(const Duration(days: 7)),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: Padding(
              // The projects tab's own gutter.
              padding: const EdgeInsets.all(16),
              child: SingleChildScrollView(
                child: ProjectTile(
                  project: h.project,
                  onDelete: () {},
                  controller: h.controller,
                  // A public instance, so the deletion date is in the row too:
                  // the widest the facts get.
                  serverConfig: const AuthConfigSnapshot(
                    enabled: true,
                    buttonLabel: 'Sign in',
                    publicMode: true,
                    projectRetention: Duration(days: 7),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return h;
    }

    testWidgets('the name gets the width, and the facts go under it', (
      tester,
    ) async {
      final h = await pumpPhone(tester);

      final name = tester.getRect(
        find.text('MIPs on FLT4, ANKRD11, KAT2B (11/2026)'),
      );
      // Most of a 343px tile, less the open and delete buttons.
      expect(name.width, greaterThan(200));
      final pill = tester.getRect(find.text('Draft'));
      expect(pill.top, greaterThan(name.bottom));
      expect(find.byIcon(Icons.auto_delete_outlined), findsOneWidget);
      expect(find.byTooltip('Delete project'), findsOneWidget);
      expect(tester.takeException(), isNull);
      h.controller.dispose();
    });

    testWidgets('opened, it lays out without overflowing', (tester) async {
      final h = await pumpPhone(tester);
      await tester.tap(find.byIcon(Icons.arrow_drop_down));
      await tester.pumpAndSettle();

      expect(find.byType(ProjectOptionsView), findsOneWidget);
      expect(tester.takeException(), isNull);
      h.controller.dispose();
    });

    testWidgets('a tablet in portrait keeps the one-line row', (tester) async {
      final h = await pumpPhone(tester, width: 768);

      final name = tester.getRect(
        find.text('MIPs on FLT4, ANKRD11, KAT2B (11/2026)'),
      );
      final pill = tester.getRect(find.text('Draft'));
      expect(pill.left, greaterThan(name.right));
      expect(tester.takeException(), isNull);
      h.controller.dispose();
    });
  });

  testWidgets('⚠️ a controller passed in is not disposed by the tile', (
    tester,
  ) async {
    final h = Harness();
    await pumpTile(tester, h);
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();

    await expectLater(h.controller.refresh(), completes);
    h.controller.dispose();
  });
}
