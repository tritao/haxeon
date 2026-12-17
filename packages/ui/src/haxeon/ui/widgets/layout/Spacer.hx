package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;

/** Empty layout node that can consume available space on either axis. */
class Spacer implements View {
	static final GrowAxis:LayoutAxis = LayoutAxis.grow();

	final key:Key;

	/** The empty box. */
	public final style:LayoutStyle;

	/** An empty box sized by `width` and `height`; grow an axis to push the siblings apart. */
	public function new(key:String, ?width:LayoutAxis, ?height:LayoutAxis) {
		this.key = new Key(key);
		style = new LayoutStyle();
		style.width = width == null ? GrowAxis : width;
		style.height = height == null ? GrowAxis : height;
	}

	public function build(context:BuildContext):ViewRoot {
		var previousScope = context.scope;
		context.scope = previousScope.child(key);
		defer context.scope = previousScope;
		return context.createNode(context.rootId("spacer"), LayoutVisualKind.Box, style);
	}
}
