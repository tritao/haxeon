import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * Verifies that restarting from a query store preserves demand-typed generic owner methods reached only through a retained
 * generic-function specialization, even when the generic function declaration itself is re-selected after a declaration edit
 * elsewhere (regression for `ProgramOwnerSpecializer.seedRestoredMemberNotes` skipping specializations whose generic origin
 * was in `selected`).
 */
class RestartSpecializationMemberDemandMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		var directory = HostFiles.fullPath(".") + "/out/restart-spec-member-demand-" + SystemRandom.next(0x3fffffff);
		var stores = directory + "/stores";
		HostFiles.createDirectory(directory);
		var column = directory + "/Column.hx",
			helper = directory + "/Helper.hx",
			place = directory + "/Place.hx",
			mainFile = directory + "/Main.hx";
		HostFiles.writeText(column, "@:generic class Column<V> {\n"
			+ "  final values:Array<Null<V>> = [];\n"
			+ "  public function new() {}\n"
			+ "  public function add():Int {\n"
			+ "    values.push(null);\n"
			+ "    return values.length - 1;\n"
			+ "  }\n"
			+ "  public function size():Int {\n"
			+ "    return values.length;\n"
			+ "  }\n"
			+ "}\n");
		HostFiles.writeText(place, "import Column;\n"
			+ "import Helper;\n"
			+ "class Place {\n"
			+ "  final globals = new Column<Int>();\n"
			+ "  public function new() {}\n"
			+ "  public function touch():Int {\n"
			+ "    return Helper.placeIn(globals) + globals.size();\n"
			+ "  }\n"
			+ "}\n");
		HostFiles.writeText(mainFile, "import Place;\n"
			+ "function main():Void {\n"
			+ "  var p = new Place();\n"
			+ "  println(p.touch());\n"
			+ "}\n");
		function build(edited:Bool, stored:Bool, checkReuse:Bool, outputName:String):Void {
			HostFiles.writeText(helper, "import Column;\n"
				+ "class Helper {\n"
				+ "  public static function placeIn<V>(column:Column<V>):Int {\n"
				+ "    return column.add();\n"
				+ "  }\n"
				+ (edited ? "  public static function extra():Int { return 3; }\n" : "")
				+ "}\n");
			var arguments = [
				"--target=hl",
				"--build-mode=release",
				"--entry=Main",
				"--root=" + directory,
				"--output=" + directory + "/" + outputName
			];
			if (stored)
				arguments.push("--build-cache=" + stores);
			if (checkReuse)
				arguments.push("--check-reuse");
			if (stored && edited)
				arguments.push("--shift-store-ids");
			var session = new CompilerSession(),
				request = CompilerArguments.parse(arguments.concat([mainFile, column, helper, place]));
			CompilerDriver.compile(request, _ -> {}, session);
			if (stored)
				session.saveQueryStore(request);
		}
		build(false, true, false, "cold.hl");
		build(true, true, true, "restarted-checked.hl");
		build(true, true, false, "restarted-unchecked.hl");
		build(true, false, false, "fresh.hl");
		var fresh = HostFiles.readBytes(directory + "/fresh.hl");
		expect(HostFiles.readBytes(directory + "/restarted-checked.hl").compare(fresh) == 0,
			"restarted checked build differed from fresh build");
		expect(HostFiles.readBytes(directory + "/restarted-unchecked.hl").compare(fresh) == 0,
			"restarted unchecked build differed from fresh build");
		println("PASS: restarted specialization member demand preserved");
	}
}
