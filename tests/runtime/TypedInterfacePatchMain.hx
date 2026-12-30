using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import runtime.ValueText;
import std.code.LoadedModule;
import std.code.Patch;
import std.memory.Collector;

/** Private class entries survive appended classes and subsequent redirects of their implementations. */
class TypedInterfacePatchMain {
	static function source(extra:Bool,
			number:Int):String return "struct Packet { public final number:Int; public function new(number:Int) this.number=number; }\n"
		+ "interface Reader { function read():Packet; }\n"
		+ "class Base implements Reader { public function new() {} public function read():Packet return new Packet(2); }\n"
		+ (extra
		? 'class Added implements Reader { public function new() {} public function read():Packet return new Packet($number); }\n'
		: "") + "function value(reader:Reader):Int return reader.read().number;\n"
		+ "class Store { static var saved:Reader=new Base(); public static function run():Int return value(saved)"
		+ (extra ? "+value(new Added())" : "") + "; }\n" + "function main():Int return Store.run();\n";
	static function exercise():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx", source(false, 0));
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().toBytes(),
				first.artifact.hashLink().runtimeIdentity).unwrap(),
			main = live.requireFunctionId("Main.main");
		if (live.callInt(main) != 2) throw "Initial typed class entry failed";
		compiler.update("Main.hx", source(true, 9));
		var appended = compiler.compile("Main");
		if (appended.requiresReload || appended.artifact.hashLink().patchBytes == null)
			throw "Adding a typed interface implementation required a reload: " + ValueText.of(appended.reloadReasons);
		live.apply(new Patch(first.revision, appended.revision,
			Needed.present(appended.artifact.hashLink().patchBytes, "patch bytes"),
			appended.changedFunctions)).unwrap();
		if (live.callInt(main) != 11) throw "Appended typed class entry failed";
		compiler.update("Main.hx", source(true, 10));
		var edited = compiler.compile("Main");
		if (edited.requiresReload
			|| edited.artifact.hashLink().patchBytes == null) throw "Editing a typed implementation required a reload";
		live.apply(new Patch(appended.revision, edited.revision,
			Needed.present(edited.artifact.hashLink().patchBytes, "patch bytes"),
			edited.changedFunctions)).unwrap();
		if (live.callInt(main) != 12) throw "Cached typed class entry ignored a patched implementation";
		live.dispose();
	}
	static function main():Void {
		exercise();
		// Cached entry closures belong to the class arena; the slot registry must not retain their module.
		for (_ in 0...3) {
			Collector.collectFully();
			LoadedModule.retryRetirements();
		}
		if (LoadedModule.retryRetirements() != 0) throw "Typed method metadata retained a disposed module";
		println("PASS: appended typed method tables and cached entries remain patchable and retire");
	}
}
