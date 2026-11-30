package haxeon.ui.widgets.layout;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;

/** A line separating content: across its parent's width (`vertical` false), or down its height. */
class Divider implements View {
	final key:Key;
	final vertical:Bool;
	final thickness:Float;
	final color:Null<Color>;

	/** A line `thickness` thick, in `color`, or the theme's border color when it is left out. */
	public function new(key:String, vertical:Bool = false, thickness:Float = 1.0, ?color:Color) {
		this.key = new Key(key);
		this.vertical = vertical;
		this.thickness = thickness;
		this.color = color;
	}

	public function body(context:BuildContext):ViewRoot return context.withScope(key, () -> {
		var style = new LayoutStyle();
		style.width = vertical ? LayoutAxis.fixed(thickness) : LayoutAxis.grow();
		style.height = vertical ? LayoutAxis.grow() : LayoutAxis.fixed(thickness);
		style.background = color ?? context.theme.tokens.border;
		return context.createNode(context.rootId("divider"), LayoutVisualKind.Box, style);
	});
}
