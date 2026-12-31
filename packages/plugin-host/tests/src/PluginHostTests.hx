import haxeon.plugins.PluginBridge;
import haxeon.plugins.PluginHostRouter;
import haxeon.plugins.PluginHostRouter.PluginCapabilityPolicy;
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

	/** Mutates state (not @:readOnly). */
	function mutate(value:String):Result<Bool, String>;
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

	public function mutate(value:String):Result<Bool, String>
		return Ok(!value.isEmpty());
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

@:test function hostRouterEnforcesCapabilityPoliciesAndReadOnly():Void {
	var methods = ServiceDispatch.of<HostOnlyDemoService>(HostOnlyDemoServiceImpl());
	var reqMap = Map<String, String>();
	reqMap.set("add", "math.add");

	var readOnlyPolicy = PluginCapabilityPolicy([], reqMap, true);
	var grantedPolicy = PluginCapabilityPolicy(["math.add", "write"], reqMap, true);
	var wildcardPolicy = PluginCapabilityPolicy(["*"], reqMap, true);

	PluginHostRouter.acquire();
	defer PluginHostRouter.release();

	var restrictedToken = PluginHostRouter.registerToken((m, p) -> PluginHostRouter.dispatchServiceChecked(methods, m,
		p, readOnlyPolicy));
	var grantedToken = PluginHostRouter.registerToken((m, p) -> PluginHostRouter.dispatchServiceChecked(methods, m, p,
		grantedPolicy));
	var wildcardToken = PluginHostRouter.registerToken((m, p) -> PluginHostRouter.dispatchServiceChecked(methods, m, p,
		wildcardPolicy));
	defer {
		PluginHostRouter.unregisterToken(restrictedToken);
		PluginHostRouter.unregisterToken(grantedToken);
		PluginHostRouter.unregisterToken(wildcardToken);
	}

	// @:readOnly without explicit capability requirement succeeds even with empty capabilities.
	Expect.equal(PluginBridge.call(restrictedToken, "greet", '{"name":"ok"}'), 'ok:"hello ok"');
	// Explicit method capability denied when not granted.
	Expect.equal(PluginBridge.call(restrictedToken, "add", '{"a":1,"b":2}'),
		'error:Plugin lacks required capability "math.add" for host method "add"');
	// Mutating method denied under enforceReadOnly when "write" is absent.
	Expect.equal(PluginBridge.call(restrictedToken, "mutate", '{"value":"x"}'),
		'error:Plugin lacks required capability "write" for mutating host method "mutate"');

	// Granted capabilities succeed.
	Expect.equal(PluginBridge.call(grantedToken, "add", '{"a":4,"b":5}'), "ok:9");
	Expect.equal(PluginBridge.call(grantedToken, "mutate", '{"value":"x"}'), "ok:true");

	// Wildcard "*" grants all methods.
	Expect.equal(PluginBridge.call(wildcardToken, "add", '{"a":2,"b":3}'), "ok:5");
	Expect.equal(PluginBridge.call(wildcardToken, "mutate", '{"value":"y"}'), "ok:true");
}

@:test function capabilityPrefixesPreferSpecificRequirements():Void {
	var policy = PluginCapabilityPolicy(["cad.read"], ["cad.inspect.secret" => "admin"], false,
		["cad." => "cad.write", "cad.inspect." => "cad.read", "ad" => "math"]);
	Expect.equal(policy.requiredCapability("cad.create_box") ?? "", "cad.write");
	Expect.equal(policy.requiredCapability("cad.inspect.box") ?? "", "cad.read");
	Expect.equal(policy.requiredCapability("cad.inspect.secret") ?? "", "admin");
	Expect.equal(policy.requiredCapability("caddy") == null, true);
	var methods = ServiceDispatch.of<HostOnlyDemoService>(HostOnlyDemoServiceImpl());
	for (method in methods) {
		if (method.name == "add")
			Expect.equal(policy.check(method).match(Err(_)), true);
	}
}

@:test function domainCapabilitySuffixCoversAnyDottedDomainWithPrecedence():Void {
	var policy = PluginCapabilityPolicy(["arch.service", "cad.read"], ["cad.inspect.secret" => "admin"], true,
		["cad.inspect." => "cad.read"], ".service");
	Expect.equal(policy.requiredCapability("cad.inspect.secret") ?? "", "admin");
	Expect.equal(policy.requiredCapability("cad.inspect.box") ?? "", "cad.read");
	Expect.equal(policy.requiredCapability("arch.check_plan") ?? "", "arch.service");
	Expect.equal(policy.requiredCapability("simulation.step") ?? "", "simulation.service");
	Expect.equal(policy.requiredCapability("greet") == null, true);
	Expect.equal(policy.requiredCapability(".leading_dot") == null, true);
}
