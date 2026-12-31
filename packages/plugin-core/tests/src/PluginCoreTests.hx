import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.PluginSdkGenerator;
import haxeon.plugins.PluginUiSchema;
import std.fs.Files;
import std.rpc.ServiceDispatch;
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

@:test function sdkGeneratorEmitsTypedArraysNullablesAndRecords():Void {
	var methods = ServiceDispatch.of<CoreTypedService>(CoreTypedServiceImpl());
	var source = PluginSdkGenerator.generate({
		packageName: "demo",
		className: "TypedApi",
		apiVersion: 1,
		includeGenericCall: false
	}, methods);

	Expect.equal(source.contains("typedef LookupResult = {"), true);
	Expect.equal(source.contains("public static function listNames(prefix:String):Array<String>"), true);
	Expect.equal(source.contains("public static function lookup(id:String):Null<LookupResult>"), true);
	Expect.equal(source.contains("public static function submit(items:Array<SubmitItemsInputItem>):Int"), true);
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
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/widgets/text/TextField.hx"), true);
	Expect.equal(sources.any(s -> s.path == "haxeon/ui/PluginUi.hx"), true);

	var sample =
		'{"formatVersion":1,"root":{"type":"column","style":{"width":{"kind":"grow"},"childGap":8},"children":[{"key":"t","node":{"type":"text","value":"Hello"}},{"key":"b","node":{"type":"button","label":"Go","actionId":"s:1","enabled":true}},{"key":"q","node":{"type":"textfield","value":"bolt","placeholder":"Filter...","actionId":"s:2","enabled":true,"readOnly":false}},{"key":"k","node":{"type":"select","selectedKey":"cad","actionId":"s:3","enabled":true,"options":[{"key":"all","label":"All","enabled":true},{"key":"cad","label":"CAD","enabled":true}]}}]}}';
	switch PluginUiSchema.decode(sample) {
		case Ok(Column(children, style)):
			Expect.equal(children.length, 4);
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
		case Ok(_): Expect.fail("expected Column");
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
