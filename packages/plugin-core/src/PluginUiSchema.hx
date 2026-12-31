package haxeon.plugins;

import std.collections.ReadonlyArray;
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
	public static function virtualSources():Array<PluginUiVirtualFile> {
		return [
			{path: "haxeon/ui/LayoutAxis.hx", content: LAYOUT_AXIS_SOURCE},
			{path: "haxeon/ui/Insets.hx", content: INSETS_SOURCE},
			{path: "haxeon/ui/LayoutStyle.hx", content: LAYOUT_STYLE_SOURCE},
			{path: "haxeon/ui/core/View.hx", content: VIEW_SOURCE},
			{path: "haxeon/ui/widgets/Keyed.hx", content: KEYED_SOURCE},
			{path: "haxeon/ui/widgets/text/Text.hx", content: TEXT_SOURCE},
			{path: "haxeon/ui/widgets/text/TextField.hx", content: TEXT_FIELD_SOURCE},
			{path: "haxeon/ui/widgets/layout/Column.hx", content: COLUMN_SOURCE},
			{path: "haxeon/ui/widgets/layout/Row.hx", content: ROW_SOURCE},
			{path: "haxeon/ui/widgets/layout/Divider.hx", content: DIVIDER_SOURCE},
			{path: "haxeon/ui/widgets/layout/Spacer.hx", content: SPACER_SOURCE},
			{path: "haxeon/ui/widgets/controls/Button.hx", content: BUTTON_SOURCE},
			{path: "haxeon/ui/widgets/controls/Toggle.hx", content: TOGGLE_SOURCE},
			{path: "haxeon/ui/widgets/controls/Slider.hx", content: SLIDER_SOURCE},
			{path: "haxeon/ui/widgets/controls/Select.hx", content: SELECT_SOURCE},
			{path: "haxeon/ui/widgets/controls/Tabs.hx", content: TABS_SOURCE},
			{path: "haxeon/ui/widgets/controls/ProgressBar.hx", content: PROGRESS_BAR_SOURCE},
			{path: "haxeon/ui/widgets/controls/StatusBadge.hx", content: STATUS_BADGE_SOURCE},
			{path: "haxeon/ui/widgets/scroll/ScrollView.hx", content: SCROLL_VIEW_SOURCE},
			{path: "haxeon/ui/PluginUi.hx", content: PLUGIN_UI_SOURCE}
		];
	}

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

	static final LAYOUT_AXIS_SOURCE = [
		'package haxeon.ui;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'enum LayoutAxis {',
		'  DefaultAxis;',
		'  Fit;',
		'  Grow;',
		'  Fixed(value:Float);',
		'  Percent(value:Float);',
		'  public static function fit():LayoutAxis return Fit;',
		'  public static function grow():LayoutAxis return Grow;',
		'  public static function fixed(value:Float):LayoutAxis return Fixed(value);',
		'  public static function percent(value:Float):LayoutAxis return Percent(value);',
		'  public static function stretch():LayoutAxis return Percent(1.0);',
		'  public function toJson():JsonValue {',
		'    return switch this {',
		'      case DefaultAxis: JsonValue.Object(JsonObject.of([JsonField("kind", JsonValue.Text("default"))]));',
		'      case Fit: JsonValue.Object(JsonObject.of([JsonField("kind", JsonValue.Text("fit"))]));',
		'      case Grow: JsonValue.Object(JsonObject.of([JsonField("kind", JsonValue.Text("grow"))]));',
		'      case Fixed(v): JsonValue.Object(JsonObject.of([JsonField("kind", JsonValue.Text("fixed")), JsonField("value", JsonValue.Number(v))]));',
		'      case Percent(v): JsonValue.Object(JsonObject.of([JsonField("kind", JsonValue.Text("percent")), JsonField("value", JsonValue.Number(v))]));',
		'    };',
		'  }',
		'}',
	].join("\n") + "\n";

	static final INSETS_SOURCE = [
		'package haxeon.ui;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'struct Insets {',
		'  public final left:Float;',
		'  public final top:Float;',
		'  public final right:Float;',
		'  public final bottom:Float;',
		'  public function new(left:Float, top:Float, right:Float, bottom:Float) {',
		'    this.left = left;',
		'    this.top = top;',
		'    this.right = right;',
		'    this.bottom = bottom;',
		'  }',
		'  public function toJson():JsonValue {',
		'    return JsonValue.Object(JsonObject.of([',
		'      JsonField("left", JsonValue.Number(left)),',
		'      JsonField("top", JsonValue.Number(top)),',
		'      JsonField("right", JsonValue.Number(right)),',
		'      JsonField("bottom", JsonValue.Number(bottom))',
		'    ]));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final LAYOUT_STYLE_SOURCE = [
		'package haxeon.ui;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'struct LayoutStyle {',
		'  public var width:LayoutAxis = DefaultAxis;',
		'  public var height:LayoutAxis = DefaultAxis;',
		'  public var childGap:Float = 0.0;',
		'  public var padding:Null<Insets> = null;',
		'  public function new() {}',
		'  public function toJson():JsonValue {',
		'    var fields:Array<JsonField> = [',
		'      JsonField("width", width.toJson()),',
		'      JsonField("height", height.toJson()),',
		'      JsonField("childGap", JsonValue.Number(childGap))',
		'    ];',
		'    final pad = padding;',
		'    if (pad != null) fields.push(JsonField("padding", pad.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final VIEW_SOURCE = [
		'package haxeon.ui.core;',
		'import std.json.JsonValue;',
		'interface PluginUiActionSink {',
		'  function register(escaping handler:(JsonValue) -> Void):String;',
		'}',
		'interface View {',
		'  function toPluginUiJson(sink:PluginUiActionSink):JsonValue;',
		'}',
	].join("\n") + "\n";

	static final KEYED_SOURCE = [
		'package haxeon.ui.widgets;',
		'import haxeon.ui.core.View;',
		'class Keyed {',
		'  public final key:String;',
		'  public final view:View;',
		'  public function new(key:String, view:View) {',
		'    this.key = key;',
		'    this.view = view;',
		'  }',
		'}',
	].join("\n") + "\n";

	static final TEXT_SOURCE = [
		'package haxeon.ui.widgets.text;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Text implements View {',
		'  public final value:String;',
		'  public final style:Null<LayoutStyle>;',
		'  public function new(value:String, ?style:LayoutStyle) {',
		'    this.value = value;',
		'    this.style = style;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("text")),',
		'      JsonField("value", JsonValue.Text(value))',
		'    ];',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final COLUMN_SOURCE = [
		'package haxeon.ui.widgets.layout;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import haxeon.ui.widgets.Keyed;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Column implements View {',
		'  public final children:Array<Keyed>;',
		'  public final style:Null<LayoutStyle>;',
		'  public function new(children:Array<Keyed>, ?style:LayoutStyle) {',
		'    this.children = children;',
		'    this.style = style;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var encoded:Array<JsonValue> = [for (c in children) JsonValue.Object(JsonObject.of([',
		'      JsonField("key", JsonValue.Text(c.key)),',
		'      JsonField("node", c.view.toPluginUiJson(sink))',
		'    ]))];',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("column")),',
		'      JsonField("children", JsonValue.List(encoded))',
		'    ];',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final ROW_SOURCE = [
		'package haxeon.ui.widgets.layout;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import haxeon.ui.widgets.Keyed;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Row implements View {',
		'  public final children:Array<Keyed>;',
		'  public final style:Null<LayoutStyle>;',
		'  public function new(children:Array<Keyed>, ?style:LayoutStyle) {',
		'    this.children = children;',
		'    this.style = style;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var encoded:Array<JsonValue> = [for (c in children) JsonValue.Object(JsonObject.of([',
		'      JsonField("key", JsonValue.Text(c.key)),',
		'      JsonField("node", c.view.toPluginUiJson(sink))',
		'    ]))];',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("row")),',
		'      JsonField("children", JsonValue.List(encoded))',
		'    ];',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final DIVIDER_SOURCE = [
		'package haxeon.ui.widgets.layout;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Divider implements View {',
		'  public final vertical:Bool;',
		'  public final thickness:Float;',
		'  public function new(vertical:Bool = false, thickness:Float = 1.0) {',
		'    this.vertical = vertical;',
		'    this.thickness = thickness;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    return JsonValue.Object(JsonObject.of([',
		'      JsonField("type", JsonValue.Text("divider")),',
		'      JsonField("vertical", JsonValue.Bool(vertical)),',
		'      JsonField("thickness", JsonValue.Number(thickness))',
		'    ]));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final SPACER_SOURCE = [
		'package haxeon.ui.widgets.layout;',
		'import haxeon.ui.LayoutAxis;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Spacer implements View {',
		'  public final width:LayoutAxis;',
		'  public final height:LayoutAxis;',
		'  public function new(?width:LayoutAxis, ?height:LayoutAxis) {',
		'    this.width = width ?? LayoutAxis.DefaultAxis;',
		'    this.height = height ?? LayoutAxis.DefaultAxis;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    return JsonValue.Object(JsonObject.of([',
		'      JsonField("type", JsonValue.Text("spacer")),',
		'      JsonField("width", width.toJson()),',
		'      JsonField("height", height.toJson())',
		'    ]));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final BUTTON_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Button implements View {',
		'  public final label:String;',
		'  public final style:Null<LayoutStyle>;',
		'  public final onClick:Null<() -> Void>;',
		'  public final enabled:Bool;',
		'  public final command:Null<String>;',
		'  public function new(label:String, ?style:LayoutStyle, escaping ?onClick:() -> Void, enabled:Bool = true, ?command:String) {',
		'    this.label = label;',
		'    this.style = style;',
		'    this.onClick = onClick;',
		'    this.enabled = enabled;',
		'    this.command = command;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("button")),',
		'      JsonField("label", JsonValue.Text(label)),',
		'      JsonField("enabled", JsonValue.Bool(enabled))',
		'    ];',
		'    final cb = onClick;',
		'    if (cb != null) {',
		'      final id = sink.register(_ -> cb());',
		'      fields.push(JsonField("actionId", JsonValue.Text(id)));',
		'    }',
		'    final cmd = command;',
		'    if (cmd != null) fields.push(JsonField("command", JsonValue.Text(cmd)));',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final TOGGLE_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Toggle implements View {',
		'  public final label:String;',
		'  public final checked:Bool;',
		'  public final onChange:Null<(Bool) -> Void>;',
		'  public final style:Null<LayoutStyle>;',
		'  public final enabled:Bool;',
		'  public function new(label:String, checked:Bool = false, escaping ?onChange:(Bool) -> Void, ?style:LayoutStyle, enabled:Bool = true) {',
		'    this.label = label;',
		'    this.checked = checked;',
		'    this.onChange = onChange;',
		'    this.style = style;',
		'    this.enabled = enabled;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("toggle")),',
		'      JsonField("label", JsonValue.Text(label)),',
		'      JsonField("checked", JsonValue.Bool(checked)),',
		'      JsonField("enabled", JsonValue.Bool(enabled))',
		'    ];',
		'    final cb = onChange;',
		'    if (cb != null) {',
		'      final id = sink.register(val -> switch val { case Bool(b): cb(b); default: });',
		'      fields.push(JsonField("actionId", JsonValue.Text(id)));',
		'    }',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final SLIDER_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class Slider implements View {',
		'  public final accessibleName:String;',
		'  public final value:Float;',
		'  public final minimum:Float;',
		'  public final maximum:Float;',
		'  public final step:Float;',
		'  public final onChange:Null<(Float) -> Void>;',
		'  public final style:Null<LayoutStyle>;',
		'  public final enabled:Bool;',
		'  public function new(accessibleName:String, value:Float, minimum:Float = 0.0, maximum:Float = 1.0, step:Float = 0.01, escaping ?onChange:(Float) -> Void, ?style:LayoutStyle, enabled:Bool = true) {',
		'    this.accessibleName = accessibleName;',
		'    this.value = value;',
		'    this.minimum = minimum;',
		'    this.maximum = maximum;',
		'    this.step = step;',
		'    this.onChange = onChange;',
		'    this.style = style;',
		'    this.enabled = enabled;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("slider")),',
		'      JsonField("accessibleName", JsonValue.Text(accessibleName)),',
		'      JsonField("value", JsonValue.Number(value)),',
		'      JsonField("minimum", JsonValue.Number(minimum)),',
		'      JsonField("maximum", JsonValue.Number(maximum)),',
		'      JsonField("step", JsonValue.Number(step)),',
		'      JsonField("enabled", JsonValue.Bool(enabled))',
		'    ];',
		'    final cb = onChange;',
		'    if (cb != null) {',
		'      final id = sink.register(val -> switch val {',
		'        case Number(n): cb(n);',
		'        case Integer(i): cb(i.toFloat());',
		'        default:',
		'      });',
		'      fields.push(JsonField("actionId", JsonValue.Text(id)));',
		'    }',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final TEXT_FIELD_SOURCE = [
		'package haxeon.ui.widgets.text;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'class TextField implements View {',
		'  public final value:String;',
		'  public final onChange:Null<(String) -> Void>;',
		'  public final style:Null<LayoutStyle>;',
		'  public final label:Null<String>;',
		'  public final placeholder:Null<String>;',
		'  public final enabled:Bool;',
		'  public final readOnly:Bool;',
		'  public function new(value:String = "", escaping ?onChange:(String) -> Void, ?style:LayoutStyle, ?label:String, ?placeholder:String, enabled:Bool = true, readOnly:Bool = false) {',
		'    this.value = value;',
		'    this.onChange = onChange;',
		'    this.style = style;',
		'    this.label = label;',
		'    this.placeholder = placeholder;',
		'    this.enabled = enabled;',
		'    this.readOnly = readOnly;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("textfield")),',
		'      JsonField("value", JsonValue.Text(value)),',
		'      JsonField("enabled", JsonValue.Bool(enabled)),',
		'      JsonField("readOnly", JsonValue.Bool(readOnly))',
		'    ];',
		'    final ph = placeholder;',
		'    if (ph != null) fields.push(JsonField("placeholder", JsonValue.Text(ph)));',
		'    final lbl = label;',
		'    if (lbl != null) fields.push(JsonField("label", JsonValue.Text(lbl)));',
		'    final cb = onChange;',
		'    if (cb != null) {',
		'      final id = sink.register(val -> switch val { case Text(s): cb(s); default: });',
		'      fields.push(JsonField("actionId", JsonValue.Text(id)));',
		'    }',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final SELECT_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'struct SelectOption<T> {',
		'  public final key:String;',
		'  public final label:String;',
		'  public final value:T;',
		'  public final enabled:Bool;',
		'  public function new(key:String, label:String, value:T, enabled:Bool = true) {',
		'    this.key = key;',
		'    this.label = label;',
		'    this.value = value;',
		'    this.enabled = enabled;',
		'  }',
		'}',
		'class Select<T> implements View {',
		'  public final options:Array<SelectOption<T>>;',
		'  public final value:T;',
		'  public final onChange:Null<(T) -> Void>;',
		'  public final style:Null<LayoutStyle>;',
		'  public final enabled:Bool;',
		'  public final accessibilityLabel:Null<String>;',
		'  public function new(options:Array<SelectOption<T>>, value:T, escaping ?onChange:(T) -> Void, ?style:LayoutStyle, enabled:Bool = true, ?accessibilityLabel:String) {',
		'    this.options = options;',
		'    this.value = value;',
		'    this.onChange = onChange;',
		'    this.style = style;',
		'    this.enabled = enabled;',
		'    this.accessibilityLabel = accessibilityLabel;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var selectedKey = "";',
		'    var encodedOptions:Array<JsonValue> = [];',
		'    for (opt in options) {',
		'      if (selectedKey.isEmpty() && opt.value == value) selectedKey = opt.key;',
		'      encodedOptions.push(JsonValue.Object(JsonObject.of([',
		'        JsonField("key", JsonValue.Text(opt.key)),',
		'        JsonField("label", JsonValue.Text(opt.label)),',
		'        JsonField("enabled", JsonValue.Bool(opt.enabled))',
		'      ])));',
		'    }',
		'    if (selectedKey.isEmpty() && options.length > 0) selectedKey = options[0].key;',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("select")),',
		'      JsonField("options", JsonValue.List(encodedOptions)),',
		'      JsonField("selectedKey", JsonValue.Text(selectedKey)),',
		'      JsonField("enabled", JsonValue.Bool(enabled))',
		'    ];',
		'    final a11y = accessibilityLabel;',
		'    if (a11y != null) fields.push(JsonField("accessibilityLabel", JsonValue.Text(a11y)));',
		'    final cb = onChange;',
		'    if (cb != null) {',
		'      final capturedOptions = options;',
		'      final id = sink.register(val -> switch val {',
		'        case Text(pickedKey):',
		'          for (opt in capturedOptions) {',
		'            if (opt.key == pickedKey) {',
		'              cb(opt.value);',
		'              return;',
		'            }',
		'          }',
		'        default:',
		'      });',
		'      fields.push(JsonField("actionId", JsonValue.Text(id)));',
		'    }',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final SCROLL_VIEW_SOURCE = [
		'package haxeon.ui.widgets.scroll;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'enum ScrollAxis {',
		'  Vertical;',
		'  Horizontal;',
		'  Both;',
		'}',
		'class ScrollView implements View {',
		'  public final child:View;',
		'  public final style:Null<LayoutStyle>;',
		'  public final axis:ScrollAxis;',
		'  public final showScrollbar:Bool;',
		'  public final label:Null<String>;',
		'  public final fillViewport:Bool;',
		'  public function new(child:View, ?style:LayoutStyle, axis:ScrollAxis = ScrollAxis.Vertical, showScrollbar:Bool = true, ?label:String, fillViewport:Bool = false) {',
		'    this.child = child;',
		'    this.style = style;',
		'    this.axis = axis;',
		'    this.showScrollbar = showScrollbar;',
		'    this.label = label;',
		'    this.fillViewport = fillViewport;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    final axisText = switch axis {',
		'      case Horizontal: "horizontal";',
		'      case Both: "both";',
		'      case Vertical: "vertical";',
		'    };',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("scrollview")),',
		'      JsonField("child", child.toPluginUiJson(sink)),',
		'      JsonField("axis", JsonValue.Text(axisText)),',
		'      JsonField("showScrollbar", JsonValue.Bool(showScrollbar)),',
		'      JsonField("fillViewport", JsonValue.Bool(fillViewport))',
		'    ];',
		'    final lbl = label;',
		'    if (lbl != null) fields.push(JsonField("label", JsonValue.Text(lbl)));',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final TABS_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.Int64;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'enum TabsSelectionMode {',
		'  Local;',
		'  Controlled;',
		'}',
		'class TabItem {',
		'  public final key:String;',
		'  public final label:String;',
		'  public final content:View;',
		'  public final enabled:Bool;',
		'  public final badgeCount:Int;',
		'  public function new(key:String, label:String, content:View, enabled:Bool = true, badgeCount:Int = 0) {',
		'    this.key = key;',
		'    this.label = label;',
		'    this.content = content;',
		'    this.enabled = enabled;',
		'    this.badgeCount = badgeCount;',
		'  }',
		'}',
		'class Tabs implements View {',
		'  public final items:Array<TabItem>;',
		'  public final selectedKey:String;',
		'  public final onChange:Null<(String) -> Void>;',
		'  public final style:Null<LayoutStyle>;',
		'  public final selectionMode:TabsSelectionMode;',
		'  public function new(items:Array<TabItem>, selectedKey:String = "", escaping ?onChange:(String) -> Void, ?style:LayoutStyle, ?selectionMode:TabsSelectionMode) {',
		'    this.items = items;',
		'    this.selectedKey = selectedKey;',
		'    this.onChange = onChange;',
		'    this.style = style;',
		'    this.selectionMode = selectionMode ?? TabsSelectionMode.Local;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    var encodedItems:Array<JsonValue> = [for (item in items) JsonValue.Object(JsonObject.of([',
		'      JsonField("key", JsonValue.Text(item.key)),',
		'      JsonField("label", JsonValue.Text(item.label)),',
		'      JsonField("content", item.content.toPluginUiJson(sink)),',
		'      JsonField("enabled", JsonValue.Bool(item.enabled)),',
		'      JsonField("badgeCount", JsonValue.Integer(Int64.ofInt(item.badgeCount)))',
		'    ]))];',
		'    final modeText = selectionMode == TabsSelectionMode.Controlled ? "controlled" : "local";',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("tabs")),',
		'      JsonField("items", JsonValue.List(encodedItems)),',
		'      JsonField("selectedKey", JsonValue.Text(selectedKey)),',
		'      JsonField("selectionMode", JsonValue.Text(modeText))',
		'    ];',
		'    final cb = onChange;',
		'    if (cb != null) {',
		'      final id = sink.register(val -> switch val { case Text(key): cb(key); default: });',
		'      fields.push(JsonField("actionId", JsonValue.Text(id)));',
		'    }',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final PROGRESS_BAR_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'enum ProgressMode {',
		'  Determinate;',
		'  Indeterminate;',
		'}',
		'class ProgressBar implements View {',
		'  public final value:Float;',
		'  public final minimum:Float;',
		'  public final maximum:Float;',
		'  public final label:Null<String>;',
		'  public final style:Null<LayoutStyle>;',
		'  public final mode:ProgressMode;',
		'  public function new(value:Float, minimum:Float = 0.0, maximum:Float = 1.0, ?label:String, ?style:LayoutStyle, mode:ProgressMode = ProgressMode.Determinate) {',
		'    this.value = value;',
		'    this.minimum = minimum;',
		'    this.maximum = maximum;',
		'    this.label = label;',
		'    this.style = style;',
		'    this.mode = mode;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    final modeText = mode == ProgressMode.Indeterminate ? "indeterminate" : "determinate";',
		'    var fields:Array<JsonField> = [',
		'      JsonField("type", JsonValue.Text("progressbar")),',
		'      JsonField("value", JsonValue.Number(value)),',
		'      JsonField("minimum", JsonValue.Number(minimum)),',
		'      JsonField("maximum", JsonValue.Number(maximum)),',
		'      JsonField("mode", JsonValue.Text(modeText))',
		'    ];',
		'    final lbl = label;',
		'    if (lbl != null) fields.push(JsonField("label", JsonValue.Text(lbl)));',
		'    final s = style;',
		'    if (s != null) fields.push(JsonField("style", s.toJson()));',
		'    return JsonValue.Object(JsonObject.of(fields));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final STATUS_BADGE_SOURCE = [
		'package haxeon.ui.widgets.controls;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'enum StatusTone {',
		'  Neutral;',
		'  Info;',
		'  Success;',
		'  Warning;',
		'  Danger;',
		'}',
		'class StatusBadge implements View {',
		'  public final label:String;',
		'  public final tone:StatusTone;',
		'  public function new(label:String, tone:StatusTone = StatusTone.Neutral) {',
		'    this.label = label;',
		'    this.tone = tone;',
		'  }',
		'  public function toPluginUiJson(sink:PluginUiActionSink):JsonValue {',
		'    final toneText = switch tone {',
		'      case Info: "info";',
		'      case Success: "success";',
		'      case Warning: "warning";',
		'      case Danger: "danger";',
		'      case Neutral: "neutral";',
		'    };',
		'    return JsonValue.Object(JsonObject.of([',
		'      JsonField("type", JsonValue.Text("statusbadge")),',
		'      JsonField("label", JsonValue.Text(label)),',
		'      JsonField("tone", JsonValue.Text(toneText))',
		'    ]));',
		'  }',
		'}',
	].join("\n") + "\n";

	static final PLUGIN_UI_SOURCE = [
		'package haxeon.ui;',
		'import haxeon.ui.core.View;',
		'import haxeon.ui.core.View.PluginUiActionSink;',
		'import std.Int64;',
		'import std.json.Json;',
		'import std.json.JsonField;',
		'import std.json.JsonObject;',
		'import std.json.JsonValue;',
		'private class ScopedActionSink implements PluginUiActionSink {',
		'  final scope:String;',
		'  final bucket:Map<String, (JsonValue) -> Void>;',
		'  public function new(scope:String, bucket:Map<String, (JsonValue) -> Void>) {',
		'    this.scope = scope;',
		'    this.bucket = bucket;',
		'  }',
		'  public function register(escaping handler:(JsonValue) -> Void):String {',
		'    final id = PluginUi.allocateId(scope);',
		'    bucket.set(id, handler);',
		'    return id;',
		'  }',
		'}',
		'class PluginUi {',
		'  static final scopedActions:Map<String, Map<String, (JsonValue) -> Void>> = Map();',
		'  static var nextActionId:Int = 1;',
		'  public static function allocateId(scope:String):String {',
		'    final id = scope + ":" + nextActionId;',
		'    nextActionId++;',
		'    return id;',
		'  }',
		'  public static function render(view:View, scope:String = "default"):String {',
		'    final bucket:Map<String, (JsonValue) -> Void> = Map();',
		'    scopedActions.set(scope, bucket);',
		'    final sink = ScopedActionSink(scope, bucket);',
		'    final root = view.toPluginUiJson(sink);',
		'    return Json.print(JsonValue.Object(JsonObject.of([',
		'      JsonField("formatVersion", JsonValue.Integer(Int64.ofInt(1))),',
		'      JsonField("root", root)',
		'    ])));',
		'  }',
		'  public static function dispatchAction(payload:String):Void {',
		'    final parsed = switch Json.parse(payload) {',
		'      case Ok(v): v;',
		'      case Err(_): return;',
		'    };',
		'    final obj = parsed.asObject();',
		'    if (obj == null) return;',
		'    final id = obj.string("id");',
		'    if (id == null || id.isEmpty()) return;',
		'    final value = obj.field("value") ?? JsonValue.Null;',
		'    final split = id.splitOnce(":");',
		'    if (split == null) return;',
		'    final bucket = scopedActions.get(split.before);',
		'    final handler = bucket?.get(id);',
		'    if (handler != null) handler(value);',
		'  }',
		'}',
	].join("\n") + "\n";
}
