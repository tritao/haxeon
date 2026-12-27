package pages;

import UiExplorer;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Align;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;

/** Demonstrations of the framework's compositional layout widgets. */
class LayoutPage {
	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Layout",
			"Resize the window to watch the native layout transaction reflow these Haxeon compositions.");
		var layoutCards:Array<Keyed> = [
			explorer.keyed("row-column", explorer.panel("row-column", [
				explorer.keyed("heading", explorer.heading("Weighted grow")),
				explorer.keyed("copy", explorer.caption("Relative space with min/max-ready grow policies")),
				explorer.keyed("row", Row([
					explorer.keyed("one",
						explorer.colorTile("Navigation · 1", UiExplorer.color(0.24, 0.48, 0.77), 1.0)),
					explorer.keyed("two", explorer.colorTile("Editor · 3", UiExplorer.color(0.39, 0.34, 0.72), 3.0)),
					explorer.keyed("three",
						explorer.colorTile("Inspector · 1", UiExplorer.color(0.20, 0.58, 0.52), 1.0))
				], explorer.rowStyle(8.0)))
			])),
			explorer.keyed("padding-align", explorer.panel("padding-align", [
				explorer.keyed("heading", explorer.heading("Padding + Align")),
				explorer.keyed("aligned",
					Align(explorer.colorTile("Centered in a padded box", UiExplorer.color(0.30, 0.40, 0.59)),
					LayoutAlignmentX.Center, LayoutAlignmentY.Center, explorer.fixedBoxStyle(270.0, 90.0)))
			]))
		];
		var layoutPrimitives:View;
		if (explorer.width < 900.0) {
			var stackedStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 14.0};
			layoutPrimitives = Column(layoutCards, stackedStyle);
		} else {
			layoutPrimitives = Row(layoutCards, explorer.rowStyle(14.0));
		}
		items.push(explorer.keyed("layout-primitives", layoutPrimitives));
		items.push(explorer.keyed("application-patterns", LayoutPatternsCard(explorer)));
		items.push(explorer.keyed("layout-stack", explorer.panel("stack-demo", [
			explorer.keyed("heading", explorer.heading("Stack + clipping")),
			explorer.keyed("copy",
				explorer.caption("Positioned children paint by z-index and inherit their parent's clip.")),
			explorer.keyed("stack", explorer.stackDemo())
		])));
	}
}

private class LayoutPatternsState implements Observable {
	public var toolbarSelection:String = "save";
	public var baselineApplied:Bool = false;
	public var flowSelection:String = "new";
	public var status:String = "Toolbar: Save · Baseline: default · Flow: New file";

	public function new() {}
}

private struct LayoutPatternsCard implements Stateful<LayoutPatternsState> implements Equatable {
	public static final Kind = StyleType("layout-patterns-card");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):LayoutPatternsState
		return LayoutPatternsState();

	public function body(context:BuildContext, state:LayoutPatternsState):ViewRoot {
		var app = explorer.value;
		var toolbarStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(46.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Center,
			childDistribution = LayoutDistribution.SpaceBetween,
			padding = Insets(4.0, 8.0, 4.0, 8.0),
			background = app.state.lightTheme
				? UiExplorer.color(0.90, 0.93, 0.98) : UiExplorer.color(0.08, 0.12, 0.19)
		};

		var baselineStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(42.0),
			direction = LayoutDirection.LeftToRight,
			childAlignY = LayoutAlignmentY.Baseline,
			childGap = 10.0
		};

		var flowStyle = LayoutStyle {
			width = LayoutAxis.grow(0.0, 520.0),
			height = LayoutAxis.fit(),
			direction = LayoutDirection.LeftToRight,
			wrapMode = LayoutWrapMode.Wrap,
			rowGap = 8.0,
			columnGap = 8.0
		};

		var aspectStyle = LayoutStyle {
			width = LayoutAxis.grow(160.0, 420.0),
			height = LayoutAxis.fit(),
			aspectRatio = 2.0,
			padding = Insets(8.0, 8.0, 8.0, 8.0),
			background = app.state.lightTheme
				? UiExplorer.color(0.86, 0.90, 0.96) : UiExplorer.color(0.07, 0.10, 0.16)
		};

		var selectFlow = (id:String, label:String) -> {
			state.flowSelection = id;
			state.status = 'Wrapped flow selected: $label';
		};

		return app.panel("application-patterns", [app.keyed("heading", app.heading("Application shell patterns")),
			app.keyed("copy",
			app.caption("Distribution, baseline alignment, wrapped flow, and bounded aspect-ratio content compose without spacer nodes.")),
			app.keyed("distributed-toolbar", Row([app.keyed("back", app.button("Back", "layout-back", () -> {
				state.toolbarSelection = "back";
				state.status = "Toolbar action: navigated back";
			}, state.toolbarSelection == "back")),
				app.keyed("toolbar-label",
				app.label(state.toolbarSelection == "back"
				? "SpaceBetween toolbar · Back" : "SpaceBetween toolbar · Saved")),
				app.keyed("save", app.button("Save", "layout-save", () -> {
			state.toolbarSelection = "save";
			state.status = "Toolbar action: changes saved";
		}, state.toolbarSelection == "save"))], toolbarStyle)),
			app.keyed("baseline-row", Row([app.keyed("large", app.heading("Aa")),
			app.keyed("label", app.label("Shared baseline")),
			app.keyed("caption",
			app.caption(state.baselineApplied ? "baseline metrics applied" : "mixed text metrics")),
			app.keyed("control", app.button(state.baselineApplied ? "Applied" : "Apply", "baseline-apply", () -> {
			state.baselineApplied = !state.baselineApplied;
			state.status = state.baselineApplied
				? "Baseline row: typography metrics applied" : "Baseline row: reset to default metrics";
		}, state.baselineApplied))], baselineStyle)),
			app.keyed("wrapped-flow", Row([
				app.keyed("new", app.button("New file", "flow-new", () -> selectFlow("new", "New file"),
					state.flowSelection == "new")),
				app.keyed("recent", app.button("Open recent", "flow-recent", () -> selectFlow("recent", "Open recent"),
					state.flowSelection == "recent")),
				app.keyed("share", app.button("Share", "flow-share", () -> selectFlow("share", "Share"),
					state.flowSelection == "share")),
				app.keyed("export", app.button("Export", "flow-export", () -> selectFlow("export", "Export"),
					state.flowSelection == "export")),
				app.keyed("settings", app.button("Settings", "flow-settings", () -> selectFlow("settings", "Settings"),
					state.flowSelection == "settings"))
			], flowStyle)),
			app.keyed("pattern-status", app.caption(state.status)),
			app.keyed("aspect-preview", Align(app.caption("2:1 surface · min 160 · max 420"),
			LayoutAlignmentX.Center, LayoutAlignmentY.Center, aspectStyle))]).build(context);
	}
}
