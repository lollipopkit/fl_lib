import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a slider goes on from a colour that was typed', (tester) async {
    final picked = <Color>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: ColorPicker(
            color: const Color(0xFF102030),
            // Not given back, as by a dialog that takes it on OK.
            onColorChanged: picked.add,
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '#8b2252');
    await tester.pump();
    expect(picked.last, const Color(0xFF8B2252));

    final sliders = tester.widgetList<Slider>(find.byType(Slider)).toList();
    expect(sliders.map((s) => s.value), [0x8B, 0x22, 0x52]);
    sliders.first.onChanged!(0xFF);
    sliders.first.onChangeEnd!(0xFF);
    await tester.pump();
    expect(picked.last, const Color(0xFFFF2252));
    expect(find.text('#ff2252'), findsOneWidget);
  });
}
