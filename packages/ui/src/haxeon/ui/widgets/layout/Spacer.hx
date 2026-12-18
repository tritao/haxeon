package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Empty layout node that can consume available space on either axis. */
struct Spacer implements View implements Equatable {
	static final GrowAxis:LayoutAxis = LayoutAxis.grow();

	static final SlotKey = new Key("spacer");

	/** The empty box. */
	public final style:LayoutStyle;

	/** An empty box sized by `width` and `height`; grow an axis to push the siblings apart. */
	public function new(?width:LayoutAxis, ?height:LayoutAxis) {
		style = new LayoutStyle();
		style.width = width == null ? GrowAxis : width;
		style.height = height == null ? GrowAxis : height;
	}

	public function build(context:BuildContext):ViewRoot {
		var previousSlot = context.slot;
		context.slot = previousSlot.child(SlotKey);
		defer context.slot = previousSlot;
		return context.createNode(context.rootId("spacer"), LayoutVisualKind.Box, style);
	}
}
