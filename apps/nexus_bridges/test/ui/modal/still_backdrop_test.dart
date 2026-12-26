import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_bridges/src/ui/modal/still_backdrop.dart';

void main() {
  final boundary = GlobalKey();
  final tone = ValueNotifier<Color>(const Color(0xFFFF0000));

  Widget host({required bool covered}) => RepaintBoundary(
    key: boundary,
    child: StillBackdropBoundary(
      covered: covered,
      pixelRatio: 1,
      child: Center(
        child: RepaintBoundary(
          child: ValueListenableBuilder<Color>(
            valueListenable: tone,
            builder: (context, color, _) =>
                ColoredBox(color: color, child: const SizedBox.expand()),
          ),
        ),
      ),
    ),
  );

  RenderStillBackdrop backdrop(WidgetTester tester) =>
      tester.renderObject(find.byType(StillBackdropBoundary));

  Future<Color> centre(WidgetTester tester) async {
    final color = await tester.runAsync(() async {
      final box =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await box.toImage();
      final bytes = await image.toByteData();
      final at = 4 * (image.width * (image.height ~/ 2) + image.width ~/ 2);
      return Color.fromARGB(
        bytes!.getUint8(at + 3),
        bytes.getUint8(at),
        bytes.getUint8(at + 1),
        bytes.getUint8(at + 2),
      );
    });
    return color!;
  }

  setUp(() => tone.value = const Color(0xFFFF0000));

  testWidgets('stays live while nothing covers it', (tester) async {
    await tester.pumpWidget(host(covered: false));
    await tester.pump(stillBackdropDelay * 2);
    expect(backdrop(tester).showsImage, isFalse);
  });

  testWidgets('becomes an image with the same pixels once still', (
    tester,
  ) async {
    await tester.pumpWidget(host(covered: true));
    expect(backdrop(tester).showsImage, isFalse);
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    expect(backdrop(tester).showsImage, isTrue);
    expect(await centre(tester), const Color(0xFFFF0000));
  });

  testWidgets('a repaint inside a nested boundary shows at once', (
    tester,
  ) async {
    await tester.pumpWidget(host(covered: true));
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    tone.value = const Color(0xFF00FF00);
    await tester.pump();
    expect(backdrop(tester).showsImage, isFalse);
    expect(await centre(tester), const Color(0xFF00FF00));
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    expect(backdrop(tester).showsImage, isTrue);
    expect(await centre(tester), const Color(0xFF00FF00));
  });

  testWidgets('a repaint in the very frame of the capture is not lost', (
    tester,
  ) async {
    await tester.pumpWidget(host(covered: true));
    tone.value = const Color(0xFF0000FF);
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    expect(await centre(tester), const Color(0xFF0000FF));
    await tester.pump(stillBackdropDelay * 2);
    expect(await centre(tester), const Color(0xFF0000FF));
  });

  testWidgets('uncovering it goes back to live content', (tester) async {
    await tester.pumpWidget(host(covered: true));
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    await tester.pumpWidget(host(covered: false));
    expect(backdrop(tester).showsImage, isFalse);
    expect(await centre(tester), const Color(0xFFFF0000));
  });

  testWidgets('StillBackdrop is covered only under another route', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: StillBackdrop(child: SizedBox.expand())),
    );
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    expect(backdrop(tester).showsImage, isFalse);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      DialogRoute<void>(
        context: navigator.context,
        builder: (_) => const SizedBox.shrink(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(stillBackdropDelay);
    await tester.pump();
    expect(backdrop(tester).showsImage, isTrue);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(backdrop(tester).showsImage, isFalse);
  });
}
