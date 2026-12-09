import 'dart:async';

import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/error_text.dart';
import 'package:flumip_flutter/snp/picked_file.dart';
import 'package:flumip_flutter/snp/snp_status.dart';
import 'package:flumip_flutter/snp/snp_transport.dart';
import 'package:flutter/foundation.dart';

/// One SNP set's upload, as the interface needs to see it.
class UploadJob {
  UploadJob({required this.total, required this.fileLabel});

  /// Bytes accepted so far, across both files.
  int sent = 0;

  /// Bytes to send in total, across both files. Known up front from the picker.
  final int total;

  /// Which file is moving right now, for the line under the bar.
  String fileLabel;

  /// Set when the upload failed; the row's own status carries the server's view.
  String? error;

  bool cancelled = false;

  /// Set once every byte has been sent and the server is being told so.
  ///
  /// ⚠️ There is nothing left to cancel by then: the PUTs have completed, and
  /// aborting a finished XHR does nothing. The tile hides its Cancel button.
  bool finishing = false;

  /// Clamped for the same reason as the row's own bar: see [progressFraction].
  double? get fraction => progressFraction(sent, total);
}

/// Drives browser uploads for custom SNP sets.
///
/// ⚠️ **Lives as a top-level singleton in `services.dart`, not in a widget.** An
/// upload takes minutes and must survive the dialog being closed, the tab being
/// switched, and the `TabBarView` rebuilding — none of which should cancel a
/// transfer somebody started.
///
/// Its I/O is injected, so the ordering logic below is tested on the Dart VM with
/// no browser: see `test/snp/snp_upload_controller_test.dart`.
class SnpUploadController extends ChangeNotifier {
  SnpUploadController({
    required this._transport,
    required Future<void> Function(int snpId) finishUpload,
  }) : _finish = finishUpload;

  final SnpTransport _transport;
  final Future<void> Function(int snpId) _finish;

  final Map<int, UploadJob> _jobs = {};
  final Map<int, void Function()> _cancels = {};

  UploadJob? operator [](int? snpId) => snpId == null ? null : _jobs[snpId];

  bool get isEmpty => _jobs.isEmpty;
  bool get isNotEmpty => _jobs.isNotEmpty;

  /// Whether anything is still moving, which is what the list's poll rate keys on.
  bool get anyLive => _jobs.values.any((j) => j.error == null && !j.cancelled);

  /// Sends [vcf], then [tbi] if given, then tells the server it is finished.
  ///
  /// ⚠️ **Sequential, not concurrent.** Two 1.5 GB streams fight for the same pipe
  /// and make both progress bars meaningless; one after the other is also what
  /// lets a single bar describe the whole job honestly.
  ///
  /// ⚠️ **`finishUpload` runs only if every file landed.** It is what reads the
  /// directory and settles the row, so calling it after a failed second PUT would
  /// mark an SNP set complete when its index never arrived.
  Future<void> start({
    required int snpId,
    required PickedFile vcf,
    PickedFile? tbi,
  }) async {
    final job = UploadJob(
      total: vcf.size + (tbi?.size ?? 0),
      fileLabel: vcf.name,
    );
    _jobs[snpId] = job;
    notifyListeners();

    try {
      await _send(snpId, job, vcf, base: 0);
      if (tbi != null) {
        job.fileLabel = tbi.name;
        notifyListeners();
        await _send(snpId, job, tbi, base: vcf.size);
      }
      job.finishing = true;
      _cancels.remove(snpId);
      notifyListeners();
      try {
        await _finish(snpId);
      } catch (e) {
        // ⚠️ `finishUpload` indexes the VCF inside the call — tabix on a big file
        // takes minutes — and the client gives up on any call after 20 s. The
        // bytes are all on the server by now, so a call that merely timed out
        // or lost its connection has not failed: the server is still working,
        // and the row's own status (which the section polls) will say how it
        // ends. Only a refusal the server actually sent is this job's to report.
        if (!_isStillWorking(e)) rethrow;
      }
      _jobs.remove(snpId);
    } on SnpUploadCancelled {
      job.cancelled = true;
      job.error = 'Cancelled.';
    } catch (e) {
      job.error = job.finishing ? describeError(e) : e.toString();
    } finally {
      _cancels.remove(snpId);
      notifyListeners();
    }
  }

  /// Whether a failed `finishUpload` call says nothing about the upload itself:
  /// the answer never came back, rather than the server refusing.
  ///
  /// A gateway timeout counts too — a proxy in front of the server gives up long
  /// before tabix does.
  static bool _isStillWorking(Object e) =>
      e is TimeoutException ||
      e is ServerpodClientNetworkException ||
      (e is ServerpodClientHttpException &&
          (e.statusCode == 502 || e.statusCode == 504));

  Future<void> _send(
    int snpId,
    UploadJob job,
    PickedFile file, {
    required int base,
  }) async {
    final handle = _transport.put(
      snpId: snpId,
      file: file,
      onProgress: (sent, _) {
        // Offset by the bytes already sent, so one bar covers both files.
        job.sent = base + sent;
        notifyListeners();
      },
    );
    _cancels[snpId] = handle.cancel;
    await handle.done;
    job.sent = base + file.size;
    notifyListeners();
  }

  /// Aborts an upload in flight.
  ///
  /// The row is left `pending` on the server with nothing in its directory, so it
  /// can be retried or cancelled from the list.
  void cancel(int snpId) => _cancels[snpId]?.call();

  /// Forgets a finished-but-failed job, so its message stops being shown.
  void dismiss(int snpId) {
    _jobs.remove(snpId);
    _cancels.remove(snpId);
    notifyListeners();
  }
}
