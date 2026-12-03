enum abstract Token(Int) {
	var Open;
	var Close;
	var Name;
	var Dot;
	var Comma;
	var Colon;
	var End;
}

/**
 * A switch over enough cases is lowered into a jump table. Cases with nothing to do jump from the table straight to the
 * loop's next step, which merges the values the other cases change, so the table has moves on its edge to that step. Run
 * before the table, they would also run on the way to the other cases and could overwrite what those read; the JIT
 * stops on such a table instead of placing them. Compiled by Haxe, whose bytecode lowers this switch that way, and
 * shaped as the parser's look-ahead for type arguments that first had the table.
 */
class JitSwitchTableEdgeMain {
	static function balanced(tokens:Array<Token>, names:Array<String>):Int {
		var depth = 0, seen = 0, label = "";
		for (index in 0...tokens.length) {
			var token = tokens[index];
			switch token {
				case Open:
					depth++;
				case Close:
					depth--;
					if (depth == 0)
						return seen * 10 + label.length;
				case Name:
					label = names[seen++];
				case Dot, Comma, Colon:
				default:
					return -1;
			}
		}
		return -2;
	}

	static function main():Void {
		var tokens = [Open, Name, Dot, Open, Name, Comma, Colon, Close, Dot, Name, Close, End];
		// Three names, the last of three letters, before the outer bracket closes.
		if (balanced(tokens, ["a", "bb", "ccc"]) != 33 || balanced([Open, End], []) != -1
			|| balanced([Open], []) != -2) {
			Sys.println("FAIL: a switch's jump table lost a value on the way to its cases");
			Sys.exit(1);
		}
		Sys.println("PASS: a switch's jump table takes the moves on the edge to each target");
	}
}
