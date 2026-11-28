import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flumip_server/src/services/snp_service.dart';

/// Bytes that look like a **complete** bgzip file to `SnpService.vcfProblem`.
///
/// ⚠️ Use this rather than a hand-written header for any fixture standing in for
/// a VCF. A header alone is, by the rule the service now applies, a *truncated*
/// file — which is the point of that rule, and means a fixture without the
/// end-of-file block fails for the right reason at a confusing moment.
///
/// The BGZF EOF marker is itself a well-formed empty BGZF member, so it doubles
/// as the smallest complete file there is.
List<int> completeBgzf({int filler = 0}) => [
  ...SnpService.bgzfEofMarker,
  if (filler > 0) ...List.filled(filler, 0x78),
  if (filler > 0) ...SnpService.bgzfEofMarker,
];

/// Bytes that are bgzip-shaped but stop before the end-of-file block.
///
/// Indistinguishable from a good file to `tabix`, which indexes it, exits 0, and
/// mentions the truncation only as a warning.
List<int> truncatedBgzf() => [
  ...SnpService.bgzfEofMarker,
  ...List.filled(120, 0x78),
];

/// Bytes compressed with plain `gzip` rather than `bgzip`.
List<int> plainGzip() => [...completeBgzf()]..[3] = 0x00; // FEXTRA cleared

/// A real BGZF file holding [text], the way `bgzip` would have written it:
/// one block per [blockBytes] of input, then the end-of-file block.
///
/// Unlike [completeBgzf], whose filler is not compressed data at all, this
/// decompresses — which is what a guest's upload has to do. A small
/// [blockBytes] makes lines straddle blocks.
List<int> bgzfOf(String text, {int blockBytes = 60000}) {
  final data = utf8.encode(text);
  return [
    for (var i = 0; i < data.length; i += blockBytes)
      ...bgzfBlock(data.sublist(i, min(i + blockBytes, data.length))),
    ...SnpService.bgzfEofMarker,
  ];
}

/// One BGZF block holding [data].
///
/// [claimedSize] overrides ISIZE, the length the block says it decompresses
/// to, and [payload] the compressed bytes themselves — for blocks that lie.
List<int> bgzfBlock(List<int> data, {int? claimedSize, List<int>? payload}) {
  final deflated = payload ?? ZLibEncoder(raw: true).convert(data);
  final total = 18 + deflated.length + 8;
  final crc = _crc32(data);
  final size = claimedSize ?? data.length;
  return [
    0x1f, 0x8b, 0x08, 0x04, 0, 0, 0, 0, 0x00, 0xff, // gzip header, FEXTRA
    6, 0, 0x42, 0x43, 2, 0, // XLEN, then the BC subfield
    (total - 1) & 0xff, (total - 1) >> 8, // BSIZE
    ...deflated,
    for (var shift = 0; shift < 32; shift += 8) (crc >> shift) & 0xff,
    for (var shift = 0; shift < 32; shift += 8) (size >> shift) & 0xff,
  ];
}

/// A small VCF that every check accepts.
const validVcf =
    '##fileformat=VCFv4.2\n'
    '##contig=<ID=chr1>\n'
    '#CHROM\tPOS\tID\tREF\tALT\tQUAL\tFILTER\tINFO\n'
    'chr1\t10177\trs367896724\tA\tAC\t.\t.\t.\n'
    'chr1\t10352\trs555500075\tT\tTA\t.\t.\t.\n';

int _crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = crc & 1 != 0 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}
