import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import platform.HostFiles;
import std.process.Environment;

/**
 * The IR of tests/fixtures/closure-inlining (ADR 0028): the cases leave no closure, environment or `try` region, the one whose
 * lambda can throw keeps its region and nothing else, and a `@:noInline` function is still called. Writes the program, which
 * checks its own allocations, to the file the first argument names.
 */
class ClosureInliningMain {
	static function main():Void {
		var session = new Compiler("stdlib");
		session.configure("closure-inlining", "closure-inlining", compiler.backend.BackendTargets.defines("hl"));
		session.options = new CompileOptions({inlining: true, checkReuse: true});
		session.livePatching = false;
		session.developmentMetadata = false;
		var source = HostFiles.readText("tests/fixtures/closure-inlining/Main.hx");
		session.update("Main.hx", source);
		var program = session.compile("Main").ir;
		IrVerifier.verify(program);
		for (name in ["styled", "nestedStyles", "accumulated", "chained"])
			expect(program, 'Main.$name', 0);
		expect(program, "Main.mayThrow", 1);
		if (count(find(program, "Main.calls"), IrOpcode.Call) != 1)
			throw "A call of a @:noInline function was inlined";

		// A warm edit gives the same, and `--check-reuse` holds what it kept against a fresh inlining.
		session.update("Main.hx", source.replace("context.withStyle(3,", "context.withStyle(13,"));
		var warmed = session.compile("Main").ir;
		IrVerifier.verify(warmed);
		expect(warmed, "Main.styled", 0);

		// The annotation alone decides: a warm edit that takes it away inlines the call, and putting it back does not.
		session.update("Main.hx", source.replace("@:noInline ", ""));
		if (count(find(session.compile("Main").ir, "Main.calls"), IrOpcode.Call) != 0)
			throw "A call was not inlined once its @:noInline was gone";
		session.update("Main.hx", source);
		if (count(find(session.compile("Main").ir, "Main.calls"), IrOpcode.Call) != 1)
			throw "A warm edit that added @:noInline did not keep the call";

		var module = HlLower.lower(session.compile("Main").ir);
		HlValidator.validate(module);
		HostFiles.writeBytes(Environment.arguments()[0], HlWriter.encode(module));
	}

	/** `name` makes no closure or object and calls none, and has `regions` `try` regions. */
	static function expect(program:IrProgram, name:String, regions:Int):Void {
		var body = find(program, name);
		for (opcode in [IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.CallClosure])
			if (count(body, opcode) != 0)
				throw 'Expected no closure or closure call in $name, got ${count(body, opcode)}';
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.NewObject)
					switch body.valueType(body.output(row)) {
						// The value a `throw` makes is not the closure's.
						case Obj(type) if (type.name() == "std.Exception"):
						default:
							throw 'Expected no closure environment or cell in $name';
					}
				row = body.nextRow(row);
			}
		}
		var tries = count(body, IrOpcode.BeginTry);
		if ((regions == 0) != (tries == 0))
			throw 'Expected ${regions == 0 ? "no try region" : "a try region"} in $name, got $tries';
	}

	static function count(body:IrBody, opcode:IrOpcode):Int {
		var found = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == opcode)
					found++;
				row = body.nextRow(row);
			}
		}
		return found;
	}

	static function find(program:IrProgram, name:String):IrBody {
		for (fn in program.functions)
			if (fn.name == name)
				return fn.encodedBody();
		throw 'Missing function $name';
	}
}
