import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionPlan;
import driver.TestPaths;
import haxe.Json;
import haxe.io.Path;
import portable.io.FileTree;
import project.PackageManifest;
import project.sources.PathSourceAcquirer;
import project.sources.SourceAcquirer;
import sys.FileSystem;
import sys.io.File;

/** Shared helpers for the split build-system tooling suites (`BuildSystemMain`, `PackageRegistryMain`, `WorkspaceGeneratorMain`). */
class BuildSystemTestSupport {
	/** The SDK the builds lower against: the test driver's (`HAXEON_SDK`), else the checkout's. */
	public static function sdk():String {
		var current = build.Sdk.current();
		return current != null ? current : build.Sdk.ofCheckout(Sys.getCwd());
	}

	public static function action(id:String, dependencies:Array<ActionId>, description:String,
			@:escaping invoke:Void->Int):ExecutionAction
		return new ExecutionAction(new ActionId(id), dependencies, [], [], description,
			Compiler("test-compiler", [description], Sys.getCwd(), new Map(), invoke));

	public static function temporaryDirectory(name:String):String {
		var base = TestPaths.tempRoot();
		if (!FileSystem.exists(base))
			base = ".";
		// The epoch in milliseconds does not fit in an Int, so the timestamp stays a Float; a stale directory
		// left by an interrupted run is removed rather than making createDirectory fail.
		var path = Path.join([base, 'haxeon-build-$name-${Std.string(Date.now().getTime())}-${Std.random(1000000)}']);
		FileTree.remove(path);
		FileSystem.createDirectory(path);
		return TestPaths.fullPath(path);
	}

	public static function writePackage(root:String, manifest:String, files:Array<String>):Void {
		ensureDirectory(root);
		ensureDirectory(Path.join([root, "src"]));
		File.saveContent(Path.join([root, "haxeon.toml"]), PackageManifest.toToml(Json.parse(manifest)));
		for (path in files) {
			var absolute = Path.join([root, path]);
			ensureDirectory(Path.directory(absolute));
			File.saveContent(absolute, path + "\n");
		}
	}

	public static function ensureDirectory(path:String):Void {
		if (path == null || path == "" || path == "." || FileSystem.exists(path))
			return;
		ensureDirectory(Path.directory(path));
		if (!FileSystem.exists(path))
			FileSystem.createDirectory(path);
	}

	public static function expectThrows(invoke:Void->Void, message:String):Void {
		var threw = false;
		try {
			invoke();
		} catch (_:haxe.Exception) {
			threw = true;
		}
		expect(threw, message);
	}

	public static function compilerAction(plan:ExecutionPlan):Null<ExecutionAction> {
		for (action in plan.actions)
			if (StringTools.startsWith(action.id.key(), "compile-project:"))
				return action;
		for (action in plan.actions)
			switch action.action {
				case Compiler(_, _, _, _, _):
					return action;
				default:
			}
		return null;
	}

	public static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw new haxe.Exception(message);
	}
}

class RecordingSourceAcquirer implements SourceAcquirer {
	public var calls:Int = 0;

	final delegate:PathSourceAcquirer;

	public function new() {
		delegate = new PathSourceAcquirer();
	}

	public function acquire(source:project.sources.PackageSource, ownerRoot:String,
			packageId:project.PackageId):project.sources.AcquiredSource {
		calls++;
		return delegate.acquire(source, ownerRoot, packageId);
	}
}
