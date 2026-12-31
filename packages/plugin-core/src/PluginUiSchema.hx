package haxeon.plugins;

import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Axis sizing policy decoded from a serializable `haxeon.ui` plugin view tree. */
enum PluginUiAxis {
	/** Default/unspecified axis sizing. */
	Default;

	/** Fit content size. */
	Fit;

	/** Grow to fill remaining space along the parent's main axis. */
	Grow;

	/** Fixed size in logical pixels. */
	Fixed(value:Float);

	/** Percentage of the parent's size (`0.0` to `1.0`). */
	Percent(value:Float);
}

/** Four-sided padding decoded from a serializable `haxeon.ui` plugin view tree. */
struct PluginUiInsets {
	/** Left inset in logical pixels. */
	public final left:Float;

	/** Top inset in logical pixels. */
	public final top:Float;

	/** Right inset in logical pixels. */
	public final right:Float;

	/** Bottom inset in logical pixels. */
	public final bottom:Float;
}

/** Subset of `haxeon.ui.LayoutStyle` carried across the plugin boundary. */
struct PluginUiStyle {
	/** Box width sizing policy. */
	public final width:PluginUiAxis = Default;

	/** Box height sizing policy. */
	public final height:PluginUiAxis = Default;

	/** Gap between child widgets in logical pixels. */
	public final childGap:Float = 0.0;

	/** Optional four-sided inner padding. */
	public final padding:Null<PluginUiInsets> = null;
}

/** Keyed child entry inside a `Column` or `Row` plugin UI node. */
struct PluginUiKeyedNode {
	/** Stable child key. */
	public final key:String;

	/** Child widget node. */
	public final node:PluginUiNode;
}

/** Scroll direction decoded for a `PluginUiNode.ScrollView`. */
enum PluginUiScrollAxis {
	/** Scroll vertically along the Y axis. */
	Vertical;

	/** Scroll horizontally along the X axis. */
	Horizontal;

	/** Scroll along both X and Y axes. */
	Both;
}

/** Selection ownership mode decoded for a `PluginUiNode.Tabs` strip. */
enum PluginUiTabsSelectionMode {
	/** The host tab strip tracks user selection locally after seeding from `selectedKey`. */
	Local;

	/** The plugin's `selectedKey` is authoritative on every render. */
	Controlled;
}

/** Progress display mode decoded for a `PluginUiNode.ProgressBar`. */
enum PluginUiProgressMode {
	/** Shows concrete progress within `[minimum, maximum]`. */
	Determinate;

	/** Shows an indeterminate busy animation. */
	Indeterminate;
}

/** Semantic tone decoded for a `PluginUiNode.StatusBadge`. */
enum PluginUiStatusTone {
	/** Unaccented secondary-text status with no pill fill. */
	Neutral;

	/** Informational accent status. */
	Info;

	/** Positive or passing status. */
	Success;

	/** Cautionary warning status. */
	Warning;

	/** Error or critical status. */
	Danger;
}

/** One tab entry decoded for a `PluginUiNode.Tabs` strip. */
struct PluginUiTabItem {
	/** Unique tab key dispatched to `onChange` when selected. */
	public final key:String;

	/** Human-readable tab header label. */
	public final label:String;

	/** Tab page view node. */
	public final content:PluginUiNode;

	/** Whether this tab is selectable. */
	public final enabled:Bool = true;

	/** Optional badge count displayed beside the tab label. */
	public final badgeCount:Int = 0;
}

/** Selectable option entry decoded for a `PluginUiNode.Select` dropdown. */
struct PluginUiSelectOption {
	/** Unique option key sent back as the selected value when chosen. */
	public final key:String;

	/** Human-readable option label shown in the dropdown. */
	public final label:String;

	/** Whether this option is selectable. */
	public final enabled:Bool = true;
}

/** Serializable `haxeon.ui` widget tree crossed between a compiled `.hx` plugin and its host hydrator. */
enum PluginUiNode {
	/** Static text label. */
	Text(value:String, style:Null<PluginUiStyle>);

	/** Vertical container of keyed child nodes. */
	Column(children:Array<PluginUiKeyedNode>, style:Null<PluginUiStyle>);

	/** Horizontal container of keyed child nodes. */
	Row(children:Array<PluginUiKeyedNode>, style:Null<PluginUiStyle>);

	/** Push button dispatching either a plugin-local callback `actionId` or a host `command`. */
	Button(label:String, actionId:Null<String>, command:Null<String>, enabled:Bool, style:Null<PluginUiStyle>);

	/** Boolean switch dispatching `(Bool) -> Void` via `actionId`. */
	Toggle(label:String, checked:Bool, actionId:Null<String>, enabled:Bool, style:Null<PluginUiStyle>);

	/** Continuous slider dispatching `(Float) -> Void` via `actionId`. */
	Slider(accessibleName:String, value:Float, minimum:Float, maximum:Float, step:Float, actionId:Null<String>,
		enabled:Bool, style:Null<PluginUiStyle>);

	/** Single-line text input dispatching `(String) -> Void` via `actionId`. */
	TextField(value:String, placeholder:Null<String>, label:Null<String>, actionId:Null<String>, enabled:Bool,
		readOnly:Bool, style:Null<PluginUiStyle>);

	/** Single-selection dropdown dispatching the chosen option key `(String) -> Void` via `actionId`. */
	Select(options:Array<PluginUiSelectOption>, selectedKey:String, actionId:Null<String>, enabled:Bool,
		accessibilityLabel:Null<String>, style:Null<PluginUiStyle>);

	/** Scrollable container clipping `child` along `axis`. */
	ScrollView(child:PluginUiNode, axis:PluginUiScrollAxis, showScrollbar:Bool, label:Null<String>, fillViewport:Bool,
		style:Null<PluginUiStyle>);

	/** Tab strip over keyed pages dispatching the selected tab key `(String) -> Void` via `actionId`. */
	Tabs(items:Array<PluginUiTabItem>, selectedKey:String, actionId:Null<String>,
		selectionMode:PluginUiTabsSelectionMode, style:Null<PluginUiStyle>);

	/** Read-only progress bar across `[minimum, maximum]` or indeterminate mode. */
	ProgressBar(value:Float, minimum:Float, maximum:Float, label:Null<String>, mode:PluginUiProgressMode,
		style:Null<PluginUiStyle>);

	/** Compact theme-aware status pill. */
	StatusBadge(label:String, tone:PluginUiStatusTone);

	/** Visual rule separating adjacent widgets. */
	Divider(vertical:Bool, thickness:Float);

	/** Flexible or fixed empty space. */
	Spacer(width:PluginUiAxis, height:PluginUiAxis);
}

/** Virtual source file descriptor emitted by `PluginUiSchema.virtualSources()`. */
typedef PluginUiVirtualFile = {
	/** Module-relative path such as `"haxeon/ui/PluginUi.hx"`. */
	final path:String;

	/** Haxeon source text for the virtual module. */
	final content:String;
}

/**
	Zero-native serializable `haxeon.ui` plugin mirror and wire-format decoder.

	Plugins import standard `haxeon.ui` paths (`Column`, `Row`, `Text`, `Button`, `Toggle`, `Slider`,
	`Divider`, `Spacer`, `Keyed`, `LayoutStyle`, `Insets`, `LayoutAxis`, and `PluginUi.render`) without
	compiling native `haxeon-ui` or leaking closures across reload domains. Callbacks stay inside a
	plugin-local table keyed by opaque action IDs; hosts hydrate the decoded `PluginUiNode` tree into real
	`haxeon.ui` widgets via `PluginUiHydrator` and dispatch callbacks back through `DISPATCH_ACTION_FUNCTION`.
 **/
class PluginUiSchema {
	/** Exported plugin function invoked by the host when a hydrated widget triggers a plugin callback. */
	public static inline final DISPATCH_ACTION_FUNCTION = "haxeon.ui.PluginUi.dispatchAction";

	/** Wire schema tag identifying a serialized `PluginUiNode` payload. */
	public static inline final FORMAT_VERSION = 1;

	/** Encodes a host → plugin UI callback dispatch payload for `DISPATCH_ACTION_FUNCTION`. */
	public static function encodeActionPayload(actionId:String, valueJson:String = "null"):String {
		var value:JsonValue = switch Json.parse(valueJson) {
			case Ok(parsed): parsed;
			case Err(_): JsonValue.Null;
		};
		return Json.print(JsonValue.Object(JsonObject.of([
			JsonField("id", JsonValue.Text(actionId)),
			JsonField("value", value)
		])));
	}

	/** Decodes a serialized `PluginUi.render(...)` JSON string into a typed `PluginUiNode` tree. */
	public static function decode(rawJson:String):Result<PluginUiNode, String> {
		var trimmed = rawJson.trim();
		if (trimmed.isEmpty())
			return Ok(PluginUiNode.Text("", null));
		var parsed = switch Json.parse(trimmed) {
			case Ok(value): value;
			case Err(err): return Err('Invalid PluginUi JSON: $err');
		};
		var obj = parsed.asObject();
		if (obj == null)
			return Err("PluginUi payload must be a JSON object");
		var root = obj.object("root");
		return decodeNode(root ?? obj);
	}

	/** Returns the zero-native virtual `haxeon.ui.*` mirror modules injected into UI-enabled plugins. */
	public static function virtualSources():Array<PluginUiVirtualFile>
		return PluginUiGuestSdk.virtualSources();

	static function decodeNode(obj:JsonObject):Result<PluginUiNode, String> {
		var kind = (obj.string("type") ?? "").trim().toLowerCase();
		var style = decodeStyle(obj.object("style"));
		return switch kind {
			case "text":
				Ok(PluginUiNode.Text(obj.string("value") ?? obj.string("text") ?? "", style));
			case "column":
				switch decodeChildren(obj.array("children")) {
					case Ok(children): Ok(PluginUiNode.Column(children, style));
					case Err(err): Err(err);
				}
			case "row":
				switch decodeChildren(obj.array("children")) {
					case Ok(children): Ok(PluginUiNode.Row(children, style));
					case Err(err): Err(err);
				}
			case "button":
				Ok(PluginUiNode.Button(obj.string("label") ?? "Run", obj.string("actionId"), obj.string("command"),
					obj.bool("enabled") ?? true, style));
			case "toggle":
				Ok(PluginUiNode.Toggle(obj.string("label") ?? "", obj.bool("checked") ?? false, obj.string("actionId"),
					obj.bool("enabled") ?? true, style));
			case "slider":
				var min = readFloat(obj, "minimum", 0.0);
				var max = readFloat(obj, "maximum", 1.0);
				var val = readFloat(obj, "value", min);
				var step = readFloat(obj, "step", 0.01);
				Ok(PluginUiNode.Slider(obj.string("accessibleName") ?? "", val, min, max, step, obj.string("actionId"),
					obj.bool("enabled") ?? true, style));
			case "textfield":
				Ok(PluginUiNode.TextField(obj.string("value") ?? "", obj.string("placeholder"), obj.string("label"),
					obj.string("actionId"), obj.bool("enabled") ?? true, obj.bool("readOnly") ?? false, style));
			case "select":
				var options:Array<PluginUiSelectOption> = [];
				var rawOptions = obj.array("options");
				if (rawOptions != null) {
					for (entry in rawOptions) {
						var optObj = entry.asObject();
						if (optObj == null)
							continue;
						var key = optObj.string("key") ?? "";
						if (key.isEmpty())
							continue;
						options.push(PluginUiSelectOption(key, optObj.string("label") ?? key,
							optObj.bool("enabled") ?? true));
					}
				}
				Ok(PluginUiNode.Select(options, obj.string("selectedKey") ?? "", obj.string("actionId"),
					obj.bool("enabled") ?? true, obj.string("accessibilityLabel"), style));
			case "scrollview":
				var childObj = obj.object("child");
				if (childObj == null)
					return Err("ScrollView node requires a child object");
				switch decodeNode(childObj) {
					case Ok(child):
						var axis = switch (obj.string("axis") ?? "vertical").trim().toLowerCase() {
							case "horizontal": PluginUiScrollAxis.Horizontal;
							case "both": PluginUiScrollAxis.Both;
							default: PluginUiScrollAxis.Vertical;
						};
						Ok(PluginUiNode.ScrollView(child, axis, obj.bool("showScrollbar") ?? true, obj.string("label"),
							obj.bool("fillViewport") ?? false, style));
					case Err(err): Err(err);
				}
			case "tabs":
				var items:Array<PluginUiTabItem> = [];
				var rawItems = obj.array("items");
				if (rawItems != null) {
					for (entry in rawItems) {
						var itemObj = entry.asObject();
						if (itemObj == null)
							continue;
						var key = itemObj.string("key") ?? "";
						if (key.isEmpty())
							continue;
						var contentObj = itemObj.object("content");
						if (contentObj == null)
							return Err('Tab "$key" requires a content node');
						switch decodeNode(contentObj) {
							case Ok(content):
								items.push(PluginUiTabItem(key, itemObj.string("label") ?? key, content,
									itemObj.bool("enabled") ?? true, itemObj.int("badgeCount") ?? 0));
							case Err(err): return Err(err);
						}
					}
				}
				var mode = (obj.string("selectionMode") ?? "local").trim().toLowerCase() == "controlled"
					? PluginUiTabsSelectionMode.Controlled : PluginUiTabsSelectionMode.Local;
				Ok(PluginUiNode.Tabs(items, obj.string("selectedKey") ?? "", obj.string("actionId"), mode, style));
			case "progressbar":
				var min = readFloat(obj, "minimum", 0.0);
				var max = readFloat(obj, "maximum", 1.0);
				var val = readFloat(obj, "value", min);
				var mode = (obj.string("mode") ?? "determinate").trim().toLowerCase() == "indeterminate"
					? PluginUiProgressMode.Indeterminate : PluginUiProgressMode.Determinate;
				Ok(PluginUiNode.ProgressBar(val, min, max, obj.string("label"), mode, style));
			case "statusbadge":
				var tone = switch (obj.string("tone") ?? "neutral").trim().toLowerCase() {
					case "info": PluginUiStatusTone.Info;
					case "success": PluginUiStatusTone.Success;
					case "warning": PluginUiStatusTone.Warning;
					case "danger": PluginUiStatusTone.Danger;
					default: PluginUiStatusTone.Neutral;
				};
				Ok(PluginUiNode.StatusBadge(obj.string("label") ?? "", tone));
			case "divider":
				Ok(PluginUiNode.Divider(obj.bool("vertical") ?? false, readFloat(obj, "thickness", 1.0)));
			case "spacer":
				Ok(PluginUiNode.Spacer(decodeAxis(obj.object("width")), decodeAxis(obj.object("height"))));
			default:
				Err('Unsupported PluginUi node type "$kind"');
		};
	}

	static function decodeChildren(raw:Null<Array<JsonValue>>):Result<Array<PluginUiKeyedNode>, String> {
		var out:Array<PluginUiKeyedNode> = [];
		if (raw == null)
			return Ok(out);
		for (index => item in raw) {
			var entry = item.asObject();
			if (entry == null)
				continue;
			var key = entry.string("key") ?? 'child-$index';
			var nodeObj = entry.object("node") ?? entry;
			switch decodeNode(nodeObj) {
				case Ok(node): out.push(PluginUiKeyedNode(key, node));
				case Err(err): return Err(err);
			}
		}
		return Ok(out);
	}

	static function decodeStyle(obj:Null<JsonObject>):Null<PluginUiStyle> {
		if (obj == null)
			return null;
		var padObj = obj.object("padding");
		var padding:Null<PluginUiInsets> = padObj == null ? null : PluginUiInsets(readFloat(padObj, "left", 0.0),
			readFloat(padObj, "top", 0.0), readFloat(padObj, "right", 0.0), readFloat(padObj, "bottom", 0.0));
		return PluginUiStyle(decodeAxis(obj.object("width")), decodeAxis(obj.object("height")),
			readFloat(obj, "childGap", 0.0), padding);
	}

	static function decodeAxis(obj:Null<JsonObject>):PluginUiAxis {
		if (obj == null)
			return PluginUiAxis.Default;
		return switch (obj.string("kind") ?? "").trim().toLowerCase() {
			case "fit": PluginUiAxis.Fit;
			case "grow": PluginUiAxis.Grow;
			case "fixed": PluginUiAxis.Fixed(readFloat(obj, "value", 0.0));
			case "percent": PluginUiAxis.Percent(readFloat(obj, "value", 0.0));
			default: PluginUiAxis.Default;
		};
	}

	static function readFloat(obj:JsonObject, key:String, fallback:Float):Float {
		return obj.number(key) ?? fallback;
	}
}
