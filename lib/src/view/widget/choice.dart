import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Deduplicates [value] while preserving insertion order, and keeps at most
/// one item when [multiple] is false.
List<T> _normalizeSelection<T>(List<T> value, {required bool multiple}) {
  final seen = <T>{};
  final normalized = <T>[];
  for (final item in value) {
    if (seen.add(item)) {
      normalized.add(item);
      if (!multiple) break;
    }
  }
  return normalized;
}

/// Holds the current selection for [Choice] and builds per-item toggle
/// callbacks respecting [multiple] and [clearable].
final class ChoiceController<T> {
  ChoiceController({
    required List<T> value,
    required this.multiple,
    required this.clearable,
    required this.onChange,
  }) : _value = List<T>.unmodifiable(
         _normalizeSelection(value, multiple: multiple),
       );

  List<T> _value;
  final bool multiple;
  final bool clearable;
  final ValueChanged<List<T>> onChange;

  /// Current selected values.
  List<T> get value => _value;

  /// Whether [item] is currently selected.
  bool selected(T item) => _value.contains(item);

  /// Returns a [ChoiceChip.onSelected]-compatible callback for [item].
  ValueChanged<bool> onSelected(T item) => (isSelected) {
    final next = List<T>.of(_value);
    if (multiple) {
      if (isSelected) {
        if (!next.contains(item)) next.add(item);
      } else if (clearable || next.length > 1) {
        next.remove(item);
      }
    } else {
      if (isSelected) {
        next
          ..clear()
          ..add(item);
      } else if (clearable) {
        next.remove(item);
      }
    }
    if (!listEquals(next, _value)) {
      _value = List<T>.unmodifiable(next);
      onChange(next);
    }
  };
}

/// Manages single- or multi-select chip state without external UI dependencies.
class Choice<T> extends StatefulWidget {
  const Choice({
    super.key,
    required this.builder,
    this.value = const [],
    this.onChanged,
    this.multiple = false,
    this.clearable = false,
    this.child,
  });

  final List<T> value;
  final ValueChanged<List<T>>? onChanged;
  final bool multiple;
  final bool clearable;
  final Widget? child;
  final Widget Function(ChoiceController<T> state, Widget? child) builder;

  @override
  State<Choice<T>> createState() => _ChoiceState<T>();
}

class _ChoiceState<T> extends State<Choice<T>> {
  // Defensive copy of the last `widget.value` so in-place mutations on the
  // caller's list are still detected in `didUpdateWidget`.
  late List<T> _lastWidgetValue = _normalizeSelection(
    widget.value,
    multiple: widget.multiple,
  );
  late List<T> _value = List<T>.of(_lastWidgetValue);

  @override
  void didUpdateWidget(covariant Choice<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextWidgetValue = _normalizeSelection(
      widget.value,
      multiple: widget.multiple,
    );
    if (widget.onChanged != null) {
      // Controlled (or hybrid callers that update their backing list inside
      // `onChanged` before rebuilding): always reconcile with the parent's
      // value so rejected/adjusted updates never drift out of sync.
      _value = List<T>.of(nextWidgetValue);
    } else if (!listEquals(_lastWidgetValue, nextWidgetValue) ||
        oldWidget.multiple != widget.multiple) {
      // Uncontrolled callers (e.g. `TagSwitcher`): preserve local selection
      // across unrelated parent rebuilds unless the initial value or mode
      // actually changed.
      _value = List<T>.of(nextWidgetValue);
    }
    _lastWidgetValue = nextWidgetValue;
  }

  void _handleChange(List<T> next) {
    setState(() => _value = next);
    widget.onChanged?.call(List<T>.of(next));
  }

  @override
  Widget build(BuildContext context) {
    final controller = ChoiceController<T>(
      value: _value,
      multiple: widget.multiple,
      clearable: widget.clearable,
      onChange: _handleChange,
    );
    return widget.builder(controller, widget.child);
  }
}

final class ChoiceWidget<T> extends StatelessWidget {
  const ChoiceWidget({
    super.key,
    this.clearable = false,
    this.multi = false,
    this.display,
    this.avatar,
    required this.items,
    required this.selected,
    required this.onChanged,
  });

  final bool multi;
  final bool clearable;
  final String? Function(T)? display;

  /// Drawn inside each chip, before its label.
  ///
  /// For a list whose entries are instances of something with a mark of its
  /// own — servers, say. Null for the whole list, or for one item, leaves the
  /// chip as it was.
  final Widget? Function(T)? avatar;

  final List<T> items;
  final List<T> selected;
  final void Function(List<T>) onChanged;

  @override
  Widget build(BuildContext context) {
    return Choice<T>(
      onChanged: onChanged,
      multiple: multi,
      clearable: clearable,
      value: selected,
      builder: (state, _) => Wrap(
        children: List<Widget>.generate(
          items.length,
          (index) {
            final item = items.elementAtOrNull(index);
            if (item == null) return UIs.placeholder;
            return ChoiceChipX<T>(
              key: ValueKey(item),
              label: display?.call(item) ?? item.toString(),
              avatar: avatar?.call(item),
              state: state,
              value: item,
            );
          },
        ),
      ),
    );
  }
}

class ChoiceChipX<T> extends StatelessWidget {
  const ChoiceChipX({
    super.key,
    required this.label,
    required this.state,
    required this.value,
    this.avatar,
    this.onSelected,
    this.outPadding,
    this.padding = const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
    this.labelPadding = const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
    this.showCheckmark = true,
    this.color,
  });

  final String label;

  /// Drawn before the label. Sized by the caller; `ChoiceChip` gives it the
  /// height of the label's line either way.
  final Widget? avatar;

  final ChoiceController<T> state;
  final T value;
  final void Function(T, bool)? onSelected;
  final EdgeInsetsGeometry? outPadding;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry labelPadding;
  final bool showCheckmark;
  final WidgetStateProperty<Color>? color;

  @override
  Widget build(BuildContext context) {
    final outPadding = this.outPadding ??
        EdgeInsets.only(
          left: 5,
          right: 5,
          top: isDesktop ? 7 : 0,
        );
    return Padding(
      padding: outPadding,
      child: ChoiceChip(
        label: Text(label),
        avatar: avatar,
        side: BorderSide.none,
        showCheckmark: showCheckmark,
        padding: padding,
        labelPadding: labelPadding,
        color: color, // ?? ChoiceChipColor(context),
        selected: state.selected(value),
        elevation: 0,
        pressElevation: 0,
        onSelected: (val) {
          state.onSelected(value)(val);
          onSelected?.call(value, val);
        },
      ),
    );
  }
}

final class ChoiceChipColor extends WidgetStateProperty<Color> {
  final BuildContext context;

  ChoiceChipColor(this.context);

  @override
  Color resolve(Set<WidgetState> states) {
    final isDark = context.isDark;
    final isSelected = states.contains(WidgetState.selected);
    return switch ((isSelected, isDark)) {
      (true, false) => const Color.fromARGB(8, 22, 22, 22),
      (true, true) => const Color.fromARGB(8, 255, 255, 255),
      (false, false) => const Color.fromARGB(16, 10, 10, 10),
      (false, true) => const Color.fromARGB(16, 255, 255, 255),
    };
  }
}
