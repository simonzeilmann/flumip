import 'dart:io';

import 'package:flumip_server/src/services/process_runner.dart';
import 'package:flumip_server/src/services/usage_service.dart';
import 'package:test/test.dart';

import '../support/fake_process_runner.dart';
import '../support/temp_dir.dart';

/// `df -P -k` as GNU coreutils prints it, for one directory.
String dfOutput({
  String filesystem = '/dev/nvme0n1p2',
  int totalKb = 71103116,
  int usedKb = 64402656,
  int availableKb = 3592148,
  String mountPoint = '/',
}) =>
    'Filesystem     1024-blocks     Used Available Capacity Mounted on\n'
    '$filesystem $totalKb $usedKb $availableKb 95% $mountPoint\n';

void main() {
  group('parseDf', () {
    test('reads GNU output in bytes', () {
      final line = parseDf(dfOutput())!;
      expect(line.filesystem, '/dev/nvme0n1p2');
      expect(line.totalBytes, 71103116 * 1024);
      expect(line.usedBytes, 64402656 * 1024);
      expect(line.availableBytes, 3592148 * 1024);
      expect(line.mountPoint, '/');
    }, tags: ['unit']);

    test('keeps a mount point with spaces in it', () {
      final line = parseDf(dfOutput(mountPoint: '/mnt/lab data/flumip'))!;
      expect(line.mountPoint, '/mnt/lab data/flumip');
    }, tags: ['unit']);

    test('reads a network share as its source', () {
      final line = parseDf(
        dfOutput(filesystem: '//nas.example/genomes', mountPoint: '/srv/g'),
      )!;
      expect(line.filesystem, '//nas.example/genomes');
      expect(line.mountPoint, '/srv/g');
    }, tags: ['unit']);

    test('nothing to read is null, not a zero-sized disk', () {
      expect(parseDf(''), isNull);
      expect(
        parseDf('Filesystem 1024-blocks Used Available Capacity\n'),
        isNull,
      );
    }, tags: ['unit']);
  });

  group('diskUsage', () {
    late FakeProcessRunner runner;
    late UsageService service;

    setUp(() {
      runner = FakeProcessRunner();
      service = UsageService(runner: runner);
    });

    test('directories on one file system share one entry', () async {
      final a = createTempDir().path;
      final b = createTempDir().path;
      runner.stubRun('df', stdout: dfOutput());

      final disks = await service.diskUsage({'Projects': a, 'Genomes': b});

      expect(disks, hasLength(1));
      expect(disks.single.directories, ['Projects', 'Genomes']);
      expect(disks.single.paths, [a, b]);
      expect(disks.single.availableBytes, 3592148 * 1024);
      expect(disks.single.error, isNull);
    }, tags: ['unit']);

    test('directories on different file systems get one entry each', () async {
      final a = createTempDir().path;
      final b = createTempDir().path;
      runner.runHandler = (executable, arguments) => ProcessResult(
        0,
        0,
        arguments.last == a
            ? dfOutput()
            : dfOutput(filesystem: 'nas:/genomes', mountPoint: '/srv/genomes'),
        '',
      );

      final disks = await service.diskUsage({'Projects': a, 'Genomes': b});

      expect(disks.map((d) => d.mountPoint), ['/', '/srv/genomes']);
    }, tags: ['unit']);

    test('⚠️ asks df with a deadline, in POSIX format', () async {
      // A hung network mount would otherwise hold the settings tab open for
      // as long as the mount stays hung.
      final a = createTempDir().path;
      runner.stubRun('df', stdout: dfOutput());

      await service.diskUsage({'Projects': a});

      final call = runner.lastFor('df')!;
      expect(call.arguments, ['-P', '-k', a]);
      expect(call.timeout, UsageService.dfTimeout);
    }, tags: ['unit']);

    test('a missing directory is reported, and df is not asked', () async {
      final disks = await service.diskUsage({
        'Custom SNP sets': '/no/such/flumip/dir',
      });

      expect(disks.single.error, 'The directory does not exist.');
      expect(disks.single.paths, ['/no/such/flumip/dir']);
      expect(runner.invocations, isEmpty);
    }, tags: ['unit']);

    test('a failure lists after the disks that could be measured', () async {
      final a = createTempDir().path;
      runner.stubRun('df', stdout: dfOutput());

      final disks = await service.diskUsage({
        'Projects': '/no/such/flumip/dir',
        'Genomes': a,
      });

      expect(disks.map((d) => d.directories.single), ['Genomes', 'Projects']);
    }, tags: ['unit']);

    test('a hanging df is reported as such', () async {
      final a = createTempDir().path;
      runner.runError = ProcessTimeoutException(
        'df',
        UsageService.dfTimeout,
        '',
      );

      final disks = await service.diskUsage({'Projects': a});

      expect(disks.single.error, contains('network mount'));
    }, tags: ['unit']);

    test('df failing says what df said', () async {
      final a = createTempDir().path;
      runner.stubRun(
        'df',
        exitCode: 1,
        stderr: "df: '$a': Permission denied\n",
      );

      final disks = await service.diskUsage({'Projects': a});

      expect(disks.single.error, contains('Permission denied'));
    }, tags: ['unit']);

    test('no df at all is said plainly', () async {
      final a = createTempDir().path;
      runner.runError = ToolUnavailableException('df', 'not found');

      final disks = await service.diskUsage({'Projects': a});

      expect(disks.single.error, contains('not installed'));
    }, tags: ['unit']);

    test(
      'an empty path is not configured, not the current directory',
      () async {
        final disks = await service.diskUsage({'Projects': '  '});

        expect(disks.single.error, 'No directory is configured.');
        expect(runner.invocations, isEmpty);
      },
      tags: ['unit'],
    );
  });
}
