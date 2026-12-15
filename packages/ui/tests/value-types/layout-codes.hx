import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutTransaction;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.WidgetId;

function main():Int {
	var kinds = [LayoutVisualKind.Box, LayoutVisualKind.Text, LayoutVisualKind.Image, LayoutVisualKind.Custom];
	for (index in 0...kinds.length) {
		if (kinds[index].rawValue != index + 1) return 3;
	}
	var style = new LayoutStyle {width = LayoutAxis.fixed(42), height = LayoutAxis.grow(3, 90, 2)};
	if (style.width != LayoutAxis.fixed(42) || haxeon.Diff.mask(style, copied(style)) != 0) return 5;
	var node = new RenderNode(new WidgetId(1), LayoutVisualKind.Image, style);
	LayoutTransaction.check(node);
	if (node.visualKind.rawValue != 3) return 6;
	return 42;
}

/** `style` bound to a new local: a struct copy. */
function copied(style:LayoutStyle):LayoutStyle {
	var copy = style;
	return copy;
}
