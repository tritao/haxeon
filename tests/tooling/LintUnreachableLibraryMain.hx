import cli.lint.LintCommand;
import cli.lint.TypedLint;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * Library-aware `unreachable` lint rule:
 * - Standalone library packages root every `public` API declaration (classes, methods, constructors, properties,
 *   abstracts, operators/conversions, static initializers, public interfaces, overrides, `__init__`, `@:keep`,
 *   `@:expose`, `@:test`) while still catching unused `private`/`internal` helpers and unconstructed private classes.
 * - Executable packages root from `entry`, catching both unused `public` and unused `private` functions.
 * - Workspaces with executables depending on library packages (whether listed in `[[projects]]` or `[dependencies]`)
 *   keep library public APIs rooted while still catching dead private helpers in libraries and dead code in apps.
 */
class LintUnreachableLibraryMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-unreachable-library-" + Std.random(0x7fffffff)]);
		testStandaloneLibrary(Path.join([base, "standalone-lib"]));
		testStandaloneExecutable(Path.join([base, "standalone-app"]));
		testWorkspaceAppAndLibrary(Path.join([base, "workspace"]), false);
		testWorkspaceAppAndLibrary(Path.join([base, "workspace-dep-only"]), true);
		testMemberLevelAllow(Path.join([base, "member-allow"]));
		testWorkspaceCrossManifestCallers(Path.join([base, "workspace-cross-manifest"]));
		testWorkspaceMultiEntryRoot(Path.join([base, "workspace-multi-entry"]));
		removeTree(base);
		Sys.println("PASS: library-aware unreachable lint catches dead private/app code without false positives on library public APIs");
	}

	static function testStandaloneLibrary(root:String):Void {
		write(root, "haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nrootPackage = "kit"\n\n[package]\nname = "kit"\n');
		write(root, "src/Api.hx", [
			'package kit;',
			'',
			'interface Runner {',
			'	public function run():Int;',
			'}',
			'',
			'class Base {',
			'	public function new() {}',
			'	public function label():String return "base";',
			'}',
			'',
			'class Api extends Base {',
			'	public static final TABLE = buildTable();',
			'	public var count(get, never):Int;',
			'',
			'	public function new() {',
			'		super();',
			'	}',
			'',
			'	static function __init__():Void {',
			'		bootHelper();',
			'	}',
			'',
			'	public function entryPoint():Int {',
			'		return usedPrivate() + InternalTools.usedInternal();',
			'	}',
			'',
			'	public static function makeRunner():Runner {',
			'		return new LiveImpl();',
			'	}',
			'',
			'	override function label():String {',
			'		return overrideHelper();',
			'	}',
			'',
			'	function get_count():Int return propHelper();',
			'	function propHelper():Int return 7;',
			'	function usedPrivate():Int return 1;',
			'	function overrideHelper():String return "api";',
			'	static function buildTable():Array<Int> return [1, 2];',
			'	static function bootHelper():Void {}',
			'	@:keep static function keptHelper():Int return keepChain();',
			'	static function keepChain():Int return 9;',
			'	@:test static function unitTest():Void { testHelper(); }',
			'	static function testHelper():Void {}',
			'	internal static function modHelper():Int return 10;',
			'	function deadPrivateMethod():Int return deadChain();',
			'	static function deadChain():Int return 99;',
			'	static function deadPrivateStatic():Int return 42;',
			'}',
			'',
			'private class LiveImpl implements Runner {',
			'	public function new() {}',
			'	public function run():Int return implHelper();',
			'	function implHelper():Int return 3;',
			'	function deadImplMethod():Int return 4;',
			'}',
			'',
			'private class DeadImpl implements Runner {',
			'	public function new() {}',
			'	public function run():Int return 5;',
			'}',
			'',
			'private class DeadHelperClass {',
			'	public function new() {}',
			'	public function unused():Int return 6;',
			'}',
			'',
			'abstract Meter(Int) {',
			'	public function new(v:Int) this = v;',
			'	@:from public static function ofInt(v:Int):Meter return new Meter(v);',
			'	@:op(A + B) static function add(a:Meter, b:Meter):Meter return new Meter(a.raw() + b.raw());',
			'	function raw():Int return this;',
			'	public function scaled():Int return scaleHelper(this);',
			'	static function scaleHelper(v:Int):Int return v * 2;',
			'	static function deadAbstractHelper():Int return 0;',
			'}',
			'',
			'function publicModFn():Int return Api.modHelper();',
			''
		].join("\n"));
		write(root, "src/InternalTools.hx", [
			'package kit;',
			'',
			'internal class InternalTools {',
			'	public static function usedInternal():Int return 12;',
			'	public static function deadInternal():Int return 13;',
			'}',
			''
		].join("\n"));

		var apiPath = Path.join([root, "src/Api.hx"]);
		var internalPath = Path.join([root, "src/InternalTools.hx"]);

		var report = TypedLint.find("unreachable", [apiPath, internalPath], "/");
		if (report.failed)
			throw 'standalone library unreachable lint failed unexpectedly: ${report.lines}';

		var expectedPresent = [
			'function kit.Api.deadPrivateMethod is never run from any public API',
			'function kit.Api.deadChain is never run from any public API',
			'function kit.Api.deadPrivateStatic is never run from any public API',
			'function kit._Api.LiveImpl.deadImplMethod is never run from any public API',
			'function kit._Api.DeadImpl.new is never run from any public API',
			'function kit._Api.DeadImpl.run is never run from any public API',
			'function kit._Api.DeadHelperClass.new is never run from any public API',
			'function kit._Api.DeadHelperClass.unused is never run from any public API',
			'function kit.Meter.deadAbstractHelper is never run from any public API',
			'function kit.InternalTools.deadInternal is never run from any public API'
		];
		assertExactFindings("standalone library", report.lines, expectedPresent);

		// Linting only InternalTools.hx still analyzes Api.hx so usedInternal is not falsely reported.
		var singleReport = TypedLint.find("unreachable", [internalPath], "/");
		if (singleReport.failed)
			throw 'single-file library unreachable lint failed: ${singleReport.lines}';
		assertExactFindings("standalone library single file", singleReport.lines, [
			'function kit.InternalTools.deadInternal is never run from any public API'
		]);
	}

	static function testStandaloneExecutable(root:String):Void {
		write(root, "haxeon.toml", 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n');
		write(root, "src/Main.hx", [
			'class Main {',
			'	public static function main():Void {',
			'		trace(usedPublic() + usedPrivate());',
			'	}',
			'	public static function usedPublic():Int return 1;',
			'	static function usedPrivate():Int return 2;',
			'	public static function deadPublic():Int return 3;',
			'	static function deadPrivate():Int return 4;',
			'}',
			''
		].join("\n"));

		var mainPath = Path.join([root, "src/Main.hx"]);
		var report = TypedLint.find("unreachable", [mainPath], "/");
		if (report.failed)
			throw 'standalone executable unreachable lint failed: ${report.lines}';
		assertExactFindings("standalone executable", report.lines, [
			'function Main.deadPublic is never run from the entry (Main)',
			'function Main.deadPrivate is never run from the entry (Main)'
		]);
	}

	static function testWorkspaceAppAndLibrary(root:String, libOnlyInDependencies:Bool):Void {
		var wsLines = [
			'version = 1',
			'',
			'[dependencies]',
			'mylib = { path = "lib" }',
			'myapp = { path = "app" }',
			'',
			'[[projects]]',
			'name = "myapp"',
			'path = "app/haxeon.toml"'
		];
		if (!libOnlyInDependencies) {
			wsLines.push('');
			wsLines.push('[[projects]]');
			wsLines.push('name = "mylib"');
			wsLines.push('path = "lib/haxeon.toml"');
		}
		wsLines.push('');
		write(root, "demo.workspace.toml", wsLines.join("\n"));
		write(root, "lib/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nrootPackage = "mylib"\n\n[package]\nname = "mylib"\n');
		write(root, "lib/src/Lib.hx", [
			'package mylib;',
			'',
			'class Lib {',
			'	public static function calledByApp():Int return sharedHelper();',
			'	public static function otherPublicApi():Int return privateForOtherPublic();',
			'	static function sharedHelper():Int return 1;',
			'	static function privateForOtherPublic():Int return 2;',
			'	static function deadLibPrivate():Int return 3;',
			'}',
			''
		].join("\n"));
		write(root, "app/haxeon.toml", [
			'version = 1',
			'entry = "Main"',
			'sourceRoots = ["src"]',
			'',
			'[dependencies]',
			'mylib = { workspace = true }',
			''
		].join("\n"));
		write(root, "app/src/Main.hx", [
			'class Main {',
			'	public static function main():Void {',
			'		trace(mylib.Lib.calledByApp());',
			'	}',
			'	public static function deadAppPublic():Int return 10;',
			'	static function deadAppPrivate():Int return 11;',
			'}',
			''
		].join("\n"));

		var wsPath = Path.join([root, "demo.workspace.toml"]);
		var appPath = Path.join([root, "app/src/Main.hx"]);
		var libPath = Path.join([root, "lib/src/Lib.hx"]);
		var expected = [
			'function Main.deadAppPublic is never run from the entry (Main)',
			'function Main.deadAppPrivate is never run from the entry (Main)',
			'function mylib.Lib.deadLibPrivate is never run from any public API'
		];

		var label = libOnlyInDependencies ? "workspace (lib in [dependencies] only)" : "workspace";
		var wsReport = TypedLint.findWorkspace("unreachable", wsPath, [], root, "stdlib");
		if (wsReport.failed)
			throw '$label TypedLint.findWorkspace failed: ${wsReport.lines}';
		assertExactFindings(label + " findWorkspace", wsReport.lines, expected);

		// Filtering to only the library directory still checks the library without app false positives.
		var libFiltered = TypedLint.findWorkspace("unreachable", wsPath, [Path.join([root, "lib/src"])], root,
			"stdlib");
		if (libFiltered.failed)
			throw '$label filtered lib failed: ${libFiltered.lines}';
		assertExactFindings(label + " filtered lib", libFiltered.lines, [
			'function mylib.Lib.deadLibPrivate is never run from any public API'
		]);

		// Direct file-based TypedLint.find with both app and lib files behaves identically.
		var fileReport = TypedLint.find("unreachable", [appPath, libPath], "/");
		if (fileReport.failed)
			throw '$label TypedLint.find failed: ${fileReport.lines}';
		assertExactFindings(label + " find", fileReport.lines, expected);

		// Verify LintCommand routes `--only unreachable --workspace` to workspaceTypedRules.
		var routed:Array<String> = [];
		var status = LintCommand.run(["--only", "unreachable", "--workspace", wsPath], null,
			(rule, _, _) -> {
				routed.push('file:$rule');
				return 0;
			}, (rule, _, _, _) -> {
			routed.push('workspace:$rule');
			return 0;
		});
		if (status != 0 || routed.join(",") != "workspace:unreachable")
			throw 'expected --only unreachable --workspace to route to workspaceTypedRules, got status=$status routed=$routed';
	}

	static function testMemberLevelAllow(root:String):Void {
		write(root, "haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nrootPackage = "scene"\n\n[package]\nname = "scene"\n');
		write(root, "src/PickResult.hx", [
			'package scene;',
			'',
			'class PickResult {',
			'	final id:Int;',
			'	@:allow(scene.Renderer) private function new(id:Int) {',
			'		this.id = initHelper(id);',
			'	}',
			'	@:allow(scene.Interaction) function nativeHandle():Int return id;',
			'	static function initHelper(id:Int):Int return id + 1;',
			'	function deadPrivate():Int return 0;',
			'}',
			'',
			'@:allow(scene)',
			'class ClassLevelAllowed {',
			'	public static function api():Int return usedHelper();',
			'	static function usedHelper():Int return 1;',
			'	static function unusedPrivateOnClassAllow():Int return 2;',
			'}',
			''
		].join("\n"));

		var path = Path.join([root, "src/PickResult.hx"]);
		var report = TypedLint.find("unreachable", [path], "/");
		if (report.failed)
			throw 'member-level @:allow unreachable lint failed: ${report.lines}';
		assertExactFindings("member-level @:allow", report.lines, [
			'function scene.PickResult.deadPrivate is never run from any public API',
			'function scene.ClassLevelAllowed.unusedPrivateOnClassAllow is never run from any public API'
		]);
	}

	static function testWorkspaceCrossManifestCallers(root:String):Void {
		write(root, "demo.workspace.toml", [
			'version = 1',
			'',
			'[dependencies]',
			'kit = { path = "kit" }',
			'example-mill = { path = "example-mill" }',
			'',
			'[[projects]]',
			'name = "kit-tests"',
			'path = "kit/tests/haxeon.toml"',
			''
		].join("\n"));
		write(root, "kit/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nrootPackage = "kit"\n\n[package]\nname = "kit"\n');
		write(root, "kit/src/Artifact.hx", [
			'package kit;',
			'',
			'class Artifact {',
			'	var secretProp(get, never):Int;',
			'	public function new() {}',
			'	function get_secretProp():Int return 7;',
			'	static function testOnlyHook():Int return ArtifactCodec.encodeHook();',
			'	static function trulyDeadPrivate():Int return 99;',
			'}',
			''
		].join("\n"));
		write(root, "kit/src/ArtifactCodec.hx", [
			'package kit;',
			'',
			'@:allow(kit)',
			'class ArtifactCodec {',
			'	static function encodeHook():Int return 42;',
			'	static function trulyDeadCodecPrivate():Int return 100;',
			'}',
			''
		].join("\n"));
		write(root, "kit/src/MillFrame.hx", [
			'package kit;',
			'',
			'class MillFrame {',
			'	public final width:Int;',
			'	function new(width:Int) {',
			'		this.width = width;',
			'	}',
			'	static function deadFrameHelper():Int return 5;',
			'}',
			''
		].join("\n"));
		write(root, "kit/tests/haxeon.toml", [
			'version = 1',
			'entry = "KitTests"',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "kit-tests"',
			'',
			'[dependencies]',
			'kit = { workspace = true }',
			''
		].join("\n"));
		write(root, "kit/tests/src/KitTests.hx", [
			'class KitTests {',
			'	public static function main():Void {',
			'		var artifact = new kit.Artifact();',
			'		var value = @:privateAccess artifact.secretProp + @:privateAccess kit.Artifact.testOnlyHook();',
			'		trace(value);',
			'	}',
			'}',
			''
		].join("\n"));
		write(root, "example-mill/haxeon.toml", [
			'version = 1',
			'entry = "MillMain"',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "example-mill"',
			'',
			'[dependencies]',
			'kit = { workspace = true }',
			''
		].join("\n"));
		write(root, "example-mill/src/BenchMillFrame.hx", [
			'class BenchMillFrame extends kit.MillFrame {',
			'	public function new() {',
			'		super(250);',
			'	}',
			'}',
			''
		].join("\n"));
		write(root, "example-mill/src/MillMain.hx", [
			'class MillMain {',
			'	public static function main():Void {',
			'		var frame = new BenchMillFrame();',
			'		trace(frame.width);',
			'	}',
			'}',
			''
		].join("\n"));

		var wsPath = Path.join([root, "demo.workspace.toml"]);
		var artifactPath = Path.join([root, "kit/src/Artifact.hx"]);
		var codecPath = Path.join([root, "kit/src/ArtifactCodec.hx"]);
		var framePath = Path.join([root, "kit/src/MillFrame.hx"]);

		// Linting ONLY Artifact.hx still discovers @:privateAccess callers from kit-tests.
		var artifactReport = TypedLint.findWorkspace("unreachable", wsPath, [artifactPath], root, "stdlib");
		if (artifactReport.failed)
			throw 'cross-manifest Artifact.hx lint failed: ${artifactReport.lines}';
		assertExactFindings("cross-manifest Artifact.hx", artifactReport.lines, [
			'function kit.Artifact.trulyDeadPrivate is never run from any public API'
		]);

		// Linting ONLY ArtifactCodec.hx still discovers transitive callers via kit-tests -> Artifact.testOnlyHook.
		var codecReport = TypedLint.findWorkspace("unreachable", wsPath, [codecPath], root, "stdlib");
		if (codecReport.failed)
			throw 'cross-manifest ArtifactCodec.hx lint failed: ${codecReport.lines}';
		assertExactFindings("cross-manifest ArtifactCodec.hx", codecReport.lines, [
			'function kit.ArtifactCodec.trulyDeadCodecPrivate is never run from any public API'
		]);

		// Linting ONLY MillFrame.hx still discovers the subclass super() call from example-mill.
		var frameReport = TypedLint.findWorkspace("unreachable", wsPath, [framePath], root, "stdlib");
		if (frameReport.failed)
			throw 'cross-manifest MillFrame.hx lint failed: ${frameReport.lines}';
		assertExactFindings("cross-manifest MillFrame.hx", frameReport.lines, [
			'function kit.MillFrame.deadFrameHelper is never run from any public API'
		]);
	}

	static function testWorkspaceMultiEntryRoot(root:String):Void {
		write(root, "demo.workspace.toml", [
			'version = 1',
			'',
			'[[projects]]',
			'name = "app-a"',
			'path = "app/haxeon.toml"',
			'',
			'[[projects]]',
			'name = "app-b"',
			'path = "app/haxeon.b.toml"',
			''
		].join("\n"));
		write(root, "app/haxeon.toml", 'version = 1\nentry = "MainA"\nsourceRoots = ["src"]\n');
		write(root, "app/haxeon.b.toml", 'version = 1\nentry = "MainB"\nsourceRoots = ["src"]\n');
		write(root, "app/src/Shared.hx", [
			'class Shared {',
			'	public static function usedByA():Int return helperA();',
			'	public static function usedByB():Int return helperB();',
			'	static function helperA():Int return 1;',
			'	static function helperB():Int return 2;',
			'	public static function usedByNeither():Int return 3;',
			'}',
			''
		].join("\n"));
		write(root, "app/src/MainA.hx", [
			'class MainA {',
			'	public static function main():Void {',
			'		trace(Shared.usedByA());',
			'	}',
			'}',
			''
		].join("\n"));
		write(root, "app/src/MainB.hx", [
			'class MainB {',
			'	public static function main():Void {',
			'		trace(Shared.usedByB());',
			'	}',
			'}',
			''
		].join("\n"));

		var wsPath = Path.join([root, "demo.workspace.toml"]);
		var srcDir = Path.join([root, "app/src"]);
		var sharedPath = Path.join([root, "app/src/Shared.hx"]);

		// Linting the whole shared src/ directory keeps MainA and MainB callers alive.
		var dirReport = TypedLint.findWorkspace("unreachable", wsPath, [srcDir], root, "stdlib");
		if (dirReport.failed)
			throw 'multi-entry dir lint failed: ${dirReport.lines}';
		assertExactFindings("multi-entry src/", dirReport.lines, [
			'function Shared.usedByNeither is never run from any entry (MainA, MainB)'
		]);

		// Linting ONLY Shared.hx lazily checks sibling manifest app-b sharing app/src/.
		var singleReport = TypedLint.findWorkspace("unreachable", wsPath, [sharedPath], root, "stdlib");
		if (singleReport.failed)
			throw 'multi-entry single file lint failed: ${singleReport.lines}';
		assertExactFindings("multi-entry Shared.hx", singleReport.lines, [
			'function Shared.usedByNeither is never run from any entry (MainA, MainB)'
		]);
	}

	static function assertExactFindings(label:String, lines:Array<String>, expectedSubstrings:Array<String>):Void {
		var actual = [for (line in lines) {
			var idx = line.indexOf(": function ");
			idx >= 0 ? line.substr(idx + 2) : line;
		}];
		actual.sort(Reflect.compare);
		var expected = expectedSubstrings.copy();
		expected.sort(Reflect.compare);
		if (actual.length != expected.length)
			throw '$label: expected ${expected.length} findings:\n  ${expected.join("\n  ")}\ngot ${actual.length}:\n  ${actual.join("\n  ")}';
		for (i in 0...expected.length)
			if (actual[i] != expected[i])
				throw '$label: finding mismatch at $i:\n  expected: ${expected[i]}\n  got:      ${actual[i]}';
	}

	static function write(root:String, rel:String, content:String):Void {
		var path = Path.join([root, rel]);
		ensureDir(Path.directory(path));
		File.saveContent(path, content);
	}

	static function ensureDir(path:String):Void {
		if (path == "" || FileSystem.exists(path))
			return;
		ensureDir(Path.directory(path));
		FileSystem.createDirectory(path);
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else
			FileSystem.deleteFile(path);
	}
}
