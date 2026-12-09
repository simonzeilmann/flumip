import 'package:flumip_client/flumip_client.dart';
import 'package:flumip_flutter/snp/add_custom_snp_dialog.dart';
import 'package:flumip_flutter/snp/picked_file.dart';
import 'package:flumip_flutter/ui/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// The add dialog as a guest on a public instance sees it: upload only, small
/// files only, never shared.
void main() {
  final genome = Genome(
    id: 3,
    name: 'hg38',
    description: '',
    category: 'Homo sapiens',
    path: '/opt/flumip/data/genomes/human/hg38',
    size: 3_100_000_000,
    indexed: true,
    indexing: false,
    active: true,
  );

  const limits = GuestSnpLimits(
    maxBytes: 10 * 1024 * 1024,
    retention: Duration(days: 7),
  );

  Future<void> pumpDialog(WidgetTester tester, PickedFile vcf) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: AddCustomSnpDialog(
            genome: genome,
            uploadAvailable: true,
            pickFile: ({required accept}) async => vcf,
            guestLimits: limits,
          ),
        ),
      ),
    );
  }

  Finder addButton() => find.widgetWithText(ElevatedButton, 'Add');

  testWidgets('offers only an upload, and no sharing', (tester) async {
    await pumpDialog(
      tester,
      const PickedFile(name: 'panel.vcf.gz', size: 2000, handle: Object()),
    );

    expect(find.text('Fetch from a URL'), findsNothing);
    expect(find.text('Choose the .vcf.gz file'), findsOneWidget);
    // No index of their own: the server refuses one from a guest.
    expect(find.textContaining('.vcf.gz.tbi'), findsNothing);
    expect(find.textContaining('builds its tabix index'), findsOneWidget);
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.textContaining('deleted automatically after 7 days'), findsOne);
  });

  testWidgets('a small file can be added', (tester) async {
    await pumpDialog(
      tester,
      const PickedFile(name: 'panel.vcf.gz', size: 2000, handle: Object()),
    );
    await tester.enterText(find.byType(TextField).first, 'my panel');
    await tester.tap(find.text('Choose the .vcf.gz file'));
    await tester.pumpAndSettle();

    expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNotNull);
    // Small is expected here, so no "did you pick the index?" warning.
    expect(find.textContaining('looks small'), findsNothing);
  });

  testWidgets('a file over the limit is refused before it is sent', (
    tester,
  ) async {
    await pumpDialog(
      tester,
      const PickedFile(
        name: 'genome-wide.vcf.gz',
        size: 11 * 1024 * 1024,
        handle: Object(),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'too big');
    await tester.tap(find.text('Choose the .vcf.gz file'));
    await tester.pumpAndSettle();

    expect(find.textContaining('this server accepts'), findsOneWidget);
    expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNull);
  });

  group('⚠️ an index must be named for its own VCF', () {
    // htslib looks for `<vcf>.tbi`, and so does the server when it settles an
    // upload: `a.vcf.gz` beside `b.vcf.gz.tbi` is a set whose index is never
    // found.
    Future<void> pumpFull(
      WidgetTester tester, {
      required PickedFile vcf,
      required PickedFile tbi,
    }) async {
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: AddCustomSnpDialog(
              genome: genome,
              uploadAvailable: true,
              pickFile: ({required accept}) async =>
                  accept == tbiAccept ? tbi : vcf,
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField).first, 'my panel');
      await tester.tap(find.text('Upload files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose the .vcf.gz file'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose the .vcf.gz.tbi index (optional)'));
      await tester.pumpAndSettle();
    }

    testWidgets('a mismatched upload is refused', (tester) async {
      await pumpFull(
        tester,
        vcf: const PickedFile(name: 'a.vcf.gz', size: 2000000, handle: 0),
        tbi: const PickedFile(name: 'b.vcf.gz.tbi', size: 2000, handle: 0),
      );

      expect(find.textContaining('must be named a.vcf.gz.tbi'), findsOneWidget);
      expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNull);
    });

    testWidgets('a matching upload is accepted', (tester) async {
      await pumpFull(
        tester,
        vcf: const PickedFile(name: 'a.vcf.gz', size: 2000000, handle: 0),
        tbi: const PickedFile(name: 'a.vcf.gz.tbi', size: 2000, handle: 0),
      );

      expect(find.textContaining('must be named'), findsNothing);
      expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNotNull);
    });

    // The server stores a downloaded index as `<vcf name>.tbi`, so an index
    // published under another name works. Typing in the field must still
    // repaint: a bad index address used to show no error until something else
    // rebuilt the dialog.
    testWidgets('an index address under another name is accepted, a bad one '
        'is refused as it is typed', (tester) async {
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: AddCustomSnpDialog(
              genome: genome,
              pickFile: ({required accept}) async => null,
            ),
          ),
        ),
      );
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'my panel');
      await tester.enterText(fields.at(2), 'https://x.org/a.vcf.gz');
      await tester.pump();
      expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNotNull);

      await tester.tap(fields.at(3));
      await tester.enterText(fields.at(3), 'https://x.org/b.vcf.gz.tbi');
      await tester.pump();
      expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNotNull);

      await tester.enterText(fields.at(3), 'https://x.org/b.txt');
      await tester.pump();
      expect(
        find.text('The address should end in .vcf.gz.tbi.'),
        findsOneWidget,
      );
      expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNull);
    });

    testWidgets('⚠️ a VCF address with a query string can still be added', (
      tester,
    ) async {
      // The prefilled index address used to be `…?token=abc.tbi`, which the
      // index check refused, so Add stayed disabled over an optional field.
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: AddCustomSnpDialog(
              genome: genome,
              pickFile: ({required accept}) async => null,
            ),
          ),
        ),
      );
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'my panel');
      await tester.enterText(fields.at(2), 'https://x.org/a.vcf.gz?token=abc');
      await tester.pump();

      expect(find.text('https://x.org/a.vcf.gz.tbi?token=abc'), findsOneWidget);
      expect(tester.widget<ElevatedButton>(addButton()).onPressed, isNotNull);
    });
  });
}
