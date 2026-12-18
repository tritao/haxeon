package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.SizedBox;

/**
	Application chrome composition with optional top bar, side rails, and a
	growing main content slot. Routing, state, and slot-specific styling remain
	owned by the caller.
*/
class AppShell implements View {
	static final SlotKey = new Key("app-shell");

	final topBar:Null<View>;
	final bottomBar:Null<View>;
	final sidebar:Null<View>;
	final content:View;
	final inspector:Null<View>;

	/** The whole shell's box. */
	public final style:LayoutStyle;

	/** The box of the row between the bars, holding the sidebar, content and inspector. */
	public final bodyStyle:LayoutStyle;

	/**
	 * A window's frame: `content` growing in the middle, with an optional `topBar` and `bottomBar` across it and
	 * `sidebar` and `inspector` beside it. Throws without content.
	 */
	public function new(content:View, ?topBar:View, ?sidebar:View,
			?inspector:View, ?style:LayoutStyle, ?bodyStyle:LayoutStyle, ?bottomBar:View) {
		if (content == null)
			throw new Exception("AppShell requires a content view");
		this.content = content;
		this.topBar = topBar;
		this.bottomBar = bottomBar;
		this.sidebar = sidebar;
		this.inspector = inspector;
		this.style = defaultStyle().overriddenBy(style);
		this.bodyStyle = defaultBodyStyle().overriddenBy(bodyStyle);
		this.bodyStyle.direction = LayoutDirection.LeftToRight;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var bodyChildren:Array<Keyed> = [];
			if (sidebar != null)
				bodyChildren.push(new Keyed("sidebar", sidebar));
			bodyChildren.push(new Keyed("content", new SizedBox(content, LayoutAxis.grow(), LayoutAxis.grow())));
			if (inspector != null)
				bodyChildren.push(new Keyed("inspector", inspector));

			var children:Array<Keyed> = [];
			if (topBar != null)
				children.push(new Keyed("top-bar", topBar));
			children.push(new Keyed("body", new Row(bodyChildren, bodyStyle)));
			if (bottomBar != null)
				children.push(new Keyed("bottom-bar", bottomBar));
			return new Column(children, style).build(context);
		});
	}

	static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}

	static function defaultBodyStyle():LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight
		};
		return result;
	}
}
