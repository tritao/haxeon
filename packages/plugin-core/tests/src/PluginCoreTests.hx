import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.PluginSdkGenerator;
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
