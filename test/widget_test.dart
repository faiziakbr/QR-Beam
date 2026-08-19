import 'package:flutter_test/flutter_test.dart';
import 'package:qr_beam/main.dart';
import 'package:qr_beam/qr_scanner_screen.dart';

void main() {
  testWidgets('App loads QR Scanner screen smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const MyApp());

    expect(find.byType(QrScannerScreen), findsOneWidget);
    expect(find.text('Continuous QR Scanner'), findsOneWidget);
  });
}
