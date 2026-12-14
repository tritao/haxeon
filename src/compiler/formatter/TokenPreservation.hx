package compiler.formatter;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.syntax.Lexer;
import compiler.syntax.Token;

private typedef PreservedToken = {
	final kind:String;
	final text:String;
}

@:nullSafety(Strict)
private class TokenizationFailure extends haxe.Exception {
	public final prefix:Array<PreservedToken>;
	public final diagnostic:String;

	public function new(prefix:Array<PreservedToken>, diagnostic:String) {
		super(diagnostic);
		this.prefix = prefix;
		this.diagnostic = diagnostic;
	}
}

/**
 * Every formatter shares this lexical refusal boundary, before publishing its output: the output's tokens are the input's, but
 * for a comma the input ends a brace's list with, which the formatter drops.
 */
@:nullSafety(Strict)
class TokenPreservation {
	public static function verify(path:String, source:String, formatted:String):Void {
		var before:Array<PreservedToken>;
		try {
			before = tokens(path, source);
		} catch (error:TokenizationFailure) {
			throw new TokenMismatch('Cannot lex formatter input $path at token ${error.prefix.length + 1}: ${error.diagnostic}');
		}
		var after:Array<PreservedToken>;
		try {
			after = tokens(path, formatted);
		} catch (error:TokenizationFailure) {
			after = error.prefix;
			after.push({kind: "Invalid", text: error.diagnostic});
		}
		var input = 0, output = 0;
		while (input < before.length || output < after.length) {
			var left = input < before.length ? before[input] : null;
			var right = output < after.length ? after[output] : null;
			if (left != null && right != null && left.kind == right.kind && left.text == right.text) {
				input++;
				output++;
			} else if (left != null && left.kind == "Comma" && input + 1 < before.length
				&& before[input + 1].kind == "RightBrace")
				// The formatter drops the comma that ends a brace's list (Formatter.dropTrailingCommas).
				input++;
			else
				throw new TokenMismatch('Formatter changed tokens in $path at token ${input + 1}: expected ${describe(left)}, got ${describe(right)}');
		}
		var commentsBefore = comments(path, source), commentsAfter = comments(path, formatted);
		for (index in 0...Std.int(Math.max(commentsBefore.length, commentsAfter.length))) {
			var left = index < commentsBefore.length ? commentsBefore[index] : "<end>";
			var right = index < commentsAfter.length ? commentsAfter[index] : "<end>";
			if (left != right)
				throw new TokenMismatch('Formatter changed comment ${index + 1} in $path: expected ${haxe.Json.stringify(left)}, got ${haxe.Json.stringify(right)}');
		}
	}

	/**
	 * The comments of a source in order, each with every line trimmed: the lexer drops comments, so the token comparison alone would not
	 * notice one going missing. Re-indenting a block comment's lines is allowed; changing its words is not.
	 */
	static function comments(path:String, source:String):Array<String> {
		var result = [];
		for (token in new FormatScanner(new SourceFile(path, source)).scan())
			switch token.kind {
				case LineComment | BlockComment | DocComment:
					result.push([for (line in token.text.split("\n")) StringTools.trim(line)].join("\n"));
				default:
			}
		return result;
	}

	static function describe(token:Null<PreservedToken>):String
		return token == null ? "<end>" : token.kind + " " + haxe.Json.stringify(token.text);

	static function tokens(path:String, source:String):Array<PreservedToken> {
		var result:Array<PreservedToken> = [];
		var cursor = 0;
		var file = new SourceFile(path, source);
		for (token in new FormatScanner(file).scan()) {
			switch token.kind {
				case Directive:
					append(result, path, file.slice(cursor, token.start));
					result.push({kind: "Directive", text: "#"});
					cursor = token.start + 1;
				case FormatterOff:
					append(result, path, file.slice(cursor, token.start));
					result.push({kind: "FormatterOff", text: token.text});
					cursor = token.end;
				default:
			}
		}
		append(result, path, file.slice(cursor, file.bytes.length));
		return result;
	}

	static function append(result:Array<PreservedToken>, path:String, source:String):Void {
		var file = new SourceFile(path, source);
		var scanned:Array<Token>;
		try {
			scanned = new Lexer(file).tokenize();
		} catch (error:CompileError) {
			for (token in new Lexer(new SourceFile(path, file.slice(0, error.diagnostic.span.start))).tokenize())
				if (token.kind != TokenKind.Eof)
					result.push({kind: token.kind.toString(), text: token.text});
			throw new TokenizationFailure(result, error.diagnostic.format());
		}
		for (token in scanned)
			if (token.kind != TokenKind.Eof)
				result.push({kind: token.kind.toString(), text: token.text});
	}
}

/** Kept distinct from an ordinary --check formatting difference. */
@:nullSafety(Strict)
class TokenMismatch extends haxe.Exception {
	public function new(message:String)
		super(message);
}
