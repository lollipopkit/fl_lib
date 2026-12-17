import 'package:fl_lib/src/res/ui.dart';
import 'package:fl_lib/src/view/widget/bounded_flex_row.dart';
import 'package:material_ui/material_ui.dart';

final class KvRow extends StatelessWidget {
  final String k;
  final String v;
  final void Function()? onTap;
  final Widget? Function()? kBuilder;
  final Widget? Function()? vBuilder;

  const KvRow({
    super.key,
    required this.k,
    required this.v,
    this.onTap,
    this.kBuilder,
    this.vBuilder,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: BoundedFlexRow(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            kBuilder?.call() ?? Text(k, style: UIs.text12),
            UIs.width7,
            () {
              final custom = vBuilder?.call();
              if (custom is Flexible) return custom;
              return Flexible(
                child: custom ??
                    Text(
                      v,
                      style: UIs.text11Grey,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
              );
            }(),
            if (onTap != null) UIs.width7,
            if (onTap != null) const Icon(Icons.keyboard_arrow_right, size: 16),
          ],
        ),
      ),
    );
  }
}
