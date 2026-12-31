package haxeon.ui;

import haxeon.plugins.PluginUiSchema;
import haxeon.plugins.PluginUiSchema.PluginUiAxis;
import haxeon.plugins.PluginUiSchema.PluginUiNode;
import haxeon.plugins.PluginUiSchema.PluginUiStyle;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Select;
import haxeon.ui.widgets.controls.Select.SelectOption;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.Toggle;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Divider;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import std.json.Json;
import std.json.JsonValue;

/**
	Hydrates a serializable `PluginUiNode` tree produced by a runtime `.hx` plugin (`haxeon.ui.PluginUi.render`)
	into real `haxeon.ui` widgets, routing interactive events back through opaque action IDs or host command IDs.
 **/
class PluginUiHydrator {
	/**
		Decodes `rawJson` produced by `PluginUi.render(...)` and hydrates it into a `haxeon.ui.core.View`.
		Falls back to a plain `Text` widget when `rawJson` is plain text rather than a `PluginUi` payload.
	 **/
	public static function hydrateJson(rawJson:String,
			escaping dispatchAction:(actionId:String, valueJson:String) -> Void,
			escaping ?onCommand:(commandId:String) -> Void):View {
		return switch PluginUiSchema.decode(rawJson) {
			case Ok(node): hydrate(node, dispatchAction, onCommand);
			case Err(_): Text(rawJson);
		};
	}

	/** Hydrates a decoded `PluginUiNode` tree into real `haxeon.ui` widgets. */
	public static function hydrate(node:PluginUiNode,
			escaping dispatchAction:(actionId:String, valueJson:String) -> Void,
			escaping ?onCommand:(commandId:String) -> Void):View {
		return switch node {
			case Text(value, style):
				Text(value, toLayoutStyle(style));
			case Column(children, style):
				Column([for (child in children) Keyed(child.key, hydrate(child.node, dispatchAction, onCommand))],
					toLayoutStyle(style));
			case Row(children, style):
				Row([for (child in children) Keyed(child.key, hydrate(child.node, dispatchAction, onCommand))],
					toLayoutStyle(style));
			case Button(label, actionId, command, enabled, style):
				final capturedAction = actionId;
				final capturedCommand = command;
				Button(label, style: toLayoutStyle(style), onClick: () -> {
					if (capturedCommand != null && !capturedCommand.isEmpty() && onCommand != null) {
						onCommand(capturedCommand);
					} else if (capturedAction != null && !capturedAction.isEmpty()) {
						dispatchAction(capturedAction, "null");
					}
				}, enabled:);
			case Toggle(label, checked, actionId, enabled, style):
				final capturedAction = actionId;
				Toggle(label, checked, onChange: next -> {
					if (capturedAction != null && !capturedAction.isEmpty())
						dispatchAction(capturedAction, next ? "true" : "false");
				}, style: toLayoutStyle(style), enabled:);
			case Slider(accessibleName, value, minimum, maximum, step, actionId, enabled, style):
				final capturedAction = actionId;
				Slider(accessibleName, value, minimum, maximum, step, onChange: next -> {
					if (capturedAction != null && !capturedAction.isEmpty())
						dispatchAction(capturedAction, '$next');
				}, style: toLayoutStyle(style), enabled:);
			case TextField(value, placeholder, label, actionId, enabled, readOnly, style):
				final capturedAction = actionId;
				TextField(value, onChange: next -> {
					if (capturedAction != null && !capturedAction.isEmpty())
						dispatchAction(capturedAction, Json.print(JsonValue.Text(next)));
				}, style: toLayoutStyle(style), label:, placeholder:, enabled:, readOnly:);
			case Select(options, selectedKey, actionId, enabled, accessibilityLabel, style):
				final capturedAction = actionId;
				final uiOptions = [for (opt in options) SelectOption(opt.key, opt.label, opt.key, opt.enabled)];
				Select(uiOptions, selectedKey, onChange: nextKey -> {
					if (capturedAction != null && !capturedAction.isEmpty())
						dispatchAction(capturedAction, Json.print(JsonValue.Text(nextKey)));
				}, style: toLayoutStyle(style), enabled:, accessibilityLabel:);
			case Divider(vertical, thickness):
				Divider(vertical, thickness);
			case Spacer(width, height):
				Spacer(toLayoutAxis(width), toLayoutAxis(height));
		};
	}

	static function toLayoutStyle(style:Null<PluginUiStyle>):Null<LayoutStyle> {
		if (style == null)
			return null;
		final out = LayoutStyle();
		final w = toLayoutAxis(style.width);
		if (w != null)
			out.width = w;
		final h = toLayoutAxis(style.height);
		if (h != null)
			out.height = h;
		if (style.childGap > 0.0)
			out.childGap = style.childGap;
		final pad = style.padding;
		if (pad != null)
			out.padding = Insets(pad.left, pad.top, pad.right, pad.bottom);
		return out;
	}

	static function toLayoutAxis(axis:PluginUiAxis):Null<LayoutAxis> {
		return switch axis {
			case Default: null;
			case Fit: LayoutAxis.fit();
			case Grow: LayoutAxis.grow();
			case Fixed(value): LayoutAxis.fixed(value);
			case Percent(value): LayoutAxis.percent(value);
		};
	}
}
