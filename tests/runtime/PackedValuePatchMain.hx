using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlType;
import std.code.LoadedModule;
import std.code.Patch;

/** A value embedded in an object gives HashLink a packed parameterized type in the loaded prefix. */
class PackedValuePatchMain {
	static final point = 'struct Point { public var value:Int; public function new(value:Int) this.value=value; }';
	static final mainSource =
		'class Holder { public var point:Point; public function new() point = new Point(0); } class Main { static function main():Int { var h=new Holder(); h.point=new Point(40); return h.point.value; } }';

	static function main():Void {
		for (inlining in [false, true])
			check(inlining);
		Sys.println('PASS: live patches with packed value fields');
	}

	static function check(inlining:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.configure('packed-patch-' + inlining, 'packed-patch',
			BackendTargets.defines('hl'));
		compiler.options = new CompileOptions({inlining: inlining});
		compiler.addSourceRoot('stdlib');
		compiler.update('Point.hx', point);
		compiler.update('Main.hx', mainSource);
		var first = compiler.compile('Main');
		var packed = false;
		for (type in first.artifact.hashLink().module.types)
			switch type {
				case Parameterized(kind, _) if (kind == HlType.Packed):
					packed = true;
				default:
			}
		if (!packed)
			throw 'the fixture has no packed type';
		var live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
			first.artifact.hashLink().runtimeIdentity).unwrap();
		try {
			var id = live.requireFunctionId('Main.main');
			if (live.callInt(id) != 40)
				throw 'wrong initial value';
			compiler.update('Point.hx', StringTools.replace(point, 'this.value=value;', 'this.value=value+2;'));
			compiler.addSourceRoot('stdlib');
			var next = compiler.compile('Main');
			if (next.requiresReload || next.artifact.hashLink().patchBytes == null)
				throw 'body edit did not produce a patch';
			live.apply(new Patch(first.revision, next.revision,
				Needed.present(next.artifact.hashLink().patchBytes, "patch bytes"),
				next.changedFunctions)).unwrap();
			if (live.callInt(id) != 42)
				throw 'wrong patched value';
		} catch (error:Dynamic) {
			live.dispose();
			throw error;
		}
		live.dispose();
	}
}
