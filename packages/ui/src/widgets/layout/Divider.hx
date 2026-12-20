package haxeon.ui.widgets.layout;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.NodeStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;

/** A line separating content: across its parent's width (`vertical` false), or down its height. */
struct Divider implements View implements Equatable {
	static final SlotKey = Key("divider");

	final color:Null<Color>;

	/** A line `thickness` thick, in `color`, or the theme's border color when it is left out. */
	public function new(final vertical:Bool = false, final thickness:Float = 1.0, ?color:Color) {
		this.color = color;
	}

	public function build(context:BuildContext):ViewRoot {
		var id = context.keyedRootId(SlotKey, "divider");
		var style = LayoutStyle {
			width = vertical ? LayoutAxis.fixed(thickness) : LayoutAxis.grow(),
			height = vertical ? LayoutAxis.grow() : LayoutAxis.fixed(thickness),
			background = color ?? context.theme.tokens.border
		};
		return context.createResolvedNode(id, LayoutVisualKind.Box, NodeStyle.of(style));
	}
}
