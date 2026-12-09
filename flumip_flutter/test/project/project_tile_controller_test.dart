import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/project/project_state.dart';
import 'package:flumip_flutter/project/project_tile_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'project_run_panel_test.dart' show projectFixture;

/// One project row's state, with the server replaced by closures.
///
/// ⚠️ The last widget in the app that reached for `client` from inside a
/// `State`, and the largest untested surface left: the poll, the genome and SNP
/// loading, and the whole run lifecycle. Every piece it *draws* already had
/// tests; the state driving them had none.
Genome genomeFixture({int id = 3, String name = 'hg38'}) => Genome(
  id: id,
  name: name,
  description: '',
  category: 'Homo sapiens',
  path: '/opt/flumip/data/genomes/human/$name',
  size: 3_100_000_000,
  indexed: true,
  indexing: false,
  active: true,
);

Snp snpFixture({int id = 9, String name = 'dbSNP common'}) => Snp(
  id: id,
  name: name,
  vcfPath: '/opt/flumip/data/custom_snp/user/$id/set.vcf.gz',
  tbiPath: '/opt/flumip/data/custom_snp/user/$id/set.vcf.gz.tbi',
  folder: '/opt/flumip/data/custom_snp/user/$id',
  custom: true,
  private: false,
  status: SnpImportStatus.ready,
  statusMessage: '',
  size: 1000,
  bytesDownloaded: 0,
  totalBytes: 0,
  created: DateTime(2026),
);

class Harness {
  Harness({Project? project, this.expanded = false})
    : project = project ?? projectFixture() {
    _build();
  }

  Project project;
  bool expanded;

  Object? loadThrows;

  /// Holds the next project read until completed.
  Completer<void>? loadGate;
  Object? actionThrows;

  /// Thrown by the SNP set lookup, when set.
  Object? snpThrows;

  /// Hold "Create BED file" / "Generate MIPs" until completed.
  Completer<void>? bedGate;
  Completer<void>? generateGate;

  /// What "Keep longer" answers with.
  Project? extended;

  /// The share token handed out, and the one a reset hands out.
  String shareToken = 'tok';
  String resetToken = 'new-tok';
  List<String> progress = const ['designing MIPs for BRCA1'];
  List<String> categories = const ['Homo sapiens'];
  List<Genome> genomes = const [];
  List<Snp> snps = const [];

  final calls = <String>[];
  final messages = <String>[];
  late final ProjectTileController controller;

  void _build() {
    controller = ProjectTileController(
      project: project,
      expanded: expanded,
      loadProject: (id) async {
        calls.add('project $id');
        if (loadThrows != null) throw loadThrows!;
        // The project as it was when the reload was sent, delivered when the
        // gate opens.
        final answer = project;
        final gate = loadGate;
        loadGate = null;
        if (gate != null) await gate.future;
        return answer;
      },
      loadOptions: (id) async {
        calls.add('options $id');
        return ProjectOptions();
      },
      loadGenome: (id) async {
        calls.add('genome $id');
        return genomeFixture(id: id);
      },
      loadSnp: (id) async {
        calls.add('snp $id');
        if (snpThrows != null) throw snpThrows!;
        return snpFixture(id: id);
      },
      loadProgress: (id) async {
        calls.add('progress $id');
        return progress;
      },
      addGene: (id, gene) async {
        calls.add('addGene $gene');
        if (actionThrows != null) throw actionThrows!;
      },
      removeGene: (id, gene) async {
        calls.add('removeGene $gene');
        if (actionThrows != null) throw actionThrows!;
      },
      createBedFile: (id) async {
        calls.add('createBed $id');
        await bedGate?.future;
        if (actionThrows != null) throw actionThrows!;
      },
      generateMips: (id, deleteExcessFiles) async {
        calls.add('generate $id delete=$deleteExcessFiles');
        await generateGate?.future;
        if (actionThrows != null) throw actionThrows!;
      },
      loadGenomeCategories: () async {
        calls.add('categories');
        return categories;
      },
      loadGenomesInCategory: (category) async {
        calls.add('genomes $category');
        return genomes;
      },
      loadSnpsForGenome: (genomeId) async {
        calls.add('snpsFor $genomeId');
        return snps;
      },
      setGenome: (projectId, genomeId) async {
        calls.add('setGenome $genomeId');
        if (actionThrows != null) throw actionThrows!;
        // The server records it, so the reload that follows sees the new one
        // — as a new copy, the way a real read arrives, not by changing the
        // one the tile already holds.
        project = project.copyWith(genome: genomeId);
      },
      setSnp: (projectId, snpId) async {
        calls.add('setSnp $snpId');
        if (actionThrows != null) throw actionThrows!;
        // Not copyWith: it cannot set a field back to null.
        project = Project.fromJson(project.toJson()..['snp'] = snpId);
      },
      setEmailNotification: (projectId, enabled) async {
        calls.add('notify $enabled');
        if (actionThrows != null) throw actionThrows!;
      },
      extendProject: (id) async {
        calls.add('extend $id');
        if (actionThrows != null) throw actionThrows!;
        return extended!;
      },
      getShareToken: (id) async => shareToken,
      resetShareToken: (id) async => resetToken,
    );
    controller.messages.listen(messages.add);
  }
}

void main() {
  group('opening and closing', () {
    test('⚠️ a collapsed tile fetches nothing and schedules nothing', () async {
      // This was one Timer.periodic(10s) per tile in the list, so a hundred
      // projects meant a hundred timers waking up to find the tile shut.
      final h = Harness();
      addTearDown(h.controller.dispose);

      await h.controller.openIfNeeded();

      expect(h.calls, isEmpty);
      expect(h.controller.polling, isFalse);
    });

    test('a tile that opens itself loads straight away', () async {
      final h = Harness(expanded: true);
      addTearDown(h.controller.dispose);

      await h.controller.openIfNeeded();

      expect(h.calls, contains('project 1'));
    });

    test('opening loads, closing stops the poll', () async {
      final h = Harness();
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();
      expect(h.controller.expanded, isTrue);
      expect(h.controller.polling, isTrue);

      await h.controller.toggleExpanded();
      expect(h.controller.expanded, isFalse);
      expect(h.controller.polling, isFalse);
    });

    test('⚠️ closing drops the genome so a stale one cannot flash', () async {
      final h = Harness(project: projectFixture(genome: 3));
      addTearDown(h.controller.dispose);
      await h.controller.toggleExpanded();
      expect(h.controller.genome, isNotNull);

      await h.controller.toggleExpanded();

      expect(h.controller.genome, isNull);
    });
  });

  group('the poll', () {
    test('runs faster while a design is going', () async {
      final h = Harness(
        project: projectFixture(
          genes: ['BRCA1'],
          genome: 3,
          bedFileCreated: true,
          active: true,
        ),
      );
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.polling, isTrue);
      expect(h.calls, contains('progress 1'), reason: 'the log is read too');
    });

    test('a finished project does not re-read its log', () async {
      final h = Harness(
        project: projectFixture(
          bedFileCreated: true,
          completedIn: const Duration(minutes: 5),
        ),
      );
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.calls, isNot(contains('progress 1')));
    });

    test('⚠️ a deleted project stops the poll and says nothing', () async {
      // The poll and the delete race by nature: a tick can be in flight when the
      // row is removed. The row is on its way out, so an error would be noise.
      final h = Harness()
        ..loadThrows = FlumipFileNotFoundException(message: 'gone');
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.polling, isFalse);
      expect(h.controller.errorMessage, isNull);
    });

    test('⚠️ a refused project stops the poll but does say why', () async {
      // A revoked session or a reassigned project: nothing will change, so stop
      // asking — but the user is looking at it and deserves the reason.
      final h = Harness()
        ..loadThrows = ProjectAccessDeniedException(message: 'not yours');
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.polling, isFalse);
      expect(h.controller.errorMessage, contains('not yours'));
    });

    test('an ordinary failure keeps trying', () async {
      final h = Harness()..loadThrows = Exception('blip');
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.polling, isTrue);
      expect(h.controller.errorMessage, contains('blip'));
    });

    test('⚠️ a good reload takes the "failed to reload" banner away', () async {
      // One dropped poll — Wi-Fi, a laptop waking — left a red banner on every
      // open tile although the data on it was current again.
      final h = Harness()..loadThrows = Exception('blip');
      addTearDown(h.controller.dispose);
      await h.controller.toggleExpanded();
      expect(h.controller.errorMessage, contains('blip'));

      h.loadThrows = null;
      await h.controller.refresh();

      expect(h.controller.errorMessage, isNull);
    });

    test('an action\'s failure outlives a good reload', () async {
      final h = Harness(project: projectFixture(genome: 3), expanded: true);
      addTearDown(h.controller.dispose);
      h.actionThrows = Exception('locked');
      await h.controller.chooseGenome(genomeFixture(id: 7));
      h.actionThrows = null;

      await h.controller.refresh();

      expect(h.controller.errorMessage, contains('locked'));
    });

    test('⚠️ an SNP set that has gone is not taken for the project', () async {
      // Deleted by an administrator, so the read of it is "not found" — which
      // the poll took to mean the *project* was gone, and stopped in silence.
      // A running design then never showed that it had finished.
      final h = Harness(
        project: projectFixture(genome: 3, snp: 9, active: true),
      )..snpThrows = FlumipFileNotFoundException(message: 'no such set');
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.polling, isTrue);
      expect(h.controller.errorMessage, isNull);
      expect(h.controller.snp, isNull);
      expect(h.controller.snpUnavailable, isTrue);
    });

    test('⚠️ an SNP set no longer shared does not stop the poll', () async {
      final h = Harness(project: projectFixture(genome: 3, snp: 9))
        ..snpThrows = ProjectAccessDeniedException(message: 'not shared');
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.polling, isTrue);
      expect(h.controller.errorMessage, isNull);
    });
  });

  group('the genome and its SNP sets', () {
    test('both are loaded when the project has them', () async {
      final h = Harness(project: projectFixture(genome: 3, snp: 9));
      addTearDown(h.controller.dispose);

      await h.controller.toggleExpanded();

      expect(h.controller.genome!.id, 3);
      expect(h.controller.snp!.id, 9);
    });

    test('⚠️ "No SNP set" is shown as none after the reload', () async {
      // The reload asked for the SNP set the project had *before* it, and
      // never cleared it: a run that used none read "SNP set: X".
      final h = Harness(project: projectFixture(genome: 3, snp: 9));
      addTearDown(h.controller.dispose);
      await h.controller.toggleExpanded();
      expect(h.controller.snp!.id, 9);
      h.calls.clear();

      await h.controller.setSnp(null);

      expect(h.controller.snp, isNull);
      expect(h.controller.snpUnavailable, isFalse);
      expect(h.calls, isNot(contains('snp 9')));
    });

    test(
      '⚠️ the SNP list is not asked for before the genome has arrived',
      () async {
        // The frame between opening a tile and its genome landing. Reaching for
        // `genome.id!` there is what threw and painted the red screen.
        final h = Harness(project: projectFixture(genome: 3));
        addTearDown(h.controller.dispose);

        expect(h.controller.snpChoices, isNull);

        await h.controller.toggleExpanded();

        expect(h.controller.snpChoices, isNotNull);
      },
    );

    test('⚠️ a finished project is not asked for alternatives', () async {
      // Its SNP set is a fact about the run, not a choice.
      final h = Harness(
        project: projectFixture(
          genome: 3,
          bedFileCreated: true,
          completedIn: const Duration(minutes: 5),
        ),
      );
      addTearDown(h.controller.dispose);
      await h.controller.toggleExpanded();

      expect(h.controller.snpChoices, isNull);
      expect(h.calls, isNot(contains('snpsFor 3')));
    });

    test('the SNP list is fetched once, not on every rebuild', () async {
      final h = Harness(project: projectFixture(genome: 3));
      addTearDown(h.controller.dispose);
      await h.controller.toggleExpanded();

      h.controller.snpChoices;
      h.controller.snpChoices;
      h.controller.snpChoices;

      expect(h.calls.where((c) => c == 'snpsFor 3'), hasLength(1));
    });

    test(
      'choosing a genome shows it at once and drops the old SNP list',
      () async {
        final h = Harness(project: projectFixture(genome: 3));
        addTearDown(h.controller.dispose);
        await h.controller.toggleExpanded();
        h.controller.snpChoices;
        h.calls.clear();

        await h.controller.chooseGenome(genomeFixture(id: 7, name: 'hs1'));

        expect(h.calls, contains('setGenome 7'));
        h.controller.snpChoices;
        expect(
          h.calls,
          contains('snpsFor 7'),
          reason: 'refetched for the new one',
        );
      },
    );

    test(
      '⚠️ after "Change" the new genome stays, as the server has it',
      () async {
        // The reload used to read the old genome id and put its name back for
        // up to a poll. The server also drops an SNP set of another build when
        // the genome changes; the tile shows whatever the project now says.
        final h = Harness(project: projectFixture(genome: 3, snp: 9));
        addTearDown(h.controller.dispose);
        await h.controller.toggleExpanded();
        h.calls.clear();

        h.project = h.project.copyWith(genome: 7);
        h.project = Project.fromJson(h.project.toJson()..remove('snp'));
        await h.controller.chooseGenome(genomeFixture(id: 7, name: 'hs1'));

        expect(h.controller.genome!.id, 7);
        expect(h.calls, isNot(contains('genome 3')));
        expect(h.controller.snp, isNull);
      },
    );

    test('a refused genome change is reported', () async {
      final h = Harness()..actionThrows = Exception('locked');
      addTearDown(h.controller.dispose);

      await h.controller.chooseGenome(genomeFixture());

      expect(h.controller.errorMessage, contains('locked'));
    });

    test('the categories are sorted, on a copy', () async {
      final h = Harness()..categories = List.unmodifiable(['B', 'A']);
      addTearDown(h.controller.dispose);

      expect(await h.controller.genomeCategories(), ['A', 'B']);
    });
  });

  group('the run', () {
    test('creating the BED file reports success and reloads', () async {
      final h = Harness();
      addTearDown(h.controller.dispose);
      await h.controller.toggleExpanded();
      h.calls.clear();

      await h.controller.createBedFile();
      await pumpEventQueue();

      expect(h.calls.first, 'createBed 1');
      expect(h.messages, contains('BED file created successfully'));
    });

    test('a BED failure carries the server\'s own words', () async {
      // They name the gene that could not be found, which is the useful half.
      final h = Harness()
        ..actionThrows = BedCreationException(message: 'No exons for XYZ');
      addTearDown(h.controller.dispose);

      await h.controller.createBedFile();
      await pumpEventQueue();

      expect(h.messages.single, 'No exons for XYZ');
    });

    test('intermediate files are deleted unless asked otherwise', () async {
      final h = Harness();
      addTearDown(h.controller.dispose);
      expect(h.controller.deleteExcessFiles, isTrue);

      await h.controller.generateMips();
      await pumpEventQueue();

      expect(h.calls.first, 'generate 1 delete=true');
      expect(h.messages, contains('MIPs generation started successfully'));
    });

    test('switching the deletion off is carried into the run', () async {
      final h = Harness();
      addTearDown(h.controller.dispose);
      h.controller.setDeleteExcessFiles(false);

      await h.controller.generateMips();
      await pumpEventQueue();

      expect(h.calls.first, 'generate 1 delete=false');
    });

    test('a refused run says why and starts nothing', () async {
      final h = Harness()
        ..actionThrows = ArgumentException(
          message: 'This SNP set is not ready',
        );
      addTearDown(h.controller.dispose);

      await h.controller.generateMips();
      await pumpEventQueue();

      expect(h.messages.single, 'This SNP set is not ready');
    });

    test('⚠️ a second Generate while the first is out is not sent', () async {
      // A double click sent two requests, and the second one's "already
      // running" sat beside the success message.
      final h = Harness();
      addTearDown(h.controller.dispose);
      final gate = h.generateGate = Completer<void>();

      final first = h.controller.generateMips();
      expect(h.controller.generating, isTrue);
      await h.controller.generateMips();
      gate.complete();
      await first;

      expect(h.calls.where((c) => c.startsWith('generate')), hasLength(1));
      expect(h.messages, ['MIPs generation started successfully']);
      expect(h.controller.generating, isFalse);
    });

    test(
      '⚠️ a second "Create BED file" while one is out is not sent',
      () async {
        // The server rewrites genes.txt for every request, so two scripts ran
        // on one file.
        final h = Harness();
        addTearDown(h.controller.dispose);
        final gate = h.bedGate = Completer<void>();

        final first = h.controller.createBedFile();
        expect(h.controller.creatingBedFile, isTrue);
        await h.controller.createBedFile();
        gate.complete();
        await first;

        expect(h.calls.where((c) => c.startsWith('createBed')), hasLength(1));
        expect(h.controller.creatingBedFile, isFalse);
      },
    );

    test('a failed Generate can be pressed again', () async {
      final h = Harness()..actionThrows = Exception('down');
      addTearDown(h.controller.dispose);
      await h.controller.generateMips();
      h.actionThrows = null;

      await h.controller.generateMips();

      expect(h.calls.where((c) => c.startsWith('generate')), hasLength(2));
    });
  });

  test('⚠️ a reload sent before Generate does not put "Failed" back', () async {
    // A poll tick leaves, Generate is pressed and reloads, and the tick's
    // answer from before the click lands last. It used to win: the tile read
    // "Failed" again and handed that to the list.
    final h = Harness(
      project: projectFixture(
        bedFileCreated: true,
        completedIn: const Duration(minutes: 2),
        error: 'mipgen exited with 1',
      ),
      expanded: true,
    );
    addTearDown(h.controller.dispose);
    await h.controller.refresh();

    final gate = h.loadGate = Completer<void>();
    final tick = h.controller.refresh();
    h.project = projectFixture(bedFileCreated: true)
      ..queuedAt = DateTime.utc(2026, 12, 1);
    await h.controller.generateMips();
    await pumpEventQueue();
    expect(ProjectState.of(h.controller.project), ProjectState.queued);

    gate.complete();
    await tick;

    expect(ProjectState.of(h.controller.project), ProjectState.queued);
  });

  test('⚠️ a reload sent before "Keep longer" does not undo it', () async {
    // `keepLonger` took the server's answer without superseding a poll
    // already in flight, which then put the old expiry back for a cycle.
    final h = Harness(
      project: projectFixture()..expires = DateTime.utc(2026, 12, 10),
      expanded: true,
    );
    addTearDown(h.controller.dispose);
    await h.controller.refresh();

    final gate = h.loadGate = Completer<void>();
    final tick = h.controller.refresh();
    final kept = h.extended = projectFixture()
      ..expires = DateTime.utc(2026, 12, 24);
    await h.controller.keepLonger();
    gate.complete();
    await tick;

    expect(identical(h.controller.project, kept), isTrue);
    expect(h.controller.polling, isTrue, reason: 'the poll goes on');
  });

  test('⚠️ a refused SNP choice makes the picker let go of it', () async {
    final h = Harness(project: projectFixture(genome: 3, snp: 9));
    addTearDown(h.controller.dispose);
    final before = h.controller.snpChoiceRevision;
    h.actionThrows = Exception('not ready');

    await h.controller.setSnp(4);

    expect(h.controller.snpChoiceRevision, isNot(before));
  });

  group('the genes', () {
    test('adding reloads the project', () async {
      final h = Harness();
      addTearDown(h.controller.dispose);
      h.calls.clear();

      await h.controller.addGene('BRCA1');

      expect(h.calls, ['addGene BRCA1', 'project 1', 'options 1']);
    });

    test('a refusal is reported without throwing', () async {
      final h = Harness()..actionThrows = Exception('bed already built');
      addTearDown(h.controller.dispose);

      await h.controller.removeGene('BRCA1');
      await pumpEventQueue();

      expect(h.messages.single, contains('Failed to remove gene'));
    });
  });

  test('the notification switch reports a refusal on the banner', () async {
    final h = Harness()..actionThrows = Exception('no owner');
    addTearDown(h.controller.dispose);

    await h.controller.setEmailNotification(true);

    expect(h.controller.errorMessage, contains('no owner'));
  });

  test('adopting the list\'s copy replaces the project', () async {
    final h = Harness();
    addTearDown(h.controller.dispose);

    h.controller.adopt(projectFixture(owner: 7));

    expect(h.controller.project.owner, 7);
  });

  test('the error can be dismissed', () async {
    final h = Harness()..loadThrows = Exception('down');
    addTearDown(h.controller.dispose);
    await h.controller.toggleExpanded();

    h.controller.dismissError();

    expect(h.controller.errorMessage, isNull);
  });

  test('⚠️ a call landing after dispose does not throw', () async {
    final h = Harness(expanded: true);
    final pending = h.controller.refresh();
    h.controller.dispose();

    await expectLater(pending, completes);
  });
}
