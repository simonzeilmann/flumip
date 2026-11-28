import 'dart:io';
import 'dart:typed_data';

import 'package:flumip_server/src/services/snp_service.dart';
import 'package:flumip_server/src/services/vcf_check.dart';
import 'package:test/test.dart';

import '../support/bgzf.dart';
import '../support/temp_dir.dart';

const _header =
    '##fileformat=VCFv4.2\n'
    '#CHROM\tPOS\tID\tREF\tALT\tQUAL\tFILTER\tINFO\n';

void main() {
  File write(List<int> bytes) =>
      File('${createTempDir('flumip_vcf').path}/panel.vcf.gz')
        ..writeAsBytesSync(bytes);

  Future<String?> check(
    String text, {
    int blockBytes = 60000,
    VcfCheckLimits limits = const VcfCheckLimits(),
  }) => vcfContentProblem(
    write(bgzfOf(text, blockBytes: blockBytes)),
    limits: limits,
  );

  group('a VCF that is accepted', () {
    test('an ordinary one', () async {
      expect(await check(validVcf), isNull);
    }, tags: ['unit']);

    test('one with a header and no records', () async {
      expect(await check(_header), isNull);
    }, tags: ['unit']);

    test('one whose last line has no newline', () async {
      expect(await check('${_header}chr1\t5\t.\tA\tC\t.\t.\t.'), isNull);
    }, tags: ['unit']);

    test('one with Windows line endings', () async {
      expect(await check(validVcf.replaceAll('\n', '\r\n')), isNull);
    }, tags: ['unit']);

    test('one with sample columns after the eight', () async {
      expect(
        await check(
          '##fileformat=VCFv4.2\n'
          '#CHROM\tPOS\tID\tREF\tALT\tQUAL\tFILTER\tINFO\tFORMAT\tS1\n'
          'chr1\t5\t.\tA\tC\t.\t.\t.\tGT\t0/1\n',
        ),
        isNull,
      );
    }, tags: ['unit']);

    // ⚠️ The state of a line lives between blocks, and this is the test that
    // would notice if it did not: every line here is cut several times.
    test('one whose lines straddle blocks', () async {
      for (final blockBytes in [1, 7, 16, 17, 64]) {
        expect(
          await check(validVcf, blockBytes: blockBytes),
          isNull,
          reason: 'blocks of $blockBytes',
        );
      }
    }, tags: ['unit']);

    test('one with an empty block in the middle', () async {
      final file = write([
        ...bgzfBlock(_header.codeUnits),
        ...SnpService.bgzfEofMarker,
        ...bgzfBlock('chr1\t5\t.\tA\tC\t.\t.\t.\n'.codeUnits),
        ...SnpService.bgzfEofMarker,
      ]);
      expect(await vcfContentProblem(file), isNull);
    }, tags: ['unit']);
  });

  group('contents that are not a VCF', () {
    Future<void> refused(String text, String because) async {
      for (final blockBytes in [60000, 5]) {
        expect(
          await check(text, blockBytes: blockBytes),
          allOf(contains('does not read as a VCF'), contains(because)),
          reason: 'blocks of $blockBytes',
        );
      }
    }

    test('something else entirely', () async {
      await refused('#!/bin/sh\nrm -rf /\n', 'first line');
    }, tags: ['unit']);

    test('records with no header at all', () async {
      await refused('chr1\t5\t.\tA\tC\t.\t.\t.\n', 'first line');
    }, tags: ['unit']);

    test('no #CHROM line', () async {
      await refused('##fileformat=VCFv4.2\n##source=x\n', 'no #CHROM line');
    }, tags: ['unit']);

    test('a record before the #CHROM line', () async {
      await refused(
        '##fileformat=VCFv4.2\nchr1\t5\t.\tA\tC\t.\t.\t.\n',
        'line 2 is a record',
      );
    }, tags: ['unit']);

    test('a # line that is neither metadata nor the column line', () async {
      await refused('##fileformat=VCFv4.2\n#comment\n', 'line 2 starts with #');
    }, tags: ['unit']);

    test('a header line among the records', () async {
      await refused('$_header##late=1\n', 'line 3 is a header line');
    }, tags: ['unit']);

    test('too few columns', () async {
      await refused('${_header}chr1\t5\t.\tA\tC\n', 'line 3 has fewer');
    }, tags: ['unit']);

    test('spaces where the tabs should be', () async {
      await refused('${_header}chr1 5 . A C . . .\n', 'line 3 has fewer');
    }, tags: ['unit']);

    test('a position that is not a number', () async {
      await refused('${_header}chr1\t5x\t.\tA\tC\t.\t.\t.\n', 'position');
      await refused('${_header}chr1\t\t.\tA\tC\t.\t.\t.\n', 'position');
      await refused('${_header}chr1\t-5\t.\tA\tC\t.\t.\t.\n', 'position');
      await refused(
        '${_header}chr1\t99999999999\t.\tA\tC\t.\t.\t.\n',
        'position',
      );
    }, tags: ['unit']);

    test('a chromosome name that is not one', () async {
      await refused('$_header\t5\t.\tA\tC\t.\t.\t.\n', 'chromosome');
      await refused('${_header}ch\u0000r\t5\t.\tA\tC\t.\t.\t.\n', 'chromosome');
      await refused(
        '$_header${'c' * 300}\t5\t.\tA\tC\t.\t.\t.\n',
        'chromosome',
      );
    }, tags: ['unit']);

    test('an empty line', () async {
      await refused('$_header\nchr1\t5\t.\tA\tC\t.\t.\t.\n', 'line 3 is empty');
    }, tags: ['unit']);

    test('nothing at all', () async {
      final file = write(SnpService.bgzfEofMarker);
      expect(await vcfContentProblem(file), contains('empty'));
    }, tags: ['unit']);

    // ⚠️ htslib holds a line in one buffer, so this is the memory limit.
    test('a line longer than the limit, wherever its end is', () async {
      const limits = VcfCheckLimits(maxLineBytes: 2048);
      final long = '${_header}chr1\t5\t.\tA\tC\t.\t.\t${'x' * 4000}\n';
      for (final blockBytes in [60000, 100]) {
        expect(
          await check(long, blockBytes: blockBytes, limits: limits),
          contains('line 3 is longer than 2 KB'),
        );
      }
      // And one that never ends.
      expect(
        await check('$_header${'x' * 4000}', limits: limits),
        contains('longer than'),
      );
      // The same line is fine when it fits.
      expect(await check(long), isNull);
    }, tags: ['unit']);
  });

  group('a file written to be expensive', () {
    test('is refused once it has expanded too far', () async {
      // 2 MB of one repeated record is about 9 KB of upload.
      final bomb = bgzfOf('$_header${'chr1\t5\t.\tA\tC\t.\t.\t.\n' * 100000}');
      expect(bomb.length, lessThan(20000));

      const strict = VcfCheckLimits(maxExpansion: 10, expandedFloor: 1 << 20);
      expect(
        await vcfContentProblem(write(bomb), limits: strict),
        contains('decompresses to more than 1 MB'),
      );
      // The floor is what lets a small repetitive file through.
      expect(await vcfContentProblem(write(bomb)), isNull);
    }, tags: ['unit']);

    test('the limit follows the size of the file', () {
      const limits = VcfCheckLimits();
      expect(limits.maxExpandedFor(1000), 64 * 1024 * 1024);
      expect(limits.maxExpandedFor(10 * 1024 * 1024), 1000 * 1024 * 1024);
    }, tags: ['unit']);

    // ⚠️ 64 KB of deflate can describe 66 MB. BGZF says a block holds 64 KB;
    // the decoder has to be stopped at that, not asked afterwards.
    test('a block that expands past 64 KB is refused', () async {
      final payload = ZLibEncoder(raw: true).convert(Uint8List(8 << 20));
      expect(payload.length, lessThan(60000));
      final file = write([
        ...bgzfBlock(const [], payload: payload, claimedSize: 65536),
        ...SnpService.bgzfEofMarker,
      ]);
      expect(await vcfContentProblem(file), contains('damaged'));
    }, tags: ['unit']);

    test('a check that runs out of time refuses the file', () async {
      expect(
        await check(
          validVcf,
          limits: const VcfCheckLimits(timeout: Duration(microseconds: -1)),
        ),
        contains('too long'),
      );
    }, tags: ['unit']);
  });

  group('a damaged file', () {
    Future<void> damaged(List<int> bytes, {int at = 0}) async {
      expect(
        await vcfContentProblem(write(bytes)),
        contains('the compressed block at byte $at cannot be read'),
      );
    }

    final good = bgzfBlock(validVcf.codeUnits);

    test('filler between two end-of-file blocks', () async {
      // What every other fixture in this suite uses for "a VCF". It passes
      // `vcfProblem`, and is exactly what this check exists to see through.
      await damaged(completeBgzf(filler: 48), at: 28);
    }, tags: ['unit']);

    test('a block that claims more than it holds', () async {
      await damaged([
        ...bgzfBlock(validVcf.codeUnits, claimedSize: validVcf.length + 1),
        ...SnpService.bgzfEofMarker,
      ]);
    }, tags: ['unit']);

    // The decoder reports no error for a stream that just stops.
    test('a block whose compressed data stops early', () async {
      final payload = ZLibEncoder(raw: true).convert(validVcf.codeUnits);
      await damaged([
        ...bgzfBlock(
          validVcf.codeUnits,
          payload: payload.sublist(0, payload.length ~/ 2),
        ),
        ...SnpService.bgzfEofMarker,
      ]);
    }, tags: ['unit']);

    test('a block whose compressed data is noise', () async {
      await damaged([
        ...bgzfBlock(validVcf.codeUnits, payload: List.filled(64, 0xff)),
        ...SnpService.bgzfEofMarker,
      ]);
    }, tags: ['unit']);

    test('a second block that is not one', () async {
      await damaged([
        ...good,
        ...List.filled(40, 0x00),
        ...SnpService.bgzfEofMarker,
      ], at: good.length);
    }, tags: ['unit']);

    test('a block longer than the file', () async {
      await damaged(good.sublist(0, good.length - 10));
    }, tags: ['unit']);

    test('a header with a different extra field', () async {
      // XLEN 8: valid gzip, and not what htslib accepts as BGZF either.
      await damaged([...good]..[10] = 8);
    }, tags: ['unit']);

    test('a few stray bytes after the last block', () async {
      await damaged([
        ...good,
        ...SnpService.bgzfEofMarker,
        1,
        2,
        3,
      ], at: good.length + 28);
    }, tags: ['unit']);

    test('a file that is not there', () async {
      expect(
        await vcfContentProblem(File('/definitely/not/here.vcf.gz')),
        contains('not on disk'),
      );
    }, tags: ['unit']);
  });

  // The two halves of "this check agrees with the real tools": it accepts what
  // bgzip writes, and tabix accepts the fixture the tests above are built on.
  group('against the real tools', () {
    test('a file written by bgzip is accepted', () async {
      final dir = createTempDir('flumip_bgzip');
      final plain = File('${dir.path}/panel.vcf')
        ..writeAsStringSync(
          '$_header${[for (var i = 1; i <= 20000; i++) 'chr1\t$i\trs$i\tA\tC\t.\t.\t.\n'].join()}',
        );
      final zipped = await Process.run('bgzip', [plain.path]);
      expect(zipped.exitCode, 0, reason: '${zipped.stderr}');

      expect(await vcfContentProblem(File('${plain.path}.gz')), isNull);
    }, tags: ['env']);

    test('the fixture these tests use is one tabix indexes', () async {
      final file = write(bgzfOf(validVcf, blockBytes: 40));
      final indexed = await Process.run('tabix', ['-p', 'vcf', file.path]);
      expect(indexed.exitCode, 0, reason: '${indexed.stderr}');
      expect('${indexed.stderr}', isEmpty);
      expect(File('${file.path}.tbi').existsSync(), isTrue);
    }, tags: ['env']);
  });
}
