package pages;

import UiExplorer;
import components.ShowcaseKit;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.icons.IconName;
import haxeon.ui.properties.PropertyEditor;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.ComboBox;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.widgets.controls.RadioGroup;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Spinner;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Align;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Padding;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

/** Interactive primitive controls and their common input states. */
class ControlsPage {
	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		var controls = explorer.state.controls;
		var variant = normalizeVariant(controls.selectValue);
		var status = normalizeStatus(controls.comboValue);

		explorer.pageHeading(items, "Controls",
			"Focus, hover, pressed, selected and disabled states are part of each widget.");
		if (explorer.state.visualPropertyInputs)
			items.push(explorer.keyed("inspector-fields", explorer.panel("inspector-fields-card", [
				explorer.keyed("heading", explorer.heading("Inspector input contrast")),
				explorer.keyed("enabled-label", explorer.label("Enabled values")),
				explorer.keyed("position", propertyInput("position-value", "1.5")),
				explorer.keyed("name", propertyInput("name-value", "Blue box")),
				explorer.keyed("colour", propertyInput("colour-value", "#458AFF")),
				explorer.keyed("disabled-label", explorer.label("Disabled value")),
				explorer.keyed("disabled", propertyInput("disabled-value", "0.1", false))
			])));

		items.push(explorer.keyed("controls-row", Row([explorer.keyed("buttons",
			explorer.panel("buttons-card", [explorer.keyed("heading", explorer.heading("Buttons")),
			explorer.keyed("primary", Button("Primary action", ShowcaseKit.buttonStyle(), () -> {
				controls.primaryClicks++;
				controls.progress = (controls.progress + 0.08).min(1.0);
				controls.lastButtonAction = 'Primary action activated (${controls.primaryClicks})';
			}, variant: ButtonVariant.Primary)),
				explorer.keyed("secondary", explorer.button("Selected", "selected-action", () -> {
			controls.selectedToggle = !controls.selectedToggle;
			controls.lastButtonAction = controls.selectedToggle
				? "Selected toggle enabled" : "Selected toggle cleared";
		}, controls.selectedToggle)),
			explorer.keyed("disabled", explorer.disabledButton("Disabled action")),
			explorer.keyed("icon-label", explorer.caption("Icon-only · accessible name: Search")),
			explorer.keyed("icon-button", iconButtonSample(explorer)),
			explorer.keyed("labeled-icon-label", explorer.caption("Leading icon + visible label")),
			explorer.keyed("labeled-icon-button", labeledIconButton(explorer)),
			explorer.keyed("button-status", explorer.caption(controls.lastButtonAction)),
			explorer.keyed("reset-row",
			Row([explorer.keyed("reset", explorer.button("Reset", "reset-controls-actions", () -> {
				controls.primaryClicks = 0;
				controls.selectedToggle = true;
				controls.searchClicks = 0;
				controls.progress = 0.72;
				controls.lastButtonAction = "Button state reset";
			})),
				explorer.keyed("counts",
				explorer.caption('Primary ${controls.primaryClicks} · Search ${controls.searchClicks}'))],
				explorer.rowStyle(10.0))),
				explorer.keyed("hint", explorer.caption("Tab to focus · Enter to activate"))])),
				explorer.keyed("selection", explorer.panel("selection-card",
				[explorer.keyed("heading", explorer.heading("Selection & live preview")),
				explorer.keyed("checkbox", Checkbox("Show labels", controls.checked, value -> {
			controls.checked = value;
		})),
			explorer.keyed("toggle", Toggle("Live updates", controls.enabled, value -> {
			controls.enabled = value;
		})),
			explorer.keyed("radio-label", explorer.caption("Card density")),
			explorer.keyed("radio", RadioGroup([
				RadioOption("comfortable", "Comfortable", "comfortable"),
				RadioOption("compact", "Compact", "compact"),
				RadioOption("disabled", "Unavailable", "disabled", false)
			], controls.radioValue, value -> {
			controls.radioValue = value;
		})),
			explorer.keyed("select-label", explorer.caption("Badge variant · select one option")),
			explorer.keyed("select", Select([
				SelectOption("accent", "Accent", "accent"),
				SelectOption("success", "Success", "success"),
				SelectOption("warning", "Warning", "warning"),
				SelectOption("neutral", "Neutral", "neutral")
			], variant, value -> {
			controls.selectValue = value;
		})),
			explorer.keyed("combo-label", explorer.caption("Status priority · type to filter")),
			explorer.keyed("combo", ComboBox([
				SelectOption("active", "Active", "active"),
				SelectOption("in-review", "In review", "in-review"),
				SelectOption("scheduled", "Scheduled", "scheduled"),
				SelectOption("archived", "Archived", "archived", false)
			], status, value -> {
			controls.comboValue = value;
		})),
			explorer.keyed("selection-preview", selectionPreviewCard(explorer, variant, status))]))],
			explorer.rowStyle(14.0))));

		items.push(explorer.keyed("controls-range",
			explorer.panel("range-card", [explorer.keyed("heading", explorer.heading("Range and progress")),
			explorer.keyed("slider-label",
			explorer.label('Opacity / volume  ·  ${(controls.volume * 100).toInt()}%')),
			explorer.keyed("slider", explorer.slider()),
			explorer.keyed("progress-label",
			explorer.label('Progress  ·  ${(controls.progress * 100).toInt()}%')),
			explorer.keyed("progress", ProgressBar(controls.progress, 0.0, 1.0, "Task progress")),
			explorer.keyed("indeterminate-label",
			explorer.label("Indeterminate · waiting for a measurable result")),
			explorer.keyed("indeterminate", indeterminateProgress()),
			explorer.keyed("advance", explorer.button("Advance progress", "advance-progress", () -> {
				controls.progress = controls.progress >= 1.0 ? 0.0 : (controls.progress + 0.1).min(1.0);
			}))])));

		items.push(explorer.keyed("controls-spinners",
			explorer.panel("spinners-card", [explorer.keyed("heading", explorer.heading("Indeterminate spinners")),
			explorer.keyed("description",
			explorer.caption("Procedural indicators share retained paint resources and the frame scheduler.")),
			explorer.keyed("variants", Row([
				explorer.keyed("ring", spinnerSample(explorer, "ring", "Ring", SpinnerKind.Ring)),
				explorer.keyed("dots", spinnerSample(explorer, "dots", "Dots", SpinnerKind.Dots)),
				explorer.keyed("bars", spinnerSample(explorer, "bars", "Bars", SpinnerKind.Bars)),
				explorer.keyed("pulse", spinnerSample(explorer, "pulse", "Pulse", SpinnerKind.Pulse))
			], explorer.rowStyle(10.0))),
			explorer.keyed("spinner-controls",
			Row([explorer.keyed("status", explorer.caption(controls.spinnerRunning ? "Animating" : "Paused")),
			explorer.keyed("toggle",
			explorer.button(controls.spinnerRunning ? "Pause spinners" : "Resume spinners",
			"toggle-spinners", () -> {
				controls.spinnerRunning = !controls.spinnerRunning;
			}))], explorer.rowStyle(10.0)))])));
	}

	static function selectionPreviewCard(explorer:UiExplorer, variant:String, status:String):Column {
		var controls = explorer.state.controls;
		var compact = controls.radioValue == "compact";
		var padX = compact ? 10.0 : 14.0;
		var padY = compact ? 8.0 : 12.0;
		var cardStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fit(),
			padding = Insets(padX, padY, padX, padY),
			childGap = compact ? 4.0 : 8.0,
			background = explorer.state.lightTheme
				? UiExplorer.color(0.91, 0.94, 0.98) : UiExplorer.color(0.07, 0.10, 0.16)
		};
		cardStyle.radiusTopLeft = cardStyle.radiusTopRight = 6.0;
		cardStyle.radiusBottomLeft = cardStyle.radiusBottomRight = 6.0;

		var badgeColor = switch variant {
			case "success": Color.rgba(0.16, 0.62, 0.44, 1.0);
			case "warning": Color.rgba(0.84, 0.54, 0.12, 1.0);
			case "neutral": explorer.state.lightTheme
				? UiExplorer.color(0.38, 0.44, 0.54) : UiExplorer.color(0.32, 0.38, 0.48);
			case _: Color.rgba(0.18, 0.48, 0.84, 1.0);
		};
		var badgeStyle = LayoutStyle {
			width = LayoutAxis.fit(),
			height = LayoutAxis.fit(),
			padding = Insets(8.0, 3.0, 8.0, 3.0),
			background = badgeColor
		};
		badgeStyle.radiusTopLeft = badgeStyle.radiusTopRight = 4.0;
		badgeStyle.radiusBottomLeft = badgeStyle.radiusBottomRight = 4.0;

		var statusLabel = switch status {
			case "in-review": "In review";
			case "scheduled": "Scheduled";
			case "archived": "Archived";
			case _: "Active";
		};
		var densityLabel = compact ? "Compact" : "Comfortable";
		var liveLabel = controls.enabled ? "Live sync on" : "Paused";
		var children:Array<Keyed> = [
			explorer.keyed("header", Row([
				explorer.keyed("badge",
					Padding(Text(statusLabel, null, UiExplorer.color(1.0, 1.0, 1.0)), badgeStyle.padding, badgeStyle)),
				explorer.keyed("live", explorer.caption(liveLabel))
			], explorer.rowStyle(8.0)))
		];
		if (controls.checked)
			children.push(explorer.keyed("details",
				explorer.caption('Density: $densityLabel · Variant: $variant · Priority: $statusLabel')));
		return Column(children, cardStyle);
	}

	static function normalizeVariant(value:String):String {
		return switch value {
			case "accent", "success", "warning", "neutral": value;
			case _: "accent";
		};
	}

	static function normalizeStatus(value:String):String {
		return switch value {
			case "active", "in-review", "scheduled", "archived": value;
			case _: "active";
		};
	}

	static function indeterminateProgress():ProgressBar {
		return ProgressBar(0.0, 0.0, 1.0, "Waiting for a measurable result",
			mode: ProgressMode.Indeterminate);
	}

	static function propertyInput(key:String, value:String, enabled:Bool = true):TextField {
		var style = LayoutStyle();
		style.width = LayoutAxis.fixed(220.0);
		return TextField(value, null, style, key, enabled:, classes: [PropertyEditor.InputClass]);
	}

	static function iconButtonSample(explorer:UiExplorer):IconButton {
		var buttonStyle = LayoutStyle {
			width = LayoutAxis.fixed(40.0),
			height = LayoutAxis.fixed(40.0),
			padding = Insets(10.0, 10.0, 10.0, 10.0)
		};
		return IconButton(IconName.Search, "Search", () -> {
			explorer.state.controls.searchClicks++;
			explorer.state.controls.lastButtonAction =
				'Icon search triggered (${explorer.state.controls.searchClicks})';
		}, buttonStyle);
	}

	static function labeledIconButton(explorer:UiExplorer):Button {
		return ShowcaseKit.button(explorer, "Search", "labeled-search-action", () -> {
			explorer.state.controls.searchClicks++;
			explorer.state.controls.lastButtonAction =
				'Labeled search triggered (${explorer.state.controls.searchClicks})';
		}, false, true, IconName.Search);
	}

	static function spinnerSample(explorer:UiExplorer, key:String, label:String, kind:SpinnerKind):Column {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(82.0),
			padding = Insets(8.0, 8.0, 8.0, 8.0),
			childGap = 6.0,
			background = explorer.state.lightTheme
				? UiExplorer.color(0.91, 0.94, 0.98) : UiExplorer.color(0.07, 0.10, 0.16)
		};
		style.radiusTopLeft = style.radiusTopRight = 5.0;
		style.radiusBottomLeft = style.radiusBottomRight = 5.0;
		var spinner = Spinner(label, null, kind, null, 1.0,
			running: explorer.state.controls.spinnerRunning);
		return Column([
			explorer.keyed("indicator", Align(spinner)),
			explorer.keyed("label", explorer.caption(label))
		], style);
	}
}
