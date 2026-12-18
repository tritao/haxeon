using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

/** Scalar optional call clones must be refreshed when their source function changes. */
class LiveOptionalScalarMain {
	static function source(step:Int):String {
		return 'struct V { public var x:Int; public function new(x:Int) this.x = x; } '
			+ 'function adjust(value:Null<V>):Null<V> { if (value != null) value.x += $step; return value; } '
			+ 'function main():Int { var value:Null<V> = new V(40); var result = adjust(value); return result == null ? 0 : result.x; }';
	}
	static function main():Void {
		for (inlining in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.livePatching = true;
			compiler.options = new CompileOptions({inlining: inlining});
			compiler.update("Main.hx", source(1));
			var first = compiler.compile("Main"),
				live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
					first.artifact.hashLink().runtimeIdentity).unwrap(),
				id = live.requireFunctionId("Main.main");
			if (live.callInt(id) != 41) throw "initial optional scalar call failed";
			compiler.update("Main.hx", source(2));
			var next = compiler.compile("Main");
			if (next.requiresReload
				|| next.artifact.hashLink().patchBytes == null)
				throw "editing an optional scalar call unexpectedly required a reload";
			live.apply(new Patch(first.revision, next.revision,
				Needed.present(next.artifact.hashLink().patchBytes, "patch bytes"),
				next.changedFunctions)).unwrap();
			if (live.callInt(id) != 42) throw "live optional scalar clone retained its old body";
			live.dispose();
		}
		Sys.println("PASS: live scalar optional calls follow their edited functions with and without inlining");
	}
}
