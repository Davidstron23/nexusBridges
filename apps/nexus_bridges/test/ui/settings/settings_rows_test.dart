import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_bridges/src/ui/settings/settings_rows.dart';
import 'package:nexus_bridges/src/ui/theme/app_theme.dart';

Future<void> _pump(WidgetTester tester, List<String> items) {
  return tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: SettingsRowList<String>(
          items: items,
          idOf: (item) => item,
          rowBuilder: (context, item, index) => Text(item),
          emptyText: 'empty',
        ),
      ),
    ),
  );
}

void main() {
  for (final left in [
    <String>['c'],
    <String>[],
  ]) {
    testWidgets('two rows leaving at once, keeping $left', (tester) async {
      await _pump(tester, ['a', 'b', ...left]);
      await _pump(tester, left);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('a'), findsNothing);
      expect(find.text('b'), findsNothing);
      expect(find.text('c'), left.isEmpty ? findsNothing : findsOneWidget);
      expect(find.text('empty'), left.isEmpty ? findsOneWidget : findsNothing);
    });
  }
}
