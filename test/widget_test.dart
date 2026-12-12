import 'package:flutter_test/flutter_test.dart';

import 'package:chatline/main.dart';

void main() {
  testWidgets('ChatLine join room screen renders', (WidgetTester tester) async {
    await tester.pumpWidget(const ChatLineApp());

    expect(find.text('chatline'), findsOneWidget);
  });
}
