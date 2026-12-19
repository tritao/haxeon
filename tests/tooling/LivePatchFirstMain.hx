import cli.live.LiveHost;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerDriver.FullModuleWrite;
import compiler.driver.CompilerSession;
import sys.FileSystem;
import sys.io.File;

/**
 * A live edit that patches publishes the patch and its stamp before the full module is written, and the `.live.full`
 * marker tells a reloading host when the module and `.hli` belong to the published description: absent from the moment
 * a publication starts until every file a reload reads has been written, then equal to the stamp. A caller that takes the
 * full module's writes (`finishLater`, as the compile server does to answer first) gets the compile back with the patch
 * published and the module, build id and marker still unwritten.
 */
@:access(cli.live.LiveHost)
class LivePatchFirstMain {
	static function main():Void {
		var root = FileSystem.fullPath(".") + "/out/live-patch-first-test-" + Std.random(0x3fffffff);
		FileSystem.createDirectory(root);
		var main = root + "/Main.hx", output = root + "/live.hl";
		function write(value:Int):Void
			File.saveContent(main,
				"class Main {\n"
				+ "  @:keep public static function start(arguments:String):Void {}\n"
				+ "  @:keep public static function tick():Int return "
				+ value
				+ ";\n"
				+ "  @:keep public static function close():Int return 0;\n"
				+ "  @:keep public static function saveState():String return \"\";\n"
				+ "  @:keep public static function restoreState(state:String):Void {}\n"
				+ "  public static function main():Void {}\n"
				+ "}\n");
		var session = new CompilerSession();
		var snapshots:Array<{
			marker:Bool,
			stamp:Bool,
			patch:Bool,
			moduleStale:Bool
		}> = [];
		var deferred = new FullModuleWrite();
		function build(value:Int, later:Bool = false):Dynamic {
			write(value);
			var before = FileSystem.exists(output) ? FileSystem.stat(output).mtime.getTime() : -1.0;
			snapshots = [];
			CompilerDriver.compile(CompilerArguments.parse([
				"--target=hl",
				"--entry=Main",
				"--root=" + root,
				"--live",
				"--output=" + output,
				main
			]), _ -> {}, session, null, () -> snapshots.push({
				marker: FileSystem.exists(output + ".live.full"),
				stamp: FileSystem.exists(output + ".live.stamp"),
				patch: FileSystem.exists(output + ".hlp"),
				moduleStale: FileSystem.stat(output).mtime.getTime() == before
			}), null, later ? deferred : null);
			return haxe.Json.parse(File.getContent(output + ".live.json"));
		}
		var first = build(1);
		expect(File.getContent(output + ".live.full") == first.moduleIdentity + ":" + Std.string(first.revision),
			"a finished build must leave the marker at its key");
		expect(File.getContent(output + ".live.stamp") == File.getContent(output + ".live.full"),
			"the marker must equal the stamp once the build is whole");
		var second = build(2);
		expect(second.patchAvailable == true && second.requiresReload == false, "a body edit must patch");
		expect(snapshots.length == 1, "the publication callback must fire once");
		var seen = snapshots[0];
		expect(seen.stamp && seen.patch, "the stamp and patch must be visible when the callback fires");
		expect(!seen.marker, "the marker must be gone while the module on disk is the previous revision");
		expect(seen.moduleStale, "the full module must be written after the patch is published");
		expect(File.getContent(output + ".live.full") == second.moduleIdentity + ":" + Std.string(second.revision),
			"the marker must name the new revision once the module is written");
		expect(File.getContent(output + ".live.full") == File.getContent(output + ".live.stamp"),
			"marker and stamp must agree after the build");
		expect(File.getBytes(output + ".hli").length > 0
			&& File.getContent(output + ".build-id").length > 0, "side files must follow the module");
		var buildId = File.getContent(output + ".build-id"),
			moduleBytes = File.getBytes(output),
			hliBytes = File.getBytes(output + ".hli");
		var third = build(3, true);
		expect(third.patchAvailable == true && third.requiresReload == false, "a second body edit must patch");
		var finish = deferred.write;
		expect(finish != null, "a patch must hand its full module's writes to the taker");
		expect(File.getContent(output + ".live.stamp") == third.moduleIdentity + ":" + Std.string(third.revision),
			"the stamp must be published when the compile returns");
		expect(!FileSystem.exists(output + ".live.full"), "the marker must stay absent until the module is written");
		expect(File.getBytes(output).compare(moduleBytes) == 0 && File.getContent(output + ".build-id") == buildId
			&& File.getBytes(output + ".hli").compare(hliBytes) == 0,
			"the module, its identity and its build id must be unwritten when the compile returns");
		var thirdDescription = LiveHost.readDescription(output);
		expect(LiveHost.readFullModule(output, thirdDescription, true) == null,
			"LiveHost must not load a stale module while .live.stamp exists and .live.full is absent");
		if (finish != null)
			finish();
		expect(File.getBytes(output).compare(moduleBytes) != 0 && File.getContent(output + ".build-id") != buildId
			&& File.getBytes(output + ".hli").compare(hliBytes) != 0,
			"the deferred writes must write the module, its identity and its build id");
		expect(File.getContent(output + ".live.full") == File.getContent(output + ".live.stamp"),
			"the deferred writes must end with the marker at the stamp");
		expect(LiveHost.readFullModule(output, thirdDescription, false) != null,
			"LiveHost must load the full module once .live.full matches");
		// A legacy compiler writes neither .live.stamp nor .live.full: trustMissing only accepts when .hli matches.
		FileSystem.deleteFile(output + ".live.full");
		FileSystem.deleteFile(output + ".live.stamp");
		expect(LiveHost.readFullModule(output, thirdDescription, true) != null,
			"LiveHost must accept a legacy markerless module when .hli matches");
		File.saveBytes(output + ".hli", hliBytes);
		expect(LiveHost.readFullModule(output, thirdDescription, true) == null,
			"LiveHost must refuse a legacy markerless module whose .hli is stale");
		for (path in FileSystem.readDirectory(root))
			FileSystem.deleteFile(root + "/" + path);
		FileSystem.deleteDirectory(root);
		Sys.println("PASS: a live patch is published before the full module, which a caller may write after it answers");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
