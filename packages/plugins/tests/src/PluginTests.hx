import haxeon.plugins.LivePluginReloader;
import haxeon.plugins.PluginBridge;
import haxeon.plugins.PluginHostRouter;
import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.PluginSdkGenerator;
import haxeon.plugins.SourcePlugin;
import std.fs.Files;
import std.rpc.ServiceDispatch;
import std.test.Expect;

@:service
interface DemoHostService {
	/** Greets a caller by name. */
	@:readOnly
	function greet(name:String):Result<String, String>;

	/** Adds two integers. */
	@:readOnly
	function add(a:Int, b:Int):Result<Int, String>;
}

class DemoHostServiceImpl implements DemoHostService {
	public function new() {}

	public function greet(name:String):Result<String, String> {
		if (name.isEmpty())
			return Err("name must not be empty");
		return Ok('hello $name');
	}

	public function add(a:Int, b:Int):Result<Int, String>
		return Ok(a + b);
}

@:test function bridgeRoundTripWithUnicode():Void {
	PluginBridge.install((token, method, payload) -> '$token|$method|$payload');
	defer PluginBridge.close();
	var out = PluginBridge.call("tok-1", "demo.echo", "é😀");
	Expect.equal(out, "tok-1|demo.echo|é😀");
}

@:test function routerTokensEnvelopeAndTypedServiceDispatch():Void {
	var methods = ServiceDispatch.of<DemoHostService>(DemoHostServiceImpl());
	PluginHostRouter.acquire();
	defer PluginHostRouter.release();

	var token = PluginHostRouter.registerToken((method, payload) -> PluginHostRouter.dispatchService(methods, method,
		payload));
	defer PluginHostRouter.unregisterToken(token);

	var okRaw = PluginBridge.call(token, "greet", '{"name":"é😀"}');
	Expect.equal(okRaw, 'ok:"hello é😀"');

	var errRaw = PluginBridge.call(token, "greet", '{"name":""}');
	Expect.equal(errRaw, "error:name must not be empty");

	PluginHostRouter.unregisterToken(token);
	var retiredRaw = PluginBridge.call(token, "greet", '{"name":"x"}');
	Expect.equal(retiredRaw, "error:plugin host token is invalid or retired");
}

@:test function tomlManifestDiscoveryAndTopologicalOrdering():Void {
	var root = Files.workingDirectory().join("packages/plugins/tests/build/tmp-manifests");
	_ = Files.removeTree(root);
	_ = Files.createDirectory(root);
	var pluginADir = root.join("plugin-a");
	var pluginBDir = root.join("plugin-b");
	var pluginCDir = root.join("plugin-c");
	_ = Files.createDirectory(pluginADir);
	_ = Files.createDirectory(pluginBDir);
	_ = Files.createDirectory(pluginCDir);

	_ = Files.writeText(pluginADir.join("plugin.toml"), [
		'id = "ext.a"',
		'version = "1.0.0"',
		'apiVersion = 2',
		'displayName = "Ext A"',
		'source = "MainA.hx"',
		'dependsOn = ["ext.b"]',
		'capabilities = ["commands"]',
	].join("\n"));
	_ = Files.writeText(pluginADir.join("MainA.hx"), "function main():Void {}\n");

	_ = Files.writeText(pluginBDir.join("plugin.toml"), [
		'id = "ext.b"',
		'version = "1.0.0"',
		'apiVersion = 2',
		'source = "MainB.hx"',
	].join("\n"));
	_ = Files.writeText(pluginBDir.join("MainB.hx"), "function main():Void {}\n");

	// Also support [plugin] inside a standard haxeon.toml.
	_ = Files.writeText(pluginCDir.join("haxeon.toml"), [
		'[package]',
		'name = "ext.c"',
		'version = "0.5.0"',
		'[plugin]',
		'apiVersion = 2',
		'source = "MainC.hx"',
		'dependsOn = ["ext.a"]',
	].join("\n"));
	_ = Files.writeText(pluginCDir.join("MainC.hx"), "function main():Void {}\n");

	_ = Files.writeText(root.join("Standalone.hx"), "function main():Void {}\n");

	var discovered = switch PluginManifest.discoverDirectory(root.toString(), 2) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('discoverDirectory failed: $err');
			[];
	};
	Expect.equal(discovered.length, 4);

	var ordered = switch PluginOrder.resolveManifests(discovered, _ -> false) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('resolveManifests failed: ${err.describe()}');
			[];
	};
	Expect.equal(ordered[0].id, "user.standalone");
	Expect.equal(ordered[1].id, "ext.b");
	Expect.equal(ordered[2].id, "ext.a");
	Expect.equal(ordered[3].id, "ext.c");
	Expect.equal(ordered[3].version, "0.5.0");

	switch PluginOrder.checkApiVersion(ordered[1], 2) {
		case Ok(_):
		case Err(err): Expect.fail('expected compatible API version: $err');
	}
	switch PluginOrder.checkApiVersion(ordered[1], 1) {
		case Ok(_): Expect.fail("expected API version mismatch");
		case Err(_):
	}
}

@:test function generatedTypedSdkTokenBoundHotPatchAndStatefulReload():Void {
	var dir = Files.workingDirectory().join("packages/plugins/tests/build/tmp-plugin");
	_ = Files.createDirectory(dir);
	var sourcePath = dir.join("SamplePlugin.hx");
	var v1 = [
		'import demo.HostApi;',
		'class State {',
		'  public static var count:Int = 0;',
		'}',
		'function stateVersion():Int return 1;',
		'function saveState():String return "" + State.count;',
		'function restoreState(s:String):Void { var parsed = Int.parse(s); State.count = switch parsed { case Ok(v): v; case Err(_): 0; }; }',
		'function bump():Int { State.count += 1; return State.count; }',
		'function hostProbe():Int { return (HostApi.greet("é😀") == "hello é😀" && HostApi.add(20, 22) == 42) ? 1 : 0; }',
		'function main():Void {}',
	].join("\n");
	if (Files.writeText(sourcePath, v1) is Err(e))
		Expect.fail('writeText failed: ${e.describe()}');

	var methods = ServiceDispatch.of<DemoHostService>(DemoHostServiceImpl());
	var sdkSource = PluginSdkGenerator.generate({packageName: "demo", className: "HostApi", apiVersion: 1}, methods);

	// Strictly token-bound routing with NO fallback handler installed!
	PluginHostRouter.acquire();
	defer PluginHostRouter.release();
	var token = PluginHostRouter.registerToken((method, payload) -> PluginHostRouter.dispatchService(methods, method,
		payload));
	defer PluginHostRouter.unregisterToken(token);

	var manifest = PluginManifest.fromSourceFile(sourcePath.toString());
	var plugin = SourcePlugin.fromManifest(manifest, [{path: "demo/HostApi.hx", content: sdkSource}], null, null, true,
		true, token);
	defer plugin.dispose();
	var reloader = LivePluginReloader(plugin, {pollSeconds: 0.0, debounceSeconds: 0.0});
	defer reloader.dispose();

	Expect.equal(plugin.callInt("hostProbe"), 1);
	Expect.equal(plugin.callInt("bump"), 1);
	Expect.equal(plugin.callInt("bump"), 2);

	// Compatible function-body edit -> live-patches in place preserving State.count (2 -> 12) and bound token.
	var v2 = v1.replace("State.count += 1", "State.count += 10");
	_ = Files.writeText(sourcePath, v2);
	switch reloader.refresh() {
		case Ok(Patched(_)):
		case Ok(other): Expect.fail('expected Patched, got $other');
		case Err(err): Expect.fail('patch failed: $err');
	}
	Expect.equal(plugin.callInt("bump"), 12);
	Expect.equal(plugin.callInt("hostProbe"), 1);

	// Structural edit -> full reload automatically re-binds token AND restores State.count (12 -> 22).
	var v3 = v2.replace("public static var count:Int = 0;",
		"public static var count:Int = 0;\n  public static var extra:Int = 99;");
	_ = Files.writeText(sourcePath, v3);
	switch reloader.refresh() {
		case Ok(Reloaded(_, restored)):
			Expect.equal(restored, true);
		case Ok(other): Expect.fail('expected Reloaded, got $other');
		case Err(err): Expect.fail('reload failed: $err');
	}
	Expect.equal(plugin.callInt("bump"), 22);
	Expect.equal(plugin.callInt("hostProbe"), 1);
}
