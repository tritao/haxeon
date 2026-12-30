import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;
import std.process.Environment;
import std.time.Clock;

/**
 * A compilation unit saved by one program holds generic classes specialized for types of modules another program never loads.
 * A dependent library's unit compiled from it must leave those out, however the type names the missing declaration: through an
 * abstract, a structure, a structure that contains itself, or a function.
 */
class UnitUnreachedEnumMain {
	static final CATALOG = "package kit;\n\nimport std.collections.ReadonlyArray;\n\n"
		+ "enum Kind {\n\tSeal;\n\tScraper;\n}\n\n"
		+ "abstract Grade(Int) from Int to Int {}\n\n"
		+ "typedef Row = {\n\tvar id:String;\n\tvar kind:Kind;\n}\n\n"
		+ "typedef Tree = {\n\tvar children:Array<Tree>;\n\tvar kind:Kind;\n}\n\n"
		+ "class Catalog {\n"
		+ "\tstatic final rows = new Once<ReadonlyArray<Row>>();\n"
		+ "\tstatic final row = new Once<Row>();\n"
		+ "\tstatic final tree = new Once<Tree>();\n"
		+ "\tstatic final pick = new Once<() -> Kind>();\n"
		+ "\tstatic final grade = new Once<Array<Grade>>();\n\n"
		+ "\tpublic static function text():String {\n"
		+ "\t\tvar first = rows.get(() -> [{id: \"a\", kind: Scraper}])[0];\n"
		+ "\t\tvar second = row.get(() -> {id: \"b\", kind: Seal});\n"
		+ "\t\tvar third = tree.get(() -> {children: [], kind: Seal});\n"
		+ "\t\tvar fourth = pick.get(() -> () -> Scraper)();\n"
		+ "\t\tvar fifth = grade.get(() -> [3])[0];\n"
		+ "\t\treturn '${first.kind}${second.kind}${third.kind}$fourth$fifth';\n"
		+ "\t}\n}\n";

	static final ONCE = "package kit;\n\nclass Once<T> {\n"
		+ "\tvar slot:Null<{value:T}> = null;\n\n"
		+ "\tpublic function new() {}\n\n"
		+ "\tpublic function get(make:() -> T):T {\n"
		+ "\t\tvar existing = slot;\n"
		+ "\t\tif (existing != null)\n\t\t\treturn existing.value;\n"
		+ "\t\tvar made = make();\n"
		+ "\t\tslot = {value: made};\n"
		+ "\t\treturn made;\n\t}\n}\n";

	static final TOOL = "package tool;\n\nimport kit.Once;\n\nclass Tool {\n"
		+ "\tstatic final names = new Once<Array<{name:String}>>();\n\n"
		+ "\tpublic static function count():Int\n"
		+ "\t\treturn names.get(() -> [{name: \"x\"}]).length;\n}\n";

	static function main():Void {
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-unit-enum-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		try {
			check(root);
		} catch (error:Exception) {
			FileTree.removeAll(root).unwrap();
			throw error;
		}
		FileTree.removeAll(root).unwrap();
		println("PASS: a library's unit leaves out specializations of types its program does not load");
	}

	static function check(root:String):Void {
		var kit = Paths.join([root, "kit"]), tool = Paths.join([root, "tool"]), app = Paths.join([root, "app"]);
		for (directory in [root, kit, tool, app])
			HostFiles.createDirectory(directory);
		HostFiles.writeText(Paths.join([kit, "Once.hx"]), ONCE);
		HostFiles.writeText(Paths.join([kit, "Catalog.hx"]), CATALOG);
		HostFiles.writeText(Paths.join([tool, "Tool.hx"]), TOOL);
		HostFiles.writeText(Paths.join([app, "Main.hx"]),
			"function main():Int\n\treturn kit.Catalog.text().byteLength();\n");
		var common = [
			"--stdlib=stdlib",
			'--unit-cache=${Paths.join([root, "units"])}',
			'--package-root=kit=$kit',
			'--dependency-root=$kit',
			'--output=${Paths.join([root, "main.hl"])}'
		];
		// The program that reaches the catalog saves the unit of `kit`, with the specializations only it asks for.
		CompilerDriver.compile(CompilerArguments.parse(common.concat([
			'--root=$app',
			"--entry=Main",
			Paths.join([app, "Main.hx"])
		])), _ -> {}, new CompilerSession("test"));
		if (!HostFiles.exists(Paths.join([root, "units", "kit"])))
			throw new Exception("the program did not save the unit of its library");
		var stamp = Paths.join([root, "tool.stamp"]),
			result = CompilerDriver.compileUnit(CompilerArguments.parse(common.concat([
				"--compile-unit=tool",
				'--unit-stamp=$stamp',
				'--package-root=tool=$tool',
				'--dependency-root=$tool',
				Paths.join([tool, "Tool.hx"])
			])), _ -> {}, new CompilerSession("test"));
		if (result.moduleNames.indexOf("kit.Catalog") >= 0)
			throw new Exception("the dependent library must not load the module that declares the enum");
		if (!(HostFiles.readText(stamp).trim()).endsWith(".hxcu"))
			throw new Exception("the dependent library's unit was not saved");
		// Verify a `--compile-unit` with an ObjectMap specialization (erased owner `ObjectMap<Dynamic,Dynamic>`)
		// lowers all unit methods eagerly so a downstream `--verify-ir` build seeded from the unit cache succeeds.
		var mapKit = Paths.join([root, "mapkit"]),
			mapApp = Paths.join([root, "mapapp"]),
			mapUnits = Paths.join([root, "map-units"]);
		for (directory in [mapKit, mapApp])
			HostFiles.createDirectory(directory);
		HostFiles.writeText(Paths.join([mapKit, "Holder.hx"]),
			"package mapkit;\nclass Key { public final id:Int; public function new(id:Int) this.id = id; }\n"
			+ "class Holder {\n\tpublic static function run():String {\n"
			+ "\t\tvar m = new Map<Key, String>();\n\t\tvar k = new Key(1);\n\t\tm.set(k, \"ok\");\n"
			+ "\t\treturn m.get(k) ?? \"\";\n\t}\n}\n");
		HostFiles.writeText(Paths.join([mapApp, "Main.hx"]),
			"function main():Int {\n\tvar d:Dynamic = 1;\n\treturn (\"\" + d + mapkit.Holder.run()).byteLength();\n}\n");
		var mapCommon = [
			"--stdlib=stdlib",
			'--unit-cache=$mapUnits',
			'--package-root=mapkit=$mapKit',
			'--dependency-root=$mapKit',
			'--output=${Paths.join([root, "map-main.hl"])}'
		];
		CompilerDriver.compileUnit(CompilerArguments.parse(mapCommon.concat([
			"--compile-unit=mapkit",
			'--unit-stamp=${Paths.join([root, "mapkit.stamp"])}',
			Paths.join([mapKit, "Holder.hx"])
		])), _ -> {}, new CompilerSession("test"));
		CompilerDriver.compile(CompilerArguments.parse(mapCommon.concat([
			'--root=$mapApp',
			"--entry=Main",
			"--verify-ir",
			Paths.join([mapApp, "Main.hx"])
		])), _ -> {}, new CompilerSession("test"));
	}
}
