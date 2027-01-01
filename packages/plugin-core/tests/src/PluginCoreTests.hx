import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.PluginSdkGenerator;
import haxeon.plugins.PluginUiGuestSdk;
import haxeon.plugins.PluginUiSchema;
import haxeon.plugins.PluginUiSchema.PluginUiProgressMode;
import haxeon.plugins.PluginUiSchema.PluginUiScrollAxis;
import haxeon.plugins.PluginUiSchema.PluginUiStatusTone;
import haxeon.plugins.PluginUiSchema.PluginUiTabsSelectionMode;
import std.fs.Files;
import std.json.Json;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;
import std.rpc.ServiceDispatch.ServiceMethodInfo;
import std.test.Expect;

struct CoreItemInfo {
	public final id:String;
	public final count:Int;
	public final tag:Null<String>;
}

@:service
interface CoreTypedService {
	@:readOnly
	function listNames(prefix:String):Result<Array<String>, String>;

	@:readOnly
	function lookup(id:String):Result<Null<CoreItemInfo>, String>;

	function submit(items:Array<CoreItemInfo>):Result<Int, String>;
}

class CoreTypedServiceImpl implements CoreTypedService {
	public function new() {}

	public function listNames(prefix:String):Result<Array<String>, String>
		return Ok(['$prefix-1', '$prefix-2']);

	public function lookup(id:String):Result<Null<CoreItemInfo>, String>
		return id == "none" ? Ok(null) : Ok(CoreItemInfo(id, 7, "ok"));

	public function submit(items:Array<CoreItemInfo>):Result<Int, String>
		return Ok(items.length);
}

@:wire(string)
enum CoreWorkMode {
	Draft;
	@:name("in-review")
	InReview;
	Published;
}

enum CoreExternalAction {
	Reset;
	Move(dx:Int, dy:Int);
	Label(text:Null<String>);
}

struct CoreOverlayPoint {
	public final x:Float;
	public final y:Float;
}

@:wire(tag = "kind")
enum CoreOverlayPrimitive {
	@:name("line")
	Line(start:CoreOverlayPoint, end:CoreOverlayPoint, color:Null<String>);
	@:name("clear")
	Clear;
}

@:service
interface CoreEnumService {
	function setMode(mode:CoreWorkMode, fallback:Null<CoreWorkMode>):Result<CoreWorkMode, String>;
	function batchModes(modes:Array<CoreWorkMode>):Result<Array<CoreWorkMode>, String>;
	function applyAction(action:CoreExternalAction):Result<Null<CoreExternalAction>, String>;
	function submitOverlay(primitives:Array<CoreOverlayPrimitive>):Result<Array<CoreOverlayPrimitive>, String>;
	function lastOverlay():Result<Null<CoreOverlayPrimitive>, String>;
}

class CoreEnumServiceImpl implements CoreEnumService {
	public function new() {}

	public function setMode(mode:CoreWorkMode, fallback:Null<CoreWorkMode>):Result<CoreWorkMode, String>
		return Ok(fallback ?? mode);

	public function batchModes(modes:Array<CoreWorkMode>):Result<Array<CoreWorkMode>, String>
		return Ok(modes);

	public function applyAction(action:CoreExternalAction):Result<Null<CoreExternalAction>, String>
		return Ok(action);

	public function submitOverlay(primitives:Array<CoreOverlayPrimitive>):Result<Array<CoreOverlayPrimitive>, String>
		return Ok(primitives);

	public function lastOverlay():Result<Null<CoreOverlayPrimitive>, String>
		return Ok(CoreOverlayPrimitive.Clear);
}

@:test function manifestTargetsDiscoveryAndOrder():Void {
	var root = Files.workingDirectory().join("packages/plugin-core/tests/build/tmp-manifests");
	_ = Files.removeTree(root);
	_ = Files.createDirectory(root);

	var editorDir = root.join("ed");
	var headlessDir = root.join("hl");
	var sharedDir = root.join("sh");
	_ = Files.createDirectory(editorDir);
	_ = Files.createDirectory(headlessDir);
	_ = Files.createDirectory(sharedDir);

	_ = Files.writeText(editorDir.join("plugin.toml"), [
		'id = "ext.editor"',
		'source = "Editor.hx"',
		'dependsOn = ["ext.shared"]',
		'targets = ["editor"]',
	].join("\n"));
	_ = Files.writeText(editorDir.join("Editor.hx"), "function main():Void {}\n");

	_ = Files.writeText(headlessDir.join("plugin.toml"), [
		'id = "ext.headless"',
		'source = "Headless.hx"',
		'dependsOn = ["ext.shared"]',
		'targets = ["headless"]',
	].join("\n"));
	_ = Files.writeText(headlessDir.join("Headless.hx"), "function main():Void {}\n");

	_ = Files.writeText(sharedDir.join("plugin.toml"), [
		'id = "ext.shared"',
		'source = "Shared.hx"',
	].join("\n"));
	_ = Files.writeText(sharedDir.join("Shared.hx"), "function main():Void {}\n");

	var editorOnly = switch PluginManifest.discoverPathForTarget(root.toString(), "editor") {
		case Ok(list): list;
		case Err(err):
			Expect.fail('discoverPathForTarget(editor) failed: $err');
			[];
	};
	var orderedEditor = switch PluginOrder.resolveManifests(editorOnly, _ -> false) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('resolveManifests failed: ${err.describe()}');
			[];
	};
	Expect.equal(orderedEditor.length, 2);
	Expect.equal(orderedEditor[0].id, "ext.shared");
	Expect.equal(orderedEditor[1].id, "ext.editor");

	var headlessOnly = switch PluginManifest.discoverPathForTarget(root.toString(), "headless") {
		case Ok(list): list;
		case Err(err):
			Expect.fail('discoverPathForTarget(headless) failed: $err');
			[];
	};
	Expect.equal(headlessOnly.length, 2);
	Expect.equal(headlessOnly.any(m -> m.id == "ext.headless"), true);
	Expect.equal(headlessOnly.any(m -> m.id == "ext.editor"), false);
}

function countOccurrences(text:String, needle:String):Int {
	if (needle.isEmpty())
		return 0;
	return text.split(needle).length - 1;
}

@:test function sdkGeneratorEmitsTypedArraysNullablesAndRecords():Void {
	var methods = ServiceDispatch.of<CoreTypedService>(CoreTypedServiceImpl());
	var source = PluginSdkGenerator.generate({
		packageName: "demo",
		className: "TypedApi",
		apiVersion: 1,
		includeGenericCall: false
	}, methods);

	Expect.equal(countOccurrences(source, "typedef CoreItemInfo = {"), 1);
	Expect.equal(source.contains("public static function listNames(prefix:String):Array<String>"), true);
	Expect.equal(source.contains("public static function lookup(id:String):Null<CoreItemInfo>"), true);
	Expect.equal(source.contains("public static function submit(items:Array<CoreItemInfo>):Int"), true);
}

@:test function manifestRetainsRawTableAndResolvesAcrossMultiplePaths():Void {
	var parsed = switch PluginManifest.parseToml([
		'id = "demo.host-sections"',
		'source = "Main.hx"',
		'contributeTo = "cad"',
		'[workbench]',
		'id = "demo.wb"',
		'title = "Demo Workbench"',
		'[[commands]]',
		'id = "demo.ping"',
		'label = "Ping"',
	].join("\n"), "/tmp/demo") {
		case Ok(m): m;
		case Err(err):
			Expect.fail('parseToml failed: $err');
			return;
	};
	Expect.equal(parsed.rawTable != null, true);
	Expect.equal(parsed.hostString("contributeTo") ?? "", "cad");
	Expect.equal(parsed.hostTable("workbench")?.string("title") ?? "", "Demo Workbench");
	Expect.equal(parsed.hostArray("commands")?.length ?? -1, 1);

	var rootA = Files.workingDirectory().join("packages/plugin-core/tests/build/tmp-multi-a");
	var rootB = Files.workingDirectory().join("packages/plugin-core/tests/build/tmp-multi-b");
	_ = Files.removeTree(rootA);
	_ = Files.removeTree(rootB);
	_ = Files.createDirectory(rootA);
	_ = Files.createDirectory(rootB);
	defer {
		_ = Files.removeTree(rootA);
		_ = Files.removeTree(rootB);
	}
	var appDir = rootA.join("app");
	var baseDir = rootB.join("base");
	_ = Files.createDirectory(appDir);
	_ = Files.createDirectory(baseDir);
	_ = Files.writeText(appDir.join("plugin.toml"),
		'id = "ext.app"\nsource = "App.hx"\ndependsOn = ["ext.base"]\ntargets = ["editor"]\n');
	_ = Files.writeText(appDir.join("App.hx"), "function main():Void {}\n");
	_ = Files.writeText(baseDir.join("plugin.toml"),
		'id = "ext.base"\nsource = "Base.hx"\ntargets = ["editor"]\n');
	_ = Files.writeText(baseDir.join("Base.hx"), "function main():Void {}\n");

	var discovered = switch PluginManifest.discoverPathsForTarget([rootA.toString(), rootB.toString()], "editor") {
		case Ok(list): list;
		case Err(err):
			Expect.fail('discoverPathsForTarget failed: $err');
			[];
	};
	var ordered = switch PluginOrder.resolveManifests(discovered, _ -> false) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('resolveManifests across multiple roots failed: ${err.describe()}');
			[];
	};
	Expect.equal(ordered.length, 2);
	Expect.equal(ordered[0].id, "ext.base");
	Expect.equal(ordered[1].id, "ext.app");
}

@:test function pluginUiSchemaDecodesWidgetsAndProvidesStandardVirtualSources():Void {
	var sources = PluginUiSchema.virtualSources();
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/controls/Button.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/controls/Select.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/controls/Tabs.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/controls/ProgressBar.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/controls/StatusBadge.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/scroll/ScrollView.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/text/TextField.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/PluginUi.hx"), true);

	var sample =
		'{"formatVersion":1,"root":{"type":"scrollview","axis":"vertical","showScrollbar":true,"fillViewport":true,"child":{"type":"column","style":{"width":{"kind":"grow"},"childGap":8},"children":[{"key":"t","node":{"type":"text","value":"Hello"}},{"key":"b","node":{"type":"button","label":"Go","actionId":"s:1","enabled":true}},{"key":"q","node":{"type":"textfield","value":"bolt","placeholder":"Filter...","actionId":"s:2","enabled":true,"readOnly":false}},{"key":"k","node":{"type":"select","selectedKey":"cad","actionId":"s:3","enabled":true,"options":[{"key":"all","label":"All","enabled":true},{"key":"cad","label":"CAD","enabled":true}]}},{"key":"tabs","node":{"type":"tabs","selectedKey":"build","selectionMode":"controlled","actionId":"s:4","items":[{"key":"build","label":"Build","enabled":true,"badgeCount":2,"content":{"type":"progressbar","value":0.6,"minimum":0,"maximum":1,"mode":"determinate","label":"Sync"}},{"key":"status","label":"Status","enabled":true,"badgeCount":0,"content":{"type":"statusbadge","label":"Ready","tone":"success"}}]}}]} }}';
	switch PluginUiSchema.decode(sample) {
		case Ok(ScrollView(Column(children, style), axis, showScrollbar, _, fillViewport, _)):
			Expect.equal(axis == PluginUiScrollAxis.Vertical, true);
			Expect.equal(showScrollbar, true);
			Expect.equal(fillViewport, true);
			Expect.equal(children.length, 5);
			Expect.equal(style?.childGap ?? 0.0, 8.0);
			Expect.equal(children[0].key, "t");
			switch children[1].node {
				case Button(label, actionId, _, enabled, _):
					Expect.equal(label, "Go");
					Expect.equal(actionId ?? "", "s:1");
					Expect.equal(enabled, true);
				default: Expect.fail("expected Button");
			}
			switch children[2].node {
				case TextField(value, placeholder, _, actionId, enabled, readOnly, _):
					Expect.equal(value, "bolt");
					Expect.equal(placeholder ?? "", "Filter...");
					Expect.equal(actionId ?? "", "s:2");
					Expect.equal(enabled, true);
					Expect.equal(readOnly, false);
				default: Expect.fail("expected TextField");
			}
			switch children[3].node {
				case Select(options, selectedKey, actionId, enabled, _, _):
					Expect.equal(options.length, 2);
					Expect.equal(selectedKey, "cad");
					Expect.equal(actionId ?? "", "s:3");
					Expect.equal(enabled, true);
				default: Expect.fail("expected Select");
			}
			switch children[4].node {
				case Tabs(items, selectedKey, actionId, mode, _):
					Expect.equal(items.length, 2);
					Expect.equal(selectedKey, "build");
					Expect.equal(actionId ?? "", "s:4");
					Expect.equal(mode == PluginUiTabsSelectionMode.Controlled, true);
					Expect.equal(items[0].badgeCount, 2);
					switch items[0].content {
						case ProgressBar(val, min, max, lbl, pMode, _):
							Expect.equal(val, 0.6);
							Expect.equal(min, 0.0);
							Expect.equal(max, 1.0);
							Expect.equal(lbl ?? "", "Sync");
							Expect.equal(pMode == PluginUiProgressMode.Determinate, true);
						default: Expect.fail("expected ProgressBar");
					}
					switch items[1].content {
						case StatusBadge(lbl, tone):
							Expect.equal(lbl, "Ready");
							Expect.equal(tone == PluginUiStatusTone.Success, true);
						default: Expect.fail("expected StatusBadge");
					}
				default: Expect.fail("expected Tabs");
			}
		case Ok(_): Expect.fail("expected ScrollView(Column)");
		case Err(err): Expect.fail('decode failed: $err');
	}
}

function manifest(id:String, deps:Array<String>):PluginManifest
	return PluginManifest(id, "1", 1, "", "Main", [], deps, [], "");

@:test function partialOrderPrunesMissingAndBlockedPlugins():Void {
	var order = PluginOrder.resolveManifestsPartial([
		manifest("blocked", ["broken"]),
		manifest("child", ["base"]),
		manifest("broken", ["other", "missing"]),
		manifest("base", ["active"]),
		manifest("active", ["absent"]),
		manifest("base", ["absent"]),
		manifest("", []),
		manifest("other", [])
	], id -> id == "active");
	Expect.equal(order.ordered.map(m -> m.id).join(","), "base,child,other");
	Expect.equal(order.diagnostics.length, 3);
	Expect.equal(order.diagnostics[0].contains("non-empty id"), true);
	Expect.equal(order.diagnostics[1].contains('"broken" depends on "missing"'), true);
	Expect.equal(order.diagnostics[2].contains('"blocked": dependency "broken"'), true);
}

@:test function partialOrderPrunesCyclesAndBlockedPlugins():Void {
	var order = PluginOrder.resolveManifestsPartial([
		manifest("blocked", ["a"]),
		manifest("a", ["b"]),
		manifest("child", ["base"]),
		manifest("b", ["a"]),
		manifest("base", []),
		manifest("other", [])
	], _ -> false);
	Expect.equal(order.ordered.map(m -> m.id).join(","), "base,child,other");
	Expect.equal(order.diagnostics.length, 2);
	Expect.equal(order.diagnostics[0].contains("a -> b -> a"), true);
	Expect.equal(order.diagnostics[1].contains('"blocked": dependency "a"'), true);
}

@:test function sdkGeneratorEmitsAllWireEnumStylesArraysAndNullables():Void {
	var methods = ServiceDispatch.of<CoreEnumService>(CoreEnumServiceImpl());
	var source = PluginSdkGenerator.generate({
		packageName: "demo",
		className: "EnumApi",
		apiVersion: 1,
		includeGenericCall: false
	}, methods);

	// 1. @:wire(string) enum preserves original name and is emitted once across all methods/params/returns
	Expect.equal(countOccurrences(source, "enum CoreWorkMode {"), 1);
	Expect.equal(source.contains("enum CoreWorkMode {\n  Draft;\n  InReview;\n  Published;\n}"), true);
	Expect.equal(countOccurrences(source, "static function __encode_CoreWorkMode("), 1);
	Expect.equal(countOccurrences(source, "static function __decode_CoreWorkMode("), 1);
	Expect.equal(source.contains('case InReview: JsonValue.Text("in-review");'), true);
	Expect.equal(source.contains('case "in-review": CoreWorkMode.InReview;'), true);
	Expect.equal(source.contains("public static function setMode(mode:CoreWorkMode, ?fallback:CoreWorkMode):CoreWorkMode"),
		true);
	Expect.equal(source.contains("public static function batchModes(modes:Array<CoreWorkMode>):Array<CoreWorkMode>"),
		true);

	// 2. Default external-tag enum preserves original name and is emitted once
	Expect.equal(countOccurrences(source, "enum CoreExternalAction {"), 1);
	Expect.equal(source.contains("  Reset;\n  Move(v0:Int, v1:Int);\n  Label(v0:Null<String>);"), true);
	Expect.equal(source.contains('case Reset: JsonValue.Object(JsonObject.of([JsonField("Reset", JsonValue.List([]))]));'),
		true);
	Expect.equal(source.contains("public static function applyAction(action:CoreExternalAction):Null<CoreExternalAction>"),
		true);

	// 3. @:wire(tag = "kind") internal-tag enum and shared nested struct CoreOverlayPoint are each emitted once
	Expect.equal(countOccurrences(source, "typedef CoreOverlayPoint = {"), 1);
	Expect.equal(countOccurrences(source, "enum CoreOverlayPrimitive {"), 1);
	Expect.equal(countOccurrences(source, "static function __encode_CoreOverlayPrimitive("), 1);
	Expect.equal(countOccurrences(source, "static function __decode_CoreOverlayPrimitive("), 1);
	Expect.equal(source.contains("Line(start:CoreOverlayPoint, end:CoreOverlayPoint, color:Null<String>);"), true);
	Expect.equal(source.contains('JsonField("kind", JsonValue.Text("line"))'), true);
	Expect.equal(source.contains('JsonField("kind", JsonValue.Text("clear"))'), true);
	Expect.equal(source.contains('case "clear": CoreOverlayPrimitive.Clear;'), true);
	Expect.equal(source.contains("public static function submitOverlay(primitives:Array<CoreOverlayPrimitive>):Array<CoreOverlayPrimitive>"),
		true);
	Expect.equal(source.contains("public static function lastOverlay():Null<CoreOverlayPrimitive>"), true);
}

@:test function sdkGeneratorDisambiguatesCollidingTitlesAndFallsBackWhenUntitled():Void {
	function method(name:String, inputJson:String, outputJson:String):ServiceMethodInfo {
		return {
			name: name,
			doc: "",
			readOnly: true,
			inputSchema: Json.parse(inputJson).unwrap(),
			outputSchema: Json.parse(outputJson).unwrap(),
			errorSchema: null,
			invokeJson: _ -> Ok(JsonValue.Null),
			invokeWithProgress: (_, _) -> Ok(JsonValue.Null)
		};
	}

	var emptyInput = '{"type":"object","properties":{},"additionalProperties":false}';
	var itemA = '{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"title":"Item"}';
	var itemB = '{"type":"object","properties":{"count":{"type":"integer"}},"required":["count"],"title":"Item"}';
	var untitled = '{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}';
	var reservedTitle =
		'{"type":"object","properties":{"flag":{"type":"boolean"}},"required":["flag"],"title":"CollisionApi"}';
	var stringMode = '{"type":"string","enum":["Fast","Slow"],"title":"Mode"}';
	var extMode =
		'{"oneOf":[{"type":"object","properties":{"Fast":{"type":"array","maxItems":0}},"required":["Fast"]},{"type":"object","properties":{"Slow":{"type":"array","maxItems":0}},"required":["Slow"]}],"title":"Mode"}';

	var source = PluginSdkGenerator.generate({
		packageName: "demo",
		className: "CollisionApi",
		includeGenericCall: false
	}, [
		method("getA", emptyInput, itemA),
		method("echoB", '{"type":"object","properties":{"b":$itemB},"required":["b"]}', itemB),
		method("untitled", emptyInput, untitled),
		method("reserved", emptyInput, reservedTitle),
		method("modeA", emptyInput, stringMode),
		method("modeB", emptyInput, extMode)
	]);

	// Different bodies sharing title "Item" disambiguate to Item and Item2, and Item2 is reused across input & output.
	Expect.equal(countOccurrences(source, "typedef Item = {"), 1);
	Expect.equal(countOccurrences(source, "typedef Item2 = {"), 1);
	Expect.equal(source.contains("public static function getA():Item"), true);
	Expect.equal(source.contains("public static function echoB(b:Item2):Item2"), true);

	// Untitled object falls back to synthesized positional name.
	Expect.equal(source.contains("typedef UntitledResult = {"), true);
	Expect.equal(source.contains("public static function untitled():UntitledResult"), true);

	// Title matching options.className disambiguates so the generated class name does not collide.
	Expect.equal(source.contains("typedef CollisionApi2 = {"), true);
	Expect.equal(source.contains("public static function reserved():CollisionApi2"), true);

	// Same enum title with different wire styles disambiguates so encoders/decoders do not collide.
	Expect.equal(countOccurrences(source, "enum Mode {"), 1);
	Expect.equal(countOccurrences(source, "enum Mode2 {"), 1);
	Expect.equal(source.contains("public static function modeA():Mode"), true);
	Expect.equal(source.contains("public static function modeB():Mode2"), true);
}

@:test function pluginUiSchemaDelegatesVirtualSourcesToGuestSdk():Void {
	var viaSchema = PluginUiSchema.virtualSources();
	var viaGuestSdk = PluginUiGuestSdk.virtualSources();
	Expect.equal(viaSchema.length, viaGuestSdk.length);
	Expect.equal(viaSchema.length, 20);
	for (i in 0...viaSchema.length) {
		Expect.equal(viaSchema[i].path, viaGuestSdk[i].path);
		Expect.equal(viaSchema[i].content, viaGuestSdk[i].content);
	}
}

function syntheticMethod(name:String, inputJson:String, outputJson:String):ServiceMethodInfo {
	return {
		name: name,
		doc: "",
		readOnly: true,
		inputSchema: Json.parse(inputJson).unwrap(),
		outputSchema: Json.parse(outputJson).unwrap(),
		errorSchema: null,
		invokeJson: _ -> Ok(JsonValue.Null),
		invokeWithProgress: (_, _) -> Ok(JsonValue.Null)
	};
}

@:test function sdkGeneratorMethodPrefixCamelCaseWirePreservationAndCollisions():Void {
	var emptyInput = '{"type":"object","properties":{},"additionalProperties":false}';
	var idInput =
		'{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}';
	var partSchema =
		'{"type":"object","properties":{"id":{"type":"string"},"volume":{"type":"number"}},"required":["id","volume"],"title":"CadPart"}';

	var methods = [
		syntheticMethod("cad.part.info", idInput, partSchema),
		syntheticMethod("cad.box", emptyInput, '{"type":"number"}'),
		syntheticMethod("cad.part_info", idInput, '{"type":"string"}'),
		syntheticMethod("cad.class", emptyInput, '{"type":"boolean"}'),
		syntheticMethod("cad.my-part.get_bounds", idInput, '{"type":"string"}')
	];

	var prefixed = PluginSdkGenerator.generate({
		packageName: "demo.domains",
		className: "Cad",
		apiVersion: 1,
		includeGenericCall: false,
		methodPrefix: "cad."
	}, methods);

	Expect.equal(prefixed.contains("package demo.domains;"), true);
	Expect.equal(prefixed.contains("public static function partInfo(id:String):CadPart"), true);
	Expect.equal(prefixed.contains('PluginRpc.invoke("cad.part.info",'), true);
	Expect.equal(prefixed.contains("public static function box():Float return PluginRpc.invokeFloat(\"cad.box\","),
		true);
	Expect.equal(prefixed.contains("public static function partInfo2(id:String):String return PluginRpc.invokeString(\"cad.part_info\","),
		true);
	Expect.equal(prefixed.contains("public static function class_():Bool return PluginRpc.invokeBool(\"cad.class\","),
		true);
	Expect.equal(prefixed.contains("public static function myPartGetBounds(id:String):String return PluginRpc.invokeString(\"cad.my-part.get_bounds\","),
		true);
	Expect.equal(prefixed.contains("callService("), false);

	// Without methodPrefix, existing sanitizeIdentifier behavior is preserved.
	var unprefixed = PluginSdkGenerator.generate({
		packageName: "demo",
		className: "LegacyApi",
		includeGenericCall: false
	}, [
		syntheticMethod("cad.part.info", idInput, '{"type":"string"}'),
		syntheticMethod("cad.my-part.get_bounds", idInput, '{"type":"string"}')
	]);
	Expect.equal(unprefixed.contains("public static function info(id:String):String"), true);
	Expect.equal(unprefixed.contains("public static function get_bounds(id:String):String"), true);
}

@:test function sdkGeneratorGenerateDomainModulesGroupsDottedDomainsAndSkipsUndotted():Void {
	var emptyInput = '{"type":"object","properties":{},"additionalProperties":false}';
	var idInput =
		'{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}';

	var methods = [
		syntheticMethod("cad.part.info", idInput, '{"type":"string"}'),
		syntheticMethod("greet", emptyInput, '{"type":"string"}'),
		syntheticMethod("aec.wall_create", emptyInput, '{"type":"string"}'),
		syntheticMethod(".leading", emptyInput, '{"type":"string"}'),
		syntheticMethod("cad.", emptyInput, '{"type":"string"}'),
		syntheticMethod("bim_core.check", emptyInput, '{"type":"boolean"}'),
		syntheticMethod("cad.box", emptyInput, '{"type":"number"}'),
		syntheticMethod("bim-core.sync", emptyInput, '{"type":"boolean"}')
	];

	var modules = PluginSdkGenerator.generateDomainModules("demo.domains", methods, 2);
	Expect.equal(modules.length, 4);

	Expect.equal(modules[0].domain, "aec");
	Expect.equal(modules[0].className, "Aec");
	Expect.equal(modules[0].virtualPath, "demo/domains/Aec.hx");
	Expect.equal(modules[0].source.contains("package demo.domains;"), true);
	Expect.equal(modules[0].source.contains("class Aec {"), true);
	Expect.equal(modules[0].source.contains("public static inline final API_VERSION = 2;"), true);
	Expect.equal(modules[0].source.contains("public static function wallCreate():String"), true);
	Expect.equal(modules[0].source.contains('"aec.wall_create"'), true);
	Expect.equal(modules[0].source.contains("callService("), false);

	Expect.equal(modules[1].domain, "bim-core");
	Expect.equal(modules[1].className, "BimCore");
	Expect.equal(modules[1].virtualPath, "demo/domains/BimCore.hx");
	Expect.equal(modules[1].source.contains("public static function sync():Bool"), true);
	Expect.equal(modules[1].source.contains('"bim-core.sync"'), true);

	Expect.equal(modules[2].domain, "bim_core");
	Expect.equal(modules[2].className, "BimCore2");
	Expect.equal(modules[2].virtualPath, "demo/domains/BimCore2.hx");
	Expect.equal(modules[2].source.contains("public static function check():Bool"), true);
	Expect.equal(modules[2].source.contains('"bim_core.check"'), true);

	Expect.equal(modules[3].domain, "cad");
	Expect.equal(modules[3].className, "Cad");
	Expect.equal(modules[3].virtualPath, "demo/domains/Cad.hx");
	Expect.equal(modules[3].source.contains("public static function partInfo(id:String):String"), true);
	Expect.equal(modules[3].source.contains('"cad.part.info"'), true);
	Expect.equal(modules[3].source.contains("public static function box():Float"), true);
	Expect.equal(modules[3].source.contains('"cad.box"'), true);

	for (mod in modules) {
		Expect.equal(mod.source.contains("greet"), false);
		Expect.equal(mod.source.contains(".leading"), false);
		Expect.equal(mod.source.contains('"cad."'), false);
	}

	var rootModules = PluginSdkGenerator.generateDomainModules("",
		[syntheticMethod("cad.box", emptyInput, '{"type":"number"}')]);
	Expect.equal(rootModules.length, 1);
	Expect.equal(rootModules[0].virtualPath, "Cad.hx");
	Expect.equal(rootModules[0].source.contains("package "), false);
}
