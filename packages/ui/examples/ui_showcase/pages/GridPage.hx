package pages;

import UiExplorer;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.GridItem;
import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LengthUnit;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Grid;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.text.Text;

/** Grid containers (ADR 0049): a form sized by its labels, a dashboard of spanning tiles, and a gallery that reflows. */
class GridPage {
	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Grid",
			"Columns sized by their content, shared fractions, spanning items and columns that repeat to fill the width.");
		items.push(explorer.keyed("form", explorer.panel("grid-form", [
			explorer.keyed("heading", explorer.heading("A form sized by its labels")),
			explorer.keyed("copy",
				explorer.caption("The label column is as wide as its longest label; each field shares a baseline with its label.")),
			explorer.keyed("grid", form(explorer))
		])));
		items.push(explorer.keyed("gallery", explorer.panel("grid-gallery", [
			explorer.keyed("heading", explorer.heading("A gallery that fills its width")),
			explorer.keyed("copy",
				explorer.caption("As many columns at least 120 wide as fit; resize the window to reflow them.")),
			explorer.keyed("grid", gallery(explorer))
		])));
		items.push(explorer.keyed("dashboard", explorer.panel("grid-dashboard", [
			explorer.keyed("heading", explorer.heading("Spanning tiles")),
			explorer.keyed("copy", explorer.caption("Four equal columns; tiles span columns and rows.")),
			explorer.keyed("grid", dashboard(explorer))
		])));
	}

	static function form(explorer:UiExplorer):View {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			columnGap = 16.0,
			rowGap = 10.0,
			childAlignY = LayoutAlignmentY.Baseline
		};
		var rows = [
			["Name", "Ada Lovelace"], ["Email address", "ada@example.com"],
			["Preferred language", "English (United Kingdom)"], ["Notification frequency", "Weekly digest"]
		];
		var children:Array<Keyed> = [];
		for (index in 0...rows.length) {
			children.push(explorer.keyed('label-$index', explorer.label(rows[index][0])));
			children.push(explorer.keyed('field-$index', field(explorer, rows[index][1])));
		}
		return Grid(children, GridTemplate.of([GridTrack.fit(), GridTrack.fraction(1.0, 10.0)], null, null, Rem),
			style);
	}

	static function field(explorer:UiExplorer, value:String):View {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.92, 0.94, 0.98) : UiExplorer.color(0.07, 0.10, 0.16)
		};
		style.radius = CornerRadii.all(5.0);
		return Padding(explorer.text(value), Insets(10.0, 7.0, 10.0, 7.0), style);
	}

	static function dashboard(explorer:UiExplorer):View {
		var style = LayoutStyle {width = LayoutAxis.grow(), columnGap = 10.0, rowGap = 10.0};
		var children:Array<Keyed> = [
			explorer.keyed("revenue",
				tile("Revenue · 2 × 2", UiExplorer.color(0.24, 0.48, 0.77), GridItem.spanning(2, 2))),
			explorer.keyed("users", tile("Users", UiExplorer.color(0.39, 0.34, 0.72))),
			explorer.keyed("sessions", tile("Sessions", UiExplorer.color(0.20, 0.58, 0.52))),
			explorer.keyed("errors", tile("Errors · 2 wide", UiExplorer.color(0.70, 0.30, 0.32), GridItem.spanning(2))),
			explorer.keyed("latency", tile("Latency", UiExplorer.color(0.62, 0.46, 0.18))),
			explorer.keyed("uptime", tile("Uptime · 3 wide", UiExplorer.color(0.30, 0.40, 0.59), GridItem.spanning(3))),
			explorer.keyed("queue", tile("Queue", UiExplorer.color(0.45, 0.30, 0.55)))
		];
		return Grid(children, GridTemplate.of([
			GridTrack.fraction(),
			GridTrack.fraction(),
			GridTrack.fraction(),
			GridTrack.fraction()
		]), style);
	}

	static function gallery(explorer:UiExplorer):View {
		var style = LayoutStyle {width = LayoutAxis.grow(), columnGap = 10.0, rowGap = 10.0};
		var children:Array<Keyed> = [];
		for (index in 0...8) {
			var hue = index / 8.0;
			var color = UiExplorer.color(0.25 + 0.35 * hue, 0.35 + 0.2 * (1.0 - hue), 0.65 - 0.3 * hue);
			children.push(explorer.keyed('card-$index', tile('Card ${index + 1}', color)));
		}
		return Grid(children, GridTemplate.fill(7.5, null, null, Rem), style);
	}

	static function tile(label:String, background:Color, ?item:GridItem):View {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(64.0),
			background = background
		};
		style.radius = CornerRadii.all(5.0);
		if (item != null) style.gridItem = item;
		return Padding(Text(label, null, UiExplorer.color(1.0, 1.0, 1.0)), Insets(10.0, 10.0, 10.0, 10.0), style);
	}
}
