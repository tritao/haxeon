using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlType;
import compiler.backend.hl.persistence.HlTypeDefStateCodec;
import compiler.core.Diagnostic.CompileError;
import platform.HostFiles;
import runtime.ValueText;
import std.process.Environment;

class ValueStructMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx",
			"@:value class Vec2 { public var x:Float; public var y:Float; public function new(x:Float, y:Float) { this.x = x; this.y = y; } } class Holder { public var point:Vec2; public function new(point:Vec2) { this.point = point; } } function main():Int { var holder = new Holder(new Vec2(20.0, 22.0)); return holder.point.x + holder.point.y == 42.0 ? 42 : 0; }");
		var result = compiler.compile("Main"),
			foundStructure = false,
			foundPacked = false;
		for (type in result.artifact.hashLink().module.types)
			switch type {
				case Structure(_, _, _, _, _, _):
					foundStructure = true;
				case Parameterized(kind, _):
					if (kind == HlType.Packed)
						foundPacked = true;
				default:
			}
		if (!foundStructure || !foundPacked)
			throw "value structures must emit HSTRUCT and packed embedded fields";
		// The standard library's value classes are structures too: every one must survive the round trip, as it was.
		function structures(types:Array<HlTypeDef>):Array<String>
			return [for (type in types) if (type.match(Structure(_, _, _, _, _, _))) ValueText.of(type)];
		var module = result.artifact.hashLink().module,
			restored = HlTypeDefStateCodec.decode(HlTypeDefStateCodec.encode(module.types), module.strings.length,
				module.globals.length);
		if (structures(restored).join("\n") != structures(module.types).join("\n"))
			throw "persisted backend state lost the value structure representation";
		var representationChange = new Compiler("stdlib");
		representationChange.livePatching = true;
		representationChange.update("Main.hx", "class Point { public var x:Int = 0; } function main():Int return 0;");
		representationChange.compile("Main");
		representationChange.update("Main.hx",
			"@:value class Point { public var x:Int = 0; } function main():Int return 0;");
		if (!representationChange.compile("Main").requiresReload)
			throw "changing object/value representation must require a reload";
		expectCompileError("class Base {} @:value class Point extends Base {} function main():Int return 0;",
			"cannot extend");
		expectCompileError("interface Located {} @:value class Point implements Located {} function main():Int return 0;",
			"cannot implement");
		expectCompileError('@:repr("C") class Point { public var x:Int; } function main():Int return 0;',
			"requires @:value");
		expectCompileError('@:value @:repr("Rust") class Point { public var x:Int; } function main():Int return 0;',
			"Unsupported native representation");
		expectCompileError("@:value @:repr class Point { public var x:Int; } function main():Int return 0;",
			"requires exactly one string argument");
		var nativeValue = new Compiler("stdlib");
		nativeValue.livePatching = true;
		nativeValue.update("Main.hx",
			'@:value @:repr("C") class Point { public var x:Int32; } function main():Int return 42;');
		var nativeResult = nativeValue.compile("Main");
		if ([for (object in nativeResult.ir.objects) if (object.name == "Point") object].length != 0)
			throw "C-represented values must not produce HashLink object declarations";
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}

	static function expectCompileError(source:String, expected:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx", source);
		try {
			compiler.compile("Main");
			throw 'expected compile error containing "$expected"';
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(expected))
				throw error;
		}
	}
}
