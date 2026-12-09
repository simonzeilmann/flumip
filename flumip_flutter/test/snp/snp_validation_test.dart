import 'package:flumip_flutter/snp/snp_validation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pure string checks, and where most of the actual defects in a form like this
/// live. Note these are conveniences, not a security boundary — the server
/// re-validates every address and resolves it before fetching anything.
void main() {
  group('validateVcfUrl', () {
    test('accepts a real dbSNP address', () {
      expect(
        validateVcfUrl(
          'https://ftp.ncbi.nlm.nih.gov/snp/organisms/'
          'human_9606/VCF/00-common_all.vcf.gz',
        ),
        isNull,
      );
    });

    test('accepts http', () {
      expect(validateVcfUrl('http://hgdownload.soe.ucsc.edu/x.vcf.gz'), isNull);
    });

    test('accepts a query string after the path', () {
      // Common on generated download links; it must not defeat the suffix check.
      expect(validateVcfUrl('https://x.org/a.vcf.gz?token=abc'), isNull);
    });

    test('requires an address', () {
      expect(validateVcfUrl(''), isNotNull);
      expect(validateVcfUrl('   '), isNotNull);
    });

    test('rejects a missing scheme', () {
      expect(validateVcfUrl('ftp.ncbi.nlm.nih.gov/x.vcf.gz'), isNotNull);
    });

    test('rejects ftp, and says why', () {
      final message = validateVcfUrl('ftp://ftp.ncbi.nlm.nih.gov/x.vcf.gz');
      expect(message, isNotNull);
      expect(message, contains('https'));
    });

    test('rejects file:', () {
      expect(validateVcfUrl('file:///etc/passwd'), isNotNull);
    });

    test('rejects credentials in the address', () {
      expect(validateVcfUrl('https://u:p@x.org/a.vcf.gz'), isNotNull);
    });

    test('rejects a wrong extension', () {
      expect(validateVcfUrl('https://x.org/a.zip'), isNotNull);
      expect(validateVcfUrl('https://x.org/a.vcf.gz.tbi'), isNotNull);
      expect(validateVcfUrl('https://x.org/'), isNotNull);
    });

    // ⚠️ Was "matching the extension ignores case", pinning a lower-cased check.
    // The server's `fileNameFromUrl` is case-sensitive, so that address passed
    // the form and was then refused with "must end in .vcf.gz".
    test('matching the extension is case-sensitive, like the server', () {
      expect(validateVcfUrl('https://x.org/A.VCF.GZ'), isNotNull);
      expect(validateVcfUrl('https://x.org/A.vcf.gz'), isNull);
    });

    test('⚠️ the file name in the address follows the upload rule', () {
      // The server applies `snpUploadFileKind` to the decoded last segment.
      final message = validateVcfUrl('https://x.org/My%20Panel.vcf.gz');
      expect(message, contains('only letters, digits'));
      expect(validateVcfUrl('https://x.org/_panel.vcf.gz'), isNotNull);
      expect(validateVcfUrl('https://x.org/a..b.vcf.gz'), isNotNull);
      expect(validateVcfUrl('https://x.org/.vcf.gz'), isNotNull);
    });

    test('a fragment does not matter to the VCF address', () {
      expect(validateVcfUrl('https://x.org/a.vcf.gz#top'), isNull);
    });
  });

  group('validateTbiUrl', () {
    test('is optional', () {
      expect(validateTbiUrl(''), isNull);
      expect(validateTbiUrl('   '), isNull);
    });

    test('accepts a matching index address', () {
      expect(validateTbiUrl('https://x.org/a.vcf.gz.tbi'), isNull);
    });

    test('rejects a plain .vcf.gz in the index field', () {
      // Pasting the same address twice is the mistake this catches.
      expect(validateTbiUrl('https://x.org/a.vcf.gz'), isNotNull);
    });

    test('rejects a bad scheme', () {
      expect(validateTbiUrl('ftp://x.org/a.vcf.gz.tbi'), isNotNull);
    });

    test('accepts a query string', () {
      expect(validateTbiUrl('https://x.org/a.vcf.gz.tbi?token=abc'), isNull);
    });

    test('⚠️ a fragment is refused, as the server would, with a reason', () {
      // The server checks the text before the first `?`, which a bare fragment
      // leaves on the end.
      expect(validateTbiUrl('https://x.org/a.vcf.gz.tbi#x'), contains('#'));
    });

    test('is case-sensitive and follows the name rule', () {
      expect(validateTbiUrl('https://x.org/A.VCF.GZ.TBI'), isNotNull);
      expect(validateTbiUrl('https://x.org/a%20b.vcf.gz.tbi'), isNotNull);
    });
  });

  group('suggestTbiUrl', () {
    test('appends .tbi to a valid VCF address', () {
      expect(
        suggestTbiUrl('https://x.org/a.vcf.gz'),
        'https://x.org/a.vcf.gz.tbi',
      );
    });

    test('trims first', () {
      expect(
        suggestTbiUrl('  https://x.org/a.vcf.gz  '),
        'https://x.org/a.vcf.gz.tbi',
      );
    });

    test('⚠️ appends .tbi to the path, keeping the query string', () {
      // It used to append to the whole address: `?token=abc.tbi`, which the
      // index check refuses, leaving Add disabled over an optional field.
      final suggestion = suggestTbiUrl('https://x.org/a.vcf.gz?token=abc');
      expect(suggestion, 'https://x.org/a.vcf.gz.tbi?token=abc');
      expect(validateTbiUrl(suggestion!), isNull);
    });

    test('drops a fragment, which the server would refuse', () {
      final suggestion = suggestTbiUrl('https://x.org/a.vcf.gz?t=1#top');
      expect(suggestion, 'https://x.org/a.vcf.gz.tbi?t=1');
      expect(validateTbiUrl(suggestion!), isNull);
      expect(
        suggestTbiUrl('https://x.org/a.vcf.gz#top'),
        'https://x.org/a.vcf.gz.tbi',
      );
    });

    test('suggests nothing for an address that is not usable', () {
      // No point offering a suggestion built on something already wrong.
      expect(suggestTbiUrl(''), isNull);
      expect(suggestTbiUrl('not a url'), isNull);
      expect(suggestTbiUrl('https://x.org/a.zip'), isNull);
      expect(suggestTbiUrl('ftp://x.org/a.vcf.gz'), isNull);
    });
  });

  group('validateVcfName', () {
    test('accepts a bgzip VCF', () {
      expect(validateVcfName('00-common_all.vcf.gz'), isNull);
    });

    test('an uncompressed .vcf gets the bgzip command, not a shrug', () {
      // The commonest mistake, and the one place a message can save somebody
      // twenty minutes.
      final message = validateVcfName('panel.vcf');
      expect(message, isNotNull);
      expect(message, contains('bgzip'));
    });

    test('rejects anything else', () {
      expect(validateVcfName(''), isNotNull);
      expect(validateVcfName('panel.gz'), isNotNull);
      expect(validateVcfName('panel.vcf.gz.tbi'), isNotNull);
    });

    test('⚠️ a name the upload route refuses is caught here', () {
      // The route answers a bad name with a bare 403 after the set has been
      // created — the row is left pending and a guest has spent a slot.
      const rename =
          'Rename the file: only letters, digits, dot, dash and underscore '
          'are allowed.';
      expect(validateVcfName('dbSNP 155.vcf.gz'), rename);
      expect(validateVcfName('panel (1).vcf.gz'), rename);
      expect(validateVcfName('pänel.vcf.gz'), rename);
      expect(validateVcfName('-panel.vcf.gz'), contains('start with'));
      expect(validateVcfName('.panel.vcf.gz'), contains('start with'));
      expect(validateVcfName('a..b.vcf.gz'), contains('two dots'));
      expect(validateVcfName('.vcf.gz'), isNotNull);
      expect(validateVcfName('${'a' * 101}.vcf.gz'), contains('100'));
      expect(validateVcfName('${'a' * 100}.vcf.gz'), isNull);
      expect(validateVcfName('dbSNP_155.v2-common.vcf.gz'), isNull);
    });
  });

  group('validateTbiName', () {
    test('is optional and accepts an index', () {
      expect(validateTbiName(''), isNull);
      expect(validateTbiName('panel.vcf.gz.tbi'), isNull);
    });

    test('rejects a non-index', () {
      expect(validateTbiName('panel.vcf.gz'), isNotNull);
      expect(validateTbiName('panel.tbi'), isNotNull);
    });

    test('⚠️ follows the same name rule as the VCF', () {
      expect(validateTbiName('panel (1).vcf.gz.tbi'), contains('Rename'));
      expect(validateTbiName('${'a' * 101}.vcf.gz.tbi'), isNotNull);
      expect(validateTbiName('${'a' * 100}.vcf.gz.tbi'), isNull);
    });
  });

  group('validateTbiMatchesVcf', () {
    test('the index must be the VCF\'s name plus .tbi', () {
      expect(validateTbiMatchesVcf('a.vcf.gz', 'a.vcf.gz.tbi'), isNull);
      expect(validateTbiMatchesVcf('a.vcf.gz', 'b.vcf.gz.tbi'), isNotNull);
    });
  });
}
