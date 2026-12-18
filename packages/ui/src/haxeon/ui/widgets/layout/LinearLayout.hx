package haxeon.ui.widgets.layout;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.KeyedView;

/** Builds a row, column, or single-child box in one scoped pass, without allocating callbacks around each child list. */
internal class LinearLayout {
	static final ContentKey = new Key("content");

	public static function build(context:BuildContext, slot:Key, type:StyleType, styleId:Null<String>,
			style:LayoutStyle, children:Array<KeyedView>, ?reserved:WidgetId):RenderNode {
		var previousScope = context.scope;
		context.scope = previousScope.child(slot);
		defer context.scope = previousScope;
		var id = reserved == null ? context.rootId(type.name) : reserved;
		var node = context.styledLocal(id, LayoutVisualKind.Box,
			new StyleIdentity(type, styleId), style);
		var previousStyle = context.styleParent;
		context.styleParent = node.computedStyle;
		defer context.styleParent = previousStyle;
		for (child in children) node.add(child.build(context));
		return node;
	}

	public static function buildSingleChild(context:BuildContext, slot:Key, type:StyleType, styleId:Null<String>,
			style:LayoutStyle, child:View):RenderNode {
		var previousScope = context.scope;
		context.scope = previousScope.child(slot);
		defer context.scope = previousScope;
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
