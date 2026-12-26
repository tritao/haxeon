import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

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
		var root = Path.join([
			Sys.getEnv("TMPDIR") ?? "/tmp",
			'haxeon-unit-enum-${Std.int(Sys.time() * 1000)}-${Std.random(1000000)}'
		]);
		try {
			check(root);
		} catch (error:haxe.Exception) {
			FileTree.remove(root);
			throw error;
		}
		FileTree.remove(root);
		Sys.println("PASS: a library's unit leaves out specializations of types its program does not load");
	}

	static function check(root:String):Void {
		var kit = Path.join([root, "kit"]), tool = Path.join([root, "tool"]), app = Path.join([root, "app"]);
		for (directory in [root, kit, tool, app])
			FileSystem.createDirectory(directory);
		File.saveContent(Path.join([kit, "Once.hx"]), ONCE);
		File.saveContent(Path.join([kit, "Catalog.hx"]), CATALOG);
		File.saveContent(Path.join([tool, "Tool.hx"]), TOOL);
		File.saveContent(Path.join([app, "Main.hx"]),
			"function main():Int\n\treturn kit.Catalog.text().length;\n");
		var common = [
			"--stdlib=stdlib",
			'--unit-cache=${Path.join([root, "units"])}',
			'--package-root=kit=$kit',
			'--dependency-root=$kit',
			'--output=${Path.join([root, "main.hl"])}'
		];
		// The program that reaches the catalog saves the unit of `kit`, with the specializations only it asks for.
		CompilerDriver.compile(CompilerArguments.parse(common.concat([
			'--root=$app',
			"--entry=Main",
			Path.join([app, "Main.hx"])
		])), _ -> {}, new CompilerSession("test"));
		if (!FileSystem.exists(Path.join([root, "units", "kit"])))
			throw new haxe.Exception("the program did not save the unit of its library");
		var stamp = Path.join([root, "tool.stamp"]),
			result = CompilerDriver.compileUnit(CompilerArguments.parse(common.concat([
				"--compile-unit=tool",
				'--unit-stamp=$stamp',
				'--package-root=tool=$tool',
				'--dependency-root=$tool',
				Path.join([tool, "Tool.hx"])
			])), _ -> {}, new CompilerSession("test"));
		if (result.moduleNames.indexOf("kit.Catalog") >= 0)
			throw new haxe.Exception("the dependent library must not load the module that declares the enum");
		if (!StringTools.endsWith(StringTools.trim(File.getContent(stamp)), ".hxcu"))
			throw new haxe.Exception("the dependent library's unit was not saved");
	}
}
