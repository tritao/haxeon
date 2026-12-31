package compiler.syntax;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import runtime.NumberText;

typedef ConditionalSource = {
	final text:String;
	final defines:Array<String>;

	/**
	 * The byte ranges of the branches left out, as start and end pairs in source order: code another configuration compiles,
	 * which `text` blanks. The directives' own lines are not in it.
	 */
	final inactive:Array<Int>;
}

private typedef ConditionalFrame = {
	final parentActive:Bool;
	var active:Bool;
	var matched:Bool;
	var sawElse:Bool;
}

/** An active `#error`: the source says it cannot be compiled with these defines. */
class ErrorDirective extends CompileError {}

/** Source-offset-preserving evaluation of Haxe conditional directives. */
class ConditionalCompilation {
	/** The defines `values` names (`NAME` or `NAME=VALUE`), by name; a define without a value is `"1"`. */
	public static function defineMap(values:Array<String>):Map<String, String> {
		var result:Map<String, String> = [];
		for (value in values) {
			var define = value.splitOnce("=");
			result.set(define == null ? value : define.before, define == null ? "1" : define.after);
		}
		return result;
	}

	/**
	 * Whether `file` stops itself with an active `#error` under `defines`: a module that says it is not available there.
	 * A malformed directive is no answer; it is reported when the module is parsed.
	 */
	public static function stops(file:SourceFile, defines:Map<String, String>):Bool {
		try {
			process(file, defines);
			return false;
		} catch (_:ErrorDirective) {
			return true;
		} catch (_:CompileError) {
			return false;
		}
	}

	/**
	 * `file`'s text with its inactive branches and directives blanked, offsets preserved, and the defines it tested. An
	 * active `#error` stops it when `errorDirectives` (a compile); a tool reading the text, as the formatter does, passes
	 * false and reads on.
	 */
	public static function process(file:SourceFile, defines:Map<String, String>,
			errorDirectives = true):ConditionalSource {
		if (!file.text.contains("#"))
			return {text: file.text, defines: [], inactive: []};
		var source = file.bytes,
			// The text with what is left out blanked in place, made at the first directive.
			output:Null<std.bytes.Bytes> = null,
			referenced:Map<String, Bool> = [],
			frames:Array<ConditionalFrame> = [],
			cursor = 0,
			scan = 0,
			inactive:Array<Int> = [],
			quote = 0,
			escaped = false,
			lineComment = false,
			blockComment = false;
		while (scan < source.length) {
			var code = source.get(scan),
				next = scan + 1 < source.length ? source.get(scan + 1) : -1;
			if (lineComment) {
				if (code == "\n".code)
					lineComment = false;
				scan++;
				continue;
			}
			if (blockComment) {
				if (code == "*".code && next == "/".code) {
					blockComment = false;
					scan += 2;
				} else
					scan++;
				continue;
			}
			if (quote != 0) {
				if (escaped)
					escaped = false;
				else if (code == "\\".code)
					escaped = true;
				else if (quote == "'".code && code == "$".code && next == "$".code) {
					scan += 2;
					continue;
				} else if (quote == "'".code && code == "$".code && next == "{".code) {
					scan = skipInterpolation(source, scan + 2);
					continue;
				} else if (code == quote)
					quote = 0;
				scan++;
				continue;
			}
			// A `#!` line at the very start of the file is skipped as Haxe skips it, so a script can name its interpreter.
			if ((code == "/".code && next == "/".code) || (scan == 0 && code == "#".code && next == "!".code)) {
				lineComment = true;
				scan += 2;
				continue;
			}
			if (code == "/".code && next == "*".code) {
				blockComment = true;
				scan += 2;
				continue;
			}
			if (code == "~".code && next == "/".code) {
				scan = skipRegex(source, scan + 2);
				continue;
			}
			if (code == "\"".code || code == "'".code) {
				quote = code;
				scan++;
				continue;
			}
			if (code != "#".code) {
				scan++;
				continue;
			}
			var nameStart = scan + 1, nameEnd = nameStart;
			while (nameEnd < source.length && isDirectiveLetter(source.get(nameEnd)))
				nameEnd++;
			var name = file.slice(nameStart, nameEnd);
			if (name != "if" && name != "elseif" && name != "else" && name != "end" && name != "error") {
				if (isLineDirective(source, scan))
					fail(file, scan, 'Unknown conditional directive #$name');
				scan++;
				continue;
			}
			var blanked = output;
			if (blanked == null)
				output = blanked = source.sub(0, source.length);
			if (!isActive(frames))
				leaveOut(blanked, cursor, scan, inactive);
			var directiveEnd = nameEnd;
			if (name == "if" || name == "elseif") {
				var lineEnd = findLineEnd(source, nameEnd),
					expression = file.slice(nameEnd, lineEnd),
					parser = new DefineExpression(expression, defines, referenced, file, nameEnd),
					condition = parser.parsePrefix();
				directiveEnd = nameEnd + parser.consumed();
				if (name == "if") {
					var parentActive = isActive(frames);
					frames.push({
						parentActive: parentActive,
						active: parentActive && condition,
						matched: condition,
						sawElse: false
					});
				} else {
					var frame = requireFrame(frames, file, scan, "#elseif");
					if (frame.sawElse)
						fail(file, scan, "#elseif after #else");
					frame.active = frame.parentActive && !frame.matched && condition;
					frame.matched = frame.matched || condition;
				}
			} else if (name == "else") {
				var frame = requireFrame(frames, file, scan, "#else");
				if (frame.sawElse)
					fail(file, scan, "Duplicate #else");
				frame.sawElse = true;
				frame.active = frame.parentActive && !frame.matched;
				frame.matched = true;
			} else if (name == "end") {
				requireFrame(frames, file, scan, "#end");
				frames.pop();
			} else {
				var lineEnd = findLineEnd(source, nameEnd);
				directiveEnd = lineEnd;
				if (errorDirectives && isActive(frames)) {
					var message = file.slice(nameEnd, lineEnd).trim();
					if (message.byteLength() >= 2
						&& ((message.startsWith("\"") && message.endsWith("\""))
						|| (message.startsWith("'") && message.endsWith("'"))))
						message = message.utf8Bytes().slice(1, message.byteLength() - 1);
					throw new ErrorDirective(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
						message == "" ? "#error" : message,
						file.span(scan, scan)));
				}
			}
			mask(blanked, scan, directiveEnd);
			cursor = directiveEnd;
			scan = directiveEnd;
		}
		// A `#` in a comment or string only: the text is the source's own.
		if (output == null)
			return {text: file.text, defines: [], inactive: []};
		if (!isActive(frames))
			leaveOut(output, cursor, source.length, inactive);
		if (frames.length > 0)
			fail(file, source.length, "Unclosed #if directive");
		var names = [for (name in referenced.keys()) name];
		std.Comparison.sort(names);
		return {text: output.getString(0, output.length), defines: names, inactive: inactive};
	}

	/** Byte extent of one directive, including an inline condition but excluding following Haxe code. */
	public static function directiveEnd(file:SourceFile, offset:Int):Int {
		var source = file.bytes;
		if (offset >= source.length || source.get(offset) != "#".code)
			return offset;
		var nameEnd = offset + 1;
		while (nameEnd < source.length && isDirectiveLetter(source.get(nameEnd)))
			nameEnd++;
		var name = file.slice(offset + 1, nameEnd);
		if (name == "else" || name == "end")
			return nameEnd;
		if (name == "error")
			return findLineEnd(source, nameEnd);
		if (name != "if" && name != "elseif")
			return offset;
		var expression = file.slice(nameEnd, findLineEnd(source, nameEnd)),
			parser = new DefineExpression(expression, [], [], file, nameEnd);
		parser.parsePrefix();
		var end = nameEnd + parser.consumed();
		while (end > nameEnd && (source.get(end - 1) == " ".code || source.get(end - 1) == "\t".code
			|| source.get(end - 1) == "\r".code))
			end--;
		return end;
	}

	static function isDirectiveLetter(code:Int):Bool
		return (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code);

	static function findLineEnd(source:std.bytes.Bytes, offset:Int):Int {
		while (offset < source.length && source.get(offset) != "\n".code)
			offset++;
		return offset;
	}

	static function isLineDirective(source:std.bytes.Bytes, offset:Int):Bool {
		var position = offset - 1;
		while (position >= 0 && source.get(position) != "\n".code) {
			var code = source.get(position);
			if (code != " ".code && code != "\t".code && code != "\r".code)
				return false;
			position--;
		}
		return true;
	}

	static function isActive(frames:Array<ConditionalFrame>):Bool
		return frames.length == 0 || frames[frames.length - 1].active;

	static function requireFrame(frames:Array<ConditionalFrame>, file:SourceFile, offset:Int,
			directive:String):ConditionalFrame {
		if (frames.length == 0)
			fail(file, offset, '$directive without #if');
		return frames[frames.length - 1];
	}

	/** `mask` for a branch left out, whose range it adds to `inactive`. */
	static function leaveOut(text:std.bytes.Bytes, start:Int, end:Int, inactive:Array<Int>):Void {
		if (end > start) {
			inactive.push(start);
			inactive.push(end);
		}
		mask(text, start, end);
	}

	/** Blanks every byte of `text` from `start` to `end` but the line breaks. */
	static function mask(text:std.bytes.Bytes, start:Int, end:Int):Void
		for (index in start...end) {
			var code = text.get(index);
			if (code != "\n".code && code != "\r".code)
				text.set(index, " ".code);
		}

	@:noReturn
	static function fail(file:SourceFile, offset:Int, message:String):Dynamic
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, file.span(offset, offset)));

	static function skipRegex(source:std.bytes.Bytes, index:Int):Int {
		var inClass = false, escaped = false;
		while (index < source.length) {
			var c = source.get(index++);
			if (escaped) {
				escaped = false;
				continue;
			}
			if (c == "\\".code) {
				escaped = true;
				continue;
			}
			if (c == "\n".code || c == "\r".code)
				return index;
			if (inClass) {
				if (c == "]".code)
					inClass = false;
			} else if (c == "[".code)
				inClass = true;
			else if (c == "/".code) {
				while (index < source.length && isDirectiveLetter(source.get(index)))
					index++;
				return index;
			}
		}
		return index;
	}

	static function skipInterpolation(source:std.bytes.Bytes, index:Int):Int {
		var depth = 1;
		while (index < source.length) {
			var c = source.get(index),
				next = index + 1 < source.length ? source.get(index + 1) : -1;
			if (c == "/".code && next == "/".code) {
				index += 2;
				while (index < source.length && source.get(index) != "\n".code)
					index++;
				continue;
			}
			if (c == "/".code && next == "*".code) {
				index += 2;
				while (index + 1 < source.length
					&& !(source.get(index) == "*".code && source.get(index + 1) == "/".code))
					index++;
				index = index + 2 <= source.length ? index + 2 : source.length;
				continue;
			}
			if (c == "~".code && next == "/".code) {
				index = skipRegex(source, index + 2);
				continue;
			}
			if (c == "\"".code || c == "'".code) {
				var q = c;
				index++;
				var esc = false;
				while (index < source.length) {
					var sc = source.get(index);
					var sn = index + 1 < source.length ? source.get(index + 1) : -1;
					if (esc) {
						esc = false;
						index++;
					} else if (sc == "\\".code) {
						esc = true;
						index++;
					} else if (q == "'".code && sc == "$".code && sn == "$".code) {
						index += 2;
					} else if (q == "'".code && sc == "$".code && sn == "{".code) {
						index = skipInterpolation(source, index + 2);
					} else if (sc == q) {
						index++;
						break;
					} else {
						index++;
					}
				}
				continue;
			}
			if (c == "{".code)
				depth++;
			else if (c == "}".code) {
				depth--;
				if (depth == 0)
					return index + 1;
			}
			index++;
		}
		return index;
	}
}

private class DefineExpression {
	final expression:String;
	final defines:Map<String, String>;
	final referenced:Map<String, Bool>;
	final file:SourceFile;
	final baseOffset:Int;
	var position = 0;

	public function new(expression:String, defines:Map<String, String>, referenced:Map<String, Bool>, file:SourceFile,
			baseOffset:Int) {
		this.expression = expression;
		this.defines = defines;
		this.referenced = referenced;
		this.file = file;
		this.baseOffset = baseOffset;
	}

	public function parsePrefix():Bool
		return parseOr();

	public function consumed():Int
		return position;

	function parseOr():Bool {
		var result = parseAnd();
		while (consume("||")) {
			var right = parseAnd();
			result = result || right;
		}
		return result;
	}

	function parseAnd():Bool {
		var result = parseUnary();
		while (consume("&&")) {
			var right = parseUnary();
			result = result && right;
		}
		return result;
	}

	function parseUnary():Bool {
		if (consume("!"))
			return !parseUnary();
		if (consume("(")) {
			var result = parseOr();
			if (!consume(")"))
				fail("Expected ) in conditional expression");
			return result;
		}
		var name = identifier();
		if (name.isEmpty())
			fail("Expected define name");
		referenced.set(name, true);
		var value = defines.get(name);
		for (operation in ["==", "!=", ">=", "<=", ">", "<"])
			if (consume(operation))
				return compare(value, scalar(), operation);
		return value != null && value != "0" && value.toLowerCase() != "false";
	}

	function scalar():String {
		skipWhitespace();
		var length = expression.byteLength();
		if (position >= length)
			fail("Expected conditional comparison value");
		var quote = expression.utf8Bytes().get(position);
		if (quote == '"'.code || quote == "'".code) {
			position++;
			var start = position;
			while (position < length && expression.utf8Bytes().get(position) != quote)
				position++;
			if (position >= length)
				fail("Unclosed conditional string value");
			var result = expression.utf8Bytes().slice(start, position);
			position++;
			return result;
		}
		var value = identifier();
		if (value.isEmpty())
			fail("Expected conditional comparison value");
		if (value == "version" && consume("(")) {
			var result = scalar();
			if (!consume(")"))
				fail("Expected ) after version value");
			return result;
		}
		var first = value.utf8Bytes().get(0);
		if (!(first >= "0".code && first <= "9".code))
			referenced.set(value, true);
		var defined = defines.get(value);
		return defined == null ? value : defined;
	}

	static function compare(actual:Null<String>, expected:String, operation:String):Bool {
		if (actual == null)
			return operation == "!=";
		var order = versionOrder(actual, expected);
		if (order == null)
			order = std.Comparison.compare(actual, expected);
		return switch operation {
			case "==": order == 0;
			case "!=": order != 0;
			case ">=": order >= 0;
			case "<=": order <= 0;
			case ">": order > 0;
			case "<": order < 0;
			default: false;
		};
	}

	static function versionOrder(left:String, right:String):Null<Int> {
		var leftParts = versionParts(left), rightParts = versionParts(right);
		if (leftParts == null || rightParts == null)
			return null;
		var length = leftParts.length > rightParts.length ? leftParts.length : rightParts.length;
		for (index in 0...length) {
			var leftPart = index < leftParts.length ? leftParts[index] : 0,
				rightPart = index < rightParts.length ? rightParts[index] : 0;
			if (leftPart != rightPart)
				return leftPart < rightPart ? -1 : 1;
		}
		return 0;
	}

	static function versionParts(value:String):Null<Array<Int>> {
		if (value.isEmpty())
			return null;
		var parts = value.split("."), result:Array<Int> = [];
		for (part in parts) {
			if (part.isEmpty())
				return null;
			for (index in 0...part.byteLength()) {
				var code = part.utf8Bytes().get(index);
				if (code < "0".code || code > "9".code)
					return null;
			}
			var number = NumberText.parseIntPrefix(part);
			if (number == null) // Too large for an Int.
				return null;
			result.push(number);
		}
		return result;
	}

	function identifier():String {
		skipWhitespace();
		var start = position;
		var length = expression.byteLength();
		while (position < length) {
			var code = expression.utf8Bytes().get(position);
			if (!((code >= "A".code && code <= "Z".code) || (code >= "a".code && code <= "z".code) || (code >= "0".code
				&& code <= "9".code) || code == "_".code
				|| code == ".".code))
				break;
			position++;
		}
		return expression.utf8Bytes().slice(start, position);
	}

	function consume(value:String):Bool {
		skipWhitespace();
		if (!expression.utf8Bytes().startsAt(position, value))
			return false;
		position += value.byteLength();
		return true;
	}

	function skipWhitespace():Void {
		var length = expression.byteLength();
		while (position < length && isSpace(expression.utf8Bytes().get(position)))
			position++;
	}

	/** A space, tab, line feed, vertical tab, form feed or carriage return. */
	static inline function isSpace(code:Int):Bool
		return code == " ".code || (code >= 9 && code <= 13);

	function fail(message:String):Dynamic {
		var offset = baseOffset + position;
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, file.span(offset, offset)));
	}
}
