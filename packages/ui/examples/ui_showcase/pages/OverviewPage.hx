package pages;

import haxeon.ui.core.UiFrameMetrics;
import components.LiveCaption;
import components.LiveCaption.LiveReading;
import haxeon.ui.Insets;



import UiExplorer;
import components.DemoCard;
import components.DemoGrid;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;

/** Landing page for the Haxeon UI framework and its live catalog. */
class OverviewPage {
	/** The live viewport card's description: the nodes of the last frame (UiExplorer.sampleLiveReadings). */
	public static function frameNodesText(metrics:Null<UiFrameMetrics>):String {
		return metrics == null
			? "Frame metrics become available after the first presentation."
			: '${metrics.nodeCount} retained nodes in the most recently completed frame.';
	}

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Haxeon UI",
			"A Haxeon-native UI framework for stateful applications, accessible controls and rich graphics.");

		items.push(explorer.keyed("overview-runtime", DemoGrid.build("overview-runtime-grid", [
			explorer.keyed("framework-card", DemoCard.build("framework-card", "FRAMEWORK",
				"Haxeon UI", "Widgets, state, styling, layout and semantics are owned in Haxeon.",
				explorer.panelStyle(), explorer.context.buildContext.theme.tokens.accent)),
			explorer.keyed("host-card", DemoCard.build("host-card", "NATIVE DEPENDENCY",
				explorer.platformLabel, "NativeKit supplies the window, platform input and graphics surface.",
				explorer.panelStyle(), explorer.context.buildContext.theme.tokens.accent)),
			explorer.keyed("viewport-card", DemoCard.withDescription("viewport-card", "LIVE VIEWPORT",
				'${explorer.width.toInt()} × ${explorer.height.toInt()}',
				LiveCaption(explorer, LiveReading.FrameNodes),
				explorer.panelStyle(), explorer.context.buildContext.theme.tokens.accent))
		], explorer.rowStyle(10.0))));

		var compact = explorer.width < 860.0;
		var rowOneItems:Array<Keyed> = [
			explorer.keyed("controls", destination(explorer, "Controls & state",
				"Buttons, selection, ranges and progress.", "controls")),
			explorer.keyed("text", destination(explorer, "Text & input",
				"Editing, selection, IME and multilingual text.", "text")),
			explorer.keyed("layout", destination(explorer, "Layout & data",
				"Responsive composition, scrolling and virtualization.", "layout"))
		];
		var rowTwoItems:Array<Keyed> = [
			explorer.keyed("graphics", destination(explorer, "Graphics & 3D",
				"Paths, gradients, images and live 3D surfaces.", "graphics-paths")),
			explorer.keyed("motion", destination(explorer, "Gestures & motion",
				"Pointer gestures, tweens and spring animation.", "gestures")),
			explorer.keyed("overlays", destination(explorer, "Navigation & overlays",
				"Tabs, menus, popups, tooltips and dialogs.", "overlays"))
		];
		var rowOne:Array<Keyed> = compact ? rowOneItems : [
			rowOneItems[0],
			explorer.keyed("divider-one", divider(explorer, "divider-one")),
			rowOneItems[1],
			explorer.keyed("divider-two", divider(explorer, "divider-two")),
			rowOneItems[2]
		];
		var rowTwo:Array<Keyed> = compact ? rowTwoItems : [
			rowTwoItems[0],
			explorer.keyed("divider-one", divider(explorer, "divider-one")),
			rowTwoItems[1],
			explorer.keyed("divider-two", divider(explorer, "divider-two")),
			rowTwoItems[2]
		];

		items.push(explorer.keyed("overview-explore", explorer.panel("overview-explore-panel", [
			explorer.keyed("explore-title", explorer.heading("Explore Haxeon UI")),
			explorer.keyed("explore-copy",
				explorer.caption("Start with a capability, then use Inspect to examine its layout, style and accessibility semantics.")),
			explorer.keyed("explore-row-one", DemoGrid.build("explore-row-one", rowOne,
				explorer.rowStyle(compact ? 10.0 : 0.0))),
			explorer.keyed("explore-row-two", DemoGrid.build("explore-row-two", rowTwo,
				explorer.rowStyle(compact ? 10.0 : 0.0)))
		])));

		items.push(explorer.keyed("overview-pipeline", explorer.panel("overview-pipeline-panel", [
			explorer.keyed("pipeline-title", explorer.heading("From Haxeon to pixels")),
			explorer.keyed("pipeline-copy",
				explorer.caption("Haxeon keeps application behavior and UI policy together while its NativeKit dependency handles platform integration and presentation.")),
			explorer.keyed("pipeline-stages", DemoGrid.build("pipeline-stages", [
				explorer.keyed("tree", stage(explorer, "1 · COMPOSE", "Widget tree",
					"Stable keys preserve state and focus.")),
				explorer.keyed("resolve", stage(explorer, "2 · RESOLVE", "Style & layout",
					"Theme rules become measured bounds.")),
				explorer.keyed("retain", stage(explorer, "3 · RETAIN", "Display list",
					"Unchanged work is reused across frames.")),
				explorer.keyed("present", stage(explorer, "4 · PRESENT", "NativeKit",
					"The native dependency composites and presents."))
			], explorer.rowStyle(10.0)))
		])));
	}

	static function destination(explorer:UiExplorer, title:String, description:String,
			page:String):Column {
		return Column([explorer.keyed("title", explorer.label(title)),
			explorer.keyed("description", explorer.caption(description)),
			explorer.keyed("open", explorer.button("Open", "open-" + page, () -> {
				explorer.openPage(page);
			}))], destinationStyle(explorer));
	}

	static function destinationStyle(explorer:UiExplorer):LayoutStyle {
		var style = explorer.panelStyle();
		style.width = explorer.width < 860.0 ? LayoutAxis.grow() : LayoutAxis.percent(0.332);
		// Insets are immutable, and the default is shared, so a change replaces the value.
		style.padding = Insets(16.0, style.padding.top, 16.0, style.padding.bottom);
		return style;
	}

	static function divider(explorer:UiExplorer, key:String):Column {
		var style = LayoutStyle {
			width = LayoutAxis.fixed(1.0),
			height = LayoutAxis.grow(),
			background = explorer.context.buildContext.theme.tokens.border
		};
		return Column([], style);
	}

	static function stage(explorer:UiExplorer, eyebrow:String, title:String,
			description:String):Column {
		return DemoCard.build("pipeline-" + title.toLowerCase().split(" ").join("-"), eyebrow,
			title, description, explorer.panelStyle(), explorer.context.buildContext.theme.tokens.accent);
	}
}
