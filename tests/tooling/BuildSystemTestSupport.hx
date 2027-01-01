import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionPlan;
import compiler.core.Paths;
import driver.TestPaths;
import platform.HostFiles;
import project.ManifestSchema.ManifestObject;
import project.PackageManifest;
import project.Sdk;
import project.sources.PathSourceAcquirer;
import project.sources.SourceAcquirer;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.fs.FileTree;
import std.fs.Files;
import std.time.Clock;

/** Shared helpers for the split build-system tooling suites (`BuildSystemMain`, `PackageRegistryMain`, `WorkspaceGeneratorMain`). */
class BuildSystemTestSupport {
	/** The SDK the builds lower against: the test driver's (`HAXEON_SDK`), else the checkout's. */
	public static function sdk():String {
		var current = Sdk.current();
		return current != null ? current : Sdk.ofCheckout(Files.workingDirectory().toString());
	}

	public static function action(id:String, dependencies:Array<ActionId>, description:String,
			@:escaping invoke:Void->Int):ExecutionAction
		return new ExecutionAction(new ActionId(id), dependencies, [], [], description,
			Compiler("test-compiler", [description], Files.workingDirectory().toString(), new Map(), invoke));

	public static function temporaryDirectory(name:String):String {
		var base = TestPaths.tempRoot();
		if (!HostFiles.exists(base))
			base = ".";
		// The epoch in milliseconds does not fit in an Int, so the timestamp stays a Float; a stale directory
		// left by an interrupted run is removed rather than making createDirectory fail.
		var path = Paths.join([
			base,
			'haxeon-build-$name-${ValueText.of(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		FileTree.removeAll(path).unwrap();
		HostFiles.createDirectory(path);
		return TestPaths.fullPath(path);
	}

	public static function writePackage(root:String, manifest:String, files:Array<String>):Void {
		ensureDirectory(root);
		ensureDirectory(Paths.join([root, "src"]));
		HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
			PackageManifest.toToml(ManifestObject.parseJson(manifest, root).fields));
		for (path in files) {
			var absolute = Paths.join([root, path]);
			ensureDirectory(Paths.directory(absolute));
			HostFiles.writeText(absolute, path + "\n");
		}
	}

	public static function ensureDirectory(path:String):Void
		Files.createDirectory(path).unwrap();

	public static function expectThrows(invoke:Void->Void, message:String):Void {
		var threw = false;
		try {
			invoke();
		} catch (_:Exception) {
			threw = true;
		}
		expect(threw, message);
	}

	public static function compilerAction(plan:ExecutionPlan):Null<ExecutionAction> {
		for (action in plan.actions)
			if (action.id.key().startsWith("compile-project:"))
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
			throw new Exception(message);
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
