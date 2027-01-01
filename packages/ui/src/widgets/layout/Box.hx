package haxeon.ui.widgets.layout;

import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

/** Where a `Box` goes and whether it takes pointer input. */
typedef BoxOptions = {
	/** Its left edge from its parent's, which places it outside the flow of its siblings; 0 when only `y` is given. */
	?x:Float,

	/** Its top edge from its parent's, which places it outside the flow of its siblings; 0 when only `x` is given. */
	?y:Float,

	/** Its stacking order among its siblings; 0 by default. */
	?zIndex:Int,

	/** Whether its own area takes pointer input, true by default; its child does either way. */
	?hitTest:Bool
}

/**
 * A filled rectangle, empty or around one child: a divider, a status dot, a highlight, a card. Style rules select it by its
 * `styleId` or `classes`, which is how it gets a border or a shadow.
 */
struct Box implements View implements Equatable {
	/** The style type of its node, "box". */
	public static final Kind = StyleType("box");

	static final SlotKey = Key("box");
	static final NoClasses:Array<StyleClass> = [];

	final child:Null<Child>;
	final styleId:Null<String>;
	final classes:Array<StyleClass>;
	final hitTest:Bool;

	/** The box, with the size, fill, corners and place given. */
	public final style:LayoutStyle;

	/** A `width` by `height` box filled with `background`, its corners rounded by `radius`, around `child` if there is one. */
	public function new(width:LayoutAxis, height:LayoutAxis, background:Color, radius:Float = 0.0, ?child:View,
			?options:BoxOptions, ?styleId:String, ?classes:Array<StyleClass>) {
		this.child = child == null ? null : Child(child);
		this.styleId = styleId;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
		hitTest = options?.hitTest ?? true;
		var box = LayoutStyle {width, height, background};
		if (radius != 0.0) box.radius = CornerRadii.all(radius);
		var x = options?.x;
		var y = options?.y;
		if (x != null || y != null) {
			box.positioning = LayoutPositioning.Absolute;
			box.positionX = x ?? 0.0;
			box.positionY = y ?? 0.0;
		}
		var zIndex = options?.zIndex;
		if (zIndex != null) box.zIndex = zIndex;
		style = box;
	}

	public function build(context:BuildContext):ViewRoot {
		var node = child == null
			? context.styledLocal(context.rootId("box"), LayoutVisualKind.Box,
			StyleIdentity(Kind, styleId, classes), style)
			: LinearLayout.buildSingleChild(context, SlotKey, Kind, styleId, style, child.view, classes);
		node.hitTestSelf = hitTest;
		return node;
	}
}
