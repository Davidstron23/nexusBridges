import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_bridges/src/l10n/app_strings.dart';

void main() {
  test('the history label shows the name of the first item', () {
    expect(
      stringsFor('es').historyFirstAndMore('lote.txt', 2),
      'lote.txt y 2 más',
    );
    expect(
      stringsFor('en').historyFirstAndMore('lote.txt', 2),
      'lote.txt and 2 more',
    );
  });
}
