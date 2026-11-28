import 'dart:io';
import 'dart:typed_data';

/// How much of a stranger's VCF the server is prepared to read.
class VcfCheckLimits {
  const VcfCheckLimits({
    this.maxExpansion = 100,
    this.expandedFloor = 64 * 1024 * 1024,
    this.maxLineBytes = 1024 * 1024,
    this.timeout = const Duration(minutes: 10),
  });

  /// How many times its own size a file may decompress to.
  ///
  /// Deflate reaches about 1000:1 on a file written to do exactly that, so
  /// 10 MB of upload can be 10 GB of text for tabix and mipgen to read. A real
  /// VCF sits between 5:1 (sites only) and about 60:1 (thousands of samples,
  /// nearly all of them reference).
  final int maxExpansion;

  /// What any file may decompress to, however small it is. Keeps the ratio
  /// from refusing a tiny file that happens to be repetitive.
  final int expandedFloor;

  /// The longest line accepted.
  ///
  /// ⚠️ This is a memory limit for the tools, not tidiness. htslib reads a
  /// line into one buffer, so a file that is a single line is a file held in
  /// memory whole.
  final int maxLineBytes;

  /// How long the check itself may take.
  final Duration timeout;

  /// The most [compressedBytes] of file may decompress to.
  int maxExpandedFor(int compressedBytes) {
    final byRatio = compressedBytes * maxExpansion;
    return byRatio > expandedFloor ? byRatio : expandedFloor;
  }
}

/// What is wrong with the contents of [vcf], or null if it reads as a VCF from
/// its first byte to its last.
///
/// `SnpService.vcfProblem` looks at 46 bytes: the header and the end-of-file
/// block. That is enough to catch a truncated transfer from somebody who meant
/// well. This reads everything in between, for a file from somebody who may not
/// have: every BGZF block is walked and decompressed under a size limit, and
/// every line has to be one a VCF could contain.
///
/// ⚠️ **It runs before `tabix` and mipgen ever open the file**, which is the
/// point. Both are native code that would otherwise be the first thing to
/// parse bytes an anonymous visitor chose.
///
/// The block rules are htslib's own (`bgzf.c`, `check_header`), so a file this
/// refuses as damaged is one tabix would have refused too. Not checked: the
/// CRC of each block, which costs a pass over the data and guards against
/// corruption rather than intent.
///
/// Memory is bounded whatever the file says about itself: one block of at most
/// 64 KB compressed and 64 KB decompressed at a time, and a few dozen bytes of
/// each line. It yields to the event loop at every block, so a large file
/// slows the server down rather than stopping it.
Future<String?> vcfContentProblem(
  File vcf, {
  VcfCheckLimits limits = const VcfCheckLimits(),
}) async {
  final RandomAccessFile handle;
  try {
    handle = await vcf.open();
  } on FileSystemException {
    return 'The VCF is not on disk.';
  }

  try {
    final length = await handle.length();
    final maxExpanded = limits.maxExpandedFor(length);
    final lines = _VcfLines(limits.maxLineBytes);
    final clock = Stopwatch()..start();
    var offset = 0;
    var expanded = 0;

    while (offset < length) {
      if (clock.elapsed > limits.timeout) {
        return 'That file took too long to check, so it was not accepted.';
      }
      if (length - offset < _minBlockBytes) return _damaged(offset);

      final header = await handle.read(_headerBytes);
      if (!_isBlockHeader(header)) return _damaged(offset);

      // BSIZE: the whole block's length, less one.
      final blockBytes = (header[16] | header[17] << 8) + 1;
      if (blockBytes < _minBlockBytes || offset + blockBytes > length) {
        return _damaged(offset);
      }

      final rest = await handle.read(blockBytes - _headerBytes);
      if (rest.length != blockBytes - _headerBytes) return _damaged(offset);

      // The last eight bytes are the CRC and ISIZE, the length the block
      // claims to decompress to.
      final payloadEnd = rest.length - 8;
      final claimed =
          rest[payloadEnd + 4] |
          rest[payloadEnd + 5] << 8 |
          rest[payloadEnd + 6] << 16 |
          rest[payloadEnd + 7] << 24;
      if (claimed > _maxBlockExpanded) return _damaged(offset);

      final sink = _BlockSink(lines);
      try {
        ZLibDecoder(raw: true).startChunkedConversion(sink)
          ..add(Uint8List.sublistView(rest, 0, payloadEnd))
          ..close();
      } on FormatException {
        return _damaged(offset);
      } on _BlockTooLarge {
        return _damaged(offset);
      }
      // ⚠️ Also what catches a deflate stream that simply stops: the decoder
      // reports no error for one, it just produces less.
      if (sink.produced != claimed) return _damaged(offset);
      if (lines.problem != null) return lines.problem;

      expanded += sink.produced;
      if (expanded > maxExpanded) {
        return 'That file decompresses to more than '
            '${_megabytes(maxExpanded)} MB, which is more than this server '
            'reads from a file of its size.';
      }
      offset += blockBytes;
    }

    return lines.finish();
  } finally {
    await handle.close();
  }
}

const _headerBytes = 18;

/// A header, the two bytes of an empty deflate stream, and the trailer.
const _minBlockBytes = _headerBytes + 2 + 8;

/// A BGZF block never holds more than this once decompressed.
const _maxBlockExpanded = 65536;

/// htslib's `check_header`: gzip, deflate, FEXTRA, and an extra field that is
/// exactly the six-byte `BC` subfield.
bool _isBlockHeader(List<int> h) =>
    h.length == _headerBytes &&
    h[0] == 0x1f &&
    h[1] == 0x8b &&
    h[2] == 0x08 &&
    h[3] & 0x04 != 0 &&
    h[10] == 6 &&
    h[11] == 0 &&
    h[12] == 0x42 &&
    h[13] == 0x43 &&
    h[14] == 2 &&
    h[15] == 0;

String _damaged(int offset) =>
    'That file is damaged: the compressed block at byte $offset cannot be '
    'read. Recompress the VCF with bgzip.';

int _megabytes(int bytes) => bytes ~/ (1024 * 1024);

class _BlockTooLarge implements Exception {
  const _BlockTooLarge();
}

/// Receives one block's decompressed bytes and passes them to the line check.
///
/// ⚠️ Throws as soon as a block runs past 64 KB, and that is what bounds the
/// work: 64 KB of deflate can describe 66 MB, and without this the decoder
/// would produce all of it before anyone looked at the total.
class _BlockSink implements Sink<List<int>> {
  _BlockSink(this._lines);

  final _VcfLines _lines;
  int produced = 0;

  @override
  void add(List<int> data) {
    produced += data.length;
    if (produced > _maxBlockExpanded) throw const _BlockTooLarge();
    if (_lines.problem != null) return;
    _lines.add(data is Uint8List ? data : Uint8List.fromList(data));
  }

  @override
  void close() {}
}

/// Checks decompressed bytes one line at a time, without holding the lines.
///
/// A line can span any number of blocks, so the state for the line in progress
/// lives here between calls to [add]. Only the start of a line is looked at
/// byte by byte — its first 16 bytes if it is a header, up to its eighth
/// column if it is a record — and the rest is skipped to the next newline.
class _VcfLines {
  _VcfLines(this._maxLineBytes);

  final int _maxLineBytes;

  /// The first thing found wrong. Nothing is checked after it.
  String? problem;

  static const _newline = 0x0a;
  static const _tab = 0x09;
  static const _hash = 0x23;
  static final _fileformat = '##fileformat=VCF'.codeUnits;
  static final _columns = '#CHROM\tPOS\t'.codeUnits;

  /// 1-based number of the line in progress.
  int _lineNo = 1;
  bool _sawColumns = false;

  // The line in progress.
  int _lineBytes = 0;
  bool _isHeader = false;
  final _head = Uint8List(16);
  int _headBytes = 0;
  int _tabs = 0;
  int _chromBytes = 0;
  bool _chromOk = true;
  int _posDigits = 0;
  bool _posOk = true;

  void add(Uint8List chunk) {
    var i = 0;
    while (i < chunk.length && problem == null) {
      final newline = chunk.indexOf(_newline, i);
      final end = newline < 0 ? chunk.length : newline;
      _take(chunk, i, end);
      if (newline < 0) return;
      if (problem == null) _endLine();
      i = newline + 1;
    }
  }

  /// Call once every byte has been given to [add]. Returns [problem].
  String? finish() {
    if (problem != null) return problem;
    // A last line with no newline after it is still a line.
    if (_lineBytes > 0) _endLine();
    if (problem == null && !_sawColumns) {
      problem = _lineNo == 1
          ? 'That file is empty once decompressed.'
          : _notAVcf('it has no #CHROM line naming its columns');
    }
    return problem;
  }

  /// Takes `chunk[start..end)`, which is part of one line and holds no newline.
  void _take(Uint8List chunk, int start, int end) {
    if (start == end) return;
    if (_lineBytes == 0) _isHeader = chunk[start] == _hash;

    _lineBytes += end - start;
    if (_lineBytes > _maxLineBytes) {
      const mb = 1024 * 1024;
      final limit = _maxLineBytes % mb == 0
          ? '${_maxLineBytes ~/ mb} MB'
          : '${_maxLineBytes ~/ 1024} KB';
      problem = _notAVcf('line $_lineNo is longer than $limit');
      return;
    }

    if (_isHeader) {
      for (var i = start; i < end && _headBytes < _head.length; i++) {
        _head[_headBytes++] = chunk[i];
      }
      return;
    }

    // A record: CHROM, POS, and then only whether six more columns follow.
    for (var i = start; i < end && _tabs < 7; i++) {
      final byte = chunk[i];
      if (byte == _tab) {
        _tabs++;
      } else if (_tabs == 0) {
        _chromBytes++;
        // Printable ASCII, no spaces: what a contig name may be.
        if (byte < 0x21 || byte > 0x7e) _chromOk = false;
      } else if (_tabs == 1) {
        _posDigits++;
        if (byte < 0x30 || byte > 0x39) _posOk = false;
      }
    }
  }

  void _endLine() {
    problem = _lineProblem();
    _lineNo++;
    _lineBytes = 0;
    _headBytes = 0;
    _tabs = 0;
    _chromBytes = 0;
    _chromOk = true;
    _posDigits = 0;
    _posOk = true;
  }

  String? _lineProblem() {
    if (_lineNo == 1 && !_headStartsWith(_fileformat)) {
      return _notAVcf('its first line does not start with ##fileformat=VCF');
    }
    if (_lineBytes == 0) return _notAVcf('line $_lineNo is empty');

    if (_isHeader) {
      if (_sawColumns) {
        return _notAVcf('line $_lineNo is a header line among the records');
      }
      // `##…` is metadata; a single `#` can only be the column line.
      if (_headBytes > 1 && _head[1] == _hash) return null;
      if (!_headStartsWith(_columns)) {
        return _notAVcf(
          'line $_lineNo starts with # but is neither ## metadata nor the '
          '#CHROM line',
        );
      }
      _sawColumns = true;
      return null;
    }

    if (!_sawColumns) {
      return _notAVcf(
        'line $_lineNo is a record, but no #CHROM line comes before it',
      );
    }
    if (_tabs < 7) {
      return _notAVcf(
        'line $_lineNo has fewer than the eight tab-separated columns every '
        'record needs',
      );
    }
    if (_chromBytes == 0 || _chromBytes > 255 || !_chromOk) {
      return _notAVcf('line $_lineNo has no usable chromosome name');
    }
    // Ten digits is past any chromosome, and past what a tabix index can hold.
    if (_posDigits == 0 || _posDigits > 10 || !_posOk) {
      return _notAVcf('the position on line $_lineNo is not a number');
    }
    return null;
  }

  bool _headStartsWith(List<int> expected) {
    if (_headBytes < expected.length) return false;
    for (var i = 0; i < expected.length; i++) {
      if (_head[i] != expected[i]) return false;
    }
    return true;
  }

  static String _notAVcf(String why) =>
      'That file does not read as a VCF: $why.';
}
