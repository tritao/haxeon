package pages;

import UiExplorer;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspace;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.icons.IconName;
import haxeon.ui.plotting.PlotModel;
import haxeon.ui.plotting.PlotView;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyEditorRegistry;
import haxeon.ui.properties.PropertyInspector;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.properties.StructuredPropertyEditor.ListPropertyEditor;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.CountBadge;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.json.Json;
import std.json.JsonValue;

/** Mini Tool / Studio combining DockWorkspace, live PropertyInspector + StructuredPropertyEditor, and PlotView. */
class WorkspacePage {
	static final state:WorkspaceDemoState = WorkspaceDemoState();

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Workspace Studio",
			"A live mini-studio combining DockWorkspace split/tabbed panels, PropertyInspector with StructuredPropertyEditor, and retained PlotView telemetry.");

		var controlsRow = Row([explorer.keyed("preset-sine", explorer.button("Sine Wave", "curve-sine", () -> {
			state.applyCurvePreset("sine");
		}, state.curvePreset == "sine")),
			explorer.keyed("preset-pulse", explorer.button("Pulse Load", "curve-pulse", () -> {
			state.applyCurvePreset("pulse");
		}, state.curvePreset == "pulse")),
			explorer.keyed("preset-ramp", explorer.button("Thermal Ramp", "curve-ramp", () -> {
			state.applyCurvePreset("ramp");
		}, state.curvePreset == "ramp")),
			explorer.keyed("reset-dock", explorer.button("Reset Layout", "dock-reset", () -> {
			state.dock.reset();
		})),
			explorer.keyed("reopen-all", explorer.button("Open All Panels", "dock-reopen", () -> {
			state.dock.open("telemetry", "preview");
			state.dock.open("summary", "telemetry");
		}))], explorer.rowStyle(8.0));

		items.push(explorer.keyed("workspace-toolbar", explorer.panel("workspace-toolbar", [
			explorer.keyed("copy",
				explorer.caption("Drag panel tabs or split dividers to rearrange the workspace. Edit any property on the right to update the live preview immediately.")),
			explorer.keyed("controls", controlsRow)
		])));

		var workspaceStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(560.0),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.92, 0.94, 0.98) : UiExplorer.color(0.07, 0.10, 0.16),
			radiusTopLeft = 7.0,
			radiusTopRight = 7.0,
			radiusBottomLeft = 7.0,
			radiusBottomRight = 7.0,
			clipHorizontal = true,
			clipVertical = true
		};

		var workspace = DockWorkspace(state.dock, [
			DockPanelContent.observing("preview", ctx -> buildPreviewPanel(explorer, ctx)),
			DockPanelContent.observing("inspector", ctx -> buildInspectorPanel(explorer, ctx)),
			DockPanelContent.observing("telemetry", ctx -> buildTelemetryPanel(explorer, ctx)),
			DockPanelContent.observing("summary", ctx -> buildSummaryPanel(explorer, ctx))
		], workspaceStyle, 560.0);

		items.push(explorer.keyed("dock-workspace", workspace));
	}

	static function buildPreviewPanel(explorer:UiExplorer, _context:BuildContext):View {
		var accent = accentColor(state.accentKey);
		var light = explorer.state.lightTheme;
		var radius = state.cornerRadius.clamp(0, 28);
		var pad = state.cardPadding.clamp(6.0, 36.0);
		var cardBg = state.enabled
			? (light ? UiExplorer.color(0.98, 0.99, 1.0) : UiExplorer.color(0.12, 0.16, 0.24))
			: (light ? UiExplorer.color(0.90, 0.91, 0.93) : UiExplorer.color(0.09, 0.10, 0.14));
		var cardStyle = LayoutStyle {
			width = LayoutAxis.fixed(state.cardWidth.clamp(160.0, 440.0)),
			height = LayoutAxis.fit(),
			padding = Insets(pad, pad, pad, pad),
			childGap = 10.0,
			background = cardBg,
			radiusTopLeft = radius,
			radiusTopRight = radius,
			radiusBottomLeft = radius,
			radiusBottomRight = radius
		};

		var accentBarStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(6.0),
			background = state.enabled ? accent : explorer.paletteMuted(),
			radiusTopLeft = 3.0,
			radiusTopRight = 3.0,
			radiusBottomLeft = 3.0,
			radiusBottomRight = 3.0
		};

		var tagItems:Array<Keyed> = [];
		var tags = state.tagsJson.asList() ?? [];
		for (index in 0...tags.length) {
			var tagText = tags[index].asText() ?? Json.print(tags[index]);
			var pillStyle = LayoutStyle {
				padding = Insets(8.0, 3.0, 8.0, 3.0),
				background = light ? UiExplorer.color(0.90, 0.93, 0.98) : UiExplorer.color(0.18, 0.23, 0.34),
				radiusTopLeft = 10.0,
				radiusTopRight = 10.0,
				radiusBottomLeft = 10.0,
				radiusBottomRight = 10.0
			};
			tagItems.push(Keyed('tag-$index',
				Padding(Text(tagText, null, null, TextStyleOverride(null, 11.0, null, null, null, TextWrap.None)),
				Insets(0.0, 0.0, 0.0, 0.0), pillStyle)));
		}

		var titleRowChildren:Array<Keyed> = [
			Keyed("label", Text(state.cardLabel, LayoutStyle {width = LayoutAxis.grow()},
				state.enabled ? null : explorer.paletteMuted(), TextStyleOverride.text(16.0)))
		];
		if (state.showBadge)
			titleRowChildren.push(Keyed("badge", CountBadge(tags.length)));

		var cardChildren:Array<Keyed> = [
			Keyed("bar", Padding(Text(""), Insets(0.0, 0.0, 0.0, 0.0), accentBarStyle)),
			Keyed("header", Row(titleRowChildren, LayoutStyle {
				width = LayoutAxis.grow(),
				direction = LayoutDirection.LeftToRight,
				childGap = 8.0,
				childAlignY = LayoutAlignmentY.Center
			})),
			Keyed("subtitle", explorer.caption(state.subtitle)),
			Keyed("metrics",
				explorer.caption('Width: ${state.cardWidth.round()}px · Padding: ${state.cardPadding.round()}px · Radius: ${state.cornerRadius}px · ${state.enabled ? "Enabled" : "Disabled"}'))
		];
		if (tagItems.length > 0)
			cardChildren.push(Keyed("tags", Row(tagItems, explorer.rowStyle(6.0))));

		var card = Column(cardChildren, cardStyle);
		var stageStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(18.0, 16.0, 18.0, 16.0),
			childGap = 12.0,
			childAlignX = LayoutAlignmentX.Center,
			childAlignY = LayoutAlignmentY.Center,
			background = light ? UiExplorer.color(0.93, 0.95, 0.98) : UiExplorer.color(0.07, 0.10, 0.15)
		};
		return Column([
			Keyed("preview-card", card)
		], stageStyle);
	}

	static function buildInspectorPanel(_explorer:UiExplorer, _context:BuildContext):View {
		var inspectorStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(8.0, 8.0, 8.0, 8.0)
		};
		return PropertyInspector(null, inspectorStyle, state.propertyRegistry, state.sections,
			state.inspectorController, "Preview Properties", true, 110.0, true, "", true, true);
	}

	static function buildTelemetryPanel(explorer:UiExplorer, _context:BuildContext):View {
		var plotStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		};
		var plot = PlotView(state.plotModel, plotStyle, "Frame Telemetry");
		if (explorer.state.lightTheme) {
			plot.setAppearance(UiExplorer.color(0.97, 0.98, 1.0),
				UiExplorer.color(0.84, 0.87, 0.92, 0.9),
				UiExplorer.color(0.42, 0.48, 0.58, 1.0),
				6, 12.0);
		} else {
			plot.setAppearance(UiExplorer.color(0.05, 0.07, 0.11),
				UiExplorer.color(0.18, 0.22, 0.30, 0.85),
				UiExplorer.color(0.55, 0.62, 0.72, 0.95),
				6, 12.0);
		}
		var legend = Row([
			Keyed("preset", explorer.caption('Curve: ${state.curvePreset}')),
			Keyed("frame", Text("● Frame ms", null, UiExplorer.color(0.24, 0.64, 1.0),
				TextStyleOverride.text(12.0))),
			Keyed("gpu", Text("● GPU ms", null, UiExplorer.color(0.22, 0.82, 0.54),
				TextStyleOverride.text(12.0)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			childGap = 14.0,
			childAlignY = LayoutAlignmentY.Center,
			padding = Insets(10.0, 6.0, 10.0, 4.0)
		});
		return Column([
			Keyed("legend", legend),
			Keyed("plot", plot)
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			childGap = 4.0
		});
	}

	static function buildSummaryPanel(explorer:UiExplorer, _context:BuildContext):View {
		var snapshot = [
			'label: "${state.cardLabel}"',
			'subtitle: "${state.subtitle}"',
			'accent: "${state.accentKey}"',
			'width: ${state.cardWidth}',
			'padding: ${state.cardPadding}',
			'radius: ${state.cornerRadius}',
			'enabled: ${state.enabled}',
			'showBadge: ${state.showBadge}',
			'tags: ${Json.print(state.tagsJson)}'
		].join("\n");
		return Padding(Column([
			Keyed("head", explorer.heading("Live Property Snapshot")),
			Keyed("json", Text(snapshot, null, null, TextStyleOverride.text(12.5)))
		], LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			childGap = 8.0
		}),
			Insets(12.0, 10.0, 12.0, 10.0));
	}

	static function accentColor(key:String):Color {
		return switch key {
			case "emerald": UiExplorer.color(0.14, 0.68, 0.48);
			case "amber": UiExplorer.color(0.88, 0.56, 0.14);
			case "crimson": UiExplorer.color(0.84, 0.26, 0.36);
			default: UiExplorer.color(0.22, 0.52, 0.96);
		};
	}
}

private class WorkspaceDemoState implements Observable {
	public var cardLabel:String = "Haxeon Studio Card";
	public var subtitle:String = "Live-bound to PropertyInspector";
	public var accentKey:String = "cobalt";
	public var cardWidth:Float = 290.0;
	public var cardPadding:Float = 18.0;
	public var cornerRadius:Int = 10;
	public var enabled:Bool = true;
	public var showBadge:Bool = true;
	public var tagsJson:JsonValue = JsonValue.List([
		JsonValue.Text("docking"),
		JsonValue.Text("reactive"),
		JsonValue.Text("canvas")
	]);
	public var curvePreset:String = "sine";

	@:unobservable public final dock:DockWorkspaceModel;
	@:unobservable public final plotModel:PlotModel;
	@:unobservable public final frameSeries:PlotSeries;
	@:unobservable public final gpuSeries:PlotSeries;
	@:unobservable public final propertyRegistry:PropertyEditorRegistry;
	@:unobservable public final inspectorController:PropertyInspectorController;
	@:unobservable public final sections:Array<PropertyInspectorSection>;

	public function new() {
		dock = DockWorkspaceModel();
		dock.register(DockPanelDescriptor("preview", "Live Preview", false, true, IconName.Cube));
		dock.register(DockPanelDescriptor("inspector", "Properties", false, true, IconName.Sliders));
		dock.register(DockPanelDescriptor("telemetry", "Telemetry Plot", true, true, IconName.Activity));
		dock.register(DockPanelDescriptor("summary", "State JSON", true, true, IconName.Terminal));
		dock.setDefaultLayout(DockNode.Split(DockSplitAxis.Horizontal, 0.62,
			DockNode.Split(DockSplitAxis.Vertical, 0.54,
			DockNode.Panel("preview"),
			DockNode.Tabs(["telemetry", "summary"], "telemetry")),
			DockNode.Panel("inspector")));

		plotModel = PlotModel();
		frameSeries = PlotSeries("frame-ms", "Frame ms", Color.rgba(0.24, 0.64, 1.0, 1.0), 2.2);
		gpuSeries = PlotSeries("gpu-ms", "GPU ms", Color.rgba(0.22, 0.82, 0.54, 1.0), 2.0);
		plotModel.addSeries(frameSeries);
		plotModel.addSeries(gpuSeries);
		plotModel.setRange(0.0, 48.0, 0.0, 20.0);

		var listEditor = ListPropertyEditor();
		listEditor.retainDrafts = true;
		propertyRegistry = PropertyEditorRegistry([listEditor]);
		inspectorController = PropertyInspectorController();

		sections = [
			PropertyInspectorSection("appearance", "Appearance", [
				makeText("card.label", "Label", () -> cardLabel, v -> cardLabel = v),
				makeText("card.subtitle", "Subtitle", () -> subtitle, v -> subtitle = v),
				makeEnum("card.accent", "Accent", [
					PropertyOption("cobalt", "Cobalt Blue"),
					PropertyOption("emerald", "Emerald Green"),
					PropertyOption("amber", "Amber Gold"),
					PropertyOption("crimson", "Crimson Red")
				], () -> accentKey, v -> accentKey = v),
				makeFloat("card.width", "Width", 160.0, 440.0, 10.0, "px", () -> cardWidth, v -> cardWidth = v),
				makeFloat("card.padding", "Padding", 6.0, 36.0, 2.0, "px", () -> cardPadding, v -> cardPadding = v),
				makeInt("card.radius", "Corner Radius", 0, 28, 2, "px", () -> cornerRadius, v -> cornerRadius = v),
				makeBool("card.enabled", "Enabled", () -> enabled, v -> enabled = v),
				makeBool("card.badge", "Show Tag Count", () -> showBadge, v -> showBadge = v)
			], true),
			PropertyInspectorSection("structured", "Structured Tags", [
				makeTagsDescriptor()
			], true)
		];
		applyCurvePreset("sine");
	}

	public function applyCurvePreset(preset:String):Void {
		curvePreset = preset;
		var framePoints:Array<PlotPoint> = [];
		var gpuPoints:Array<PlotPoint> = [];
		for (step in 0...49) {
			var x:Float = step;
			var frameY = switch preset {
				case "pulse":
					var spike = (step % 12 == 4 || step % 12 == 5) ? 9.5 : 0.0;
					5.5 + spike + Math.sin(x * 0.35) * 1.4;
				case "ramp":
					3.5 + (x / 48.0) * 12.5 + Math.sin(x * 0.6) * 0.9;
				default:
					9.5 + Math.sin(x * 0.24) * 5.0 + Math.cos(x * 0.11) * 1.8;
			};
			var gpuY = switch preset {
				case "pulse":
					var spike = (step % 12 == 4 || step % 12 == 5) ? 6.0 : 0.0;
					3.0 + spike + Math.cos(x * 0.30) * 0.8;
				case "ramp":
					2.0 + (x / 48.0) * 8.5 + Math.cos(x * 0.45) * 0.6;
				default:
					5.8 + Math.cos(x * 0.22) * 3.0 + Math.sin(x * 0.15) * 1.0;
			};
			framePoints.push(PlotPoint(x, frameY.clamp(0.5, 19.5)));
			gpuPoints.push(PlotPoint(x, gpuY.clamp(0.5, 19.5)));
		}
		frameSeries.setPoints(framePoints);
		gpuSeries.setPoints(gpuPoints);
	}

	function makeText(id:String, label:String, escaping read:Void->String,
			escaping write:String->Void):PropertyDescriptor {
		var opts = PropertyDescriptorOptions();
		opts.recordHistory = false;
		return PropertyDescriptor(id, label, PropertyType.Text,
			() -> PropertyValue.Text(read()),
			(_, value) -> switch value {
				case Text(v): write(v);
				default:
			}, opts);
	}

	function makeEnum(id:String, label:String, options:Array<PropertyOption>,
			escaping read:Void->String, escaping write:String->Void):PropertyDescriptor {
		var opts = PropertyDescriptorOptions();
		opts.recordHistory = false;
		opts.options = options;
		return PropertyDescriptor(id, label, PropertyType.Enum,
			() -> PropertyValue.Enum(read()),
			(_, value) -> switch value {
				case Enum(v): write(v);
				default:
			}, opts);
	}

	function makeFloat(id:String, label:String, min:Float, max:Float, step:Float, unit:String,
			escaping read:Void->Float, escaping write:Float->Void):PropertyDescriptor {
		var opts = PropertyDescriptorOptions();
		opts.recordHistory = false;
		opts.minimum = min;
		opts.maximum = max;
		opts.step = step;
		opts.unit = unit;
		return PropertyDescriptor(id, label, PropertyType.Float,
			() -> PropertyValue.Float(read()),
			(_, value) -> switch value {
				case Float(v): write(v);
				case Int(v): write(v);
				default:
			}, opts);
	}

	function makeInt(id:String, label:String, min:Int, max:Int, step:Int, unit:String,
			escaping read:Void->Int, escaping write:Int->Void):PropertyDescriptor {
		var opts = PropertyDescriptorOptions();
		opts.recordHistory = false;
		opts.minimum = min;
		opts.maximum = max;
		opts.step = step;
		opts.unit = unit;
		return PropertyDescriptor(id, label, PropertyType.Int,
			() -> PropertyValue.Int(read()),
			(_, value) -> switch value {
				case Int(v): write(v);
				case Float(v): write(v.round().toInt());
				default:
			}, opts);
	}

	function makeBool(id:String, label:String, escaping read:Void->Bool,
			escaping write:Bool->Void):PropertyDescriptor {
		var opts = PropertyDescriptorOptions();
		opts.recordHistory = false;
		return PropertyDescriptor(id, label, PropertyType.Bool,
			() -> PropertyValue.Bool(read()),
			(_, value) -> switch value {
				case Bool(v): write(v);
				default:
			}, opts);
	}

	function makeTagsDescriptor():PropertyDescriptor {
		var opts = PropertyDescriptorOptions();
		opts.recordHistory = false;
		opts.structure = PropertyStructure.List(PropertyStructure.Value(PropertyType.Text), 0, 8, "Tag");
		return PropertyDescriptor("card.tags", "Tags", PropertyType.Custom(ListPropertyEditor.TYPE),
			() -> PropertyValue.Custom(ListPropertyEditor.TYPE, tagsJson),
			(_, value) -> switch value {
				case Custom(_, data) if (data is JsonValue): tagsJson = data;
				default:
			}, opts);
	}
}
