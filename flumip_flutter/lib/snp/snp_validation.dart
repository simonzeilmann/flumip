/// Client-side checks for the add-SNP form.
///
/// Pure string functions, so they can be tested on the Dart VM and so the dialog
/// itself stays a layout. Each returns null when the value is acceptable, or the
/// message to show beneath the field.
///
/// ⚠️ **None of this is a security boundary.** The server validates every address
/// again, resolves it, and refuses private networks — see `snpSourceUrlRejection`.
/// These exist so a typo is caught before a round trip, not to be relied on.
library;

/// Whether [name] looks like a bgzip-compressed VCF.
String? validateVcfName(String name) {
  if (name.isEmpty) return 'Choose a .vcf.gz file.';
  if (name.toLowerCase().endsWith('.vcf')) {
    return 'FLUMIP needs a bgzip-compressed VCF (.vcf.gz). '
        'Compress it first with: bgzip -c yourfile.vcf > yourfile.vcf.gz';
  }
  if (!name.endsWith('.vcf.gz')) return 'This is not a .vcf.gz file.';
  return _renameFile(_fileNameProblem(name, _vcf));
}

/// Whether [name] looks like a tabix index.
String? validateTbiName(String name) {
  if (name.isEmpty) return null; // optional
  if (!name.endsWith('.vcf.gz.tbi')) return 'This is not a .vcf.gz.tbi file.';
  return _renameFile(_fileNameProblem(name, _tbi));
}

/// Whether the index [tbiName] belongs beside the VCF [vcfName].
///
/// ⚠️ htslib finds an index by appending `.tbi` to the VCF's path, and the server
/// asks the same question when it settles an upload — so `a.vcf.gz` with
/// `b.vcf.gz.tbi` is a set whose index is never found. Uploads only: for a URL
/// import the server stores the index as `<vcf name>.tbi` itself, so an index
/// published under another name works and is not refused.
String? validateTbiMatchesVcf(String vcfName, String tbiName) {
  if (vcfName.isEmpty || tbiName.isEmpty) return null;
  if (tbiName == '$vcfName.tbi') return null;
  return 'The index must be named $vcfName.tbi, to match the VCF.';
}

/// The file name at the end of [url]'s path, decoded, or null when there is none.
///
/// What the server names the downloaded file after (`fileNameFromUrl`), so it is
/// what its name rule is applied to.
String? fileNameOfUrl(String url) {
  try {
    final segments = Uri.tryParse(url.trim())?.pathSegments;
    if (segments == null || segments.isEmpty || segments.last.isEmpty) {
      return null;
    }
    return segments.last;
  } on FormatException {
    // A percent escape that does not decode — not a name anything can use.
    return null;
  }
}

/// Whether [url] is an address the server will accept as a VCF source.
///
/// ⚠️ Case-sensitive, and the decoded file name must pass the same rule as an
/// upload: the server checks the address with `fileNameFromUrl`, which is
/// `snpUploadFileKind` on the last path segment. Checking less here — this used
/// to lower-case the path — let `A.VCF.GZ` or `My%20Panel.vcf.gz` through the
/// form, only for the server to say the address must end in .vcf.gz.
String? validateVcfUrl(String url) {
  final basic = _validateUrl(url, required: true);
  if (basic != null) return basic;
  final name = fileNameOfUrl(url) ?? '';
  if (!name.endsWith(_vcf)) return 'The address should end in .vcf.gz.';
  return _renameInUrl(_fileNameProblem(name, _vcf));
}

/// Whether [url] is an address the server will accept as an index source.
String? validateTbiUrl(String url) {
  if (url.trim().isEmpty) return null; // optional
  final basic = _validateUrl(url, required: false);
  if (basic != null) return basic;
  final name = fileNameOfUrl(url) ?? '';
  if (!name.endsWith(_tbi)) return 'The address should end in .vcf.gz.tbi.';
  // ⚠️ The server checks this one as text: whatever precedes the first `?` must
  // end in .vcf.gz.tbi. A `#fragment` without a query string therefore fails
  // there even though the path is right, so it is refused here with a reason.
  if (!url.trim().split('?').first.endsWith(_tbi)) {
    return 'Remove the #… part from the end of the address.';
  }
  return _renameInUrl(_fileNameProblem(name, _tbi));
}

/// The index address implied by a VCF address, for prefilling.
///
/// By convention a tabix index sits beside its VCF under the same name plus
/// `.tbi`, which is what every one of the real sources does. Returned as a
/// suggestion the user can edit or clear, never forced.
///
/// ⚠️ `.tbi` goes on the *path*, before any query string. Appending it to the
/// whole address turned `a.vcf.gz?token=abc` into `a.vcf.gz?token=abc.tbi`,
/// which [validateTbiUrl] refuses — and since the field is prefilled, that
/// disabled Add until somebody cleared an optional field by hand. A fragment is
/// dropped: it never reaches a server, and the server's index check fails on one.
String? suggestTbiUrl(String vcfUrl) {
  final trimmed = vcfUrl.trim();
  if (trimmed.isEmpty) return null;
  if (validateVcfUrl(trimmed) != null) return null;
  final withoutFragment = trimmed.split('#').first;
  final query = withoutFragment.indexOf('?');
  if (query < 0) return '$withoutFragment.tbi';
  return '${withoutFragment.substring(0, query)}.tbi'
      '${withoutFragment.substring(query)}';
}

const _vcf = '.vcf.gz';
const _tbi = '.vcf.gz.tbi';

/// What is wrong with [name] by the server's rule for SNP file names, or null.
///
/// ⚠️ A copy of `SnpService.snpUploadFileKind` in flumip_server, which the upload
/// route and URL imports both apply. The route answers a refused name with a
/// bare 403 — by then the set has been created, so the row is left pending and a
/// guest has spent a slot — which is why it is worth repeating here. [suffix] has
/// already been checked by the caller.
String? _fileNameProblem(String name, String suffix) {
  if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(name)) {
    return 'only letters, digits, dot, dash and underscore are allowed.';
  }
  final stem = name.substring(0, name.length - suffix.length);
  if (stem.isEmpty) return 'it needs a name before $suffix.';
  if (!RegExp('^[A-Za-z0-9]').hasMatch(stem)) {
    return 'the name must start with a letter or digit.';
  }
  if (stem.contains('..')) return 'two dots in a row are not allowed.';
  if (stem.length > 100 || name.length > 120) {
    return 'the part before $suffix can be at most 100 characters.';
  }
  return null;
}

String? _renameFile(String? problem) =>
    problem == null ? null : 'Rename the file: $problem';

String? _renameInUrl(String? problem) => problem == null
    ? null
    : 'The server cannot use the file name in this address: $problem';

String? _validateUrl(String url, {required bool required}) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return required ? 'Paste a download address.' : null;

  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return 'This is not a valid web address.';
  if (parsed.scheme.isEmpty) {
    return 'Start the address with https://';
  }
  if (parsed.scheme != 'http' && parsed.scheme != 'https') {
    // ftp is the one people reach for, and it is worth saying why not: the real
    // sources all serve these files over HTTPS anyway.
    return 'Only http and https addresses can be fetched. '
        'These files are usually available over https.';
  }
  if (!parsed.hasAuthority || parsed.host.isEmpty) {
    return 'This address has no host.';
  }
  if (parsed.userInfo.isNotEmpty) {
    return 'Remove the username and password from the address.';
  }
  return null;
}
