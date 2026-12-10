import 'dart:io';

import 'package:flumip_server/service_locator.dart';
import 'package:flumip_server/src/generated/protocol.dart';
import 'package:flumip_server/src/services/file_service.dart';
import 'package:flumip_server/src/services/genome_service.dart';
import 'package:serverpod/serverpod.dart';
import 'package:test/test.dart';

import '../integration/test_tools/serverpod_test_tools.dart';
import '../support/fake_process_runner.dart';
import '../support/matchers.dart';
import '../support/seed.dart';
import '../support/temp_dir.dart';

/// GenomeService with future-call scheduling stubbed so indexFasta can be
/// tested without the serverpod future-call machinery.
class NoScheduleGenomeService extends GenomeService {
  @override
  Future<void> scheduleIndexProgressCheck(
    Session session,
    Genome genome,
  ) async {}
}

// Single shared fake registered once (see mipgen_service_test.dart for why).
final fake = FakeProcessRunner();

/// [FileService] that runs [beforeSize] the first time it is asked for the size
/// of [path], standing in for an edit that lands during a long directory walk.
class HookedFileService extends FileService {
  HookedFileService(this.path, this.beforeSize);

  final String path;
  Future<void> Function()? beforeSize;

  @override
  Future<int> getDirSize(String dirPath) async {
    final hook = beforeSize;
    if (dirPath == path && hook != null) {
      beforeSize = null;
      await hook();
    }
    return super.getDirSize(dirPath);
  }
}

/// A genome tree whose FASTA directory holds only what a failed `bwa index`
/// leaves behind. Returns the genome folder.
String writeHalfIndexedGenome(String genomeDir) {
  final hg38 = '$genomeDir/human/hg38';
  Directory('$hg38/fa').createSync(recursive: true);
  File('$hg38/refGene.txt').writeAsStringSync('gene\n');
  File('$hg38/fa/hg38.fa').writeAsStringSync('>chr1\nACGT\n');
  for (final ext in ['.fa.pac', '.fa.ann', '.fa.amb']) {
    File('$hg38/fa/hg38$ext').writeAsStringSync('x');
  }
  return hg38;
}

/// Writes the five bwa index files (plus the .fa) into [faDir].
void writeIndexedFa(String faDir) {
  Directory(faDir).createSync(recursive: true);
  File('$faDir/hg38.fa').writeAsStringSync('>chr1\nACGT\n');
  for (final ext in ['.fa.amb', '.fa.pac', '.fa.sa', '.fa.bwt', '.fa.ann']) {
    File('$faDir/hg38$ext').writeAsStringSync('x');
  }
}

void main() {
  withServerpod('GenomeService.indexFasta', (sessionBuilder, endpoints) {
    setup(processRunner: fake);
    setUp(fake.reset);
    var session = sessionBuilder.build();

    test('indexFasta starts bwa and records the pid', () async {
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/data/hg38/fa/hg38.fa',
      );
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout: '321 bwa index /data/hg38/fa/hg38.fa\n',
      );
      await NoScheduleGenomeService().indexFasta(session, genome.id!);
      final reloaded = await GenomeService().getGenome(session, genome.id!);
      expect(reloaded.indexing, isTrue);
      expect(reloaded.indexPID, 321);
      final started = fake.startCalls.firstWhere((c) => c.executable == 'bwa');
      expect(started.arguments, ['index', '/data/hg38/fa/hg38.fa']);
    }, tags: ['unit']);

    test('⚠️ the pid is looked for again when bwa has not shown up '
        'yet', () async {
      // bwa is started through /bin/sh, and a look made before the shell has
      // exec'd it finds nothing. One look stored pid 0, which the check a
      // minute later read as "finished" while bwa went on for hours.
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/data/hg38/fa/hg38.fa',
      );
      var looks = 0;
      fake.runHandler = (executable, arguments) {
        if (executable != 'pgrep') return null;
        looks++;
        return looks < 3
            ? ProcessResult(0, 1, '', '')
            : ProcessResult(0, 0, '321 bwa index /data/hg38/fa/hg38.fa\n', '');
      };

      final service = NoScheduleGenomeService()
        ..pidLookupInterval = Duration.zero;
      await service.indexFasta(session, genome.id!);

      final reloaded = await GenomeService().getGenome(session, genome.id!);
      expect(looks, 3);
      expect(reloaded.indexPID, 321);
    }, tags: ['unit']);

    test('a bwa that never shows up is recorded as pid 0 after the last '
        'look', () async {
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/data/hg38/fa/hg38.fa',
      );
      fake.stubRun('pgrep', exitCode: 1);

      final service = NoScheduleGenomeService()
        ..pidLookupInterval = Duration.zero
        ..pidLookupAttempts = 4;
      await service.indexFasta(session, genome.id!);

      final reloaded = await GenomeService().getGenome(session, genome.id!);
      expect(fake.runCalls.where((c) => c.executable == 'pgrep').length, 4);
      expect(reloaded.indexing, isTrue);
      expect(reloaded.indexPID, 0);
    }, tags: ['unit']);

    test("⚠️ a design's bwa on the same FASTA is not taken for the "
        'index', () async {
      // The bare FASTA path is on the command line of every `bwa aln` mipgen
      // runs against this genome; only ` index <fasta>` is the build.
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/data/hg38/fa/hg38.fa',
      );
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout:
            '77 bwa aln -t 4 /data/hg38/fa/hg38.fa reads.fq\n'
            '321 bwa index /data/hg38/fa/hg38.fa\n',
      );

      await NoScheduleGenomeService().indexFasta(session, genome.id!);

      final reloaded = await GenomeService().getGenome(session, genome.id!);
      expect(reloaded.indexPID, 321);
    }, tags: ['unit']);

    test('⚠️ an edit made while bwa is being started is not '
        'reverted', () async {
      // The row is read before bwa is started and its pid looked for, and all
      // of it used to be written back.
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/data/hg38/fa/hg38.fa',
      );
      fake.stubRun(
        'pgrep',
        exitCode: 0,
        stdout: '321 bwa index /data/hg38/fa/hg38.fa\n',
      );
      fake.whileRunning = (executable) async {
        fake.whileRunning = null;
        await GenomeService().updateGenome(
          session,
          genome.id!,
          genome.copyWith(active: !genome.active, description: 'edited'),
        );
      };

      await NoScheduleGenomeService().indexFasta(session, genome.id!);

      final reloaded = await GenomeService().getGenome(session, genome.id!);
      expect(reloaded.description, 'edited');
      expect(reloaded.active, !genome.active);
      expect(reloaded.indexing, isTrue);
      expect(reloaded.indexPID, 321);
    }, tags: ['unit']);

    test('indexFasta throws for a missing genome', () async {
      expect(
        () => NoScheduleGenomeService().indexFasta(session, -1),
        throwsMessage('This genome no longer exists.'),
      );
    }, tags: ['unit']);

    test('indexFasta throws when already indexed', () async {
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/x.fa',
        indexed: true,
      );
      expect(
        () => NoScheduleGenomeService().indexFasta(session, genome.id!),
        throwsMessage('is already indexed'),
      );
    }, tags: ['unit']);

    test('indexFasta throws when already indexing', () async {
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
        fastaPath: '/x.fa',
        indexing: true,
      );
      expect(
        () => NoScheduleGenomeService().indexFasta(session, genome.id!),
        throwsMessage('is already being indexed'),
      );
    }, tags: ['unit']);

    test('indexFasta throws when the genome has no fasta path', () async {
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: '/data/hg38',
      );
      expect(
        () => NoScheduleGenomeService().indexFasta(session, genome.id!),
        throwsMessage('has no sequence file on this server'),
      );
    }, tags: ['unit']);
  });

  withServerpod('GenomeService.indexIsFinished', (sessionBuilder, endpoints) {
    var session = sessionBuilder.build();
    final genomeService = GenomeService();

    test('marks indexed when all bwa index files are present', () async {
      final base = createTempDir('idxfin');
      writeIndexedFa('${base.path}/fa');
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: base.path,
        indexing: true,
        indexPID: 5,
      );
      await genomeService.indexIsFinished(session, genome);
      final reloaded = await genomeService.getGenome(session, genome.id!);
      expect(reloaded.indexed, isTrue);
      expect(reloaded.indexResults, 0);
      expect(reloaded.indexing, isFalse);
      expect(reloaded.indexPID, 0);
    }, tags: ['unit']);

    test('marks failure when the index files are missing', () async {
      final base = createTempDir('idxfin');
      Directory('${base.path}/fa').createSync(recursive: true);
      File('${base.path}/fa/hg38.fa').writeAsStringSync('>chr1\n');
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: base.path,
        indexing: true,
      );
      await genomeService.indexIsFinished(session, genome);
      final reloaded = await genomeService.getGenome(session, genome.id!);
      expect(reloaded.indexed, isFalse);
      expect(reloaded.indexResults, 1);
      expect(reloaded.indexing, isFalse);
    }, tags: ['unit']);
    test('⚠️ a file that only contains an index suffix does not '
        'count', () async {
      // The listing's `toString()` used to be searched for the suffixes, so
      // `hg38.fa.sa.tmp` — a build still being written — stood in for
      // `hg38.fa.sa`.
      final base = createTempDir('idxfin');
      Directory('${base.path}/fa').createSync(recursive: true);
      File('${base.path}/fa/hg38.fa').writeAsStringSync('>chr1\n');
      for (final ext in ['.fa.amb', '.fa.pac', '.fa.bwt', '.fa.ann']) {
        File('${base.path}/fa/hg38$ext').writeAsStringSync('x');
      }
      File('${base.path}/fa/hg38.fa.sa.tmp').writeAsStringSync('x');
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: base.path,
        indexing: true,
      );

      await genomeService.indexIsFinished(session, genome);

      final reloaded = await genomeService.getGenome(session, genome.id!);
      expect(reloaded.indexed, isFalse);
      expect(reloaded.indexResults, 1);
    }, tags: ['unit']);

    test('⚠️ an edit made since the row was read is not reverted', () async {
      final base = createTempDir('idxfin');
      writeIndexedFa('${base.path}/fa');
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: base.path,
        indexing: true,
        indexPID: 5,
      );
      await genomeService.updateGenome(
        session,
        genome.id!,
        genome.copyWith(active: !genome.active, description: 'edited'),
      );

      // Handed the row as it was before the edit.
      await genomeService.indexIsFinished(session, genome);

      final reloaded = await genomeService.getGenome(session, genome.id!);
      expect(reloaded.description, 'edited');
      expect(reloaded.active, !genome.active);
      expect(reloaded.indexed, isTrue);
      expect(reloaded.indexing, isFalse);
    }, tags: ['unit']);
  });

  withServerpod('GenomeService.deleteFastaIndex', (sessionBuilder, endpoints) {
    var session = sessionBuilder.build();
    final genomeService = GenomeService();

    test('deletes the bwa index files but keeps the fasta', () async {
      final base = createTempDir('delidx');
      writeIndexedFa('${base.path}/fa');
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: base.path,
        indexed: true,
      );
      await genomeService.deleteFastaIndex(session, genome.id!);
      expect(File('${base.path}/fa/hg38.fa').existsSync(), isTrue);
      expect(File('${base.path}/fa/hg38.fa.amb').existsSync(), isFalse);
      expect(File('${base.path}/fa/hg38.fa.bwt').existsSync(), isFalse);
      final reloaded = await genomeService.getGenome(session, genome.id!);
      expect(reloaded.indexed, isFalse);
    }, tags: ['unit']);

    test('throws when the genome is not indexed', () async {
      final base = createTempDir('delidx');
      Directory('${base.path}/fa').createSync(recursive: true);
      final genome = await seedGenome(
        session,
        name: 'hg38',
        path: base.path,
        indexed: false,
      );
      expect(
        () => genomeService.deleteFastaIndex(session, genome.id!),
        throwsMessage('has no index to remove'),
      );
    }, tags: ['unit']);
  });

  withServerpod('GenomeService.collectGenomes', (sessionBuilder, endpoints) {
    setup(processRunner: fake);
    var session = sessionBuilder.build();
    final genomeService = GenomeService();

    test(
      'discovers a genome tree with reference, fasta index and snp',
      () async {
        final base = createTempDir('collect');
        final genomeDir = '${base.path}/genomes';
        final hg38 = '$genomeDir/human/hg38';
        Directory(hg38).createSync(recursive: true);
        File('$hg38/refGene.txt').writeAsStringSync('gene\n');
        writeIndexedFa('$hg38/fa');
        final snpDir = '$hg38/snp/00-common';
        Directory(snpDir).createSync(recursive: true);
        File('$snpDir/common.vcf.gz').writeAsStringSync('v');
        File('$snpDir/common.vcf.gz.tbi').writeAsStringSync('t');
        await overrideSettingsDirs(session, genomeDir: genomeDir);

        await genomeService.collectGenomes(session);

        final genomes = await genomeService.getAllGenomes(session);
        expect(genomes.length, 1);
        final g = genomes.single;
        expect(g.name, 'hg38');
        expect(g.category, 'human');
        expect(g.indexed, isTrue);
        expect(g.refPath, endsWith('refGene.txt'));
        expect(g.fastaPath, endsWith('hg38.fa'));
        final snps = await genomeService.getAllSnps(session);
        expect(snps.length, 1);
        expect(snps.single.name, '00-common');
        // The link lives on the SNP now, not in a list on the genome.
        expect(snps.single.genome, g.id);
      },
      tags: ['unit'],
    );

    test('⚠️ leftover files from a failed bwa index do not mark it '
        'indexing', () async {
      // The scan used to set `indexing` from any bwa output at all, which is
      // exactly what a failed build leaves. With no poller to clear it,
      // indexFasta and deleteFastaIndex then refused the genome for good.
      final base = createTempDir('collect');
      final genomeDir = '${base.path}/genomes';
      writeHalfIndexedGenome(genomeDir);
      await overrideSettingsDirs(session, genomeDir: genomeDir);

      // The first scan creates the row, the second is the one that reads an
      // existing genome's files.
      await genomeService.collectGenomes(session);
      await genomeService.collectGenomes(session);

      final g = (await genomeService.getAllGenomes(session)).single;
      expect(g.indexing, isFalse);
      expect(g.indexed, isFalse);
    }, tags: ['unit']);

    test('a genome stranded at indexing with no bwa running is '
        'settled', () async {
      // Rows the old scan already left stuck on real installs.
      fake.reset();
      final base = createTempDir('collect');
      final genomeDir = '${base.path}/genomes';
      writeHalfIndexedGenome(genomeDir);
      await overrideSettingsDirs(session, genomeDir: genomeDir);
      await genomeService.collectGenomes(session);
      final stuck = (await genomeService.getAllGenomes(session)).single;
      await Genome.db.updateRow(
        session,
        stuck
          ..indexing = true
          ..indexPID = 0,
      );

      await genomeService.collectGenomes(session);

      final g = (await genomeService.getAllGenomes(session)).single;
      expect(g.indexing, isFalse);
      expect(g.indexed, isFalse);
      expect(g.indexResults, 1, reason: 'reported as a failed build');
    }, tags: ['unit']);

    test(
      '⚠️ a genome whose bwa index is still running is left alone',
      () async {
        fake.reset();
        final base = createTempDir('collect');
        final genomeDir = '${base.path}/genomes';
        writeHalfIndexedGenome(genomeDir);
        await overrideSettingsDirs(session, genomeDir: genomeDir);
        await genomeService.collectGenomes(session);
        final live = (await genomeService.getAllGenomes(session)).single;
        await Genome.db.updateRow(
          session,
          live
            ..indexing = true
            ..indexPID = 321,
        );
        fake.stubRun(
          'ps',
          exitCode: 0,
          stdout: 'bwa bwa index ${live.fastaPath}\n',
        );

        await genomeService.collectGenomes(session);

        final g = (await genomeService.getAllGenomes(session)).single;
        expect(g.indexing, isTrue);
        expect(g.indexPID, 321);
      },
      tags: ['unit'],
    );

    test('⚠️ an edit made during the size walk is not reverted', () async {
      // `getDirSize` over a genome tree can take minutes, and the scan wrote
      // back the whole row it loaded before it.
      final base = createTempDir('collect');
      final genomeDir = '${base.path}/genomes';
      final hg38 = '$genomeDir/human/hg38';
      Directory(hg38).createSync(recursive: true);
      File('$hg38/refGene.txt').writeAsStringSync('gene\n');
      writeIndexedFa('$hg38/fa');
      await overrideSettingsDirs(session, genomeDir: genomeDir);
      await genomeService.collectGenomes(session);
      final g = (await genomeService.getAllGenomes(session)).single;

      sl.registerSingleton<FileService>(
        HookedFileService(hg38, () async {
          await genomeService.updateGenome(
            session,
            g.id!,
            g.copyWith(active: !g.active, description: 'edited meanwhile'),
          );
        }),
      );
      try {
        await genomeService.collectGenomes(session);
      } finally {
        sl.registerSingleton<FileService>(FileService());
      }

      final after = await genomeService.getGenome(session, g.id!);
      expect(after.description, 'edited meanwhile');
      expect(after.active, !g.active);
      expect(after.indexed, isTrue);
    }, tags: ['unit']);

    test('⚠️ only the folders called exactly fa and snp are read as '
        'such', () async {
      // The scan asked `endsWith("fa")` / `endsWith("snp")`, so these two
      // neighbours were read as the FASTA folder and an SNP folder: whichever
      // the listing returned last supplied the FASTA path, the genome read as
      // indexed from an index that is not its own, and `dbsnp` became SNP sets.
      final base = createTempDir('collect');
      final genomeDir = '${base.path}/genomes';
      final hg38 = '$genomeDir/human/hg38';
      Directory('$hg38/fa').createSync(recursive: true);
      File('$hg38/refGene.txt').writeAsStringSync('gene\n');
      File('$hg38/fa/hg38.fa').writeAsStringSync('>chr1\nACGT\n');
      writeIndexedFa('$hg38/old_fa');
      final stray = '$hg38/dbsnp/build151';
      Directory(stray).createSync(recursive: true);
      File('$stray/all.vcf.gz').writeAsStringSync('v');
      File('$stray/all.vcf.gz.tbi').writeAsStringSync('t');
      await overrideSettingsDirs(session, genomeDir: genomeDir);

      // Twice: once creating the genome, once as the re-scan of a known one.
      await genomeService.collectGenomes(session);
      await genomeService.collectGenomes(session);

      final g = (await genomeService.getAllGenomes(session)).single;
      expect(g.fastaPath, '$hg38/fa/hg38.fa');
      expect(g.indexed, isFalse);
      expect(g.snpFolder, isNull);
      expect(await genomeService.getAllSnps(session), isEmpty);
    }, tags: ['unit']);

    test('throws when the genome directory does not exist', () async {
      await overrideSettingsDirs(session, genomeDir: '/does/not/exist/xyz');
      expect(
        () => genomeService.collectGenomes(session),
        throwsMessage('The genome library is not set up'),
      );
    }, tags: ['unit']);
  });
}
