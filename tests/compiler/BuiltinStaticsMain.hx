import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.StdlibNames;

/**
 * A built-in type's statics (ADR 0007 section 26) are named on the type, `Int.MAX`, and declared `@:onType` in its
 * `std.builtin` module. A name the type has no static of says which statics it has, as a call, a read or a method receiver.
 */
class BuiltinStaticsMain {
	static function main():Void {
		Frontend.compile("function main():Int { var f = String.fromCharCode; return Int.MAX + Int.MIN.abs() + f(65).byteLength(); }");
		expectError("a read", "return Int.LARGEST;", 'Int has no static "LARGEST"',
			"the statics of Int are MIN, MAX, parse");
		expectError("a call", "return Int.largest(1);", 'Int has no static "largest"',
			"the statics of Int are MIN, MAX, parse");
		expectError("a type without statics", "return Array.MAX;", 'Array has no static "MAX"', "Array has no statics");
		expectError("a Haxe helper of Int64", "return Int64.make(0, 1).toInt();", 'Int64 has no static "make"',
			"the statics of Int64 are MIN, MAX, parse, fromHalves", "std.Int64");
		// A 64-bit literal is a constant of the built-in type, an inline one too: one ConstInt64 row, and no call into the
		// compatibility package, which an Int64 once took its constants from.
		var program = Frontend.compile("class Limits { public static inline final MAX:Int64 = 0x7FFFFFFFFFFFFFFF; }"
			+ " function main():Int { var limit = Limits.MAX; return (limit >> 32).toInt(); }"),
			constants = 0;
		for (fn in program.functions)
			if (fn.name == "Main.main")
				for (row in fn.body.rows())
					switch fn.body.opcode(row) {
						case compiler.ir.IrOpcode.ConstInt64:
							if (fn.body.auxInt(row, 0) != 0x7FFFFFFF || fn.body.auxInt(row, 1) != -1)
								throw 'main holds the 64-bit constant ${fn.body.auxInt(row, 0)}:${fn.body.auxInt(row, 1)}';
							constants++;
						case compiler.ir.IrOpcode.Call if (fn.body.symbol(row).name == StdlibNames.INT64_MAKE):
							throw 'main makes a 64-bit literal by calling ${StdlibNames.INT64_MAKE}';
						default:
					}
		if (constants != 1)
			throw 'main holds $constants 64-bit constants, not one';
		Sys.println("PASS: built-in types' statics are named on the type, and a missing one lists those it has");
	}

	static function expectError(label:String, body:String, message:String, note:String, ?importCandidate:String):Void {
		try {
			Frontend.compile('function main():Int { $body }');
		} catch (error:CompileError) {
			if (error.diagnostic.message != message || error.diagnostic.notes.indexOf(note) < 0
				|| importCandidate != null && error.diagnostic.importCandidates.indexOf(importCandidate) < 0)
				throw '$label: expected "$message" with the note "$note", got ${error.diagnostic.format()}${error.diagnostic.formatNotes()}';
			return;
		}
		throw '$label: the source was expected not to compile';
	}
}
