import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('InkBoundary preserves all inherited DefaultTextStyle fields', (
    tester,
  ) async {
    const style = TextStyle(fontSize: 17, color: Colors.teal);
    const heightBehavior = TextHeightBehavior(
      applyHeightToFirstAscent: false,
      applyHeightToLastDescent: false,
    );
    late DefaultTextStyle observed;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DefaultTextStyle(
            style: style,
            textAlign: TextAlign.end,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
            textWidthBasis: TextWidthBasis.longestLine,
            textHeightBehavior: heightBehavior,
            child: InkBoundary(
              child: Builder(
                builder: (context) {
                  observed = DefaultTextStyle.of(context);
                  return const Text('one\ntwo');
                },
              ),
            ),
          ),
        ),
      ),
    );

    expect(observed.style, style);
    expect(observed.textAlign, TextAlign.end);
    expect(observed.softWrap, isFalse);
    expect(observed.overflow, TextOverflow.ellipsis);
    expect(observed.maxLines, 1);
    expect(observed.textWidthBasis, TextWidthBasis.longestLine);
    expect(observed.textHeightBehavior, heightBehavior);
  });

  testWidgets('InkBoundary clips ListTile ink to its own bounds', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              const SizedBox(key: Key('header'), height: 48),
              Expanded(
                child: InkBoundary(
                  child: ListView.builder(
                    itemCount: 20,
                    itemBuilder: (_, i) => ListTile(
                      key: Key('tile-$i'),
                      selected: i == 0,
                      selectedTileColor: Colors.purple,
                      title: Text('row $i'),
                      onTap: () {},
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    await tester.drag(find.byType(ListView), const Offset(0, -100));
    await tester.pump();

    final headerRect = tester.getRect(find.byKey(const Key('header')));
    final listRect = tester.getRect(find.byType(ListView));
    final firstTile = find.byKey(const Key('tile-0'), skipOffstage: false);
    expect(tester.getRect(firstTile).top, lessThan(listRect.top));

    final tileElement = tester.element(firstTile);
    final inkElement =
        tileElement.findAncestorStateOfType<State<Material>>()!.context;
    final inkRect = tester.getRect(
      find.byElementPredicate((e) => e == inkElement),
    );
    expect(inkRect, listRect);
    expect(inkRect.top, greaterThanOrEqualTo(headerRect.bottom));
    expect(
      Material.of(tileElement),
      paints
        ..clipRect(rect: Offset.zero & listRect.size)
        ..rect(color: Colors.purple),
    );
  });
}
