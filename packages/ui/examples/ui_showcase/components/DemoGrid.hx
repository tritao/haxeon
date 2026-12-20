package components;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;

/** Simple responsive container for peer demo cards that stacks on narrow viewports (< 860px). */
class DemoGrid {
	public static inline final STACK_BREAKPOINT:Float = 860.0;

	public static function build(key:String, children:Array<Keyed>, style:LayoutStyle):View
		return DemoGridView(children, style);
}

private class DemoGridView implements View {
	final children:Array<Keyed>;
	final style:LayoutStyle;

	public function new(children:Array<Keyed>, style:LayoutStyle) {
		this.children = children;
		this.style = style;
	}

	public function build(context:BuildContext):ViewRoot {
		if (context.viewportWidth < DemoGrid.STACK_BREAKPOINT) {
			var stacked = style;
			stacked.direction = LayoutDirection.TopToBottom;
			stacked.width = LayoutAxis.grow();
			stacked.height = LayoutAxis.fit();
			return Column(children, stacked).build(context);
		}
		return Row(children, style).build(context);
	}
}
