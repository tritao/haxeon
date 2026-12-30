import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Paths;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

/**
 * A write to an Observable's `Null<E>` field compares the old value with the new one by the enum's generated equality. The
 * code writing the field asks for that comparison: here the class is a dependency package's, written from the package and
 * from the application, a non-null value replaces null and a case replaces another, cold and again after an edit.
 */
class ObservableEnumWriteMain {
	static final PRESENTATION = "package lib;\n\n"
		+ "enum Source implements Equatable {\n"
		+ "\tGenerated(producer:String);\n"
		+ "\tAuthored;\n"
		+ "}\n"
		+ "class View implements Observable {\n"
		+ "\tpublic var source:Null<Source>;\n"
		+ "\tpublic function new() {}\n"
		+ "}\n"
		+ "class Authoring {\n"
		+ "\tpublic static function author(view:View):Void view.source = Authored;\n"
		+ "}\n";

	static function app(value:Int):String
		return "import lib.View;\n"
			+ "import lib.View.Source;\n"
			+ "class Main {\n"
			+ "\tstatic function main():Int {\n"
			+ "\t\tvar view = new View();\n"
			+ "\t\tvar given:Source = Generated(\"p\");\n"
			+ "\t\tview.source = given;\n"
			+ "\t\tvar generated = view.source == Generated(\"p\");\n"
			+ "\t\tview.source = null;\n"
			+ "\t\tlib.View.Authoring.author(view);\n"
			+ '\t\treturn generated && view.source == Authored ? $value : 1;\n'
			+ "\t}\n"
			+ "}\n";

	static function main():Void {
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-observable-enum-write-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		HostFiles.createDirectory(Paths.join([root, "lib"]));
		HostFiles.writeText(Paths.join([root, "lib", "View.hx"]), PRESENTATION);
		try {
			var session = new Compiler("stdlib");
			session.livePatching = false;
			session.options = new CompileOptions({checkReuse: true, keepSession: true});
			session.addSourceRoot(root, true);
			for (value in [21, 20]) {
				session.update("Main.hx", app(value));
				var code = GeneratedProgramRunner.exitCode(session.compile("Main"));
				if (code != value)
					throw 'expected $value, got $code';
			}
		} catch (error:Exception) {
			remove(root);
			throw error;
		}
		remove(root);
		println("PASS: writes to an Observable's nullable enum field compare by the generated equality the writer asks for");
	}

	static function remove(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				remove(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else
			HostFiles.deleteFile(path);
	}
}
