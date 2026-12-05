package compiler.ir.text;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction.IrRetention;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrValueId;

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
@:nullSafety(Strict)
class IrText {
	public static function printModule(objects:Array<IrObject>, functions:Array<IrBody>):String {
		var text = new StringBuf();
		for (object in objects) {
			printObjectTo(text, object);
			text.add("\n");
		}
		for (index in 0...functions.length) {
			if (index > 0)
				text.add("\n");
			printBodyTo(text, functions[index]);
		}
		return text.toString();
	}

	public static function printBody(body:IrBody):String {
		var text = new StringBuf();
		printBodyTo(text, body);
		return text.toString();
	}

	public static function printType(type:IrType):String {
		var text = new StringBuf();
		typeTo(text, type);
		return text.toString();
	}

	/** The objects and functions of `text`; an `InternalError` naming the line when it is not the text form. */
	public static function parse(text:String):IrTextModule
		return new IrTextParser(text).module();

	static function printObjectTo(text:StringBuf, object:IrObject):Void {
		text.add("object ");
		text.add(name(object.name));
		if (object.isValue)
			text.add(" value");
		var layout = object.nativeLayout;
		if (layout != null) {
			text.add(" native(");
			text.add(quoted(layout.target));
			text.add(", " + layout.size + ", " + layout.alignment + ")");
		}
		var base = object.base;
		if (base != null)
			text.add(" extends " + name(base));
		if (object.interfaces.length > 0)
			text.add(" implements " + [for (entry in object.interfaces) name(entry)].join(", "));
		text.add(" {\n");
		for (field in object.fields) {
			text.add("  ");
			text.add(name(field.name));
			text.add(": ");
			typeTo(text, field.type);
			var native = field.nativeLayout;
			if (native != null)
				text.add(' native(${native.offset}, ${native.size}, ${native.alignment}, ${native.signed ? "signed" : "unsigned"}${native.inlineRecord ? ", inline" : ""})');
			var scalar = field.scalarStorage;
			if (scalar != null)
				text.add(' scalar(${scalar.size}, ${scalar.signed ? "signed" : "unsigned"})');
			var nullable = field.nullableScalarStorage;
			if (nullable != null)
				text.add(' nullableScalar(${nullable.size}, ${nullable.signed ? "signed" : "unsigned"})');
			text.add("\n");
		}
		for (method in object.methods)
			text.add("  method " + name(method.name) + " = @" + name(method.functionName.name) + "\n");
		text.add("}\n");
	}

	static function printBodyTo(text:StringBuf, body:IrBody):Void {
		text.add("function ");
		text.add(name(body.name));
		text.add("(");
		for (index in 0...body.argumentCount()) {
			if (index > 0)
				text.add(", ");
			defined(text, body, body.argument(index));
		}
		text.add("): ");
		typeTo(text, IrTypeIds.type(body.result));
		text.add(" {\n");
		for (block in 0...body.blockCount()) {
			text.add("b" + body.blockId(block) + ":\n");
			var row = body.firstRow(block);
			while (row >= 0) {
				text.add("  ");
				rowTo(text, body, row);
				text.add("\n");
				row = body.nextRow(row);
			}
		}
		text.add("}\n");
	}

	static function rowTo(text:StringBuf, body:IrBody, row:Int):Void {
		var output = body.output(row);
		if (output.exists()) {
			defined(text, body, output);
			text.add(" = ");
		}
		var opcode = body.opcode(row);
		text.add(opcode.name());
		for (index in 0...body.operandCount(row)) {
			text.add(index == 0 ? " %" : ", %");
			text.add((body.operand(row, index):Int));
		}
		var aux = body.aux(row);
		switch opcode.aux() {
			case Plain:
				if (aux != 0)
					text.add(" #" + aux);
			case FloatIndex:
				text.add(" " + float(body.float(row)));
			case StringIndex:
				text.add(" " + quoted(body.string(row)));
			case TypeId:
				text.add(" <");
				typeTo(text, body.typeOperand(row));
				text.add(">");
			case SymbolId:
				text.add(" @" + name(body.symbol(row).name));
			case SymbolFlag:
				text.add(" @" + name(IrSymbol.at(aux >> 1).name));
				if (aux & 1 != 0)
					text.add(" terminal");
			case IntRun:
				runTo(text, body, row, 0);
			case SymbolRun:
				text.add(" @" + name(IrSymbol.at(body.auxInt(row, 0)).name));
				runTo(text, body, row, 1);
		}
	}

	static function runTo(text:StringBuf, body:IrBody, row:Int, from:Int):Void {
		text.add(" [");
		for (index in from...body.runLength(row)) {
			if (index > from)
				text.add(", ");
			text.add(body.auxInt(row, index));
		}
		text.add("]");
	}

	static function defined(text:StringBuf, body:IrBody, value:IrValueId):Void {
		text.add("%" + (value:Int) + " " + name(body.valueName(value)) + ": ");
		typeTo(text, body.valueType(value));
	}

	static function typeTo(text:StringBuf, type:IrType):Void
		switch type {
			case Nullable(element):
				text.add("Nullable<");
				typeTo(text, element);
				text.add(">");
			case Array(element):
				text.add("Array<");
				typeTo(text, element);
				text.add(">");
			case Iterator(element):
				text.add("Iterator<");
				typeTo(text, element);
				text.add(">");
			case Enum(subject):
				text.add("Enum(" + name(subject) + ")");
			case EnumTag(subject):
				text.add("EnumTag(" + name(subject) + ")");
			case Obj(subject):
				text.add("Obj(" + name(subject) + ")");
			case Abstract(subject):
				text.add("Abstract(" + name(subject) + ")");
			case Virtual(subject):
				text.add("Virtual(" + name(subject) + ")");
			case Function(arguments, result):
				text.add("(");
				for (index in 0...arguments.length) {
					if (index > 0)
						text.add(", ");
					typeTo(text, arguments[index]);
				}
				text.add(") -> ");
				typeTo(text, result);
			default:
				text.add(IrTextParser.primitiveName(type));
		}

	/** A float as text that reads back as the same bits: its shortest decimal form when that does, else its bits. */
	static function float(value:Float):String {
		if (Math.isNaN(value))
			return "NaN";
		if (!Math.isFinite(value))
			return value > 0 ? "Infinity" : "-Infinity";
		var text = Std.string(value);
		if (Std.parseFloat(text) == value && !(value == 0 && 1 / value < 0))
			return text.indexOf(".") >= 0 || text.indexOf("e") >= 0 ? text : text + ".0";
		var bits = haxe.io.FPHelper.doubleToI64(value);
		return "bits(" + bits.high + ", " + bits.low + ")";
	}

	/** `text` as it is when it is a plain name (letters, digits, `_`, `.`, `$`, not starting with a digit), else quoted. */
	public static function name(text:String):String
		return IrTextParser.plainName(text) ? text : quoted(text);

	public static function quoted(text:String):String {
		var result = new StringBuf();
		result.add("\"");
		for (index in 0...text.length) {
			var code = StringTools.fastCodeAt(text, index);
			switch code {
				case "\"".code:
					result.add("\\\"");
				case "\\".code:
					result.add("\\\\");
				case "\n".code:
					result.add("\\n");
				case "\r".code:
					result.add("\\r");
				case "\t".code:
					result.add("\\t");
				default:
					if (code < 0x20)
						result.add("\\u" + StringTools.hex(code, 4));
					else
						result.addChar(code);
			}
		}
		result.add("\"");
		return result.toString();
	}
}

/** One line of the text, read token by token. */
@:nullSafety(Strict)
private class IrTextParser {
	static final PRIMITIVES:Array<IrType> = [
		Void, I32, I64, Bool, F32, F64, Bytes, I8, U8, I16, U16, U32, U64, RawPtr, ManagedBytes, Dyn, TypeRef
	];
	static final PRIMITIVE_NAMES = [
		"Void", "I32", "I64", "Bool", "F32", "F64", "Bytes", "I8", "U8", "I16", "U16", "U32", "U64", "RawPtr",
		"ManagedBytes", "Dyn", "TypeRef"
	];

	final lines:Array<String>;
	final builder = new IrBodyBuilder();
	var lineIndex = 0;
	var line = "";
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
			default: throw new InternalError("Not a primitive IR type");
		};

	public static function plainName(text:String):Bool {
		if (text.length == 0)
			return false;
		for (index in 0...text.length)
			if (!nameCode(StringTools.fastCodeAt(text, index), index == 0))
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
			at = 0;
			skipSpace();
			if (at < line.length && StringTools.fastCodeAt(line, at) != ";".code)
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
				native:Null<IrObjectFieldNativeLayout> = null,
				scalar:Null<IrScalarStorage> = null,
				nullable:Null<IrScalarStorage> = null;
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
			if (word("scalar"))
				scalar = storage();
			if (word("nullableScalar"))
				nullable = storage();
			endOfLine();
			fields.push(native == null && scalar == null && nullable == null ? {name: fieldName, type: type} : {
				name: fieldName,
				type: type,
				nativeLayout: native,
				scalarStorage: scalar,
				nullableScalarStorage: nullable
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

	function storage():IrScalarStorage {
		expect("(");
		var size = int();
		expect(",");
		var signed = signedness();
		expect(")");
		return {size: size, signed: signed};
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
			if (peek("b") && at + 1 < line.length && StringTools.fastCodeAt(line, at + 1) >= "0".code
				&& StringTools.fastCodeAt(line, at + 1) <= "9".code) {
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
			};
			endOfLine();
			builder.row(opcode, output, aux, where);
		}
		for (id in used)
			if (!defined.exists(id))
				throw new InternalError('IR text: function ${functionName} reads %$id, which nothing defines');
		return builder.finishAs(functionName, Ordinary, IrTypeIds.id(result), false, Reachable);
	}

	/** `%id name: type`, defined in the builder; its id. */
	function definition(defined:Map<Int, Bool>):Int {
		expect("%");
		var id = int();
		if (defined.exists(id))
			throw error('%$id is defined twice');
		defined.set(id, true);
		var valueName = nameToken();
		expect(":");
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
			case "Enum" | "EnumTag" | "Obj" | "Abstract" | "Virtual":
				expect("(");
				var subject = nameToken();
				expect(")");
				return switch head {
					case "Enum": Enum(subject);
					case "EnumTag": EnumTag(subject);
					case "Obj": Obj(subject);
					case "Abstract": Abstract(subject);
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
			return haxe.io.FPHelper.i64ToDouble(low, high);
		}
		var start = at;
		while (at < line.length && " ,)]".indexOf(line.charAt(at)) < 0)
			at++;
		var text = line.substring(start, at), value = Std.parseFloat(text);
		if (Math.isNaN(value))
			throw error('not a float: $text');
		return value;
	}

	function int():Int {
		skipSpace();
		var start = at;
		if (at < line.length && line.charAt(at) == "-")
			at++;
		while (at < line.length && StringTools.fastCodeAt(line, at) >= "0".code
			&& StringTools.fastCodeAt(line, at) <= "9".code)
			at++;
		var value = Std.parseInt(line.substring(start, at));
		return value == null ? throw error("expected an integer") : value;
	}

	function nameToken():String {
		skipSpace();
		return peek("\"") ? stringToken() : identifier();
	}

	function identifier():String {
		skipSpace();
		var start = at;
		while (at < line.length && nameCode(StringTools.fastCodeAt(line, at), at == start))
			at++;
		if (at == start)
			throw error("expected a name");
		return line.substring(start, at);
	}

	function stringToken():String {
		expect("\"");
		var result = new StringBuf();
		while (true) {
			if (at >= line.length)
				throw error("a string without its closing quote");
			var code = StringTools.fastCodeAt(line, at++);
			if (code == "\"".code)
				break;
			if (code != "\\".code) {
				result.addChar(code);
				continue;
			}
			var escaped = at < line.length ? line.charAt(at++) : "";
			switch escaped {
				case "n":
					result.add("\n");
				case "r":
					result.add("\r");
				case "t":
					result.add("\t");
				case "u":
					var value = Std.parseInt("0x" + line.substr(at, 4));
					if (value == null)
						throw error("a bad \\u escape");
					else
						result.addChar(value);
					at += 4;
				case "\"" | "\\":
					result.add(escaped);
				default:
					throw error('a bad escape \\$escaped');
			}
		}
		return result.toString();
	}

	/** Whether the line goes on with the word `text` (not followed by a name's letter), taking it if so. */
	function word(text:String):Bool {
		skipSpace();
		if (line.substr(at, text.length) != text)
			return false;
		var after = at + text.length;
		if (after < line.length && nameCode(StringTools.fastCodeAt(line, after), false))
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
		return line.substr(at, text.length) == text;
	}

	function take(text:String):Bool {
		if (!peek(text))
			return false;
		at += text.length;
		return true;
	}

	function expect(text:String):Void
		if (!take(text))
			throw error('expected $text');

	function endOfLine():Void {
		skipSpace();
		if (at < line.length)
			throw error("unexpected " + line.substr(at));
	}

	function skipSpace():Void
		while (at < line.length && (line.charAt(at) == " " || line.charAt(at) == "\t" || line.charAt(at) == "\r"))
			at++;

	function error(what:String):InternalError
		return new InternalError('IR text, line $lineIndex: $what');
}
