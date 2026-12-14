package haxeon.ui.widgets.layout;

import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.widgets.KeyedView;

/** Builds a row, column, or single-child box in one scoped pass, without allocating callbacks around each child list. */
internal class LinearLayout {
	static final ContentKey = new Key("content");

	public static function build(context:BuildContext, key:Key, tags:Array<String>, style:LayoutStyle,
			children:Array<KeyedView>, ?reserved:WidgetId):RenderNode {
		var previousScope = context.scope;
		context.scope = previousScope.child(key);
		defer context.scope = previousScope;
		var kind = tags[0];
		var id = reserved == null ? context.rootId(kind) : reserved;
		var node = context.styledLocal(id, LayoutVisualKind.Box,
			new StyleIdentity(kind, key.rawValue, key.rawValue, null, tags), style);
		var previousStyle = context.styleParent;
		context.styleParent = node.computedStyle;
		defer context.styleParent = previousStyle;
		for (child in children) node.add(child.build(context));
		return node;
	}

	public static function buildSingleChild(context:BuildContext, key:Key, tags:Array<String>, style:LayoutStyle,
			child:View):RenderNode {
		var previousScope = context.scope;
		context.scope = previousScope.child(key);
		defer context.scope = previousScope;
		var kind = tags[0];
		var id = context.rootId(kind);
		var node = context.styledLocal(id, LayoutVisualKind.Box,
			new StyleIdentity(kind, key.rawValue, key.rawValue, null, tags), style);
		var previousStyle = context.styleParent;
		context.styleParent = node.computedStyle;
		defer context.styleParent = previousStyle;
		node.add(context.buildKeyed(ContentKey, child));
		return node;
	}
}
