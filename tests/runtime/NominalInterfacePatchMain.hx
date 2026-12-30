using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;
import std.memory.Collector;

class NominalInterfacePatchMain {
	static function configuredCompiler():Compiler {
		var result = new Compiler("stdlib");
		result.livePatching = true;
		// The test calls these as a host does, by name.
		result.setExportedFunctions(["Main.make", "Main.probe", "Main.reject"]);
		return result;
	}
	static function contract(version:Int):String return "interface BaseReader { var count:Int; function score():Int; }\n"
		+ "interface Reader extends BaseReader {}\n" + "interface Other { function score():Int; }\n"
		+ 'function contractVersion():Int return $version;\n';
	static function source(extra:Bool,
			version:Int):String return "import Contract.Reader; import Contract.BaseReader; import Contract.Other; import Contract.contractVersion;\n"
		+ "class Owner implements Reader { public var saved:Reader; public var count:Int = 5; public function new() { saved=this; } public function score():Int return 7; }\n"
		+ (extra
		? "class Added implements Reader { public var count:Int = 6; public function new() {} public function score():Int return 9; }\n"
		: "")
		+ "function make():Owner return new Owner();\n" // Unchanged by every edit: a call through it reaches a class a patch adds through the dispatch entry the patch replaces.
		+ "function scoreOf(reader:Reader):Int return reader.score();\n" // The variable through the interface: a retained object of an earlier load is read and written by name.
		+ "function countOf(reader:Reader):Int { var before = reader.count; reader.count = before + 1; var after = reader.count; reader.count = before; return after - before == 1 ? before : -1; }\n"
		+ "function probe(value:Dynamic):Int {\n"
		+ " if (!(value is Reader) || !(value is BaseReader)) return 1;\n"
		+ " if (value is Other) return 2;\n"
		+ " var raw:Dynamic=value; var cached:Reader=cast raw.saved; if (!(cached is Reader) || !(cached is BaseReader) || (cached is Other)) return 4;\n"
		+ " var view:Reader=cast value;\n"
		+ ' return view.score()==7 && scoreOf(view)==7 && countOf(view)==5 && contractVersion()==$version ? 42 : 3;\n}\n'
		+ (extra
		? "function added():Int { var value:Dynamic=new Added(); if (!(value is Reader) || (value is Other)) return 1; var view:Reader=cast value; return view.score()==9 && scoreOf(view)==9 && countOf(view)==6?42:2; }\n"
		: "") + "function main():Int return probe(make())" + (extra ? "+(added()==42?0:10)" : "") + ";\n";
	static function main():Void {
		var compiler = configuredCompiler();
		compiler.update("Contract.hx", contract(1));
		compiler.update("Main.hx", source(false, 1));
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().toBytes(),
				first.artifact.hashLink().runtimeIdentity).unwrap();
		var retained = live.retainObject(live.requireFunctionId("Main.make"));
		if (live.callIntObject(live.requireFunctionId("Main.probe"), retained) != 42)
			throw "Initial conformance failed";
		compiler.update("Contract.hx", contract(2));
		compiler.update("Main.hx", source(false, 2));
		var changed = compiler.compile("Main");
		if (changed.requiresReload
			|| changed.artifact.hashLink().patchBytes == null) throw "Re-emitting the interface module required reload";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		if (live.callIntObject(live.requireFunctionId("Main.probe"), retained) != 42)
			throw "Pre-patch object lost conformance";
		compiler.update("Main.hx", source(true, 2));
		var appended = compiler.compile("Main");
		if (appended.requiresReload
			|| appended.artifact.hashLink().patchBytes == null) throw "Added implementation required reload";
		live.apply(new Patch(changed.revision, appended.revision,
			Needed.present(appended.artifact.hashLink().patchBytes, "patch bytes"),
			appended.changedFunctions)).unwrap();
		if (live.callIntObject(live.requireFunctionId("Main.probe"), retained) != 42
			|| live.callInt(live.requireFunctionId("Main.main")) != 42)
			throw "Appending an implementation changed interface identity";
		live.dispose();
		var freshCompiler = configuredCompiler();
		freshCompiler.update("Contract.hx", contract(3));
		freshCompiler.update("Main.hx", source(true, 3));
		var fresh = freshCompiler.compile("Main"),
			reloaded = LoadedModule.load(fresh.artifact.hashLink().hashLinkBytes().toBytes(),
				fresh.artifact.hashLink().runtimeIdentity).unwrap();
		Collector.collectFully();
		LoadedModule.retryRetirements();
		var result = reloaded.callIntObject(reloaded.requireFunctionId("Main.probe"), retained);
		if (result != 42) throw "Old object lost conformance after reload: " + result;
		var changedCompiler = configuredCompiler();
		changedCompiler.update("Contract.hx", contract(4).split("score():Int").join("score(extra:Int):Int"));
		changedCompiler.update("Main.hx",
			source(true, 4).split("score():Int").join("score(extra:Int):Int").split(".score()").join(".score(0)")
			+ "function reject(value:Dynamic):Int return (value is Reader)?1:42;\n");
		var incompatible = changedCompiler.compile("Main"),
			replacement = LoadedModule.load(incompatible.artifact.hashLink().hashLinkBytes().toBytes(),
				incompatible.artifact.hashLink().runtimeIdentity).unwrap();
		if (replacement.callIntObject(replacement.requireFunctionId("Main.reject"),
			retained) != 42)
			throw "An incompatible reloaded interface accepted the old object";
		retained.release();
		reloaded.dispose();
		replacement.dispose();
		for (_ in 0...3) {
			Collector.collectFully();
			LoadedModule.retryRetirements();
		}
		if (LoadedModule.retryRetirements() != 0)
			throw "Interface identity retained a retired module: " + LoadedModule.describeBlockedRetirements();
		println("PASS: interface identity survives patches, appended implementations and reloads");
	}
}
