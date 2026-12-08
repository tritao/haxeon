import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;

/**
 * A built-in type's statics (ADR 0007 section 26) are named on the type, `Int.MAX`, and declared `@:onType` in its
 * `std.builtin` module. A name the type has no static of says which statics it has, as a call, a read or a method receiver.
 */
class BuiltinStaticsMain {
	static function main():Void {
		Frontend.compile("function main():Int { var f = String.fromCharCode; return Int.MAX + Int.MIN.abs() + f(65).length; }");
		expectError("a read", "return Int.LARGEST;", 'Int has no static "LARGEST"', "the statics of Int are MIN, MAX");
		expectError("a call", "return Int.largest(1);", 'Int has no static "largest"',
			"the statics of Int are MIN, MAX");
		expectError("a type without statics", "return Float.MAX;", 'Float has no static "MAX"', "Float has no statics");
		Sys.println("PASS: built-in types' statics are named on the type, and a missing one lists those it has");
	}

	static function expectError(label:String, body:String, message:String, note:String):Void {
		try {
			Frontend.compile('function main():Int { $body }');
		} catch (error:CompileError) {
			if (error.diagnostic.message != message || error.diagnostic.notes.indexOf(note) < 0)
				throw '$label: expected "$message" with the note "$note", got ${error.diagnostic.format()}${error.diagnostic.formatNotes()}';
			return;
		}
		throw '$label: the source was expected not to compile';
	}
}
