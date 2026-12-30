package compiler.syntax;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic.DiagnosticSeverity;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.syntax.Token.TokenKind;

/** Converts one source file into a positioned token stream or a lexical diagnostic. */
class Lexer {
	final file:SourceFile;
	final source:std.bytes.Bytes;
	var position:Int = 0;

	public function new(file:SourceFile, ?source:String) {
		var table = operatorTables.value;
		if (table == null) {
			table = [];
			operatorTables.value = table;
		}
		operators = table;
		this.names = threadNames();
		this.file = file;
		this.source = source == null || source == file.text ? file.bytes : std.bytes.Bytes.ofString(source);
	}

	/** This thread's table of names, made when it has none. */
	public static function threadNames():NameTable {
		var table = nameTables.value;
		if (table == null) {
			table = new NameTable();
			nameTables.value = table;
		}
		return table;
	}

	/** Releases the thread's borrowed scratch columns after a caller that passed `borrow = true` finishes parsing. */
	public static function releaseBorrowed():Void {
		var scratch = scratchColumns.value;
		if (scratch != null)
			scratch.borrowed = false;
	}

	/** Drops this thread's scratch token columns and name table once a parsing phase finishes so their peak capacity is not retained. */
	public static function releaseScratch():Void {
		scratchColumns.value = null;
		nameTables.value = null;
	}

	/** The file's tokens as objects, for callers that keep them; `tokenizeTable` gives the same tokens as a table. */
	public function tokenize():Array<Token>
		return tokenizeTable().toTokens();

	/**
	 * The file's tokens, lexed into this thread's scratch columns and copied out at their final length. With `borrow`, the table
	 * reads this thread's scratch columns directly until the next lex on this thread, for callers that parse and discard the table.
	 */
	public function tokenizeTable(borrow:Bool = false):TokenTable {
		var scratch = scratchColumns.value;
		if (scratch == null) {
			scratch = new LexerColumns();
			scratchColumns.value = scratch;
		}
		var tokens = scratch.borrowed ? new LexerColumns() : scratch;
		tokens.clear();
		// A `#!` line at the very start of the file (only there, as in Haxe) names a script's interpreter.
		if (position == 0 && source.length >= 2 && source.get(0) == "#".code && source.get(1) == "!".code)
			while (position < source.length && source.get(position) != "\n".code)
				position++;
		while (position < source.length) {
			var code = source.get(position);
			if (isWhitespace(code)) {
				position++;
				continue;
			}
			if (code == "/".code && position + 1 < source.length) {
				var next = source.get(position + 1);
				if (next == "/".code) {
					position += 2;
					while (position < source.length && source.get(position) != "\n".code)
						position++;
					continue;
				}
				if (next == "*".code) {
					var commentStart = position;
					position += 2;
					while (position + 1 < source.length
						&& !(source.get(position) == "*".code && source.get(position + 1) == "/".code))
						position++;
					if (position + 1 >= source.length)
						throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
							"Unterminated block comment",
							file.span(commentStart, position),
							DiagnosticSeverity.Error, [
								{
									id: "close-block-comment",
									title: "Close block comment",
									edits: [{span: file.span(position, position), replacement: "*/"}]
								}
							]));
					position += 2;
					continue;
				}
			}
			var start = position;
			if (code == "~".code && position + 1 < source.length && source.get(position + 1) == "/".code) {
				position += 2;
				var escaped = false, characterClass = false, closed = false;
				while (position < source.length) {
					var current = source.get(position++);
					if (escaped) {
						escaped = false;
						continue;
					}
					if (current == "\\".code) {
						escaped = true;
						continue;
					}
					if (current == "[".code)
						characterClass = true;
					else if (current == "]".code)
						characterClass = false;
					else if (current == "/".code && !characterClass) {
						closed = true;
						break;
					}
				}
				if (!closed)
					throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
						"Unterminated regular expression literal",
						file.span(start, position)));
				while (position < source.length && isIdentifierPart(source.get(position)))
					position++;
				tokens.add(TokenKind.RegexLiteral, text(start, position), start, position);
				continue;
			}
			if (code == "\"".code || code == "'".code) {
				var quote = code;
				position++;
				var closed = scanString(quote);
				if (!closed)
					throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR, "Unterminated string literal",
						file.span(start, position), DiagnosticSeverity.Error, [
							{
								id: "close-string-literal",
								title: "Close string literal",
								edits: [
									{
										span: file.span(position, position),
										replacement: String.fromCharCode(quote)
									}
								]
							}
						]));
				tokens.add(TokenKind.StringLiteral, text(start, position), start, position);
				continue;
			}
			if (isIdentifierStart(code)) {
				position++;
				while (position < source.length && isIdentifierPart(source.get(position)))
					position++;
				var value = names.intern(source, start, position);
				tokens.add(keyword(value), value, start, position);
				continue;
			}
			if (isDigit(code)) {
				position++;
				if (code == "0".code && position < source.length) {
					var prefix = source.get(position);
					if (prefix == "x".code || prefix == "X".code) {
						position++;
						scanNumericDigits(start, 16, false, true);
						tokens.add(TokenKind.Integer, text(start, position), start, position);
						continue;
					}
					if (prefix == "b".code || prefix == "B".code) {
						position++;
						scanNumericDigits(start, 2, false, true);
						tokens.add(TokenKind.Integer, text(start, position), start, position);
						continue;
					}
				}
				scanNumericDigits(start, 10, true);
				var kind = TokenKind.Integer;
				if (position + 1 < source.length && source.get(position) == ".".code
					&& isDigit(source.get(position + 1))) {
					kind = TokenKind.Float;
					position++;
					scanNumericDigits(start, 10, false);
				} else if (position + 1 < source.length && source.get(position) == ".".code
					&& source.get(position + 1) == "_".code) {
					throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
						"Numeric separator must appear between digits",
						file.span(start, position + 2)));
				}
				// Match HXON (`packages/document/src/Parser.hx:418`): `e`/`E` begins a scientific exponent only when
				// followed by digits or a sign so suffixes like `5eV` stay distinct from `1.5e3mm`.
				if (position < source.length
					&& (source.get(position) == "e".code || source.get(position) == "E".code)
					&& position + 1 < source.length
					&& (isDigit(source.get(position + 1))
					|| source.get(position + 1) == "+".code
					|| source.get(position + 1) == "-".code)) {
					kind = TokenKind.Float;
					position++;
					if (position < source.length
						&& (source.get(position) == "+".code || source.get(position) == "-".code))
						position++;
					scanNumericDigits(start, 10, false, true);
				}
				if (position < source.length && isAsciiLetter(source.get(position))) {
					kind = TokenKind.QuantityLiteral;
					position++;
					while (position < source.length && isIdentifierPart(source.get(position)))
						position++;
				}
				tokens.add(kind, text(start, position), start, position);
				continue;
			}
			if (code >= 0x80) {
				var end = position + utf8Width(code);
				if (end > source.length)
					end = source.length;
				throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
					'Unexpected character "${text(position, end)}"',
					file.span(position, end)));
			}
			position++;
			var kind = switch code {
				case "(".code: TokenKind.LeftParen;
				case ")".code: TokenKind.RightParen;
				case "{".code: TokenKind.LeftBrace;
				case "}".code: TokenKind.RightBrace;
				case ":".code: TokenKind.Colon;
				case ";".code: TokenKind.Semicolon;
				case ",".code: TokenKind.Comma;
				case ".".code:
					if (position + 1 < source.length && source.get(position) == ".".code
						&& source.get(position + 1) == "=".code) {
						position += 2;
						TokenKind.DotDotEquals;
					} else TokenKind.Dot;
				case "=".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.EqualEqual;
					} else TokenKind.Assign;
				case "<".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.LessEqual;
					} else TokenKind.Less;
				case ">".code:
					if (position < source.length && source.get(position) == "=".code) {
						// Two rows, as the table keeps `>=`.
						tokens.add(TokenKind.Greater, operatorText(start, position), start, position);
						start = position;
						position++;
						TokenKind.Assign;
					} else TokenKind.Greater;
				case "!".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.NotEqual;
					} else TokenKind.Not;
				case "~".code: TokenKind.BitNot;
				case "&".code:
					if (position < source.length && source.get(position) == "&".code) {
						position++;
						TokenKind.AndAnd;
					} else if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.AndAssign;
					} else TokenKind.Ampersand;
				case "|".code:
					if (position < source.length && source.get(position) == "|".code) {
						position++;
						TokenKind.OrOr;
					} else if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.OrAssign;
					} else TokenKind.Pipe;
				case "^".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.XorAssign;
					} else TokenKind.Caret;
				case "[".code: TokenKind.LeftBracket;
				case "]".code: TokenKind.RightBracket;
				case "?".code:
					if (position < source.length && source.get(position) == "?".code) {
						position++;
						TokenKind.NullCoalesce;
					} else if (position < source.length && source.get(position) == ".".code
						&& !(position + 1 < source.length && isDigit(source.get(position + 1)))) {
						position++;
						TokenKind.QuestionDot;
					} else TokenKind.Question;
				case "@".code: TokenKind.At;
				case "\\".code: TokenKind.Backslash;
				case "$".code: TokenKind.Dollar;
				case "+".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.PlusAssign;
					} else if (position < source.length && source.get(position) == "+".code) {
						position++;
						TokenKind.Increment;
					} else TokenKind.Plus;
				case "-".code:
					if (position < source.length && source.get(position) == ">".code) {
						position++;
						TokenKind.Arrow;
					} else if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.MinusAssign;
					} else if (position < source.length && source.get(position) == "-".code) {
						position++;
						TokenKind.Decrement;
					} else TokenKind.Minus;
				case "*".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.StarAssign;
					} else TokenKind.Star;
				case "/".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.SlashAssign;
					} else TokenKind.Slash;
				case "%".code:
					if (position < source.length && source.get(position) == "=".code) {
						position++;
						TokenKind.PercentAssign;
					} else TokenKind.Percent;
				default: throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
					'Unexpected character "${String.fromCharCode(code)}"', file.span(start, position)));
			}
			tokens.add(kind, operatorText(start, position), start, position);
		}
		tokens.add(TokenKind.Eof, "", position, position);
		if (borrow && tokens == scratch)
			tokens.borrowed = true;
		return borrow ? tokens.borrowedTable(file) : tokens.table(file);
	}

	/** Advances over a string body, including complete expressions embedded in single-quoted strings. */
	function scanString(quote:Int):Bool {
		while (position < source.length) {
			var current = source.get(position++);
			if (current == "\\".code) {
				if (position < source.length)
					position++;
				continue;
			}
			if (quote == "'".code && current == "$".code && position < source.length
				&& source.get(position) == "{".code) {
				position++;
				if (!scanInterpolation())
					return false;
				continue;
			}
			if (current == quote)
				return true;
		}
		return false;
	}

	/** Advances to the matching interpolation brace while respecting nested lexical constructs. */
	function scanInterpolation():Bool {
		var depth = 1;
		while (position < source.length) {
			var current = source.get(position++);
			if (current == "\"".code || current == "'".code) {
				if (!scanString(current))
					return false;
				continue;
			}
			if (current == "/".code && position < source.length) {
				var next = source.get(position);
				if (next == "/".code) {
					position++;
					while (position < source.length && source.get(position) != "\n".code)
						position++;
					continue;
				}
				if (next == "*".code) {
					position++;
					while (position + 1 < source.length
						&& !(source.get(position) == "*".code && source.get(position + 1) == "/".code))
						position++;
					if (position + 1 >= source.length)
						return false;
					position += 2;
					continue;
				}
			}
			if (current == "{".code)
				depth++;
			else if (current == "}".code) {
				depth--;
				if (depth == 0)
					return true;
			}
		}
		return false;
	}

	inline function text(start:Int, end:Int):String
		return source.getString(start, end - start);

	/**
	 * Operator and punctuation texts, by their bytes packed into an Int: they are few and repeat in every file. One table per
	 * thread, so files lexed on several threads at once never write a shared map.
	 */
	@:processWide("one table of operator texts per thread: the text of a lexeme never changes, and only its own thread uses a table")
	static final operatorTables = new std.thread.ThreadLocal<Null<Map<Int, String>>>();

	final operators:Map<Int, String>;

	@:processWide("one table of identifier names per thread: a name's text never changes, and only its own thread uses a table")
	static final nameTables = new std.thread.ThreadLocal<Null<NameTable>>();

	@:processWide("one set of scratch columns per thread, cleared by each file it lexes and copied out")
	static final scratchColumns = new std.thread.ThreadLocal<Null<LexerColumns>>();

	final names:NameTable;

	/** The text of an operator token, shared by every token with the same bytes; longer texts are read as usual. */
	function operatorText(start:Int, end:Int):String {
		if (end - start > 3)
			return text(start, end);
		var key = end - start;
		for (index in start...end)
			key = (key << 8) | source.get(index);
		var known = operators.get(key);
		if (known != null)
			return known;
		var value = text(start, end);
		operators.set(key, value);
		return value;
	}

	static inline function utf8Width(code:Int):Int
		return code < 0xE0 ? 2 : code < 0xF0 ? 3 : 4;

	public static function keyword(text:String):TokenKind {
		return switch text {
			case "package": TokenKind.Package;
			case "import": TokenKind.Import;
			case "typedef": TokenKind.Typedef;
			case "class": TokenKind.Class;
			case "struct": TokenKind.Struct;
			case "interface": TokenKind.Interface;
			case "enum": TokenKind.Enum;
			case "extends": TokenKind.Extends;
			case "implements": TokenKind.Implements;
			case "public": TokenKind.Public;
			case "private": TokenKind.Private;
			case "static": TokenKind.Static;
			case "inline": TokenKind.Inline;
			case "final": TokenKind.Final;
			case "new": TokenKind.New;
			case "this": TokenKind.This;
			case "Void": TokenKind.Void;
			case "function": TokenKind.Function;
			case "var": TokenKind.Var;
			case "return": TokenKind.Return;
			case "defer": TokenKind.Defer;
			case "throw": TokenKind.Throw;
			case "try": TokenKind.Try;
			case "catch": TokenKind.Catch;
			case "if": TokenKind.If;
			case "else": TokenKind.Else;
			case "while": TokenKind.While;
			case "do": TokenKind.Do;
			case "for": TokenKind.For;
			case "in": TokenKind.In;
			case "break": TokenKind.Break;
			case "continue": TokenKind.Continue;
			case "switch": TokenKind.Switch;
			case "case": TokenKind.Case;
			case "default": TokenKind.Default;
			case "true": TokenKind.BoolTrue;
			case "false": TokenKind.BoolFalse;
			case "Int": TokenKind.TypeInt;
			case "Bool": TokenKind.TypeBool;
			case "Float": TokenKind.TypeFloat;
			case "String": TokenKind.TypeString;
			default: TokenKind.Identifier;
		}
	}

	static inline function isWhitespace(code:Int):Bool
		return code == " ".code || code == "\t".code || code == "\n".code || code == "\r".code;

	static inline function isDigit(code:Int):Bool
		return code >= "0".code && code <= "9".code;

	static inline function isAsciiLetter(code:Int):Bool
		return (code >= "A".code && code <= "Z".code) || (code >= "a".code && code <= "z".code);

	static inline function isIdentifierStart(code:Int):Bool
		return isAsciiLetter(code) || code == "_".code;

	static inline function isIdentifierPart(code:Int):Bool
		return isIdentifierStart(code) || isDigit(code);

	static inline function isHexDigit(code:Int):Bool
		return isDigit(code) || (code >= "A".code && code <= "F".code) || (code >= "a".code && code <= "f".code);

	static inline function isBinaryDigit(code:Int):Bool
		return code == "0".code || code == "1".code;

	static inline function isDigitForRadix(code:Int, radix:Int):Bool
		return radix == 16 ? isHexDigit(code) : radix == 2 ? isBinaryDigit(code) : isDigit(code);

	/** Scans a numeric digit run, accepting separators only between digits. */
	function scanNumericDigits(start:Int, radix:Int, initialDigit:Bool, requireDigit:Bool = false):Void {
		var count = initialDigit ? 1 : 0, previousDigit = initialDigit;
		while (position < source.length) {
			var code = source.get(position),
				digit = isDigitForRadix(code, radix);
			if (digit) {
				count++;
				previousDigit = true;
				position++;
			} else if (code == "_".code) {
				var nextIsDigit = position + 1 < source.length && isDigitForRadix(source.get(position + 1), radix);
				if (!previousDigit || !nextIsDigit)
					throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
						"Numeric separator must appear between digits",
						file.span(start, position + 1)));
				previousDigit = false;
				position++;
			} else
				break;
		}
		if (requireDigit && count == 0)
			throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR,
				radix == 16 ? "Hexadecimal literal requires at least one digit"
				: radix == 2 ? "Binary literal requires at least one digit"
				: "Exponent requires at least one digit", file.span(start, position)));
	}
}

/** The columns a file's tokens are lexed into, reused by the files lexed on one thread (`Lexer.tokenizeTable`). */
private class LexerColumns {
	public var borrowed = false;
	final kinds:Array<TokenKind> = [];
	final texts:Array<String> = [];
	final starts:Array<Int> = [];
	final ends:Array<Int> = [];

	public function new() {}

	public function clear():Void {
		kinds.truncate(0);
		texts.truncate(0);
		starts.truncate(0);
		ends.truncate(0);
	}

	public inline function add(kind:TokenKind, text:String, start:Int, end:Int):Void {
		kinds.push(kind);
		texts.push(text);
		starts.push(start);
		ends.push(end);
	}

	/** The rows as the table of `file`, each column copied at its length. */
	public function table(file:SourceFile):TokenTable
		return new TokenTable(file, kinds.copy(), texts.copy(), starts.copy(), ends.copy());

	/** The rows as a transient table over these columns directly, valid until this thread lexes another file. */
	public function borrowedTable(file:SourceFile):TokenTable
		return new TokenTable(file, kinds, texts, starts, ends);
}
