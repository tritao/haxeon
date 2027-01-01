import haxeon.plugins.LivePluginReloader;
import haxeon.plugins.ManagedSourcePlugin;
import haxeon.plugins.PluginBatchLoader;
import haxeon.plugins.PluginBridge;
import haxeon.plugins.PluginHostRouter;
import haxeon.plugins.PluginHostRouter.PluginCapabilityPolicy;
import haxeon.plugins.PluginManifest;
import haxeon.plugins.PluginOrder;
import haxeon.plugins.PluginSdkGenerator;
import haxeon.plugins.PluginUiGuestSdk;
import haxeon.plugins.PluginUiSchema;
import haxeon.plugins.PluginUiSchema.PluginUiAxis;
import haxeon.plugins.PluginUiSchema.PluginUiProgressMode;
import haxeon.plugins.PluginUiSchema.PluginUiScrollAxis;
import haxeon.plugins.PluginUiSchema.PluginUiStatusTone;
import haxeon.plugins.PluginUiSchema.PluginUiTabsSelectionMode;
import haxeon.plugins.SourcePlugin;
import std.fs.Files;
import std.process.Environment;
import std.rpc.ServiceDispatch;
import std.test.Expect;

struct DemoItem {
	public final id:String;
	public final score:Int;
}

@:service
interface DemoHostService {
	/** Greets a caller by name. */
	@:readOnly
	function greet(name:String):Result<String, String>;

	/** Adds two integers. */
	@:readOnly
	function add(a:Int, b:Int):Result<Int, String>;

	/** Returns a typed array of tags. */
	@:readOnly
	function listTags(prefix:String):Result<Array<String>, String>;

	/** Returns a nullable typed record. */
	@:readOnly
	function findItem(id:String):Result<Null<DemoItem>, String>;

	/** Accepts an array of typed records and returns their total score. */
	function sumItems(items:Array<DemoItem>):Result<Int, String>;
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

	public function listTags(prefix:String):Result<Array<String>, String>
		return Ok(['$prefix-a', '$prefix-b']);

	public function findItem(id:String):Result<Null<DemoItem>, String>
		return id == "missing" ? Ok(null) : Ok(DemoItem(id, 42));

	public function sumItems(items:Array<DemoItem>):Result<Int, String> {
		var total = 0;
		for (item in items)
			total += item.score;
		return Ok(total);
	}
}

@:wire(string)
enum DemoMode {
	Draft;
	@:name("in-review")
	InReview;
	Published;
}

enum DemoAction {
	Reset;
	Move(dx:Int, dy:Int);
	Annotate(note:Null<String>);
}

struct DemoOverlayPoint {
	public final x:Float;
	public final y:Float;
}

@:wire(tag = "kind")
enum DemoOverlayPrimitive {
	@:name("line")
	Line(x1:Float, y1:Float, x2:Float, y2:Float, color:Null<String>);
	@:name("polyline")
	Polyline(points:Array<DemoOverlayPoint>, closed:Bool);
	@:name("clear")
	Clear;
}

@:service
interface DemoEnumHostService {
	function echoOverlay(primitives:Array<DemoOverlayPrimitive>):Result<Array<DemoOverlayPrimitive>, String>;
	function pickOverlay(kind:String):Result<Null<DemoOverlayPrimitive>, String>;
	function echoAction(action:DemoAction):Result<DemoAction, String>;
	function maybeAction(action:Null<DemoAction>):Result<Null<DemoAction>, String>;
	function echoMode(mode:DemoMode):Result<DemoMode, String>;
	function echoModes(modes:Array<DemoMode>, fallback:Null<DemoMode>):Result<Array<DemoMode>, String>;
}

class DemoEnumHostServiceImpl implements DemoEnumHostService {
	public function new() {}

	public function echoOverlay(primitives:Array<DemoOverlayPrimitive>):Result<Array<DemoOverlayPrimitive>, String>
		return Ok(primitives);

	public function pickOverlay(kind:String):Result<Null<DemoOverlayPrimitive>, String> {
		return switch kind {
			case "line": Ok(DemoOverlayPrimitive.Line(1.0, 2.0, 3.0, 4.0, null));
			case "clear": Ok(DemoOverlayPrimitive.Clear);
			default: Ok(null);
		};
	}

	public function echoAction(action:DemoAction):Result<DemoAction, String>
		return Ok(action);

	public function maybeAction(action:Null<DemoAction>):Result<Null<DemoAction>, String>
		return Ok(action);

	public function echoMode(mode:DemoMode):Result<DemoMode, String>
		return Ok(mode);

	public function echoModes(modes:Array<DemoMode>, fallback:Null<DemoMode>):Result<Array<DemoMode>, String> {
		var out = modes.copy();
		if (fallback != null)
			out.push(fallback);
		return Ok(out);
	}
}

struct DemoCadPartInfo {
	public final id:String;
	public final volume:Float;
	public final material:Null<String>;
}

@:service
interface DemoDomainHostService {
	@:name("cad.part.info")
	@:readOnly
	function cadPartInfo(id:String):Result<DemoCadPartInfo, String>;

	@:name("cad.box")
	function cadBox(width:Float, height:Float):Result<Float, String>;

	@:name("aec.wall_create")
	function aecWallCreate(length:Float):Result<String, String>;

	@:readOnly
	function ping():Result<String, String>;
}

class DemoDomainHostServiceImpl implements DemoDomainHostService {
	public function new() {}

	public function cadPartInfo(id:String):Result<DemoCadPartInfo, String> {
		var material:Null<String> = id == "raw" ? null : "steel";
		return Ok(DemoCadPartInfo(id, 12.5, material));
	}

	public function cadBox(width:Float, height:Float):Result<Float, String>
		return Ok(width * height);

	public function aecWallCreate(length:Float):Result<String, String>
		return Ok('wall:$length');

	public function ping():Result<String, String>
		return Ok("pong");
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

	if (PluginOrder.checkApiVersion(ordered[1], 2) is Err(err))
		Expect.fail('expected compatible API version: $err');
	if (PluginOrder.checkApiVersion(ordered[1], 1) is Ok(_))
		Expect.fail("expected API version mismatch");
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

@:test function managedPluginTypedStructsArraysAndBatchLoaderTargets():Void {
	var root = Files.workingDirectory().join("packages/plugins/tests/build/tmp-managed");
	_ = Files.removeTree(root);
	_ = Files.createDirectory(root);

	var activeDir = root.join("typed-plugin");
	var skippedDir = root.join("other-target");
	_ = Files.createDirectory(activeDir);
	_ = Files.createDirectory(skippedDir);

	_ = Files.writeText(activeDir.join("plugin.toml"), [
		'id = "demo.typed"',
		'apiVersion = 1',
		'source = "TypedPlugin.hx"',
		'targets = ["editor"]',
	].join("\n"));
	_ = Files.writeText(activeDir.join("TypedPlugin.hx"), [
		'import demo.HostApi;',
		'import demo.HostApi.DemoItem;',
		'function runTypedProbe():Int {',
		'  final tags = HostApi.listTags("p");',
		'  if (tags.length != 2 || tags[0] != "p-a" || tags[1] != "p-b") return 1;',
		'  final found:Null<DemoItem> = HostApi.findItem("bolt");',
		'  if (found == null || found.id != "bolt" || found.score != 42) return 2;',
		'  final missing = HostApi.findItem("missing");',
		'  if (missing != null) return 3;',
		'  final total = HostApi.sumItems([found, {id: "x", score: 10}, {id: "y", score: 32}]);',
		'  return total == 84 ? 100 : 4;',
		'}',
		'function main():Void {}',
	].join("\n"));

	_ = Files.writeText(skippedDir.join("plugin.toml"), [
		'id = "demo.headless"',
		'apiVersion = 1',
		'source = "HeadlessOnly.hx"',
		'targets = ["headless"]',
	].join("\n"));
	_ = Files.writeText(skippedDir.join("HeadlessOnly.hx"), "function main():Void {}\n");

	var methods = ServiceDispatch.of<DemoHostService>(DemoHostServiceImpl());
	var sdkSource = PluginSdkGenerator.generate({packageName: "demo", className: "HostApi", apiVersion: 1}, methods);

	var loaded = switch PluginBatchLoader.loadPath(root.toString(), 1, _ -> false, manifest -> {
		Ok(ManagedSourcePlugin({
			manifest: manifest,
			virtualSources: [{path: "demo/HostApi.hx", content: sdkSource}],
			dispatch: (method, payload) -> PluginHostRouter.dispatchService(methods, method, payload)
		}));
	}, item -> item.dispose(), "editor") {
		case Ok(list): list;
		case Err(err): Expect.fail('PluginBatchLoader.loadPath failed: $err');
		[];
	};
	defer {
		for (item in loaded)
			item.dispose();
	}
	Expect.equal(loaded.length, 1);
	Expect.equal(loaded[0].manifest.id, "demo.typed");
	Expect.equal(loaded[0].plugin.callInt("runTypedProbe"), 100);
}

@:test function batchLoaderResolvesCrossDirectoryDependencies():Void {
	var dirA = Files.workingDirectory().join("packages/plugins/tests/build/tmp-multi-a");
	var dirB = Files.workingDirectory().join("packages/plugins/tests/build/tmp-multi-b");
	_ = Files.removeTree(dirA);
	_ = Files.removeTree(dirB);
	_ = Files.createDirectory(dirA);
	_ = Files.createDirectory(dirB);
	defer {
		_ = Files.removeTree(dirA);
		_ = Files.removeTree(dirB);
	}
	var childDir = dirA.join("child");
	var parentDir = dirB.join("parent");
	_ = Files.createDirectory(childDir);
	_ = Files.createDirectory(parentDir);

	_ = Files.writeText(childDir.join("plugin.toml"),
		'id = "demo.child"\napiVersion = 1\nsource = "Child.hx"\ndependsOn = ["demo.parent"]\ntargets = ["editor"]\n');
	_ = Files.writeText(childDir.join("Child.hx"), "function value():Int return 2;\nfunction main():Void {}\n");

	_ = Files.writeText(parentDir.join("plugin.toml"),
		'id = "demo.parent"\napiVersion = 1\nsource = "Parent.hx"\ntargets = ["editor"]\n');
	_ = Files.writeText(parentDir.join("Parent.hx"), "function value():Int return 1;\nfunction main():Void {}\n");

	var loaded = switch PluginBatchLoader.loadPaths([dirA.toString(), dirB.toString()], 1, _ -> false, manifest -> {
		Ok(ManagedSourcePlugin({
			manifest: manifest,
			dispatch: (_, _) -> "ok"
		}));
	}, item -> item.dispose(), "editor") {
		case Ok(list): list;
		case Err(err): Expect.fail('PluginBatchLoader.loadPaths failed: $err');
		[];
	};
	defer {
		for (item in loaded)
			item.dispose();
	}
	Expect.equal(loaded.length, 2);
	Expect.equal(loaded[0].manifest.id, "demo.parent");
	Expect.equal(loaded[1].manifest.id, "demo.child");
	Expect.equal(loaded[0].plugin.callInt("value") + loaded[1].plugin.callInt("value"), 3);
}

@:test function standardHaxeonUiMirrorActionDispatchAndHandlerValidation():Void {
	var dir = Files.workingDirectory().join("packages/plugins/tests/build/tmp-plugin-ui");
	_ = Files.removeTree(dir);
	_ = Files.createDirectory(dir);
	defer _ = Files.removeTree(dir);

	_ = Files.writeText(dir.join("plugin.toml"),
		'id = "demo.ui"\napiVersion = 1\nsource = "UiPlugin.hx"\n');
	_ = Files.writeText(dir.join("UiPlugin.hx"), [
		'import haxeon.ui.Insets;',
		'import haxeon.ui.LayoutAxis;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.PluginUi;',
		'import haxeon.ui.widgets.Keyed;',
		'import haxeon.ui.widgets.controls.Button;',
		'import haxeon.ui.widgets.controls.ProgressBar;',
		'import haxeon.ui.widgets.controls.Select;',
		'import haxeon.ui.widgets.controls.Select.SelectOption;',
		'import haxeon.ui.widgets.controls.Slider;',
		'import haxeon.ui.widgets.controls.StatusBadge;',
		'import haxeon.ui.widgets.controls.StatusBadge.StatusTone;',
		'import haxeon.ui.widgets.controls.Tabs;',
		'import haxeon.ui.widgets.controls.Tabs.TabItem;',
		'import haxeon.ui.widgets.controls.Tabs.TabsSelectionMode;',
		'import haxeon.ui.widgets.controls.Toggle;',
		'import haxeon.ui.widgets.layout.Column;',
		'import haxeon.ui.widgets.layout.Divider;',
		'import haxeon.ui.widgets.layout.Row;',
		'import haxeon.ui.widgets.layout.Spacer;',
		'import haxeon.ui.widgets.scroll.ScrollView;',
		'import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;',
		'import haxeon.ui.widgets.text.Text;',
		'import haxeon.ui.widgets.text.TextField;',
		'class UiState {',
		'  public static var clicks:Int = 0;',
		'  public static var enabled:Bool = false;',
		'  public static var level:Float = 0.25;',
		'  public static var query:String = "";',
		'  public static var category:String = "all";',
		'  public static var activeTab:String = "main";',
		'}',
		'function renderPanel():String {',
		'  return PluginUi.render(ScrollView(Column([',
		'    Keyed("hdr", Row([Keyed("t", Text("Clicks: " + UiState.clicks)), Keyed("badge", StatusBadge("Ready", StatusTone.Success)), Keyed("sp", Spacer(LayoutAxis.grow()))], LayoutStyle { childGap = 4.0 })),',
		'    Keyed("div", Divider()),',
		'    Keyed("btn", Button("Increment", onClick: () -> { UiState.clicks++; })),',
		'    Keyed("tog", Toggle("Enabled", UiState.enabled, onChange: next -> { UiState.enabled = next; })),',
		'    Keyed("sld", Slider("Level", UiState.level, 0.0, 1.0, 0.05, onChange: next -> { UiState.level = next; })),',
		'    Keyed("qry", TextField(UiState.query, onChange: next -> { UiState.query = next; }, placeholder: "Search...")),',
		'    Keyed("cat", Select([SelectOption("all", "All", "all"), SelectOption("cad", "CAD", "cad")], UiState.category, onChange: next -> { UiState.category = next; })),',
		'    Keyed("tabs", Tabs([TabItem("main", "Main", ProgressBar(UiState.level, 0.0, 1.0, "Progress")), TabItem("info", "Info", Text("Details"))], UiState.activeTab, onChange: next -> { UiState.activeTab = next; }, selectionMode: TabsSelectionMode.Controlled))',
		'  ], LayoutStyle { width = LayoutAxis.grow(), childGap = 6.0, padding = Insets(8.0, 8.0, 8.0, 8.0) }), axis: ScrollAxis.Vertical), "panel-main");',
		'}',
		'function clicks():Int return UiState.clicks;',
		'function isEnabled():Int return UiState.enabled ? 1 : 0;',
		'function levelPercent():Int return Math.round(UiState.level * 100.0);',
		'function currentQuery():String return UiState.query;',
		'function currentCategory():String return UiState.category;',
		'function currentTab():String return UiState.activeTab;',
		'function main():Void {}',
	].join("\n"));

	var manifest = switch PluginManifest.loadTomlFile(dir.join("plugin.toml").toString()) {
		case Ok(m): m;
		case Err(err):
			Expect.fail('loadTomlFile failed: $err');
			return;
	};
	var managed = ManagedSourcePlugin({
		manifest: manifest,
		dispatch: (_, _) -> "ok",
		includePluginUi: true
	});
	defer managed.dispose();

	// Load-time handler validation succeeds for existing exports and fails cleanly for missing ones.
	if (managed.validateHandlers(["renderPanel", "clicks"]) is Err(err))
		Expect.fail('validateHandlers unexpectedly failed: $err');
	switch managed.validateHandlers(["renderPanel", "missingCommand"]) {
		case Err(msg): Expect.equal(msg.contains("missingCommand"), true);
		case Ok(_): Expect.fail("expected validateHandlers to fail for missingCommand");
	}

	var renderedJson = managed.callOptionalString("renderPanel") ?? "";
	var rootNode = switch PluginUiSchema.decode(renderedJson) {
		case Ok(node): node;
		case Err(err):
			Expect.fail('PluginUiSchema.decode failed: $err');
			return;
	};
	switch rootNode {
		case ScrollView(Column(children, style), _, _, _, _, _):
			Expect.equal(children.length, 8);
			Expect.equal(style?.childGap ?? 0.0, 6.0);
			switch children[2].node {
				case Button(label, actionId, _, _, _):
					Expect.equal(label, "Increment");
					Expect.equal(managed.dispatchUiAction(actionId ?? "", "null"), true);
				default: Expect.fail("expected Button at index 2");
			}
			switch children[3].node {
				case Toggle(label, checked, actionId, _, _):
					Expect.equal(label, "Enabled");
					Expect.equal(checked, false);
					Expect.equal(managed.dispatchUiAction(actionId ?? "", "true"), true);
				default: Expect.fail("expected Toggle at index 3");
			}
			switch children[4].node {
				case Slider(name, _, _, _, _, actionId, _, _):
					Expect.equal(name, "Level");
					Expect.equal(managed.dispatchUiAction(actionId ?? "", "0.75"), true);
				default: Expect.fail("expected Slider at index 4");
			}
			switch children[5].node {
				case TextField(_, placeholder, _, actionId, _, _, _):
					Expect.equal(placeholder ?? "", "Search...");
					Expect.equal(managed.dispatchUiAction(actionId ?? "", '"bracket"'), true);
				default: Expect.fail("expected TextField at index 5");
			}
			switch children[6].node {
				case Select(options, selectedKey, actionId, _, _, _):
					Expect.equal(options.length, 2);
					Expect.equal(selectedKey, "all");
					Expect.equal(managed.dispatchUiAction(actionId ?? "", '"cad"'), true);
				default: Expect.fail("expected Select at index 6");
			}
			switch children[7].node {
				case Tabs(items, selectedKey, actionId, _, _):
					Expect.equal(items.length, 2);
					Expect.equal(selectedKey, "main");
					Expect.equal(managed.dispatchUiAction(actionId ?? "", '"info"'), true);
				default: Expect.fail("expected Tabs at index 7");
			}
		default:
			Expect.fail("expected root ScrollView(Column) node");
	}
	Expect.equal(managed.plugin.callInt("clicks"), 1);
	Expect.equal(managed.plugin.callInt("isEnabled"), 1);
	Expect.equal(managed.plugin.callInt("levelPercent"), 75);
	Expect.equal(managed.plugin.callString("currentQuery") ?? "", "bracket");
	Expect.equal(managed.plugin.callString("currentCategory") ?? "", "cad");
	Expect.equal(managed.plugin.callString("currentTab") ?? "", "info");
}

@:test function userDirectoryUsesTrimmedOverrideOrConfiguration():Void {
	var key = "HAXEON_TEST_PLUGIN_DIRECTORY";
	var prior = Environment.variable(key);
	defer {
		if (prior == null)
			Environment.removeVariable(key);
		else
			Environment.setVariable(key, prior);
	}
	Environment.setVariable(key, "  custom/plugins  ");
	Expect.equal(PluginBatchLoader.userPluginsDirectory("Demo", key) ?? "", "custom/plugins");
	Environment.setVariable(key, "  ");
	var config = Environment.configurationDirectory();
	Expect.equal(PluginBatchLoader.userPluginsDirectory("Demo", key),
		config?.join("Demo/extensions")?.toString());
	Expect.equal(PluginBatchLoader.userPluginsDirectory("Demo", subdir: "addons"),
		config?.join("Demo/addons")?.toString());
}

@:test function isolatedDirectorySkipsAbsentPathsAndReportsDiscoveryErrors():Void {
	var root = Files.workingDirectory().join("packages/plugins/tests/build/tmp-discovery");
	_ = Files.removeTree(root);
	defer _ = Files.removeTree(root);
	var path = root.toString();
	var missing = PluginBatchLoader.loadDirectoryFaultIsolated(path, 1, _ -> false, m -> Ok(m.id));
	Expect.equal(missing.loaded.length, 0);
	Expect.equal(missing.diagnostics.length, 0);
	Files.createDirectory(root).unwrap();
	Files.writeText(root.join("plugin.toml"), "id = [").unwrap();
	var invalid = PluginBatchLoader.loadDirectoryFaultIsolated(path, 1, _ -> false, m -> Ok(m.id));
	Expect.equal(invalid.loaded.length, 0);
	Expect.equal(invalid.diagnostics.length, 1);
	Expect.equal(invalid.diagnostics[0].startsWith('Plugin directory "$path": '), true);
}

@:test function isolatedDirectoryLoadsOnlyUsablePlugins():Void {
	var root = Files.workingDirectory().join("packages/plugins/tests/build/tmp-isolated");
	_ = Files.removeTree(root);
	Files.createDirectory(root).unwrap();
	defer _ = Files.removeTree(root);
	function plugin(id:String, options:String):Void {
		var dir = root.join(id);
		Files.createDirectory(dir).unwrap();
		Files.writeText(dir.join("plugin.toml"), 'id = "$id"\nsource = "Main.hx"\n$options\n').unwrap();
	}
	plugin("active", "apiVersion = 2");
	plugin("bad", "apiVersion = 2");
	plugin("broken", "");
	plugin("child", 'dependsOn = ["parent"]');
	plugin("dependent", 'dependsOn = ["broken"]');
	plugin("editor", 'targets = ["editor"]');
	plugin("missing", 'dependsOn = ["absent"]');
	plugin("parent", 'dependsOn = ["active"]\ntargets = ["headless"]');
	plugin("transitive", 'dependsOn = ["dependent"]');
	var attempted:Array<String> = [];
	var result = PluginBatchLoader.loadDirectoryFaultIsolated(root.toString(), 1, id -> id == "active", m -> {
		attempted.push(m.id);
		return m.id == "broken" ? Err("compile error in broken") : Ok(m.id);
	}, "headless");
	Expect.equal(attempted.join(","), "broken,parent,child");
	Expect.equal(result.loaded.join(","), "parent,child");
	Expect.equal(result.diagnostics.length, 5);
	Expect.equal(result.diagnostics[0].contains('"bad" targets API version 2'), true);
	Expect.equal(result.diagnostics[1].contains('"missing" depends on "absent"'), true);
	Expect.equal(result.diagnostics[2], "compile error in broken");
	Expect.equal(result.diagnostics[3], 'Skipped "dependent": dependency "broken" failed to load');
	Expect.equal(result.diagnostics[4], 'Skipped "transitive": dependency "dependent" failed to load');
}

@:test function generatedTypedSdkRoundTripsAllWireEnumStyles():Void {
	var dir = Files.workingDirectory().join("packages/plugins/tests/build/tmp-enum-plugin");
	_ = Files.removeTree(dir);
	_ = Files.createDirectory(dir);
	defer _ = Files.removeTree(dir);

	_ = Files.writeText(dir.join("plugin.toml"), 'id = "demo.enums"\napiVersion = 1\nsource = "EnumPlugin.hx"\n');
	_ = Files.writeText(dir.join("EnumPlugin.hx"), [
		'import demo.EnumHost;',
		'import demo.EnumHost.DemoAction;',
		'import demo.EnumHost.DemoMode;',
		'import demo.EnumHost.DemoOverlayPoint;',
		'import demo.EnumHost.DemoOverlayPrimitive;',
		'function verifyInternalTaggedEnums():Int {',
		'  final ptA:DemoOverlayPoint = {x: 1.0, y: 2.0};',
		'  final ptB:DemoOverlayPoint = {x: 3.0, y: 4.0};',
		'  final echoed:Array<DemoOverlayPrimitive> = EnumHost.echoOverlay([',
		'    DemoOverlayPrimitive.Line(1.5, 2.5, 3.5, 4.5, "#ff0000"),',
		'    DemoOverlayPrimitive.Line(0.0, 0.0, 10.0, 10.0, null),',
		'    DemoOverlayPrimitive.Polyline([ptA, ptB], true),',
		'    DemoOverlayPrimitive.Clear',
		'  ]);',
		'  if (echoed.length != 4) return 1;',
		'  switch echoed[0] {',
		'    case Line(x1, y1, x2, y2, color): if (x1 != 1.5 || y1 != 2.5 || x2 != 3.5 || y2 != 4.5 || color != "#ff0000") return 2;',
		'    default: return 3;',
		'  }',
		'  switch echoed[1] {',
		'    case Line(x1, _, x2, _, color): if (x1 != 0.0 || x2 != 10.0 || color != null) return 4;',
		'    default: return 5;',
		'  }',
		'  switch echoed[2] {',
		'    case Polyline(pts, closed): if (pts.length != 2 || pts[0].x != 1.0 || pts[1].y != 4.0 || !closed) return 6;',
		'    default: return 7;',
		'  }',
		'  switch echoed[3] {',
		'    case Clear:',
		'    default: return 8;',
		'  }',
		'  final picked:Null<DemoOverlayPrimitive> = EnumHost.pickOverlay("line");',
		'  if (picked == null) return 9;',
		'  switch picked {',
		'    case Line(x1, y1, x2, y2, color): if (x1 != 1.0 || y1 != 2.0 || x2 != 3.0 || y2 != 4.0 || color != null) return 10;',
		'    default: return 11;',
		'  }',
		'  final reEchoed = EnumHost.echoOverlay([picked]);',
		'  if (reEchoed.length != 1) return 14;',
		'  switch EnumHost.pickOverlay("clear") {',
		'    case Clear:',
		'    default: return 12;',
		'  }',
		'  if (EnumHost.pickOverlay("none") != null) return 13;',
		'  return 100;',
		'}',
		'function verifyExternalTaggedEnums():Int {',
		'  switch EnumHost.echoAction(DemoAction.Reset) {',
		'    case Reset:',
		'    default: return 1;',
		'  }',
		'  switch EnumHost.echoAction(DemoAction.Move(7, -3)) {',
		'    case Move(dx, dy): if (dx != 7 || dy != -3) return 2;',
		'    default: return 3;',
		'  }',
		'  switch EnumHost.echoAction(DemoAction.Annotate("note")) {',
		'    case Annotate(text): if (text != "note") return 4;',
		'    default: return 5;',
		'  }',
		'  switch EnumHost.echoAction(DemoAction.Annotate(null)) {',
		'    case Annotate(text): if (text != null) return 6;',
		'    default: return 7;',
		'  }',
		'  if (EnumHost.maybeAction(null) != null) return 8;',
		'  switch EnumHost.maybeAction(DemoAction.Move(9, 10)) {',
		'    case Move(dx, dy): if (dx != 9 || dy != 10) return 9;',
		'    default: return 10;',
		'  }',
		'  return 200;',
		'}',
		'function verifyStringEnums():Int {',
		'  final echoed:DemoMode = EnumHost.echoMode(DemoMode.InReview);',
		'  switch echoed {',
		'    case InReview:',
		'    default: return 1;',
		'  }',
		'  final batch:Array<DemoMode> = EnumHost.echoModes([DemoMode.Draft, echoed], DemoMode.Published);',
		'  if (batch.length != 3) return 2;',
		'  switch batch[0] { case Draft: default: return 3; }',
		'  switch batch[1] { case InReview: default: return 4; }',
		'  switch batch[2] { case Published: default: return 5; }',
		'  final noFallback = EnumHost.echoModes([DemoMode.Published], null);',
		'  if (noFallback.length != 1) return 6;',
		'  switch noFallback[0] { case Published: default: return 7; }',
		'  return 300;',
		'}',
		'function main():Void {}',
	].join("\n"));

	var methods = ServiceDispatch.of<DemoEnumHostService>(DemoEnumHostServiceImpl());
	var sdkSource = PluginSdkGenerator.generate({packageName: "demo", className: "EnumHost", apiVersion: 1}, methods);
	var manifest = switch PluginManifest.loadTomlFile(dir.join("plugin.toml").toString()) {
		case Ok(m): m;
		case Err(err):
			Expect.fail('loadTomlFile failed: $err');
			return;
	};
	var managed = ManagedSourcePlugin({
		manifest: manifest,
		virtualSources: [{path: "demo/EnumHost.hx", content: sdkSource}],
		dispatch: (method, payload) -> PluginHostRouter.dispatchService(methods, method, payload)
	});
	defer managed.dispose();

	Expect.equal(managed.plugin.callInt("verifyInternalTaggedEnums"), 100);
	Expect.equal(managed.plugin.callInt("verifyExternalTaggedEnums"), 200);
	Expect.equal(managed.plugin.callInt("verifyStringEnums"), 300);
}

@:test function allPluginUiGuestSdkWidgetsCompileRenderAndDecode():Void {
	var guestSources = PluginUiGuestSdk.virtualSources();
	Expect.equal(guestSources.length, PluginUiSchema.virtualSources().length);

	var dir = Files.workingDirectory().join("packages/plugins/tests/build/tmp-plugin-ui-all");
	_ = Files.removeTree(dir);
	_ = Files.createDirectory(dir);
	defer _ = Files.removeTree(dir);

	_ = Files.writeText(dir.join("plugin.toml"), 'id = "demo.ui.all"\napiVersion = 1\nsource = "AllWidgets.hx"\n');
	_ = Files.writeText(dir.join("AllWidgets.hx"), [
		'import haxeon.ui.Insets;',
		'import haxeon.ui.LayoutAxis;',
		'import haxeon.ui.LayoutStyle;',
		'import haxeon.ui.PluginUi;',
		'import haxeon.ui.widgets.Keyed;',
		'import haxeon.ui.widgets.controls.Button;',
		'import haxeon.ui.widgets.controls.ProgressBar;',
		'import haxeon.ui.widgets.controls.ProgressBar.ProgressMode;',
		'import haxeon.ui.widgets.controls.Select;',
		'import haxeon.ui.widgets.controls.Select.SelectOption;',
		'import haxeon.ui.widgets.controls.Slider;',
		'import haxeon.ui.widgets.controls.StatusBadge;',
		'import haxeon.ui.widgets.controls.StatusBadge.StatusTone;',
		'import haxeon.ui.widgets.controls.Tabs;',
		'import haxeon.ui.widgets.controls.Tabs.TabItem;',
		'import haxeon.ui.widgets.controls.Tabs.TabsSelectionMode;',
		'import haxeon.ui.widgets.controls.Toggle;',
		'import haxeon.ui.widgets.layout.Column;',
		'import haxeon.ui.widgets.layout.Divider;',
		'import haxeon.ui.widgets.layout.Row;',
		'import haxeon.ui.widgets.layout.Spacer;',
		'import haxeon.ui.widgets.scroll.ScrollView;',
		'import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;',
		'import haxeon.ui.widgets.text.Text;',
		'import haxeon.ui.widgets.text.TextField;',
		'function renderAll():String {',
		'  final style = LayoutStyle { width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 8.0, padding = Insets(4.0, 6.0, 4.0, 6.0) };',
		'  final tree = ScrollView(',
		'    Column([',
		'      Keyed("text", Text("All Widgets", style)),',
		'      Keyed("row", Row([',
		'        Keyed("b_neutral", StatusBadge("Idle", StatusTone.Neutral)),',
		'        Keyed("b_info", StatusBadge("Info", StatusTone.Info)),',
		'        Keyed("b_ok", StatusBadge("Ok", StatusTone.Success)),',
		'        Keyed("b_warn", StatusBadge("Warn", StatusTone.Warning)),',
		'        Keyed("b_danger", StatusBadge("Err", StatusTone.Danger)),',
		'        Keyed("vdiv", Divider(true, 2.0)),',
		'        Keyed("sp", Spacer(LayoutAxis.fixed(12.0), LayoutAxis.percent(0.5)))',
		'      ], LayoutStyle { childGap = 4.0 })),',
		'      Keyed("hdiv", Divider(false, 1.0)),',
		'      Keyed("btn_cb", Button("Run", onClick: () -> {})),',
		'      Keyed("btn_cmd", Button("HostCmd", enabled: false, command: "host.ping")),',
		'      Keyed("tog", Toggle("Active", true, onChange: _ -> {})),',
		'      Keyed("sld", Slider("Gain", 0.5, 0.0, 2.0, 0.25, onChange: _ -> {})),',
		'      Keyed("tf", TextField("abc", onChange: _ -> {}, label: "Name", placeholder: "Enter", readOnly: true)),',
		'      Keyed("sel", Select([SelectOption("a", "Alpha", "a"), SelectOption("b", "Beta", "b", false)], "a", onChange: _ -> {}, accessibilityLabel: "Choice")),',
		'      Keyed("tabs", Tabs([',
		'        TabItem("det", "Determinate", ProgressBar(0.4, 0.0, 1.0, "Work", mode: ProgressMode.Determinate), true, 3),',
		'        TabItem("ind", "Indeterminate", ProgressBar(0.0, 0.0, 1.0, "Busy", mode: ProgressMode.Indeterminate), false, 0)',
		'      ], "det", onChange: _ -> {}, selectionMode: TabsSelectionMode.Local))',
		'    ], style),',
		'    axis: ScrollAxis.Both,',
		'    showScrollbar: true,',
		'    label: "MainScroll",',
		'    fillViewport: true',
		'  );',
		'  return PluginUi.render(tree, "all");',
		'}',
		'function main():Void {}',
	].join("\n"));

	var manifest = switch PluginManifest.loadTomlFile(dir.join("plugin.toml").toString()) {
		case Ok(m): m;
		case Err(err):
			Expect.fail('loadTomlFile failed: $err');
			return;
	};
	var managed = ManagedSourcePlugin({
		manifest: manifest,
		dispatch: (_, _) -> "ok",
		includePluginUi: true
	});
	defer managed.dispose();

	var rendered = managed.callOptionalString("renderAll") ?? "";
	var decoded = switch PluginUiSchema.decode(rendered) {
		case Ok(node): node;
		case Err(err):
			Expect.fail('PluginUiSchema.decode failed: $err');
			return;
	};
	switch decoded {
		case ScrollView(Column(children, style), axis, showScrollbar, label, fillViewport, _):
			Expect.equal(axis == PluginUiScrollAxis.Both, true);
			Expect.equal(showScrollbar, true);
			Expect.equal(label ?? "", "MainScroll");
			Expect.equal(fillViewport, true);
			Expect.equal(style?.childGap ?? 0.0, 8.0);
			Expect.equal(style?.padding?.top ?? 0.0, 6.0);
			Expect.equal(children.length, 10);
			switch children[0].node {
				case Text(val, _): Expect.equal(val, "All Widgets");
				default: Expect.fail("expected Text");
			}
			switch children[1].node {
				case Row(rowChildren, _):
					Expect.equal(rowChildren.length, 7);
					switch rowChildren[0].node {
						case StatusBadge(l, t): Expect.equal(l, "Idle");
							Expect.equal(t == PluginUiStatusTone.Neutral, true);
						default: Expect.fail("expected Neutral StatusBadge");
					}
					switch rowChildren[1].node {
						case StatusBadge(_, t): Expect.equal(t == PluginUiStatusTone.Info, true);
						default: Expect.fail("expected Info StatusBadge");
					}
					switch rowChildren[2].node {
						case StatusBadge(_, t): Expect.equal(t == PluginUiStatusTone.Success, true);
						default: Expect.fail("expected Success StatusBadge");
					}
					switch rowChildren[3].node {
						case StatusBadge(_, t): Expect.equal(t == PluginUiStatusTone.Warning, true);
						default: Expect.fail("expected Warning StatusBadge");
					}
					switch rowChildren[4].node {
						case StatusBadge(_, t): Expect.equal(t == PluginUiStatusTone.Danger, true);
						default: Expect.fail("expected Danger StatusBadge");
					}
					switch rowChildren[5].node {
						case Divider(vert, thick): Expect.equal(vert, true);
							Expect.equal(thick, 2.0);
						default: Expect.fail("expected vertical Divider");
					}
					switch rowChildren[6].node {
						case Spacer(w, h):
							switch w {
								case Fixed(v): Expect.equal(v, 12.0);
								default: Expect.fail("expected Fixed Spacer width");
							}
							switch h {
								case Percent(v): Expect.equal(v, 0.5);
								default: Expect.fail("expected Percent Spacer height");
							}
						default: Expect.fail("expected Spacer");
					}
				default: Expect.fail("expected Row");
			}
			switch children[2].node {
				case Divider(vert, thick): Expect.equal(vert, false);
					Expect.equal(thick, 1.0);
				default: Expect.fail("expected horizontal Divider");
			}
			switch children[3].node {
				case Button(lbl, actionId, cmd, enabled, _):
					Expect.equal(lbl, "Run");
					Expect.equal(actionId != null, true);
					Expect.equal(cmd == null, true);
					Expect.equal(enabled, true);
				default: Expect.fail("expected callback Button");
			}
			switch children[4].node {
				case Button(lbl, actionId, cmd, enabled, _):
					Expect.equal(lbl, "HostCmd");
					Expect.equal(actionId == null, true);
					Expect.equal(cmd ?? "", "host.ping");
					Expect.equal(enabled, false);
				default: Expect.fail("expected command Button");
			}
			switch children[5].node {
				case Toggle(lbl, checked, actionId, enabled, _):
					Expect.equal(lbl, "Active");
					Expect.equal(checked, true);
					Expect.equal(actionId != null, true);
					Expect.equal(enabled, true);
				default: Expect.fail("expected Toggle");
			}
			switch children[6].node {
				case Slider(name, val, min, max, step, actionId, enabled, _):
					Expect.equal(name, "Gain");
					Expect.equal(val, 0.5);
					Expect.equal(min, 0.0);
					Expect.equal(max, 2.0);
					Expect.equal(step, 0.25);
					Expect.equal(actionId != null, true);
					Expect.equal(enabled, true);
				default: Expect.fail("expected Slider");
			}
			switch children[7].node {
				case TextField(val, ph, lbl, actionId, enabled, readOnly, _):
					Expect.equal(val, "abc");
					Expect.equal(ph ?? "", "Enter");
					Expect.equal(lbl ?? "", "Name");
					Expect.equal(actionId != null, true);
					Expect.equal(enabled, true);
					Expect.equal(readOnly, true);
				default: Expect.fail("expected TextField");
			}
			switch children[8].node {
				case Select(opts, selKey, actionId, enabled, a11y, _):
					Expect.equal(opts.length, 2);
					Expect.equal(opts[1].enabled, false);
					Expect.equal(selKey, "a");
					Expect.equal(actionId != null, true);
					Expect.equal(enabled, true);
					Expect.equal(a11y ?? "", "Choice");
				default: Expect.fail("expected Select");
			}
			switch children[9].node {
				case Tabs(items, selKey, actionId, mode, _):
					Expect.equal(items.length, 2);
					Expect.equal(selKey, "det");
					Expect.equal(actionId != null, true);
					Expect.equal(mode == PluginUiTabsSelectionMode.Local, true);
					Expect.equal(items[0].badgeCount, 3);
					Expect.equal(items[1].enabled, false);
					switch items[0].content {
						case ProgressBar(v, _, _, lbl, pm, _):
							Expect.equal(v, 0.4);
							Expect.equal(lbl ?? "", "Work");
							Expect.equal(pm == PluginUiProgressMode.Determinate, true);
						default: Expect.fail("expected Determinate ProgressBar");
					}
					switch items[1].content {
						case ProgressBar(_, _, _, lbl, pm, _):
							Expect.equal(lbl ?? "", "Busy");
							Expect.equal(pm == PluginUiProgressMode.Indeterminate, true);
						default: Expect.fail("expected Indeterminate ProgressBar");
					}
				default: Expect.fail("expected Tabs");
			}
		default:
			Expect.fail("expected ScrollView(Column)");
	}
}

@:test function generatedDomainSdkModulesRoundTripWithCapabilityGating():Void {
	var dir = Files.workingDirectory().join("packages/plugins/tests/build/tmp-domain-sdk");
	_ = Files.removeTree(dir);
	_ = Files.createDirectory(dir);
	defer _ = Files.removeTree(dir);

	var pluginSource = [
		'import demo.domains.Aec;',
		'import demo.domains.Cad;',
		'import demo.domains.Cad.DemoCadPartInfo;',
		'function verifyGranted():Int {',
		'  final info:DemoCadPartInfo = Cad.partInfo("bracket");',
		'  if (info.id != "bracket" || info.volume != 12.5 || info.material != "steel") return 1;',
		'  final rawInfo:DemoCadPartInfo = Cad.partInfo("raw");',
		'  if (rawInfo.id != "raw" || rawInfo.volume != 12.5 || rawInfo.material != null) return 2;',
		'  if (Cad.box(3.0, 4.0) != 12.0) return 3;',
		'  return 100;',
		'}',
		'function callCadDenied():String {',
		'  try {',
		'    final info = Cad.partInfo("bracket");',
		'    return "unexpected:" + info.id;',
		'  } catch (err:String) {',
		'    return "denied:" + err;',
		'  } catch (err:std.Exception) {',
		'    return "denied:" + err.message;',
		'  }',
		'}',
		'function callAecDenied():String {',
		'  try {',
		'    return "unexpected:" + Aec.wallCreate(5.0);',
		'  } catch (err:String) {',
		'    return "denied:" + err;',
		'  } catch (err:std.Exception) {',
		'    return "denied:" + err.message;',
		'  }',
		'}',
		'function main():Void {}',
	].join("\n");

	var deniedDir = dir.join("denied");
	var grantedDir = dir.join("granted");
	_ = Files.createDirectory(deniedDir);
	_ = Files.createDirectory(grantedDir);
	_ = Files.writeText(deniedDir.join("plugin.toml"),
		'id = "demo.cad.denied"\napiVersion = 1\nsource = "DomainPlugin.hx"\n');
	_ = Files.writeText(deniedDir.join("DomainPlugin.hx"), pluginSource);
	_ = Files.writeText(grantedDir.join("plugin.toml"),
		'id = "demo.cad.granted"\napiVersion = 1\nsource = "DomainPlugin.hx"\ncapabilities = ["cad.service"]\n');
	_ = Files.writeText(grantedDir.join("DomainPlugin.hx"), pluginSource);

	var methods = ServiceDispatch.of<DemoDomainHostService>(DemoDomainHostServiceImpl());
	var domainModules = PluginSdkGenerator.generateDomainModules("demo.domains", methods, 1);
	Expect.equal(domainModules.length, 2);
	Expect.equal(domainModules[0].domain, "aec");
	Expect.equal(domainModules[0].virtualPath, "demo/domains/Aec.hx");
	Expect.equal(domainModules[1].domain, "cad");
	Expect.equal(domainModules[1].virtualPath, "demo/domains/Cad.hx");
	var virtualSources = [for (m in domainModules) {path: m.virtualPath, content: m.source}];

	var deniedManifest = switch PluginManifest.loadTomlFile(deniedDir.join("plugin.toml").toString()) {
		case Ok(m): m;
		case Err(err):
			Expect.fail('loadTomlFile(denied) failed: $err');
			return;
	};
	var deniedPolicy = PluginCapabilityPolicy(deniedManifest.capabilities, Map(), false, null, ".service");
	var deniedPlugin = ManagedSourcePlugin({
		manifest: deniedManifest,
		virtualSources: virtualSources,
		dispatch: (method, payload) -> PluginHostRouter.dispatchServiceChecked(methods, method, payload, deniedPolicy)
	});
	defer deniedPlugin.dispose();

	var deniedMsg = deniedPlugin.plugin.callString("callCadDenied") ?? "";
	Expect.equal(deniedMsg.contains('Plugin lacks required capability "cad.service" for host method "cad.part.info"'),
		true);

	var grantedManifest = switch PluginManifest.loadTomlFile(grantedDir.join("plugin.toml").toString()) {
		case Ok(m): m;
		case Err(err):
			Expect.fail('loadTomlFile(granted) failed: $err');
			return;
	};
	var grantedPolicy = PluginCapabilityPolicy(grantedManifest.capabilities, Map(), false, null, ".service");
	var grantedPlugin = ManagedSourcePlugin({
		manifest: grantedManifest,
		virtualSources: virtualSources,
		dispatch: (method, payload) -> PluginHostRouter.dispatchServiceChecked(methods, method, payload, grantedPolicy)
	});
	defer grantedPlugin.dispose();

	Expect.equal(grantedPlugin.plugin.callInt("verifyGranted"), 100);
	var aecDeniedMsg = grantedPlugin.plugin.callString("callAecDenied") ?? "";
	Expect.equal(aecDeniedMsg.contains('Plugin lacks required capability "aec.service" for host method "aec.wall_create"'),
		true);
}
