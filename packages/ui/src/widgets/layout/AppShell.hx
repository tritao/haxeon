package haxeon.ui.widgets.layout;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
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
struct AppShell implements View implements Equatable {
	static final SlotKey = Key("app-shell");

	final content:Child;
	final topBar:Null<Child>;
	final bottomBar:Null<Child>;
	final sidebar:Null<Child>;
	final inspector:Null<Child>;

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
			throw Exception("AppShell requires a content view");
		this.content = Child(content);
		this.topBar = topBar == null ? null : Child(topBar);
		this.bottomBar = bottomBar == null ? null : Child(bottomBar);
		this.sidebar = sidebar == null ? null : Child(sidebar);
		this.inspector = inspector == null ? null : Child(inspector);
		this.style = defaultStyle().overriddenBy(style);
		this.bodyStyle = defaultBodyStyle().overriddenBy(bodyStyle);
		this.bodyStyle.direction = LayoutDirection.LeftToRight;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var bodyChildren:Array<Keyed> = [];
			if (sidebar != null)
				bodyChildren.push(Keyed("sidebar", sidebar.view));
			bodyChildren.push(Keyed("content", SizedBox(content.view, LayoutAxis.grow(), LayoutAxis.grow())));
			if (inspector != null)
				bodyChildren.push(Keyed("inspector", inspector.view));

			var children:Array<Keyed> = [];
			if (topBar != null)
				children.push(Keyed("top-bar", topBar.view));
			children.push(Keyed("body", Row(bodyChildren, bodyStyle)));
			if (bottomBar != null)
				children.push(Keyed("bottom-bar", bottomBar.view));
			return Column(children, style).build(context);
		});
	}

	static function defaultStyle():LayoutStyle {
		var result = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		return result;
	}

	static function defaultBodyStyle():LayoutStyle {
		var result = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight
		};
		return result;
	}
}
