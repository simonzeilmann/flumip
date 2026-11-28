import 'package:flumip_client/flumip_client.dart';
import 'package:material_ui/material_ui.dart';

import '../format.dart';
import '../ui/theme.dart';
import '../ui/warning_banner.dart';

/// How worried to be about one disk.
enum DiskLevel { ok, warning, critical, unknown }

/// Used from this share upwards, a disk is getting full.
const diskWarningFraction = 0.80;

/// Used from this share upwards, a disk is almost full.
const diskCriticalFraction = 0.90;

/// Less free space than this is critical whatever the share: one genome with
/// its index is about 10 GB, and a design run writes a few GB besides, so a
/// big disk at 89 % can still be out of room for the next import.
const diskCriticalBytes = 5 * 1000 * 1000 * 1000;

/// The share of the disk in use, as `df` counts it: of the space an ordinary
/// process could ever have, not of the raw size, so blocks reserved for root
/// do not make a full disk look like it has room.
double diskUsedFraction(DiskUsageDto disk) {
  final capacity = disk.usedBytes + disk.availableBytes;
  if (capacity <= 0) return 0;
  return (disk.usedBytes / capacity).clamp(0, 1).toDouble();
}

DiskLevel diskLevel(DiskUsageDto disk) {
  if (disk.error != null || disk.totalBytes <= 0) return DiskLevel.unknown;
  final used = diskUsedFraction(disk);
  if (used >= diskCriticalFraction || disk.availableBytes < diskCriticalBytes) {
    return DiskLevel.critical;
  }
  if (used >= diskWarningFraction) return DiskLevel.warning;
  return DiskLevel.ok;
}

/// What to do about [disk], or null when nothing needs doing.
String? diskAdvice(DiskUsageDto disk) => switch (diskLevel(disk)) {
  DiskLevel.critical =>
    'Design runs and genome imports may fail part-way. Delete old '
        'projects, or move a directory to a larger disk.',
  DiskLevel.warning =>
    'A genome with its index needs about 10 GB, a design run a few GB.',
  DiskLevel.unknown => disk.error ?? 'Could not be measured.',
  DiskLevel.ok => null,
};

/// `1,284`: counts are read, not estimated, so they are never abbreviated.
String formatCount(int n) {
  final digits = n.abs().toString();
  final out = StringBuffer(n < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}

String _plural(int n, String one, [String? many]) =>
    '${formatCount(n)} ${n == 1 ? one : (many ?? '${one}s')}';

/// The panel at the top of the settings tab: what the server holds, and how
/// much room is left for more.
///
/// Stateless and free of `client`, like the form below it, so it can be pumped
/// in a test. [SettingsController] does the loading.
class UsageOverview extends StatelessWidget {
  const UsageOverview({
    super.key,
    required this.usage,
    required this.loading,
    required this.error,
    required this.onRefresh,
  });

  final UsageStatsDto? usage;
  final bool loading;
  final String? error;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final usage = this.usage;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 12, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(context, usage),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (error != null) ...[
                    const SizedBox(height: 12),
                    WarningBanner('Usage could not be loaded: $error'),
                  ],
                  // Not only while [loading]: the controller asks for usage
                  // after the other status calls, and until then the card
                  // would otherwise be a title over nothing.
                  if (usage == null && error == null) ...[
                    const SizedBox(height: 16),
                    const LinearProgressIndicator(),
                  ],
                  if (usage != null) ...[
                    const SizedBox(height: 16),
                    _StatGrid(usage: usage),
                    const SizedBox(height: 24),
                    Text('Disk space', style: context.text.titleSmall),
                    const SizedBox(height: 4),
                    Text(
                      'The file systems the storage directories live on.',
                      style: context.text.bodySmall?.copyWith(
                        color: context.colours.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (usage.disks.isEmpty)
                      Text(
                        'No storage directory could be measured.',
                        style: context.text.bodyMedium,
                      ),
                    for (final disk in usage.disks) ...[
                      _DiskCard(disk: disk, usage: usage),
                      if (disk != usage.disks.last) const SizedBox(height: 12),
                    ],
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(BuildContext context, UsageStatsDto? usage) {
    final updated = usage?.collectedAt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Usage', style: context.text.titleMedium),
              const SizedBox(height: 4),
              Text(
                updated == null
                    ? 'What this server holds, and how much room is left.'
                    : 'What this server holds, and how much room is left. '
                          'As of ${two(updated.hour)}:${two(updated.minute)}.',
                style: context.text.bodySmall?.copyWith(
                  color: context.colours.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        SizedBox.square(
          dimension: 40,
          child: loading && usage != null
              ? const Padding(
                  padding: EdgeInsets.all(11),
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : IconButton(
                  tooltip: 'Refresh usage',
                  onPressed: loading ? null : onRefresh,
                  icon: const Icon(Icons.refresh),
                ),
        ),
      ],
    );
  }
}

/// Four tiles in a row on a wide window, two by two on a narrow one.
class _StatGrid extends StatelessWidget {
  const _StatGrid({required this.usage});

  final UsageStatsDto usage;

  @override
  Widget build(BuildContext context) {
    final status = context.status;
    final colours = context.colours;
    final users = usage.signedInUsers + usage.guestUsers;
    final tiles = [
      _StatTile(
        icon: Icons.people_outline,
        label: 'Users',
        value: users,
        details: [
          '${formatCount(usage.signedInUsers)} signed in · '
              '${_plural(usage.guestUsers, 'guest')}',
          '${formatCount(usage.activeUsers)} active in the last 30 days',
        ],
        pills: [
          if (usage.openSessions > 0)
            _Pill(
              _plural(usage.openSessions, 'open session'),
              status.info,
              Icons.login,
            ),
        ],
      ),
      _StatTile(
        icon: Icons.folder_outlined,
        label: 'Projects',
        value: usage.projects,
        details: ['${formatBytes(usage.projectBytes)} of results'],
        pills: [
          if (usage.runningProjects > 0)
            _Pill(
              '${formatCount(usage.runningProjects)} running',
              status.info,
              Icons.play_arrow,
            ),
          if (usage.queuedProjects > 0)
            _Pill(
              '${formatCount(usage.queuedProjects)} queued',
              status.neutral,
              Icons.schedule,
            ),
          if (usage.failedProjects > 0)
            _Pill(
              '${formatCount(usage.failedProjects)} failed',
              colours.error,
              Icons.error_outline,
            ),
          if (usage.expiringProjects > 0)
            _Pill(
              '${formatCount(usage.expiringProjects)} expiring',
              status.warning,
              Icons.auto_delete_outlined,
            ),
        ],
      ),
      _StatTile(
        icon: Icons.scatter_plot_outlined,
        label: 'SNP sets',
        value: usage.snpSets,
        details: [
          '${formatCount(usage.globalSnpSets)} shared · '
              '${formatCount(usage.customSnpSets)} added by users',
          '${formatBytes(usage.customSnpBytes)} of uploads',
        ],
        pills: [
          if (usage.guestSnpSets > 0)
            _Pill(
              '${formatCount(usage.guestSnpSets)} from guests',
              status.warning,
              Icons.auto_delete_outlined,
            ),
        ],
      ),
      _StatTile(
        icon: Icons.biotech_outlined,
        label: 'Genomes',
        value: usage.genomes,
        details: [
          '${formatBytes(usage.genomeBytes)} with SNP sets and indexes',
        ],
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 12.0;
        final columns = switch (constraints.maxWidth) {
          >= 760 => 4,
          >= 280 => 2,
          _ => 1,
        };
        // Rows rather than a Wrap, so the tiles in a row share the height of
        // the tallest instead of ending at four different lines.
        return Column(
          spacing: gap,
          children: [
            for (var i = 0; i < tiles.length; i += columns)
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: gap,
                  children: [
                    for (final tile in tiles.skip(i).take(columns))
                      Expanded(child: tile),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _Pill {
  const _Pill(this.label, this.colour, this.icon);
  final String label;
  final Color colour;
  final IconData icon;
}

class _StatTile extends StatelessWidget {
  const _StatTile({
    required this.icon,
    required this.label,
    required this.value,
    this.details = const [],
    this.pills = const [],
  });

  final IconData icon;
  final String label;
  final int value;
  final List<String> details;
  final List<_Pill> pills;

  @override
  Widget build(BuildContext context) {
    final colours = context.colours;
    final muted = context.text.bodySmall?.copyWith(
      color: colours.onSurfaceVariant,
    );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colours.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colours.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: colours.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(icon, size: 18, color: colours.onPrimaryContainer),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  style: context.text.labelLarge?.copyWith(
                    color: colours.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            formatCount(value),
            style: context.text.headlineMedium?.copyWith(
              fontWeight: FontWeight.w600,
              height: 1.1,
            ),
          ),
          const SizedBox(height: 6),
          for (final line in details) Text(line, style: muted),
          if (pills.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [for (final pill in pills) _PillChip(pill: pill)],
            ),
          ],
        ],
      ),
    );
  }
}

class _PillChip extends StatelessWidget {
  const _PillChip({required this.pill});
  final _Pill pill;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: pill.colour.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(pill.icon, size: 13, color: pill.colour),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              pill.label,
              overflow: TextOverflow.ellipsis,
              style: context.text.labelSmall?.copyWith(
                color: context.colours.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One file system: how full, which directories are on it, and what of it is
/// FLUMIP's.
class _DiskCard extends StatelessWidget {
  const _DiskCard({required this.disk, required this.usage});

  final DiskUsageDto disk;
  final UsageStatsDto usage;

  @override
  Widget build(BuildContext context) {
    final colours = context.colours;
    final status = context.status;
    final level = diskLevel(disk);
    final (accent, icon, verdict) = switch (level) {
      DiskLevel.ok => (
        colours.primary,
        Icons.check_circle_outline,
        'Plenty of room',
      ),
      DiskLevel.warning => (
        status.warning,
        Icons.warning_amber,
        'Getting full',
      ),
      DiskLevel.critical => (colours.error, Icons.error_outline, 'Almost full'),
      DiskLevel.unknown => (status.warning, Icons.help_outline, 'Not measured'),
    };
    final background = switch (level) {
      DiskLevel.critical => colours.errorContainer.withValues(alpha: 0.35),
      DiskLevel.warning ||
      DiskLevel.unknown => status.warningContainer.withValues(alpha: 0.45),
      DiskLevel.ok => colours.surfaceContainerLow,
    };
    final muted = context.text.bodySmall?.copyWith(
      color: colours.onSurfaceVariant,
    );
    final advice = diskAdvice(disk);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: level == DiskLevel.ok
              ? colours.outlineVariant
              : accent.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.storage_outlined,
                size: 20,
                color: colours.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      level == DiskLevel.unknown
                          ? disk.paths.join(', ')
                          : disk.mountPoint,
                      style: context.mono.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(disk.directories.join(' · '), style: muted),
                  ],
                ),
              ),
              if (level != DiskLevel.unknown) ...[
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '${formatBytes(disk.availableBytes)} free',
                      style: context.text.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text('of ${formatBytes(disk.totalBytes)}', style: muted),
                  ],
                ),
              ],
            ],
          ),
          if (level != DiskLevel.unknown) ...[
            const SizedBox(height: 12),
            _Meter(fraction: diskUsedFraction(disk), colour: accent),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Icon(icon, size: 16, color: accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  level == DiskLevel.unknown
                      ? verdict
                      : '${(diskUsedFraction(disk) * 100).round()} % used · $verdict',
                  style: context.text.labelLarge,
                ),
              ),
            ],
          ),
          if (advice != null) ...[
            const SizedBox(height: 4),
            Text(advice, style: context.text.bodySmall),
          ],
          if (_breakdown() case final parts? when parts.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('FLUMIP data here: $parts', style: muted),
          ],
        ],
      ),
    );
  }

  /// What FLUMIP's own rows say they take on this disk.
  ///
  /// Keyed on the directory names `UsageService.collect` gives, which is what
  /// ties a byte total to the disk its directory is on.
  String? _breakdown() {
    if (disk.error != null) return null;
    final parts = [
      if (disk.directories.contains('Projects'))
        'projects ${formatBytes(usage.projectBytes)}',
      if (disk.directories.contains('Genomes'))
        'genomes ${formatBytes(usage.genomeBytes)}',
      if (disk.directories.contains('Custom SNP sets'))
        'uploaded SNP sets ${formatBytes(usage.customSnpBytes)}',
    ];
    return parts.join(' · ');
  }
}

/// A bar against a track of the same hue, so the state reads across the whole
/// width and not only where the fill ends.
class _Meter extends StatelessWidget {
  const _Meter({required this.fraction, required this.colour});

  final double fraction;
  final Color colour;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '${(fraction * 100).round()} percent used',
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5),
        child: SizedBox(
          height: 10,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: colour.withValues(alpha: 0.16)),
              FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: fraction,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colour,
                    borderRadius: BorderRadius.circular(5),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
