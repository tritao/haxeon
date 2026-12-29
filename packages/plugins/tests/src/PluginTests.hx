import haxeon.plugins.LivePluginReloader;
import haxeon.plugins.PluginBridge;
import haxeon.plugins.PluginHostRouter;
import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.SourcePlugin;
import std.Exception;
import std.fs.Files;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;
import std.test.Expect;

@:service
interface DemoHostService {
	/** Greets a caller by name. */
	@:readOnly
	function greet(name:String):Result<String, String>;
}

class DemoHostServiceImpl implements DemoHostService {
	public function new() {}

	public function greet(name:String):Result<String, String> {
		if (name.isEmpty())
			return Err("name must not be empty");
		return Ok('hello $name');
	}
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

@:test function manifestDiscoveryAndTopologicalOrdering():Void {
	var root = Files.workingDirectory().join("packages/plugins/tests/build/tmp-manifests");
	_ = Files.removeTree(root);
	_ = Files.createDirectory(root);
	var pluginADir = root.join("plugin-a");
	var pluginBDir = root.join("plugin-b");
	_ = Files.createDirectory(pluginADir);
	_ = Files.createDirectory(pluginBDir);

	_ = Files.writeText(pluginADir.join("plugin.json"),
		'{"id":"ext.a","version":"1.0.0","apiVersion":2,"displayName":"Ext A","source":"MainA.hx","dependsOn":["ext.b"],"capabilities":["commands"]}');
	_ = Files.writeText(pluginADir.join("MainA.hx"), "function main():Void {}\n");
	_ = Files.writeText(pluginBDir.join("plugin.json"),
		'{"id":"ext.b","version":"1.0.0","apiVersion":2,"source":"MainB.hx"}');
	_ = Files.writeText(pluginBDir.join("MainB.hx"), "function main():Void {}\n");
	_ = Files.writeText(root.join("Standalone.hx"), "function main():Void {}\n");

	var discovered = switch PluginManifest.discoverDirectory(root.toString(), 2) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('discoverDirectory failed: $err');
			[];
	};
	Expect.equal(discovered.length, 3);

	var ordered = switch PluginOrder.resolveManifests(discovered, _ -> false) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('resolveManifests failed: ${err.describe()}');
			[];
	};
	Expect.equal(ordered[0].id, "user.standalone");
	Expect.equal(ordered[1].id, "ext.b");
	Expect.equal(ordered[2].id, "ext.a");

	switch PluginOrder.checkApiVersion(ordered[0], 2) {
		case Ok(_):
		case Err(err): Expect.fail('expected compatible API version: $err');
	}
	switch PluginOrder.checkApiVersion(ordered[0], 1) {
		case Ok(_): Expect.fail("expected API version mismatch");
		case Err(_):
	}
}

@:test function sourcePluginWithRpcReloaderAndStatefulReload():Void {
	var dir = Files.workingDirectory().join("packages/plugins/tests/build/tmp-plugin");
	_ = Files.createDirectory(dir);
	var sourcePath = dir.join("SamplePlugin.hx");
	var v1 = [
		'import haxeon.PluginRpc;',
		'class State {',
		'  public static var count:Int = 0;',
		'}',
		'function stateVersion():Int return 1;',
		'function saveState():String return "" + State.count;',
		'function restoreState(s:String):Void { var parsed = Int.parse(s); State.count = switch parsed { case Ok(v): v; case Err(_): 0; }; }',
		'function bump():Int { State.count += 1; return State.count; }',
		'function hostEcho():Int { return PluginRpc.call("t1", "echo", "hi-é😀") == "echo:hi-é😀" ? 1 : 0; }',
		'function main():Void {}',
	].join("\n");
	switch Files.writeText(sourcePath, v1) {
		case Ok(_):
		case Err(e): Expect.fail('writeText failed: ${e.describe()}');
	}

	PluginHostRouter.acquire();
	defer PluginHostRouter.release();
	PluginHostRouter.setFallback((_, method, payload) -> method == "echo" ? 'echo:$payload' : "");

	var manifest = PluginManifest.fromSourceFile(sourcePath.toString());
	var plugin = SourcePlugin.fromManifest(manifest);
	defer plugin.dispose();
	var reloader = LivePluginReloader(plugin, {pollSeconds: 0.0, debounceSeconds: 0.0});
	defer reloader.dispose();

	Expect.equal(plugin.callInt("hostEcho"), 1);
	Expect.equal(plugin.callInt("bump"), 1);
	Expect.equal(plugin.callInt("bump"), 2);

	// Compatible function-body edit -> synchronous reloader.refresh() live-patches in place (2 -> 12).
	var v2 = v1.replace("State.count += 1", "State.count += 10");
	_ = Files.writeText(sourcePath, v2);
	switch reloader.refresh() {
		case Ok(Patched(_)):
		case Ok(other): Expect.fail('expected Patched, got $other');
		case Err(err): Expect.fail('patch failed: $err');
	}
	Expect.equal(plugin.callInt("bump"), 12);

	// Structural edit (new static field) -> full reload restores State.count (12 -> 22).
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
}
