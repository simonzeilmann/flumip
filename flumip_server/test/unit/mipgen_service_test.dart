import 'dart:io';

import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/file_service.dart';
import 'package:flumip_server/src/services/mipgen_service.dart';
import 'package:flumip_server/src/services/project_service.dart';
import 'package:flumip_server/src/services/ucsc_track.dart';
import 'package:serverpod/protocol.dart' show FutureCallEntry;
import 'package:serverpod/serverpod.dart';
import 'package:test/test.dart';

import '../support/matchers.dart';

import '../integration/test_tools/serverpod_test_tools.dart';
import '../support/fake_process_runner.dart';
import '../support/mipgen_output.dart';
import '../support/seed.dart';
import '../support/temp_dir.dart';

/// MipgenService with the future-call scheduling stubbed out, so generateMips
/// can be tested without the serverpod future-call machinery.
class NoScheduleMipgenService extends MipgenService {
  NoScheduleMipgenService() {
    // The fake answers at once; no need to wait between pid lookups.
    pidLookupInterval = Duration.zero;
  }

  @override
  Future<void> scheduleMipgenProgressCheck(
    Session session,
    Project project, {
    Duration delay = const Duration(seconds: 10),
  }) async {}
}

/// Records which projects a progress check was scheduled for.
class RecordingScheduleMipgenService extends NoScheduleMipgenService {
  final scheduled = <int>[];

  @override
  Future<void> scheduleMipgenProgressCheck(
    Session session,
    Project project, {
    Duration delay = const Duration(seconds: 10),
  }) async {
    scheduled.add(project.id!);
  }
}

/// Starts mipgen, then fails to schedule its first progress check.
class FailingScheduleMipgenService extends NoScheduleMipgenService {
  @override
  Future<void> scheduleMipgenProgressCheck(
    Session session,
    Project project, {
    Duration delay = const Duration(seconds: 10),
  }) async {
    throw StateError('scheduler unavailable');
  }
}

/// A [FileService] that, while the finish path sizes the project, does what
/// a user can do at the same moment: switches on a share link.
class SharingWhileSizingFileService extends FileService {
  SharingWhileSizingFileService(this.session, this.projectId);
  final Session session;
  final int projectId;

  @override
  Future<int> getDirSize(String dirPath) async {
    final row = await Project.db.findById(session, projectId);
    await Project.db.updateRow(
      session,
      row!..shareToken = 'shared-meanwhile',
      columns: (t) => [t.shareToken],
    );
    return super.getDirSize(dirPath);
  }
}

// One shared fake for the whole file. withServerpod group bodies run at
// collection time, so registering a *different* fake per group would leave the
// last one globally registered; instead we register a single fake once and
// reset it before each test.
final fake = FakeProcessRunner();

void main() {
  withServerpod('MipgenService.createBedFile', (sessionBuilder, endpoints) {
    setup(processRunner: fake);
    setUp(fake.reset);
    var session = sessionBuilder.build();
    final mipgenService = sl<MipgenService>();

    // Seeds a project (with an on-disk dir) linked to a genome, plus a temp
    // projectDir and a stubbable exon-extract script path.
    Future<({int id, String dir, String refPath})> prepare({
      bool withGenome = true,
      String? refPath = '/data/hg38/refGene.txt',
      List<String>? genes,
    }) async {
      final base = createTempDir('bedfile');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        exonExtractScript: 'exon-script',
      );
      int? genomeId;
      if (withGenome) {
        final genome = await seedGenome(
          session,
          name: 'hg38',
          refPath: refPath,
        );
        genomeId = genome.id;
      }
      final project = await seedProject(
        session,
        options: 1,
        folderName: 'proj',
        genome: genomeId,
        genes: genes,
      );
      final dir = '${base.path}/proj';
      Directory(dir).createSync(recursive: true);
      return (id: project.id!, dir: dir, refPath: refPath ?? '');
    }

    test(
      'createBedFile writes a bed file from the exon-script output',
      () async {
        final p = await prepare(genes: ['BRCA1']);
        fake.stubRun(
          'exon-script',
          exitCode: 0,
          stdout: 'chr17\t1\t2\tBRCA1\n' * 100,
        );
        await mipgenService.createBedFile(session, p.id);
        expect(File('${p.dir}/genes.bed').existsSync(), isTrue);
        // The exon script is invoked with [geneFile, refPath].
        final call = fake.lastFor('exon-script')!;
        expect(call.arguments, ['${p.dir}/genes.txt', p.refPath]);
      },
      tags: ['unit'],
    );

    test(
      '⚠️ a genome changed while the BED is being built does not get that BED',
      () async {
        final p = await prepare(genes: ['BRCA1']);
        final other = await seedGenome(
          session,
          name: 'hs1',
          refPath: '/data/hs1/refGene.txt',
        );
        // Somebody picks another genome while the exon script is running.
        fake.stubRun(
          'exon-script',
          exitCode: 0,
          stdout: 'chr17\t1\t2\tBRCA1\n' * 100,
        );
        fake.whileRunning = (executable) async {
          if (executable != 'exon-script') return;
          await sl<ProjectService>().setGenomeById(session, p.id, other.id!);
        };
        await expectLater(
          () => mipgenService.createBedFile(session, p.id),
          throwsA(
            isA<ArgumentException>().having(
              (e) => e.message,
              'message',
              contains('Create it again'),
            ),
          ),
        );
        final after = await Project.db.findById(session, p.id);
        expect(after!.genome, other.id);
        expect(after.bedFileCreated, isFalse);
      },
      tags: ['unit'],
    );

    test('createBedFile throws when the project has no genome', () async {
      final p = await prepare(withGenome: false, genes: ['BRCA1']);
      expect(
        () => mipgenService.createBedFile(session, p.id),
        throwsMessage('This project has no genome yet.'),
      );
    }, tags: ['unit']);

    test(
      'createBedFile throws when the genome has no reference path',
      () async {
        final p = await prepare(refPath: null, genes: ['BRCA1']);
        expect(
          () => mipgenService.createBedFile(session, p.id),
          throwsMessage('has no gene annotation file'),
        );
      },
      tags: ['unit'],
    );

    test('createBedFile throws when the project has no genes', () async {
      final p = await prepare();
      expect(
        () => mipgenService.createBedFile(session, p.id),
        throwsMessage('This project has no genes yet.'),
      );
    }, tags: ['unit']);

    // ⚠️ Two tests, because these used to be one message for two causes — and
    // the shared wording sent whoever read it off checking gene symbols when
    // the real problem was a path in Settings.
    test('createBedFile blames the script when the script fails', () async {
      final p = await prepare(genes: ['BRCA1']);
      fake.stubRun('exon-script', exitCode: 1, stdout: '');
      expect(
        () => mipgenService.createBedFile(session, p.id),
        throwsMessage('The gene lookup did not run'),
      );
    }, tags: ['unit']);

    test('createBedFile blames the genes when nothing matched', () async {
      final p = await prepare(genes: ['BRCA1']);
      fake.stubRun('exon-script', exitCode: 0, stdout: '');
      expect(
        () => mipgenService.createBedFile(session, p.id),
        throwsMessage('None of these genes were found'),
      );
    }, tags: ['unit']);
  });

  withServerpod('MipgenService.generateMips', (sessionBuilder, endpoints) {
    setUp(fake.reset);
    var session = sessionBuilder.build();

    test('generateMips starts mipgen and records the discovered pid', () async {
      final base = createTempDir('genmips');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await seedOptions(session);
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final project = await seedProject(
        session,
        name: 'demo',
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      // ⚠️ Another design with the same name is listed first. Names are free
      // text and need not be unique, so the pid is found by the project's
      // folder; finding it by `-project_name` recorded 700 here.
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout:
            '700 mipgen -regions_to_scan /p/other/genes.bed -project_name demo\n'
            '777 mipgen -regions_to_scan /p/proj/genes.bed -project_name demo\n',
      );

      await NoScheduleMipgenService().generateMips(session, project.id!, false);

      final started = fake.startCalls.firstWhere(
        (c) => c.executable == 'mipgen-exe',
      );
      expect(started.arguments, contains('-project_name'));
      expect(started.arguments, contains('demo'));
      final reloaded = await ProjectService().getProject(session, project.id!);
      expect(reloaded.pid, 777);
      expect(reloaded.active, isTrue);
    }, tags: ['unit']);

    test('a hostile project name never reaches mipgen', () async {
      // mipgen pastes `-project_name` unquoted into `system()` calls, so the
      // name itself on the command line was a shell for whoever chose it.
      final base = createTempDir('hostile');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await seedOptions(session);
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final project = await seedProject(
        session,
        name: r'x;id>&2;#$(reboot) `a` ../../y',
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout: '777 mipgen -regions_to_scan /p/proj/genes.bed\n',
      );

      await NoScheduleMipgenService().generateMips(session, project.id!, false);

      final args = fake.startCalls
          .firstWhere((c) => c.executable == 'mipgen-exe')
          .arguments;
      expect(args[args.indexOf('-project_name') + 1], 'x_id_2_reboot_a_y');
      expect(args, isNot(contains(project.name)));
      expect(
        args.where((a) => RegExp(r'''[;&|<>$`'"\\\s#()]''').hasMatch(a)),
        isEmpty,
        reason: 'mipgen puts several of these into shell commands',
      );
    }, tags: ['unit']);

    for (final (what, fastaPath) in [
      ('a command separator', '/data/hg38.fa;id;#'),
      ('a space', '/data/my genomes/hg38.fa'),
      ('a substitution', r'/data/$(id)/hg38.fa'),
      ('a leading dash', '-file_of_parameters'),
    ]) {
      test('a reference path with $what is refused, not run', () async {
        final base = createTempDir('unsafe-path');
        await overrideSettingsDirs(
          session,
          projectDir: base.path,
          mipgenExecutable: 'mipgen-exe',
        );
        final options = await seedOptions(session);
        final genome = await seedGenome(
          session,
          name: 'hg38',
          fastaPath: fastaPath,
        );
        final project = await seedProject(
          session,
          name: 'demo',
          options: options.id!,
          folderName: 'proj',
          genome: genome.id,
        );
        Directory('${base.path}/proj').createSync(recursive: true);

        await expectLater(
          NoScheduleMipgenService().generateMips(session, project.id!, false),
          throwsMessage(
            'The genome "hg38" is stored under a path with spaces or special '
            'characters in it, which MIPGEN cannot use. Ask your administrator '
            'to rename the folder or file and re-scan.',
          ),
        );
        expect(
          fake.startCalls.where((c) => c.executable == 'mipgen-exe'),
          isEmpty,
        );
      }, tags: ['unit']);
    }

    /// A project ready to run, in a fresh project directory, with the run
    /// limits set as given.
    Future<Project> seedRunnable(
      String name, {
      int maxConcurrentRuns = 0,
      int maxBwaThreads = 0,
      int bwaThreads = 1,
    }) async {
      final base = createTempDir('queue');
      final settings = await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      settings
        ..maxConcurrentRuns = maxConcurrentRuns
        ..maxBwaThreads = maxBwaThreads;
      await Settings.db.updateRow(session, settings);
      final options = await ProjectOptions.db.insertRow(
        session,
        ProjectOptions(armLengths: '', bwaThreads: bwaThreads),
      );
      final genome = await seedGenome(
        session,
        name: 'hg38-$name',
        fastaPath: '/data/hg38.fa',
      );
      Directory('${base.path}/$name').createSync(recursive: true);
      return seedProject(
        session,
        name: name,
        options: options.id!,
        folderName: name,
        genome: genome.id,
      );
    }

    int mipgenStarts() =>
        fake.startCalls.where((c) => c.executable == 'mipgen-exe').length;

    group('the run queue', () {
      test('a second start of a running project is refused', () async {
        // `active` used to be written and never read, so a double click ran
        // mipgen twice in the same directory.
        final project = await seedRunnable('twice');
        project.active = true;
        await Project.db.updateRow(session, project);

        await expectLater(
          NoScheduleMipgenService().generateMips(session, project.id!, false),
          throwsA(isA<ArgumentException>()),
        );
        expect(mipgenStarts(), 0);
      }, tags: ['unit']);

      test('two starts at once run mipgen once', () async {
        // ⚠️ A double click. Both requests read the row before either had
        // written `active` (only written after the prepare, the process start
        // and the pid lookup), so both started mipgen in the same folder.
        final project = await seedRunnable('double');
        fake.stubRun(
          'pgrep',
          exitCode: 0,
          stdout: '777 mipgen -regions_to_scan /p/double/genes.bed\n',
        );

        Future<Object?> start() => NoScheduleMipgenService()
            .generateMips(session, project.id!, false)
            .then<Object?>((_) => null, onError: (Object e) => e);
        final outcomes = await Future.wait([start(), start()]);

        expect(mipgenStarts(), 1);
        expect(outcomes.whereType<Object>(), hasLength(1));
        expect(
          outcomes.whereType<ArgumentException>().single.message,
          'MIP generation is already running for this project.',
        );
        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.active, isTrue);
      }, tags: ['unit']);

      test('a failed start leaves no claim behind', () async {
        final project = await seedRunnable('retry');
        fake.startError = StateError('boom');
        await expectLater(
          NoScheduleMipgenService().generateMips(session, project.id!, false),
          throwsA(isA<StateError>()),
        );

        fake.startError = null;
        fake.stubRun(
          'pgrep',
          exitCode: 0,
          stdout: '777 mipgen -regions_to_scan /p/retry/genes.bed\n',
        );
        await NoScheduleMipgenService().generateMips(
          session,
          project.id!,
          false,
        );
        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.active, isTrue);
        expect(reloaded.pid, 777);
      }, tags: ['unit']);

      test(
        'a pid not visible yet is looked for again, not stored as 0',
        () async {
          // mipgen starts through /bin/sh; a lookup before the shell has exec'd
          // it finds nothing. Storing 0 made the first poll call a healthy run
          // failed, while mipgen went on running untracked.
          final project = await seedRunnable('slowexec');
          var looks = 0;
          fake.runHandler = (executable, arguments) {
            if (executable != 'pgrep') return null;
            looks++;
            return looks == 1
                ? ProcessResult(0, 1, '', '')
                : ProcessResult(
                    0,
                    0,
                    '777 mipgen -regions_to_scan /p/slowexec/genes.bed\n',
                    '',
                  );
          };

          await NoScheduleMipgenService().generateMips(
            session,
            project.id!,
            false,
          );

          final reloaded = await Project.db.findById(session, project.id!);
          expect(reloaded!.pid, 777);
          expect(reloaded.active, isTrue);
          expect(looks, 2);
        },
        tags: ['unit'],
      );

      test(
        'a start that cannot be tracked is stopped, not left active',
        () async {
          // mipgen started, then scheduling its poll failed. The project used to
          // be stored `active` with nothing polling it, holding a slot for good.
          final project = await seedRunnable('untracked');
          fake.stubRun(
            'pgrep',
            exitCode: 0,
            stdout: '777 mipgen -regions_to_scan /p/untracked/genes.bed\n',
          );
          fake.stubRun(
            'ps',
            exitCode: 0,
            stdout: 'mipgen mipgen -regions_to_scan /p/untracked/genes.bed\n',
          );

          await expectLater(
            FailingScheduleMipgenService().generateMips(
              session,
              project.id!,
              false,
            ),
            throwsA(isA<StateError>()),
          );

          final reloaded = await Project.db.findById(session, project.id!);
          expect(reloaded!.active, isFalse);
          expect(reloaded.pid, 0);
          expect(reloaded.error, contains('could not start'));
          expect(
            fake.runCalls.where(
              (c) => c.executable == 'kill' && c.arguments.contains('777'),
            ),
            isNotEmpty,
            reason: 'the run nothing would poll is stopped',
          );
        },
        tags: ['unit'],
      );

      test(
        'a queued start that cannot be tracked is not left active',
        () async {
          final project = await seedRunnable(
            'untracked-q',
            maxConcurrentRuns: 1,
          );
          project.queuedAt = DateTime.now().toUtc();
          await Project.db.updateRow(session, project);
          fake.stubRun(
            'pgrep',
            exitCode: 0,
            stdout: '777 mipgen -regions_to_scan /p/untracked-q/genes.bed\n',
          );

          await FailingScheduleMipgenService().startNextQueued(session);

          final reloaded = await Project.db.findById(session, project.id!);
          expect(reloaded!.active, isFalse);
          expect(reloaded.pid, 0);
          expect(reloaded.queuedAt, isNull);
          expect(reloaded.error, contains('could not start'));
        },
        tags: ['unit'],
      );

      test('a queue with nothing running starts when a project joins', () async {
        // The run holding the only slot finished between this request's counts
        // and its `queuedAt` write, and found nothing queued. Nothing would
        // ever call startNextQueued again, so the queue waited for good.
        final stalled = await seedRunnable('stalled', maxConcurrentRuns: 1);
        stalled.queuedAt = DateTime.now().toUtc().subtract(
          const Duration(minutes: 5),
        );
        await Project.db.updateRow(session, stalled);
        final joining = await seedRunnable('joining', maxConcurrentRuns: 1);

        await NoScheduleMipgenService().generateMips(
          session,
          joining.id!,
          false,
        );

        expect(mipgenStarts(), 1);
        final first = await Project.db.findById(session, stalled.id!);
        expect(first!.active, isTrue, reason: 'first come, first served');
        final second = await Project.db.findById(session, joining.id!);
        expect(second!.queuedAt, isNotNull);
      }, tags: ['unit']);

      test('a restart polls active runs that lost their poll', () async {
        final orphan = await seedRunnable('orphan');
        final polled = await seedRunnable('polled');
        for (final p in [orphan, polled]) {
          await Project.db.updateRow(
            session,
            p
              ..active = true
              ..pid = 4242,
          );
        }
        await FutureCallEntry.db.insertRow(
          session,
          FutureCallEntry(
            name: MipgenService.progressCheckCallName,
            serializedObject: SerializationManager.encode(polled.toJson()),
            time: DateTime.now().toUtc().add(const Duration(hours: 1)),
            serverId: 'test',
          ),
        );

        final service = RecordingScheduleMipgenService();
        await service.recoverRuns(session);

        expect(service.scheduled, [orphan.id]);
      }, tags: ['unit']);

      test('a restart starts a queue left waiting', () async {
        final project = await seedRunnable('left', maxConcurrentRuns: 1);
        project.queuedAt = DateTime.now().toUtc();
        await Project.db.updateRow(session, project);

        await NoScheduleMipgenService().recoverRuns(session);

        expect(mipgenStarts(), 1);
        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.active, isTrue);
      }, tags: ['unit']);

      test('waits in the queue when every slot is taken', () async {
        final project = await seedRunnable('waiting', maxConcurrentRuns: 1);
        final options = await seedOptions(session);
        await seedProject(
          session,
          name: 'busy',
          options: options.id!,
          active: true,
        );

        await NoScheduleMipgenService().generateMips(
          session,
          project.id!,
          true,
        );

        expect(mipgenStarts(), 0, reason: 'nothing may start over the limit');
        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.queuedAt, isNotNull);
        expect(reloaded.active, isFalse);
        expect(reloaded.cleanup, isTrue, reason: 'remembered for later');
      }, tags: ['unit']);

      test('a queued project cannot be queued twice', () async {
        final project = await seedRunnable('queued', maxConcurrentRuns: 1);
        project.queuedAt = DateTime.now().toUtc();
        await Project.db.updateRow(session, project);

        await expectLater(
          NoScheduleMipgenService().generateMips(session, project.id!, false),
          throwsA(isA<ArgumentException>()),
        );
      }, tags: ['unit']);

      test('starts the oldest waiting project when a slot frees', () async {
        final project = await seedRunnable('next', maxConcurrentRuns: 1);
        project.queuedAt = DateTime.now().toUtc().subtract(
          const Duration(minutes: 5),
        );
        await Project.db.updateRow(session, project);

        await NoScheduleMipgenService().startNextQueued(session);

        expect(mipgenStarts(), 1);
        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.queuedAt, isNull);
        expect(reloaded.active, isTrue);
      }, tags: ['unit']);

      test('leaves the queue alone while the limit is reached', () async {
        final project = await seedRunnable('patient', maxConcurrentRuns: 1);
        project.queuedAt = DateTime.now().toUtc();
        await Project.db.updateRow(session, project);
        final options = await seedOptions(session);
        await seedProject(
          session,
          name: 'busy',
          options: options.id!,
          active: true,
        );

        await NoScheduleMipgenService().startNextQueued(session);

        expect(mipgenStarts(), 0);
        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.queuedAt, isNotNull);
      }, tags: ['unit']);

      test('a queued project that can no longer run is told why', () async {
        final project = await seedRunnable('broken', maxConcurrentRuns: 1);
        project
          ..queuedAt = DateTime.now().toUtc()
          ..genome = null;
        await Project.db.updateRow(session, project);

        await NoScheduleMipgenService().startNextQueued(session);

        final reloaded = await Project.db.findById(session, project.id!);
        expect(reloaded!.queuedAt, isNull);
        expect(reloaded.error, contains('no genome'));
      }, tags: ['unit']);

      test('no limit starts straight away, as before', () async {
        final project = await seedRunnable('free');
        final options = await seedOptions(session);
        await seedProject(
          session,
          name: 'busy',
          options: options.id!,
          active: true,
        );

        await NoScheduleMipgenService().generateMips(
          session,
          project.id!,
          false,
        );

        expect(mipgenStarts(), 1);
      }, tags: ['unit']);
    });

    test('bwa threads are held to the server cap', () async {
      final project = await seedRunnable(
        'threads',
        maxBwaThreads: 2,
        bwaThreads: 16,
      );

      await NoScheduleMipgenService().generateMips(session, project.id!, false);

      final args = fake.startCalls
          .firstWhere((c) => c.executable == 'mipgen-exe')
          .arguments;
      expect(args[args.indexOf('-bwa_threads') + 1], '2');
    }, tags: ['unit']);

    /// A project with TRF switched on, ready to run, with the tools directory
    /// at [toolsDir].
    Future<Project> seedTrfProject(String toolsDir) async {
      final base = createTempDir('trf');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
        toolsDir: toolsDir,
      );
      final options = await ProjectOptions.db.insertRow(
        session,
        ProjectOptions(armLengths: '', trf: true),
      );
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      return seedProject(
        session,
        name: 'demo',
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
      );
    }

    test('generateMips hands mipgen the TRF wrapper, not trf', () async {
      // Upstream mipgen rejects the trf that Ubuntu ships; the wrapper is what
      // makes it acceptable without modifying mipgen.
      final tools = createTempDir('tools');
      File('${tools.path}/mipgen-trf').writeAsStringSync('#!/bin/sh\n');
      final project = await seedTrfProject(tools.path);
      fake.stubRun('pgrep', exitCode: 0, stdout: '777 mipgen\n');

      await NoScheduleMipgenService().generateMips(session, project.id!, false);

      final args = fake.startCalls
          .firstWhere((c) => c.executable == 'mipgen-exe')
          .arguments;
      expect(args[args.indexOf('-trf') + 1], '${tools.path}/mipgen-trf');
    }, tags: ['unit']);

    test(
      'generateMips refuses TRF in words when the wrapper is missing',
      () async {
        final project = await seedTrfProject(createTempDir('tools').path);

        await expectLater(
          NoScheduleMipgenService().generateMips(session, project.id!, false),
          throwsA(
            isA<FlumipFileNotFoundException>().having(
              (e) => e.message,
              'message',
              contains('setup-mipgen.sh'),
            ),
          ),
        );
        expect(
          fake.startCalls.where((c) => c.executable == 'mipgen-exe'),
          isEmpty,
        );
      },
      tags: ['unit'],
    );

    test('generateMips refuses a project with no genome, in words', () async {
      // It used to dereference project.genome! and reach the user as a 500,
      // while createBedFile checked the very same thing properly.
      final base = createTempDir('genmips');
      await overrideSettingsDirs(session, projectDir: base.path);
      final options = await seedOptions(session);
      final project = await seedProject(
        session,
        options: options.id!,
        folderName: 'proj',
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      expect(
        () =>
            NoScheduleMipgenService().generateMips(session, project.id!, false),
        throwsMessage('This project has no genome yet.'),
      );
    }, tags: ['unit']);

    test('generateMips survives options with no arm lengths', () async {
      // armLengths is nullable and was dereferenced with `!`, so a null took the
      // whole run down. The seed helper even carries a note about seeding an
      // empty string to dodge it.
      final base = createTempDir('genmips');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await ProjectOptions.db.insertRow(
        session,
        ProjectOptions(),
      );
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final project = await seedProject(
        session,
        name: 'demo',
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout:
            '777 mipgen -regions_to_scan /p/proj/genes.bed -project_name demo\n',
      );

      await expectLater(
        NoScheduleMipgenService().generateMips(session, project.id!, false),
        completes,
      );
      final started = fake.startCalls.firstWhere(
        (c) => c.executable == 'mipgen-exe',
      );
      expect(started.arguments, isNot(contains('-arm_lengths')));
    }, tags: ['unit']);

    test('generateMips throws when the genome has no fasta path', () async {
      final base = createTempDir('genmips');
      await overrideSettingsDirs(session, projectDir: base.path);
      final options = await seedOptions(session);
      final genome = await seedGenome(session, name: 'hg38'); // no fastaPath
      final project = await seedProject(
        session,
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      expect(
        () =>
            NoScheduleMipgenService().generateMips(session, project.id!, false),
        throwsMessage('has no sequence file'),
      );
    }, tags: ['unit']);

    test('generateMips passes the chosen SNP as -snp_file', () async {
      final base = createTempDir('genmips');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await seedOptions(session);
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final snp = await seedSnp(
        session,
        name: 'dbsnp',
        genome: genome.id,
        vcfPath: '/data/snp/dbsnp.vcf.gz',
        tbiPath: '/data/snp/dbsnp.vcf.gz.tbi',
      );
      final project = await seedProject(
        session,
        name: 'demo',
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
        snp: snp.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout:
            '777 mipgen -regions_to_scan /p/proj/genes.bed -project_name demo\n',
      );

      await NoScheduleMipgenService().generateMips(session, project.id!, false);

      final started = fake.startCalls.firstWhere(
        (c) => c.executable == 'mipgen-exe',
      );
      expect(
        started.arguments,
        containsAllInOrder(['-snp_file', '/data/snp/dbsnp.vcf.gz']),
      );
    }, tags: ['unit']);

    test(
      'generateMips directs mipgen\'s output into the project directory',
      () async {
        // ⚠️ Without this, mipgen's own explanation of a failure goes into a pipe
        // nobody reads, and every failure reaches the user as the bare string
        // "MIP generation failed".
        final base = createTempDir('genmips');
        await overrideSettingsDirs(
          session,
          projectDir: base.path,
          mipgenExecutable: 'mipgen-exe',
        );
        final options = await seedOptions(session);
        final genome = await seedGenome(
          session,
          name: 'hg38',
          fastaPath: '/data/hg38.fa',
        );
        final project = await seedProject(
          session,
          name: 'demo',
          options: options.id!,
          folderName: 'proj',
          genome: genome.id,
        );
        Directory('${base.path}/proj').createSync(recursive: true);
        fake.stubRun(
          'pgrep',
          exitCode: 0,
          stdout:
              '777 mipgen -regions_to_scan /p/proj/genes.bed -project_name demo\n',
        );

        await NoScheduleMipgenService().generateMips(
          session,
          project.id!,
          false,
        );

        final started = fake.startCalls.firstWhere(
          (c) => c.executable == 'mipgen-exe',
        );
        expect(started.outputPath, '${base.path}/proj/$mipgenLogName');
      },
      tags: ['unit'],
    );

    test('generateMips refuses to run when the chosen SNP is not ready', () async {
      // ⚠️ A behaviour change, and the point of it. The old code simply left
      // `-snp_file` off the command line when the paths were empty, so the run
      // went ahead and produced a perfectly plausible set of MIPs designed
      // without the masking the user asked for — with nothing in the result to
      // say so. Now that an SNP can fail to import or be deleted out from under
      // a project, that is reachable in normal use.
      final base = createTempDir('genmips');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await seedOptions(session);
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final snp = await seedSnp(
        session,
        name: 'broken panel',
        genome: genome.id,
        custom: true,
        status: SnpImportStatus.failed,
        vcfPath: '',
        tbiPath: '',
      );
      final project = await seedProject(
        session,
        name: 'demo',
        options: options.id!,
        folderName: 'proj',
        genome: genome.id,
        snp: snp.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);

      await expectLater(
        NoScheduleMipgenService().generateMips(session, project.id!, false),
        throwsA(
          isA<ArgumentException>().having(
            (e) => e.message,
            'message',
            contains('broken panel'),
          ),
        ),
      );
      expect(
        fake.startCalls.where((c) => c.executable == 'mipgen-exe'),
        isEmpty,
      );
    }, tags: ['unit']);

    test('generateMips refuses an SNP set of another genome build', () async {
      // The setter refuses this pairing now, but rows written before it did
      // can still hold one — and a design masked with another build's variants
      // looks perfectly normal.
      final base = createTempDir('genmips');
      await overrideSettingsDirs(
        session,
        projectDir: base.path,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await seedOptions(session);
      final hg38 = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final hg19 = await seedGenome(
        session,
        name: 'hg19',
        fastaPath: '/data/hg19.fa',
      );
      final snp = await seedSnp(
        session,
        name: 'hg19 panel',
        genome: hg19.id,
        vcfPath: '/data/snp/hg19.vcf.gz',
        tbiPath: '/data/snp/hg19.vcf.gz.tbi',
      );
      final project = await seedProject(
        session,
        name: 'demo',
        options: options.id!,
        folderName: 'proj',
        genome: hg38.id,
        snp: snp.id,
      );
      Directory('${base.path}/proj').createSync(recursive: true);

      await expectLater(
        NoScheduleMipgenService().generateMips(session, project.id!, false),
        throwsA(
          isA<ArgumentException>().having(
            (e) => e.message,
            'message',
            'The SNP set "hg19 panel" is for a different genome build. Pick '
                'another one, or none, and try again.',
          ),
        ),
      );
      expect(
        fake.startCalls.where((c) => c.executable == 'mipgen-exe'),
        isEmpty,
      );
    }, tags: ['unit']);
  });

  withServerpod('MipgenService.mipgenIsFinished', (sessionBuilder, endpoints) {
    setUp(fake.reset);
    var session = sessionBuilder.build();
    final mipgenService = sl<MipgenService>();

    /// Seeds an active project and, when asked, the output of a run.
    ///
    /// ⚠️ `withProgress: true` writes a *complete* run: a progress file that
    /// reaches mipgen's own completion marker and a design whose rows all carry
    /// their twenty fields. It used to write the single line `done`, which is
    /// what a run cut short leaves behind — so every test here that meant
    /// "finished successfully" was in fact asserting success on the exact
    /// output [MipgenService.designProblem] now refuses.
    Future<({int id, String dir})> prepare({
      required bool withProgress,
      String? progress,
      String? pickedMips,
    }) async {
      final base = createTempDir('finish');
      await overrideSettingsDirs(session, projectDir: base.path);
      final project = await seedProject(
        session,
        name: 'demo',
        options: 1,
        folderName: 'proj',
        pid: 999,
        active: true,
        started: DateTime.now().subtract(const Duration(minutes: 1)),
      );
      final dir = '${base.path}/proj';
      Directory(dir).createSync(recursive: true);
      if (withProgress) {
        File(
          '$dir/run.progress.txt',
        ).writeAsStringSync(progress ?? completeProgress);
        File(
          '$dir/demo.$pickedMipsSuffix',
        ).writeAsStringSync(pickedMips ?? completeDesign);
      }
      return (id: project.id!, dir: dir);
    }

    test('records failure and finalizes when progress is empty', () async {
      final p = await prepare(withProgress: false);
      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );
      final project = await ProjectService().getProject(session, p.id);
      // With no log to read, it says so and points at the file to look for,
      // rather than repeating a bare "failed".
      expect(project.error, contains('MIP generation failed'));
      expect(project.error, contains(mipgenLogName));
      expect(project.active, isFalse);
      expect(project.pid, 0);
      // ⚠️ The ending is recorded too. Without it the app read this project as
      // "Ready to run" and never showed the error: the deployed hg38
      // KAT2B/ANKRD11/FLT4 run went back to the BED step with no message.
      expect(project.completedIn, isNotNull);
    }, tags: ['unit']);

    test('a failure reports what mipgen actually said', () async {
      // ⚠️ The whole point. "MIP generation failed" used to be the entire
      // diagnosis for every kind of failure, so a run that died explaining
      // exactly what was wrong was indistinguishable from one that vanished.
      final p = await prepare(withProgress: false);
      File('${p.dir}/$mipgenLogName').writeAsStringSync(
        '-trf off\n'
        '[mipgen] feature #1\n'
        '[mipgen] feature #2\n'
        'could not open snp file: no index found\n',
      );

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final project = await ProjectService().getProject(session, p.id);
      expect(project.error, contains('no index found'));
      // Its own progress chatter is dropped, or the "reason" would just be the
      // last feature number it reached.
      expect(project.error, isNot(contains('feature #')));
    }, tags: ['unit']);

    test(
      'a very long complaint is truncated rather than stored whole',
      () async {
        final p = await prepare(withProgress: false);
        File('${p.dir}/$mipgenLogName').writeAsStringSync('x' * 5000);

        await mipgenService.mipgenIsFinished(
          session,
          await ProjectService().getProject(session, p.id),
        );

        final project = await ProjectService().getProject(session, p.id);
        expect(project.error.length, lessThan(500));
      },
      tags: ['unit'],
    );

    test('finalizes successfully and generates the UCSC track', () async {
      final p = await prepare(withProgress: true);
      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );
      final project = await ProjectService().getProject(session, p.id);
      expect(project.error, '');
      expect(project.active, isFalse);
      expect(project.pid, 0);
      expect(project.completedIn, isNotNull);
      // The UCSC track was written beside the design.
      expect(
        File('${p.dir}/demo.$pickedMipsSuffix$ucscTrackSuffix').existsSync(),
        isTrue,
      );
    }, tags: ['unit']);

    test('a failed UCSC track is a warning, not a failed project', () async {
      // ⚠️ This asserted the opposite until now: `project.error` contained
      // "MIP generation failed". But `withProgress: true` means the MIPs were
      // designed and are on disk — the only thing that went wrong is the track
      // file generated *after* them. Reporting that as a failed run sends people
      // looking for results they already have.
      final p = await prepare(withProgress: true);
      // A directory where the track file should go makes writing it fail.
      Directory('${p.dir}/demo.$pickedMipsSuffix$ucscTrackSuffix').createSync();

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final project = await ProjectService().getProject(session, p.id);
      expect(project.active, isFalse);
      expect(project.pid, 0);
      expect(project.error, isEmpty);
      expect(project.warning, contains('UCSC track'));
      expect(project.warning, contains('Cannot open file'));
      // Still a completed run.
      expect(project.completedIn, isNotNull);
    }, tags: ['unit']);

    test('a run that produced nothing is still a failure', () async {
      // The distinction only holds if the genuine failure still reports as one.
      final p = await prepare(withProgress: false);

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final project = await ProjectService().getProject(session, p.id);
      expect(project.active, isFalse);
      expect(project.pid, 0);
      expect(project.error, contains('MIP generation failed'));
      expect(project.warning, isEmpty);
    }, tags: ['unit']);

    test('a design cut short is a failed project, not a complete one', () async {
      // ⚠️ The bug this check exists for. Everything here says success by the
      // old test — mipgen is gone, a progress file is there and reaches its own
      // completion marker — and the design is still missing a field off its
      // last row, because the run was killed while writing it.
      final p = await prepare(withProgress: true, pickedMips: truncatedDesign);

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final project = await ProjectService().getProject(session, p.id);
      expect(project.active, isFalse);
      expect(project.pid, 0);
      expect(project.error, contains('should not be used'));
      // Says which row, so the file can be opened at the same place.
      expect(project.error, contains('row 3'));
      // ⚠️ And it says what to do about it. The tile and the email show this
      // string and nothing else, so a diagnosis with no next step strands the
      // reader.
      expect(project.error, contains('Generate the MIPs again'));
      expect(project.error, contains(mipgenLogName));
      // ⚠️ And it is a *failure*, not a warning about the track. Reporting this
      // as "the MIPs were designed, but the UCSC track could not be built" is
      // exactly how an incomplete design went unnoticed.
      expect(project.warning, isEmpty);
    }, tags: ['unit']);

    test('an incomplete design gets no UCSC track', () async {
      // No point, and worse than no point: the track would be built from the
      // same truncated file, so it fails too and its complaint is what people
      // see instead of the real one.
      final p = await prepare(withProgress: true, pickedMips: truncatedDesign);

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      expect(
        File('${p.dir}/demo.$pickedMipsSuffix$ucscTrackSuffix').existsSync(),
        isFalse,
      );
    }, tags: ['unit']);

    test('a failing cleanup still finishes the run', () async {
      // The byproduct cleanup ran in front of the `try`, so a project folder
      // that had gone threw past the `finally`: `active` stayed true with
      // nothing polling it, holding a run slot for good.
      final p = await prepare(withProgress: false);
      final project = await ProjectService().getProject(session, p.id);
      await Project.db.updateRow(
        session,
        project..cleanup = true,
        columns: (t) => [t.cleanup],
      );
      Directory(p.dir).deleteSync(recursive: true);

      await mipgenService.mipgenIsFinished(session, project);

      final reloaded = await ProjectService().getProject(session, p.id);
      expect(reloaded.active, isFalse);
      expect(reloaded.pid, 0);
      expect(reloaded.error, isNotEmpty);
      expect(reloaded.completedIn, isNotNull);
    }, tags: ['unit']);

    test('finishing keeps what the user changed meanwhile', () async {
      // The finish path wrote back the whole row it had read before the
      // cleanup, the size count and the checks, reverting a share link (or
      // Keep longer, or the notification switch) set in the meantime.
      final p = await prepare(withProgress: true);
      sl.registerSingleton<FileService>(
        SharingWhileSizingFileService(session, p.id),
      );
      addTearDown(() => sl.registerSingleton<FileService>(FileService()));

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final project = await ProjectService().getProject(session, p.id);
      expect(project.active, isFalse);
      expect(project.error, '');
      expect(project.shareToken, 'shared-meanwhile');
    }, tags: ['unit']);

    test('a re-run that dies at once is not judged by the last run', () async {
      // mipgen truncates its progress file only once it is past its own
      // start-up checks. A run that died before that left the previous run's
      // complete design in place, and the finish path read it: "complete",
      // with the old MIPs, instead of mipgen's own complaint.
      final p = await prepare(withProgress: true);
      final base = Directory(p.dir).parent.path;
      await overrideSettingsDirs(
        session,
        projectDir: base,
        mipgenExecutable: 'mipgen-exe',
      );
      final options = await seedOptions(session);
      final genome = await seedGenome(
        session,
        name: 'hg38',
        fastaPath: '/data/hg38.fa',
      );
      final project = await ProjectService().getProject(session, p.id);
      await Project.db.updateRow(
        session,
        project
          ..active = false
          ..pid = 0
          ..options = options.id!
          ..genome = genome.id,
      );
      File(
        '${p.dir}/demo.$pickedMipsSuffix$ucscTrackSuffix',
      ).writeAsStringSync('track name=old\n');
      fake.startOutput = 'sh: 1: bwa: not found\n';

      await NoScheduleMipgenService().generateMips(session, p.id, false);
      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final reloaded = await ProjectService().getProject(session, p.id);
      expect(reloaded.active, isFalse);
      expect(reloaded.error, contains('bwa: not found'));
      expect(File('${p.dir}/demo.$pickedMipsSuffix').existsSync(), isFalse);
      expect(
        File('${p.dir}/demo.$pickedMipsSuffix$ucscTrackSuffix').existsSync(),
        isFalse,
      );
    }, tags: ['unit']);

    test('a run that stopped before picking is a failed project', () async {
      // The other ending: the file mipgen wrote is intact as far as it goes,
      // and only its progress file shows it never reached the end.
      final p = await prepare(
        withProgress: true,
        progress: interruptedProgress,
      );

      await mipgenService.mipgenIsFinished(
        session,
        await ProjectService().getProject(session, p.id),
      );

      final project = await ProjectService().getProject(session, p.id);
      expect(project.active, isFalse);
      expect(project.error, contains('interrupted before it finished'));
      expect(project.error, contains('Generate the MIPs again'));
      expect(
        File('${p.dir}/demo.$pickedMipsSuffix$ucscTrackSuffix').existsSync(),
        isFalse,
      );
    }, tags: ['unit']);
  });
}
