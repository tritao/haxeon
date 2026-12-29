import haxeon.plugins.PluginBridge;
import haxeon.plugins.PluginHostRouter;
import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.PluginSdkGenerator;
import std.fs.Files;
import std.rpc.ServiceDispatch;
import std.test.Expect;

@:service
interface HostOnlyDemoService {
	/** Greets a caller by name. */
	@:readOnly
	function greet(name:String):Result<String, String>;

	/** Adds two integers. */
	@:readOnly
	function add(a:Int, b:Int):Result<Int, String>;
}

class HostOnlyDemoServiceImpl implements HostOnlyDemoService {
	public function new() {}

	public function greet(name:String):Result<String, String> {
		if (name.isEmpty())
			return Err("name must not be empty");
		return Ok('hello $name');
	}

	public function add(a:Int, b:Int):Result<Int, String>
		return Ok(a + b);
}

@:test function hostBridgeRoundTripWithUnicode():Void {
	PluginBridge.install((token, method, payload) -> '$token|$method|$payload');
	defer PluginBridge.close();
	var out = PluginBridge.call("tok-1", "demo.echo", "é😀");
	Expect.equal(out, "tok-1|demo.echo|é😀");
}

@:test function hostRouterTokensEnvelopeAndTypedServiceDispatch():Void {
	var methods = ServiceDispatch.of<HostOnlyDemoService>(HostOnlyDemoServiceImpl());
	PluginHostRouter.acquire();
	defer PluginHostRouter.release();

	var token = PluginHostRouter.registerToken((method, payload) -> PluginHostRouter.dispatchService(methods, method,
		payload));
	defer PluginHostRouter.unregisterToken(token);

	Expect.equal(PluginBridge.call(token, "greet", '{"name":"é😀"}'), 'ok:"hello é😀"');
	Expect.equal(PluginBridge.call(token, "greet", '{"name":""}'), "error:name must not be empty");

	PluginHostRouter.unregisterToken(token);
	Expect.equal(PluginBridge.call(token, "greet", '{"name":"x"}'), "error:plugin host token is invalid or retired");
}

@:test function hostManifestDiscoveryOrderAndSdkGeneration():Void {
	var root = Files.workingDirectory().join("packages/plugin-host/tests/build/tmp-manifests");
	_ = Files.removeTree(root);
	_ = Files.createDirectory(root);
	var pluginADir = root.join("plugin-a");
	var pluginBDir = root.join("plugin-b");
	_ = Files.createDirectory(pluginADir);
	_ = Files.createDirectory(pluginBDir);

	_ = Files.writeText(pluginADir.join("plugin.toml"), [
		'id = "ext.a"',
		'version = "1.0.0"',
		'apiVersion = 1',
		'source = "MainA.hx"',
		'dependsOn = ["ext.b"]',
	].join("\n"));
	_ = Files.writeText(pluginADir.join("MainA.hx"), "function main():Void {}\n");

	_ = Files.writeText(pluginBDir.join("plugin.toml"), [
		'id = "ext.b"',
		'version = "1.0.0"',
		'apiVersion = 1',
		'source = "MainB.hx"',
	].join("\n"));
	_ = Files.writeText(pluginBDir.join("MainB.hx"), "function main():Void {}\n");

	var discovered = switch PluginManifest.discoverDirectory(root.toString(), 1) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('discoverDirectory failed: $err');
			[];
	};
	Expect.equal(discovered.length, 2);

	var ordered = switch PluginOrder.resolveManifests(discovered, _ -> false) {
		case Ok(list): list;
		case Err(err):
			Expect.fail('resolveManifests failed: ${err.describe()}');
			[];
	};
	Expect.equal(ordered[0].id, "ext.b");
	Expect.equal(ordered[1].id, "ext.a");

	var methods = ServiceDispatch.of<HostOnlyDemoService>(HostOnlyDemoServiceImpl());
	var generated = PluginSdkGenerator.generate({packageName: "demo", className: "HostApi", apiVersion: 1}, methods);
	Expect.equal(generated.contains("public static function greet(name:String):String"), true);
	Expect.equal(generated.contains("public static function add(a:Int, b:Int):Int"), true);
}
