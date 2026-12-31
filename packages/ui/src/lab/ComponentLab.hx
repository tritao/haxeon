package haxeon.ui.lab;

import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiInspector;
import haxeon.ui.core.View;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.widgets.controls.RadioGroup;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.SizedBox;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

/** Interactive Storybook-style surface backed by ordinary UIKit views. */
class ComponentLab implements Observable {
	/** The stories it can show, in order. */
	public final stories:Array<ComponentStory> = [];
	var selectedId:String = "";
	var textValue:String = "Editable text";
	var checkboxValue:Bool = true;
	var selectValue:String = "balanced";
	var sliderValue:Float = 0.62;
	var radioValue:String = "middle";
	var multilineValue:String = "A multiline editor\nwith deterministic content.";
	var previewWidth:Float = 0.0;

	/** A lab over `registry`'s stories, or the built-in ones, showing `initialStory` or the first. */
	public function new(?initialStory:String,
			?registry:ComponentStoryRegistry) {
		for (story in registry == null ? makeStories() : registry.all()) stories.push(story);
		if (stories.length == 0) throw Exception("Component Lab requires at least one story");
		selectedId = initialStory == null || find(initialStory) == null ? stories[0].id : initialStory;
	}

	/** The lab: a story list, the selected story and its controls. */
	public function view(ui:UiContext):View {
		var tokens = ui.buildContext.theme.tokens;
		var chromeBg = tokens.surfaceRaised;
		var selected = find(selectedId);
		if (selected == null) selected = stories[0];

		var sidebarRows:Array<Keyed> = [];
		var previousGroup = "";
		for (story in stories) {
			if (story.group != previousGroup) {
				previousGroup = story.group;
				sidebarRows.push(Keyed("group:" + story.group,
					Text(story.group.toUpperCase(), null, tokens.accent, null, TextRole.Caption)));
			}
			var captured = story;
			var button = Button(story.title, onClick: () -> {
				selectedId = captured.id;

			}, variant: ButtonVariant.Navigation, selected: story.id == selected.id);
			sidebarRows.push(Keyed(story.id, button));
		}

		var sidebarStyle = LayoutStyle {
			width = LayoutAxis.fixed(250.0),
			height = LayoutAxis.grow(),
			padding = Insets(12.0, 14.0, 12.0, 14.0),
			childGap = 8.0,
			background = chromeBg
		};

		var canvasStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			padding = Insets(28.0, 24.0, 28.0, 24.0),
			childGap = 18.0,
			background = tokens.isDark ? tokens.surface : tokens.surfaceSunken
		};

		var previewStyle = LayoutStyle {
			width = previewWidth <= 0.0 ? LayoutAxis.grow() : LayoutAxis.fixed(previewWidth),
			height = LayoutAxis.grow(),
			padding = Insets(24.0, 24.0, 24.0, 24.0),
			background = tokens.isDark ? tokens.surfaceSunken : tokens.surface,
			radius = CornerRadii.all(tokens.radiusMedium)
		};

		var content = Column([
			Keyed("eyebrow",
				Text(selected.group.toUpperCase(), null, tokens.accent, null, TextRole.Caption)),
			Keyed("title", Text(selected.title, null, tokens.textPrimary, null, TextRole.Heading)),
			Keyed("description", Text(selected.description, null, tokens.textSecondary)),
			Keyed("environment", environmentToolbar(ui, tokens)),
			Keyed("preview",
				Column([Keyed("story", selected.build())], previewStyle))
		],
			canvasStyle);

		var rootStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight
		};
		return Row([
			Keyed("catalog", Column(sidebarRows, sidebarStyle)),
			Keyed("content", content),
			Keyed("inspector", inspector(ui, tokens, chromeBg))
		],
			rootStyle);
	}

	/** The selection and control values, for live-session diagnostics. */
	public function diagnosticState():JsonValue return JsonValue.Object(JsonObject.of([
		JsonField("selectedStory", JsonValue.Text(selectedId)),
		JsonField("storyIds", JsonValue.List([for (story in stories) JsonValue.Text(story.id)])),
		JsonField("controls", JsonValue.Object(JsonObject.of([
			JsonField("text", JsonValue.Text(textValue)),
			JsonField("checked", JsonValue.Bool(checkboxValue)),
			JsonField("select", JsonValue.Text(selectValue))
		]))),
		JsonField("environment", JsonValue.Object(JsonObject.of([
			JsonField("previewWidth", JsonValue.Number(previewWidth))
		])))
	]));

	function environmentToolbar(ui:UiContext, tokens:ThemeTokens):View {
		var items:Array<Keyed> = [Keyed("label", Text("Preview width", null, tokens.textSecondary))];
		for (entry in [
			{key: "auto", label: "Auto", width: 0.0},
			{key: "compact", label: "480", width: 480.0},
			{key: "wide", label: "768", width: 768.0}
		]) {
			var captured = entry;
			var button = Button(entry.label, onClick: () -> {
				previewWidth = captured.width;

			}, variant: ButtonVariant.Navigation, selected: previewWidth == entry.width);
			items.push(Keyed(entry.key, button));
		}
		return Row(items, rowStyle());
	}

	function inspector(ui:UiContext, tokens:ThemeTokens, bg:Color):View {
		var active:Null<UiNodeSnapshot> = null;
		for (node in ui.inspect()) {
			if (node.focused || node.hovered || node.pressed) active = node;
		}
		var lines:Array<Keyed> = [Keyed("heading",
			Text("INSPECTOR", null, tokens.accent, null, TextRole.Caption))];
		if (active == null) {
			lines.push(Keyed("empty",
				Text("Focus or hover a component to inspect it.", null, tokens.textSecondary)));
		}
		else {
			var node:UiNodeSnapshot = cast active;
			lines.push(Keyed("type",
				Text("Type: " + (node.styleType ?? "untyped"), null, tokens.textPrimary)));
			lines.push(Keyed("bounds",
				Text("Bounds: " + round(node.bounds.x)
				+ ", " + round(node.bounds.y) + "  " + round(node.bounds.width) + " × " + round(node.bounds.height),
				null, tokens.textPrimary)));
			lines.push(Keyed("role", Text("Role: " + node.role, null, tokens.textPrimary)));
			lines.push(Keyed("states", Text("States: " + node.interactionStates, null, tokens.textPrimary)));
			lines.push(Keyed("label", Text("Label: " + (node.label ?? "—"), null, tokens.textPrimary)));
			lines.push(Keyed("actions", Text("Actions: " + node.actions, null, tokens.textPrimary)));
		}
		var metrics = ui.frameMetrics;
		if (metrics != null) {
			lines.push(Keyed("metrics-heading", Text("FRAME", null, tokens.accent, null, TextRole.Caption)));
			lines.push(Keyed("nodes", Text("Nodes: " + metrics.nodeCount, null, tokens.textPrimary)));
			lines.push(Keyed("submit",
				Text("Submit: " + round(metrics.submitSeconds * 1000.0) + " ms", null, tokens.textPrimary)));
			lines.push(Keyed("render",
				Text("Render: " + round(metrics.renderSeconds * 1000.0) + " ms", null, tokens.textPrimary)));
		}
		var style = LayoutStyle {
			width = LayoutAxis.fixed(260.0),
			height = LayoutAxis.grow(),
			padding = Insets(14.0, 14.0, 14.0, 14.0),
			childGap = 9.0,
			background = bg
		};
		return Column(lines, style);
	}

	static function round(value:Float):Float return (value * 100.0).round().toInt() / 100.0;

	function makeStories():Array<ComponentStory> return [
		ComponentStory("button/states",
			"Button states",
			"Controls",
			"Primary, secondary, selected, and disabled states in one deterministic frame.",
			buttonStates),
		ComponentStory("text-field/editing",
			"Text field",
			"Controls",
			"Editable text with retained selection, keyboard, and IME state.",
			textFieldStory),
		ComponentStory("selection/controls",
			"Selection controls",
			"Controls",
			"Checkbox and typed select controls with live local state.",
			selectionStory),
		ComponentStory("controls/value",
			"Value controls",
			"Controls",
			"Slider, progress, toggle, and radio states over shared theme tokens.",
			valueControlsStory),
		ComponentStory("text/multiline",
			"Multiline text",
			"Text & Input",
			"A constrained multiline editor for wrapping, selection, and IME testing.",
			multilineStory),
		ComponentStory("navigation/tabs",
			"Tabs",
			"Navigation",
			"A constrained tab strip whose selected page fills the preview width.",
			tabsStory),
		ComponentStory("layout/split-view",
			"Split view",
			"Layout",
			"A draggable two-pane split with fixed minimum and maximum extents.",
			splitStory),
		ComponentStory("design/tokens",
			"Design tokens",
			"Foundations",
			"Canonical control rhythm, spacing, selection, and disabled treatments.",
			tokensStory)
	];

	function buttonStates():View {
		var primary = Button("Primary", onClick: () -> {}, variant: ButtonVariant.Primary);
		var secondary = Button("Navigation", onClick: () -> {},
			variant: ButtonVariant.Navigation);
		var selected = Button("Selected", onClick: () -> {}, selected: true);
		var disabled = Button("Disabled", enabled: false);
		return Row([
			Keyed("primary", primary),
			Keyed("navigation", secondary),
			Keyed("selected", selected),
			Keyed("disabled", disabled)
		],
			rowStyle());
	}

	function textFieldStory():View {
		var style = LayoutStyle();
		style.width = LayoutAxis.fixed(360.0);
		return TextField(textValue, next -> {
			textValue = next;
		}, style, "Example text");
	}

	function selectionStory():View {
		var selectStyle = LayoutStyle();
		selectStyle.width = LayoutAxis.fixed(220.0);
		return Row([
			Keyed("checkbox",
				Checkbox("Enabled", checkboxValue, next -> checkboxValue = next)),
			Keyed("select",
				Select<String>([
					SelectOption<String>("fast", "Fast", "fast"),
					SelectOption<String>("balanced", "Balanced", "balanced"),
					SelectOption<String>("quality", "High quality", "quality")
				],
				selectValue,
				next -> selectValue = next,
				selectStyle))
		],
			rowStyle());
	}

	function tabsStory():View {
		var style = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(240.0)};
		return Tabs([
			TabItem("overview", "Overview", Text("Overview content")),
			TabItem("details", "Details", Text("Detailed component information")),
			TabItem("disabled", "Disabled", Text("Unavailable"), false)
		],
			"overview",
			null,
			style);
	}

	function valueControlsStory():View {
		var columnStyle = LayoutStyle {width = LayoutAxis.fixed(480.0), childGap = 18.0};
		var slider = Slider("Volume", sliderValue, 0.0, 1.0, 0.01, next -> sliderValue = next);
		var progress = ProgressBar(sliderValue, 0.0, 1.0, "Progress", animationDuration: 0.0);
		return Column([
			Keyed("slider", slider),
			Keyed("progress", progress),
			Keyed("toggle",
				Toggle("Notifications", checkboxValue, next -> checkboxValue = next)),
			Keyed("radio",
				RadioGroup([
					RadioOption("low", "Low", "low"),
					RadioOption("middle", "Balanced", "middle"),
					RadioOption("high", "High", "high")
				],
				radioValue,
				next -> radioValue = next))
		],
			columnStyle);
	}

	function multilineStory():View {
		var style = LayoutStyle {width = LayoutAxis.fixed(520.0), height = LayoutAxis.fixed(220.0)};
		return TextField(multilineValue, next -> multilineValue = next, style, "Example notes",
			multiline: true);
	}

	function tokensStory():View {
		var columnStyle = LayoutStyle {width = LayoutAxis.fixed(560.0), childGap = 16.0};
		var disabled = Button("Disabled action", enabled: false);
		var nav = Button("Navigation item", onClick: () -> {},
			variant: ButtonVariant.Navigation, selected: true);
		var primary = Button("Primary action", onClick: () -> {},
			variant: ButtonVariant.Primary);
		return Column([
			Keyed("heading", Text("Typography / Heading", null, null, null, TextRole.Heading)),
			Keyed("body", Text("Body text establishes the default reading rhythm.")),
			Keyed("muted",
				Text("Muted text supports secondary information.", null, null, null, TextRole.Caption)),
			Keyed("actions",
				Row([
					Keyed("primary", primary),
					Keyed("navigation", nav),
					Keyed("disabled", disabled)
				],
				rowStyle()))
		],
			columnStyle);
	}

	function splitStory():View {
		var splitStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(320.0)};
		return SplitView(SizedBox(Text("Leading pane"), LayoutAxis.grow(), LayoutAxis.grow()),
			SizedBox(Text("Trailing pane"), LayoutAxis.grow(), LayoutAxis.grow()),
			orientation: SplitOrientation.Horizontal, resizableSide: SplitSide.Leading, extent: 240.0,
			minimumExtent: 120.0, maximumExtent: 420.0, style: splitStyle);
	}

	function find(id:String):Null<ComponentStory> {
		for (story in stories) {
			if (story.id == id) return story;
		}
		return null;
	}

	static function rowStyle():LayoutStyle {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			childGap = 12.0
		};
		return style;
	}
}
