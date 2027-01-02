using compiler.compilation.BackendArtifacts;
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
			"struct Vec2 { public var x:Float; public var y:Float; public function new(x:Float, y:Float) { this.x = x; this.y = y; } } class Holder { public var point:Vec2; public function new(point:Vec2) { this.point = point; } } function main():Int { var holder = new Holder(new Vec2(20.0, 22.0)); return holder.point.x + holder.point.y == 42.0 ? 42 : 0; }");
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
			"struct Point { public var x:Int = 0; } function main():Int return 0;");
		if (!representationChange.compile("Main").requiresReload)
			throw "changing object/value representation must require a reload";
		expectCompileError("@:value class Point { public var x:Int = 0; } function main():Int return 0;",
			"@:value has been replaced by 'struct'; declare 'struct Point' instead");
		expectCompileError('@:value @:repr("C") class Point { public var x:Int; } function main():Int return 0;',
			"@:value has been replaced by 'struct'; declare 'struct Point' instead");
		expectCompileError("@:value struct Point { public var x:Int = 0; } function main():Int return 0;",
			"@:value has been replaced by 'struct'; remove @:value from 'struct Point'");
		expectCompileError('@:repr("C") class Point { public var x:Int; } function main():Int return 0;',
			"@:repr has been replaced by 'struct'; declare 'struct Point' instead");
		expectCompileError('@:repr("Rust") class Point { public var x:Int; } function main():Int return 0;',
			"@:repr has been replaced by 'struct'; declare 'struct Point' instead");
		expectCompileError("@:repr class Point { public var x:Int; } function main():Int return 0;",
			"@:repr has been replaced by 'struct'; declare 'struct Point' instead");
		var flatStruct = new Compiler("stdlib");
		flatStruct.livePatching = true;
		flatStruct.update("Main.hx",
			'struct Point { public var x:Int32; } function main():Int return sizeof<Point>() == 4 ? 42 : 1;');
		var flatResult = flatStruct.compile("Main");
		var pointObjects = [for (object in flatResult.ir.objects) if (object.name == "Point") object];
		if (pointObjects.length != 1 || !pointObjects[0].isValue)
			throw "flat struct declarations must produce value IR objects";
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
