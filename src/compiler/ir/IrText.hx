package compiler.ir;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction.IrRetention;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import runtime.NumberText;
import runtime.ValueText;
import std.text.Format;
import std.text.StringBuilder;

/** What a text holds (`IrText.parse`): its objects and its functions, in order. */
typedef IrTextModule = {
	final objects:Array<IrObject>;
	final functions:Array<IrBody>;
}

/**
 * The IR as text, for tests (docs/design/IR_CORE_COLUMNS.md, 6a): functions' bodies and the objects passes read, printed and
 * parsed, and printing what was parsed gives the same text. Line by line: an object or a function opens with a line that ends
 * in `{` and closes with a line that is `}`, a function's blocks are `bN:` lines and each row is a line. Lines that start with
 * `;` are comments. A function's kind, inline hint, retention, positions and debug bindings are not written; a parsed function
 * is `Ordinary`, `Reachable`, not inline, and its rows are at the position `generated("ir-text")`.
 */
class IrText {
	public static function printModule(objects:Array<IrObject>, functions:Array<IrBody>):String {
		var text = new StringBuilder();
		for (object in objects) {
			printObjectTo(text, object);
			text.append("\n");
		}
		for (index in 0...functions.length) {
			if (index > 0)
				text.append("\n");
			printBodyTo(text, functions[index]);
		}
		return text.toString();
	}

	public static function printBody(body:IrBody):String {
		var text = new StringBuilder();
		printBodyTo(text, body);
		return text.toString();
	}

	public static function printType(type:IrType):String {
		var text = new StringBuilder();
		typeTo(text, type);
		return text.toString();
	}

	/** The objects and functions of `text`; an `InternalError` naming the line when it is not the text form. */
	public static function parse(text:String):IrTextModule
		return new IrTextParser(text).module();

	static function printObjectTo(text:StringBuilder, object:IrObject):Void {
		text.append("object ");
		text.append(name(object.name));
		if (object.isValue)
			text.append(" value");
		var layout = object.nativeLayout;
		if (layout != null) {
			text.append(" native(");
			text.append(quoted(layout.target));
			text.append(", " + layout.size + ", " + layout.alignment + ")");
		}
		var base = object.base;
		if (base != null)
			text.append(" extends " + name(base));
		if (object.interfaces.length > 0)
			text.append(" implements " + [for (entry in object.interfaces) name(entry)].join(", "));
		text.append(" {\n");
		for (field in object.fields) {
			text.append("  ");
			text.append(name(field.name));
			text.append(": ");
			typeTo(text, field.type);
			var native = field.nativeLayout;
			if (native != null)
				text.append(' native(${native.offset}, ${native.size}, ${native.alignment}, ${native.signed ? "signed" : "unsigned"}${native.inlineRecord ? ", inline" : ""})');
			text.append("\n");
		}
		for (method in object.methods)
			text.append("  method " + name(method.name) + " = @" + name(method.functionName.name) + "\n");
		text.append("}\n");
	}

	static function printBodyTo(text:StringBuilder, body:IrBody):Void {
		text.append("function ");
		text.append(name(body.name));
		text.append("(");
		for (index in 0...body.argumentCount()) {
			if (index > 0)
				text.append(", ");
			defined(text, body, body.argument(index));
		}
		text.append("): ");
		typeTo(text, IrTypeIds.type(body.result));
		text.append(" {\n");
		for (block in 0...body.blockCount()) {
			text.append("b" + body.blockId(block) + ":\n");
			var row = body.firstRow(block);
			while (row >= 0) {
				text.append("  ");
				rowTo(text, body, row);
				text.append("\n");
				row = body.nextRow(row);
			}
		}
		text.append("}\n");
	}

	static function rowTo(text:StringBuilder, body:IrBody, row:Int):Void {
		var output = body.output(row);
		if (output.exists()) {
			defined(text, body, output);
			text.append(" = ");
		}
		var opcode = body.opcode(row);
		text.append(opcode.name());
		for (index in 0...body.operandCount(row)) {
			text.append(index == 0 ? " %" : ", %");
			text.append('${(body.operand(row, index):Int)}');
		}
		var aux = body.aux(row);
		switch opcode.aux() {
			case Plain:
				if (opcode == IrOpcode.FloatUnary) {
					var op:compiler.ir.IrOpcode.IrFloatUnaryOp = aux;
					text.append(" " + op.name());
				} else if (aux != 0)
					text.append(" #" + aux);
			case FloatIndex:
				text.append(" " + float(body.float(row)));
			case StringIndex:
				text.append(" " + quoted(body.string(row)));
			case TypeId:
				text.append(" <");
				typeTo(text, body.typeOperand(row));
				text.append(">");
			case SymbolId:
				text.append(" @" + name(body.symbol(row).name));
			case SymbolFlag:
				text.append(" @" + name(IrSymbol.at(aux >> 1).name));
				if (aux & 1 != 0)
					text.append(" terminal");
			case IntRun:
				runTo(text, body, row, 0);
			case SymbolRun:
				text.append(" @" + name(IrSymbol.at(body.auxInt(row, 0)).name));
				runTo(text, body, row, 1);
			case SymbolPair:
				text.append(" @" + name(IrSymbol.at(body.auxInt(row, 0)).name));
				text.append(" @" + name(IrSymbol.at(body.auxInt(row, 1)).name));
		}
	}

	static function runTo(text:StringBuilder, body:IrBody, row:Int, from:Int):Void {
		text.append(" [");
		for (index in from...body.runLength(row)) {
			if (index > from)
				text.append(", ");
			text.append('${body.auxInt(row, index)}');
		}
		text.append("]");
	}

	static function defined(text:StringBuilder, body:IrBody, value:IrValueId):Void {
		var valueName = body.valueName(value);
		text.append("%" + (value:Int) + (valueName == "" ? ": " : " " + name(valueName) + ": "));
		typeTo(text, body.valueType(value));
	}

	static function typeTo(text:StringBuilder, type:IrType):Void
		switch type {
			case Nullable(element):
				text.append("Nullable<");
				typeTo(text, element);
				text.append(">");
			case Array(element):
				text.append("Array<");
				typeTo(text, element);
				text.append(">");
			case Iterator(element):
				text.append("Iterator<");
				typeTo(text, element);
				text.append(">");
			case Enum(subject):
				text.append("Enum(" + name(subject.name()) + ")");
			case EnumTag(subject):
				text.append("EnumTag(" + name(subject.name()) + ")");
			case Obj(subject):
				text.append("Obj(" + name(subject.name()) + ")");
			case Abstract(subject):
				text.append("Abstract(" + name(subject.name()) + ")");
			case Virtual(subject):
				text.append("Virtual(" + name(subject.name()) + ")");
			case Structure(subject):
				text.append("Structure(" + name(subject.name()) + ")");
			case Function(arguments, result):
				text.append("(");
				for (index in 0...arguments.length) {
					if (index > 0)
						text.append(", ");
					typeTo(text, arguments[index]);
				}
				text.append(") -> ");
				typeTo(text, result);
			default:
				text.append(IrTextParser.primitiveName(type));
		}

	/** A float as text that reads back as the same bits: its shortest decimal form when that does, else its bits. */
	static function float(value:Float):String {
		if (Math.isNaN(value))
			return "NaN";
		if (!Math.isFinite(value))
			return value > 0 ? "Infinity" : "-Infinity";
		var text = ValueText.of(value);
		if (NumberText.parseFloat(text) == value && !(value == 0 && 1 / value < 0))
			return text.contains(".") || text.contains("e") ? text : text + ".0";
		var bits = runtime.FloatBits.toInt64(value);
		return "bits(" + bits.high + ", " + bits.low + ")";
	}

	/** `text` as it is when it is a plain name (letters, digits, `_`, `.`, `$`, not starting with a digit), else quoted. */
	public static function name(text:String):String
		return IrTextParser.plainName(text) ? text : quoted(text);

	public static function quoted(text:String):String {
		var result = new StringBuilder();
		result.append("\"");
		for (code in text.codePoints()) {
			switch code {
				case "\"".code:
					result.append("\\\"");
				case "\\".code:
					result.append("\\\\");
				case "\n".code:
					result.append("\\n");
				case "\r".code:
					result.append("\\r");
				case "\t".code:
					result.append("\\t");
				default:
					if (code < 0x20)
						result.append("\\u" + Format.hex(code, 4).toUpperCase());
					else
						result.appendChar(code);
			}
		}
		result.append("\"");
		return result.toString();
	}
}

/** One line of the text, read token by token. */
private class IrTextParser {
	static final PRIMITIVES:Array<IrType> = [
		Void, I32, I64, Bool, F32, F64, Bytes, I8, U8, I16, U16, U32, U64, RawPtr, ManagedBytes, Dyn, TypeRef, SharedRef
	];
	static final PRIMITIVE_NAMES = [
		"Void", "I32", "I64", "Bool", "F32", "F64", "Bytes", "I8", "U8", "I16", "U16", "U32", "U64", "RawPtr",
		"ManagedBytes", "Dyn", "TypeRef", "SharedRef"
	];

	final lines:Array<String>;
	final builder = new IrBodyBuilder();
	var lineIndex = 0;
	var line = "";
	/** `line`'s UTF-8 bytes; `at` counts in them. */
	var bytes = "".utf8Bytes();
	var at = 0;

	public function new(text:String)
		lines = text.split("\n");

	public static function primitiveName(type:IrType):String
		return switch type {
			case Void: "Void";
			case I32: "I32";
			case I64: "I64";
			case Bool: "Bool";
			case F32: "F32";
			case F64: "F64";
			case Bytes: "Bytes";
			case I8: "I8";
			case U8: "U8";
			case I16: "I16";
			case U16: "U16";
			case U32: "U32";
			case U64: "U64";
			case RawPtr: "RawPtr";
			case ManagedBytes: "ManagedBytes";
			case Dyn: "Dyn";
			case TypeRef: "TypeRef";
			case SharedRef: "SharedRef";
			default: throw new InternalError("Not a primitive IR type");
		};

	public static function plainName(text:String):Bool {
		if (text.isEmpty())
			return false;
		var bytes = text.utf8Bytes();
		for (index in 0...bytes.length)
			if (!nameCode(bytes.get(index), index == 0))
				return false;
		return true;
	}

	static function nameCode(code:Int, first:Bool):Bool
		return (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code) || code == "_".code
			|| code == "$".code || (!first && ((code >= "0".code && code <= "9".code) || code == ".".code));

	public function module():IrTextModule {
		var objects:Array<IrObject> = [], functions:Array<IrBody> = [];
		while (nextLine()) {
			if (word("object"))
				objects.push(object());
			else if (word("function"))
				functions.push(body());
			else
				throw error("expected an object or a function");
		}
		return {objects: objects, functions: functions};
	}

	/** Moves to the next line with something on it; false at the end. */
	function nextLine():Bool {
		while (lineIndex < lines.length) {
			line = lines[lineIndex++];
			bytes = line.utf8Bytes();
			at = 0;
			skipSpace();
			if (at < bytes.length && bytes.get(at) != ";".code)
				return true;
		}
		return false;
	}

	function object():IrObject {
		var objectName = nameToken(),
			isValue = word("value"),
			layout:Null<IrObjectNativeLayout> = null,
			base:Null<String> = null,
			interfaces:Array<String> = [];
		if (word("native")) {
			expect("(");
			var target = stringToken();
			expect(",");
			var size = int();
			expect(",");
			var alignment = int();
			expect(")");
			layout = {target: target, size: size, alignment: alignment};
		}
		if (word("extends"))
			base = nameToken();
		if (word("implements")) {
			interfaces.push(nameToken());
			while (take(","))
				interfaces.push(nameToken());
		}
		expect("{");
		endOfLine();
		var fields:Array<IrObjectField> = [], methods:Array<IrObjectMethod> = [];
		while (true) {
			if (!nextLine())
				throw error("an object without its closing }");
			if (take("}")) {
				endOfLine();
				break;
			}
			if (word("method")) {
				var method = nameToken();
				expect("=");
				expect("@");
				methods.push({name: method, functionName: IrSymbol.of(nameToken())});
				endOfLine();
				continue;
			}
			var fieldName = nameToken();
			expect(":");
			var type = this.type(),
				native:Null<IrObjectFieldNativeLayout> = null;
			if (word("native")) {
				expect("(");
				var offset = int();
				expect(",");
				var size = int();
				expect(",");
				var alignment = int();
				expect(",");
				var signed = signedness();
				var inlineRecord = take(",") && expectWord("inline");
				expect(")");
				native = {
					offset: offset,
					size: size,
					alignment: alignment,
					signed: signed,
					inlineRecord: inlineRecord
				};
			}
			endOfLine();
			fields.push(native == null ? {name: fieldName, type: type} : {
				name: fieldName,
				type: type,
				nativeLayout: native
			});
		}
		return {
			name: objectName,
			isValue: isValue,
			nativeLayout: layout,
			base: base,
			interfaces: interfaces,
			fields: fields,
			methods: methods
		};
	}

	function signedness():Bool {
		if (word("signed"))
			return true;
		if (word("unsigned"))
			return false;
		throw error("expected signed or unsigned");
	}

	function body():IrBody {
		builder.reset();
		var functionName = nameToken(), defined:Map<Int, Bool> = [], used:Array<Int> = [];
		expect("(");
		if (!take(")")) {
			do {
				var id = definition(defined);
				builder.addArgument(IrValueId.of(id));
			} while (take(","));
			expect(")");
		}
		expect(":");
		var result = type();
		expect("{");
		endOfLine();
		var where = IrPosition.generated("ir-text"), blocks = 0;
		while (true) {
			if (!nextLine())
				throw error("a function without its closing }");
			if (take("}")) {
				endOfLine();
				break;
			}
			if (peek("b") && at + 1 < bytes.length && bytes.get(at + 1) >= "0".code && bytes.get(at + 1) <= "9".code) {
				at++;
				var id = int();
				expect(":");
				endOfLine();
				builder.beginBlock(id);
				blocks++;
				continue;
			}
			if (blocks == 0)
				throw error("a row before the first block");
			var output = -1;
			if (peek("%")) {
				output = definition(defined);
				expect("=");
			}
			var opcode = opcodeToken();
			if (peek("%")) {
				do {
					expect("%");
					var id = int();
					used.push(id);
					builder.operandId(IrValueId.of(id));
				} while (take(","));
			}
			var aux = switch opcode.aux() {
				case Plain:
					take("#") ? int() : 0;
				case FloatIndex:
					builder.float(floatToken());
				case StringIndex:
					builder.string(stringToken());
				case TypeId:
					expect("<");
					var operand = type();
					expect(">");
					IrTypeIds.id(operand);
				case SymbolId:
					expect("@");
					IrSymbol.of(nameToken()).id;
				case SymbolFlag:
					expect("@");
					var symbol = IrSymbol.of(nameToken()).id;
					(symbol << 1) | (word("terminal") ? 1 : 0);
				case IntRun:
					var start = builder.poolStart();
					intRun();
					start;
				case SymbolRun:
					expect("@");
					var start = builder.int(IrSymbol.of(nameToken()).id);
					intRun();
					start;
				case SymbolPair:
					expect("@");
					var start = builder.int(IrSymbol.of(nameToken()).id);
					expect("@");
					builder.int(IrSymbol.of(nameToken()).id);
					start;
			};
			endOfLine();
			builder.row(opcode, output, aux, where);
		}
		for (id in used)
			if (!defined.exists(id))
				throw new InternalError('IR text: function ${functionName} reads %$id, which nothing defines');
		return builder.finishAs(functionName, Ordinary, IrTypeIds.id(result), false, Reachable);
	}

	/** `%id name: type`, or `%id: type` for a temporary, defined in the builder; its id. */
	function definition(defined:Map<Int, Bool>):Int {
		expect("%");
		var id = int();
		if (defined.exists(id))
			throw error('%$id is defined twice');
		defined.set(id, true);
		var valueName = "";
		if (!take(":")) {
			valueName = nameToken();
			expect(":");
		}
		builder.defineValue(IrValueId.of(id), valueName, IrTypeIds.id(type()));
		return id;
	}

	function intRun():Void {
		expect("[");
		if (!take("]")) {
			do builder.int(int()) while (take(","));
			expect("]");
		}
	}

	function opcodeToken():IrOpcode {
		var text = identifier();
		for (code in 0...IrOpcode.COUNT)
			if ((code:IrOpcode).name() == text)
				return code;
		throw error('no opcode $text');
	}

	function type():IrType {
		if (take("(")) {
			var arguments:Array<IrType> = [];
			if (!take(")")) {
				do arguments.push(type()) while (take(","));
				expect(")");
			}
			expect("->");
			return Function(arguments, type());
		}
		var head = identifier();
		switch head {
			case "Nullable" | "Array" | "Iterator":
				expect("<");
				var element = type();
				expect(">");
				return head == "Nullable" ? Nullable(element) : head == "Array" ? Array(element) : Iterator(element);
			case "Enum" | "EnumTag" | "Obj" | "Abstract" | "Virtual" | "Structure":
				expect("(");
				var subject = SymbolTable.intern(nameToken());
				expect(")");
				return switch head {
					case "Enum": Enum(subject);
					case "EnumTag": EnumTag(subject);
					case "Obj": Obj(subject);
					case "Abstract": Abstract(subject);
					case "Structure": Structure(subject);
					default: Virtual(subject);
				};
			default:
				var index = PRIMITIVE_NAMES.indexOf(head);
				if (index < 0)
					throw error('no type $head');
				return PRIMITIVES[index];
		}
	}

	function floatToken():Float {
		skipSpace();
		if (word("NaN"))
			return Math.NaN;
		if (word("Infinity"))
			return Math.POSITIVE_INFINITY;
		if (take("-Infinity"))
			return Math.NEGATIVE_INFINITY;
		if (word("bits")) {
			expect("(");
			var high = int();
			expect(",");
			var low = int();
			expect(")");
			return runtime.FloatBits.fromInt64(std.Int64.make(high, low));
		}
		var start = at;
		while (at < bytes.length) {
			var code = bytes.get(at);
			if (code == " ".code || code == ",".code || code == ")".code || code == "]".code)
				break;
			at++;
		}
		var text = cut(start, at), value = NumberText.parseFloat(text);
		if (Math.isNaN(value))
			throw error('not a float: $text');
		return value;
	}

	function int():Int {
		skipSpace();
		var start = at;
		if (at < bytes.length && bytes.get(at) == "-".code)
			at++;
		while (at < bytes.length && bytes.get(at) >= "0".code && bytes.get(at) <= "9".code)
			at++;
		var value = NumberText.parseIntPrefix(cut(start, at));
		return value == null ? throw error("expected an integer") : value;
	}

	function nameToken():String {
		skipSpace();
		return peek("\"") ? stringToken() : identifier();
	}

	function identifier():String {
		skipSpace();
		var start = at;
		while (at < bytes.length && nameCode(bytes.get(at), at == start))
			at++;
		if (at == start)
			throw error("expected a name");
		return cut(start, at);
	}

	function stringToken():String {
		expect("\"");
		var result = new StringBuilder();
		// The bytes from `run` are not yet appended: text is appended by whole runs, never byte by byte.
		var run = at;
		while (true) {
			if (at >= bytes.length)
				throw error("a string without its closing quote");
			var code = bytes.get(at++);
			if (code != "\"".code && code != "\\".code)
				continue;
			result.append(cut(run, at - 1));
			if (code == "\"".code)
				break;
			var escaped = at < bytes.length ? bytes.get(at++) : -1;
			switch escaped {
				case "n".code:
					result.append("\n");
				case "r".code:
					result.append("\r");
				case "t".code:
					result.append("\t");
				case "u".code:
					var digits = new StringBuilder();
					for (index in at...at + 4) {
						if (index >= bytes.length || bytes.get(index) >= 0x80)
							break;
						digits.appendChar(bytes.get(index));
					}
					var value = NumberText.parseIntPrefix("0x" + digits.toString());
					if (value == null)
						throw error("a bad \\u escape");
					else
						result.appendChar(value);
					at += 4;
				case "\"".code | "\\".code:
					result.appendChar(escaped);
				default:
					throw error('a bad escape \\${escaped < 0 ? "" : String.fromCharCode(escaped)}');
			}
			run = at;
		}
		return result.toString();
	}

	/** Whether the line goes on with the word `text` (not followed by a name's letter), taking it if so. */
	function word(text:String):Bool {
		skipSpace();
		if (!follows(text))
			return false;
		var after = at + text.byteLength();
		if (after < bytes.length && nameCode(bytes.get(after), false))
			return false;
		at = after;
		return true;
	}

	function expectWord(text:String):Bool {
		if (!word(text))
			throw error('expected $text');
		return true;
	}

	function peek(text:String):Bool {
		skipSpace();
		return follows(text);
	}

	/** Whether the bytes at `at` are `text`'s. */
	function follows(text:String):Bool {
		var expected = text.utf8Bytes();
		if (at + expected.length > bytes.length)
			return false;
		for (index in 0...expected.length)
			if (bytes.get(at + index) != expected.get(index))
				return false;
		return true;
	}

	/** The line's text from byte `from` to byte `to`, both between code points. */
	function cut(from:Int, to:Int):String
		return line.slice(bytes.textIndex(from), bytes.textIndex(to));

	function take(text:String):Bool {
		if (!peek(text))
			return false;
		at += text.byteLength();
		return true;
	}

	function expect(text:String):Void
		if (!take(text))
			throw error('expected $text');

	function endOfLine():Void {
		skipSpace();
		if (at < bytes.length)
			throw error("unexpected " + line.slice(bytes.textIndex(at)));
	}

	function skipSpace():Void
		while (at < bytes.length
			&& (bytes.get(at) == " ".code || bytes.get(at) == "\t".code || bytes.get(at) == "\r".code))
			at++;

	function error(what:String):InternalError
		return new InternalError('IR text, line $lineIndex: $what');
}
