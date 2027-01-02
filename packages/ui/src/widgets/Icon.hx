package haxeon.ui.widgets;
import haxeon.ui.Length;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Image;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconData;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;

/** Font-independent vector icon rendered from an embedded typed path. */
struct Icon implements View implements Equatable {
	static final SlotKey = Key("icon");

	/** Which icon it shows. */
	public final name:IconName;

	/** The side of its square box; in ems it counts the font size it is built under. */
	public final size:Length;

	/** Its color; the theme's text color when null. */
	public final color:Null<Color>;

	/** Its accessible name; without one it is decorative and assistive technology skips it. */
	public final label:Null<String>;

	/** The icon `name`, `size` square, a rem by default, so it grows with the text. Throws when `size` is not positive. */
	public function new(name:IconName, ?size:Length, ?color:Color, ?label:String) {
		if (size != null && size.amount <= 0.0) throw Exception("Icons require a positive size");
		this.name = name;
		this.size = size ?? Length.rem(1.0);
		this.color = color;
		this.label = label;
	}

	public function build(context:BuildContext):ViewRoot {
		var previousSlot = context.slot;
		context.slot = previousSlot.child(SlotKey);
		defer context.slot = previousSlot;
		var side = context.pixels(size);
		var node = context.createNode(context.rootId("icon"), LayoutVisualKind.Custom,
			LayoutStyle {width = LayoutAxis.fixed(side), height = LayoutAxis.fixed(side)});
		node.hitTestSelf = false;
		final iconName = name;
		final paintColor = color ?? context.theme.tokens.textPrimary;
		node.onPaint((canvas, geometry:ResolvedLayoutItem) -> {
			if (geometry.width <= 0.0 || geometry.height <= 0.0) return;
			canvas.save();
			defer canvas.restore();
			canvas.scale(geometry.width / 24.0, geometry.height / 24.0);
			canvas.strokeTransient(IconData.build(iconName), paintColor, 2.0, LineCap.Round, LineJoin.Round);
		});
		if (label != null) node.semantics = Semantics(AccessibilityRole.Image, label);
		return node;
	}
}
