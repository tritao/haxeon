package haxeon.ui.widgets.layout;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;

/** Builds a row, column, or single-child box in one scoped pass, without allocating callbacks around each child list. */
internal class LinearLayout {
	static final ContentKey = new Key("content");

	public static function build(context:BuildContext, slot:Key, type:StyleType, styleId:Null<String>,
			style:LayoutStyle, children:Array<Keyed>, ?reserved:NodeId):RenderNode {
		var previousSlot = context.slot;
		context.slot = previousSlot.child(slot);
		defer context.slot = previousSlot;
		var id = reserved == null ? context.rootId(type.name) : reserved;
		var node = context.styledLocal(id, LayoutVisualKind.Box,
			new StyleIdentity(type, styleId), style);
		var previousStyle = context.styleParent;
		context.styleParent = node.computedStyle;
		defer context.styleParent = previousStyle;
		for (child in children) node.add(child.build(context));
		return node;
	}

	/** Whether `a` and `b` place the same children in the same order: each pair under one key, alike (`Keyed`). */
	public static function sameChildren(a:Array<Keyed>, b:Array<Keyed>):Bool {
		if (a == b) return true;
		if (a.length != b.length) return false;
		for (index in 0...a.length) if (a[index] != b[index]) return false;
		return true;
	}

	public static function buildSingleChild(context:BuildContext, slot:Key, type:StyleType, styleId:Null<String>,
			style:LayoutStyle, child:View):RenderNode {
		var previousSlot = context.slot;
		context.slot = previousSlot.child(slot);
		defer context.slot = previousSlot;
		var id = context.rootId(type.name);
		var node = context.styledLocal(id, LayoutVisualKind.Box,
			new StyleIdentity(type, styleId), style);
		var previousStyle = context.styleParent;
		context.styleParent = node.computedStyle;
		defer context.styleParent = previousStyle;
		node.add(context.buildKeyed(ContentKey, child));
		return node;
	}
}
