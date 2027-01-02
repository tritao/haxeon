package compiler.backend.hl.incremental;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrTypeIds;
import runtime.ValueText;

/**
 * Dense numbers for the questions lowering puts to the symbol tables and the function layout (`HlSymbolRequest`): one number per
 * question, whatever function or build asked it, so a lowered function keeps its requests as numbers, the distinct questions in
 * the order it first asked them and the answer each got (`HlLoweredFunction.requests`). Linking asks each
 * question at most once per build (`HlRequestAnswers`), so a function whose answers all stand costs an array read per request.
 *
 * The session keeps one, with the lowered functions (`HlFunctionQueries`); it only grows, so the copies of the session share it.
 */
class HlRequestKeys {
	/** Questions by number, as first asked: the index in them is the asker's answer, which another build may answer otherwise. */
	final requests:Array<HlSymbolRequest> = [];

	/** By number, which table the answer indexes (`HlRemap`), or `CHECK` for a position that must not move. */
	final tables:Array<Int> = [];

	final ints:Map<Int, Int> = [];
	final floats:Map<Int, Map<Int, Int>> = [];
	final strings:Map<String, Int> = [];
	final literals:Map<String, Int> = [];
	final functions:Map<String, Int> = [];
	final globals:Map<String, Int> = [];
	final interfaceTypes:Map<String, Int> = [];
	final fieldSlots:Map<String, Map<String, Int>> = [];
	final methodSlots:Map<String, Map<String, Int>> = [];
	final knownMethodSlots:Map<String, Map<String, Int>> = [];
	final enumValues:Map<String, Map<Int, Int>> = [];

	/**
	 * By type id, the number of the type's request (`TypeOf`) and of its reference's (`RefTo`), or -1: lowering asks one for every
	 * register, so finding it is an array read.
	 */
	final types:Array<Int> = [];

	final references:Array<Int> = [];

	/** The rare requests (`RuntimeHeader`, `NativeStorage`, `GlobalSlot`), by a text key. */
	final others:Map<String, Int> = [];

	/** By type id, the symbol table's key of the type (`HlSymbolTable.typeKey`), made when a type request first needs it. */
	final typeKeys:Array<Null<String>> = [];

	/** `seen[key]` is `recording` when the function being recorded asked `key` already. */
	final seen:Array<Int> = [];

	var recording = 0;

	public static inline final INTS = 0;
	public static inline final FLOATS = 1;
	public static inline final STRINGS = 2;
	public static inline final TYPES = 3;
	public static inline final GLOBALS = 4;
	public static inline final FUNCTIONS = 5;
	public static inline final CHECK = -1;

	public function new() {}

	public var count(get, never):Int;

	inline function get_count():Int
		return requests.length;

	public inline function request(key:Int):HlSymbolRequest
		return requests[key];

	public inline function table(key:Int):Int
		return tables[key];

	/** The symbol table's key of the type with id `type`, which a `TypeOf` or `RefTo` names. */
	public function typeKey(type:Int):String {
		var known = type < typeKeys.length ? typeKeys[type] : null;
		if (known == null) {
			known = internText(HlSymbolTable.typeKey(IrTypeIds.type(type)));
			if (type >= typeKeys.length)
				typeKeys.resize(type + 1);
			typeKeys[type] = known;
		}
		return known;
	}

	static inline function internText(text:String):String
		return SymbolTable.shared(text);

	/** Calls `visit` with the number of every request about a field or a method of the object `name`. */
	public function eachOfObject(name:String, visit:(Int) -> Void):Void
		for (slots in [fieldSlots, methodSlots, knownMethodSlots]) {
			var own = slots.get(name);
			if (own != null)
				for (key in own)
					visit(key);
		}

	/** The number of the request for the function `name`, or -1 when none asked it. */
	public function ofFunction(name:String):Int
		return functions.get(name) ?? -1;

	/** The number of the request for the static field `name` (`GlobalByName`), or -1 when none asked it. */
	public function ofGlobal(name:String):Int
		return globals.get(name) ?? -1;

	/** Starts recording a function's requests (`record`). */
	public function startFunction():Void
		recording++;

	/**
	 * Notes `request` for the function being recorded: appends its number and answer to `keys` and `answers` unless the function
	 * asked it already (asking again changes nothing, and the answer is the same).
	 */
	public function record(request:HlSymbolRequest, keys:Array<Int>, answers:Array<Int>):Void
		recordKey(keyOf(request), answerOf(request), keys, answers);

	/** `record` of `TypeOf(type, index)`, which lowering asks for every register: it makes the request only when it is new. */
	public function recordType(type:Int, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = byType(types, type);
		recordKey(key >= 0 ? key : keyOf(TypeOf(type, index)), index, keys, answers);
	}

	public function recordRefTo(type:Int, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = byType(references, type);
		recordKey(key >= 0 ? key : keyOf(RefTo(type, index)), index, keys, answers);
	}

	public function recordConstInt(value:Int, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = ints.get(value);
		recordKey(key != null ? key : keyOf(ConstInt(value, index)), index, keys, answers);
	}

	public function recordConstFloat(value:Float, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var bits = runtime.FloatBits.toInt64(value), key = getIntPair(floats, bits.low, bits.high);
		recordKey(key != null ? key : keyOf(ConstFloat(value, index)), index, keys, answers);
	}

	public function recordConstString(value:String, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = strings.get(value);
		recordKey(key != null ? key : keyOf(ConstString(value, index)), index, keys, answers);
	}

	public function recordInterfaceType(name:String, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = interfaceTypes.get(name);
		recordKey(key != null ? key : keyOf(InterfaceType(name, index)), index, keys, answers);
	}

	public function recordGlobalByName(name:String, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = globals.get(name);
		recordKey(key != null ? key : keyOf(GlobalByName(name, index)), index, keys, answers);
	}

	public function recordStringLiteral(value:String, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = literals.get(value);
		recordKey(key != null ? key : keyOf(StringLiteral(value, index)), index, keys, answers);
	}

	public function recordEnumValue(enumName:String, constructor:Int, index:Int, keys:Array<Int>,
			answers:Array<Int>):Void {
		var key = getStringIntPair(enumValues, enumName, constructor);
		recordKey(key != null ? key : keyOf(EnumValue(enumName, constructor, index)), index, keys, answers);
	}

	public function recordFunctionRef(name:String, index:Int, keys:Array<Int>, answers:Array<Int>):Void {
		var key = functions.get(name);
		recordKey(key != null ? key : keyOf(FunctionRef(name, index)), index, keys, answers);
	}

	public function recordFieldSlot(owner:String, name:String, index:Null<Int>, keys:Array<Int>,
			answers:Array<Int>):Void {
		var key = getStringPair(fieldSlots, owner, name);
		recordKey(key != null ? key : keyOf(FieldSlot(owner, name, index)),
			index == null ? HlRequestAnswers.NONE : index, keys, answers);
	}

	public function recordMethodSlot(typeName:String, name:String, slot:Int, keys:Array<Int>,
			answers:Array<Int>):Void {
		var key = getStringPair(methodSlots, typeName, name);
		recordKey(key != null ? key : keyOf(MethodSlot(typeName, name, slot)), slot, keys, answers);
	}

	public function recordMethodSlotKnown(typeName:String, name:String, answer:Int, keys:Array<Int>,
			answers:Array<Int>):Void {
		var key = getStringPair(knownMethodSlots, typeName, name);
		recordKey(key != null ? key : keyOf(MethodSlotKnown(typeName, name, answer)), answer, keys, answers);
	}

	function recordKey(key:Int, answer:Int, keys:Array<Int>, answers:Array<Int>):Void {
		if (seen[key] == recording)
			return;
		seen[key] = recording;
		keys.push(key);
		answers.push(answer);
	}

	/** The answer `request` recorded, as `HlRequestAnswers.answer` gives it. */
	static function answerOf(request:HlSymbolRequest):Int
		return switch request {
			case ConstInt(_, index) | ConstFloat(_, index) | ConstString(_, index) | TypeOf(_, index) | RefTo(_, index)
				| RuntimeHeader(_, index) | GlobalSlot(_, _, index) | GlobalByName(_, index) | StringLiteral(_, index)
				| EnumValue(_, _, index) | FunctionRef(_, index) | MethodSlot(_, _, index) | InterfaceType(_, index):
				index;
			case NativeStorage(_, _, index) | FieldSlot(_, _, index): index == null ? HlRequestAnswers.NONE : index;
			case MethodSlotKnown(_, _, answer): answer;
		};

	/** The number of `request`, given the first time it is asked. */
	public function keyOf(request:HlSymbolRequest):Int {
		var fallbackKey:Null<String> = null;
		var known:Null<Int> = switch request {
			case ConstInt(value, _): ints.get(value);
			case ConstFloat(value, _):
				var bits = runtime.FloatBits.toInt64(value);
				getIntPair(floats, bits.low, bits.high);
			case ConstString(value, _): strings.get(value);
			case TypeOf(type, _): byType(types, type);
			case RefTo(type, _): byType(references, type);
			case StringLiteral(value, _): literals.get(value);
			case GlobalByName(name, _): globals.get(name);
			case FunctionRef(name, _): functions.get(name);
			case InterfaceType(interfaceName, _): interfaceTypes.get(interfaceName);
			case FieldSlot(owner, name, _): getStringPair(fieldSlots, owner, name);
			case MethodSlot(typeName, name, _): getStringPair(methodSlots, typeName, name);
			case MethodSlotKnown(typeName, name, _): getStringPair(knownMethodSlots, typeName, name);
			case EnumValue(enumName, constructor, _): getStringIntPair(enumValues, enumName, constructor);
			default:
				fallbackKey = otherKey(request);
				others.get(fallbackKey);
		};
		if (known != null && known >= 0)
			return known;
		var key = requests.length;
		request = switch request {
			case ConstString(value, index): ConstString(internText(value), index);
			case StringLiteral(value, index): StringLiteral(internText(value), index);
			case GlobalByName(name, index): GlobalByName(SymbolTable.shared(name), index);
			case FunctionRef(name, index): FunctionRef(SymbolTable.shared(name), index);
			case InterfaceType(interfaceName, index): InterfaceType(SymbolTable.shared(interfaceName), index);
			case FieldSlot(owner, name, index):
				FieldSlot(SymbolTable.shared(owner), SymbolTable.shared(name), index);
			case MethodSlot(typeName, name, slot):
				MethodSlot(SymbolTable.shared(typeName), SymbolTable.shared(name), slot);
			case MethodSlotKnown(typeName, name, answer):
				MethodSlotKnown(SymbolTable.shared(typeName), SymbolTable.shared(name), answer);
			case EnumValue(enumName, constructor, index):
				EnumValue(SymbolTable.shared(enumName), constructor, index);
			case GlobalSlot(name, type, index):
				GlobalSlot(SymbolTable.shared(name), type, index);
			default: request;
		};
		requests.push(request);
		seen.push(0);
		switch request {
			case ConstInt(value, _): ints.set(value, key);
			case ConstFloat(value, _):
				var bits = runtime.FloatBits.toInt64(value);
				setIntPair(floats, bits.low, bits.high, key);
			case ConstString(value, _): strings.set(value, key);
			case TypeOf(type, _): setByType(types, type, key);
			case RefTo(type, _): setByType(references, type, key);
			case StringLiteral(value, _): literals.set(value, key);
			case GlobalByName(name, _): globals.set(name, key);
			case FunctionRef(name, _): functions.set(name, key);
			case InterfaceType(interfaceName, _): interfaceTypes.set(interfaceName, key);
			case FieldSlot(owner, name, _): setStringPair(fieldSlots, owner, name, key);
			case MethodSlot(typeName, name, _): setStringPair(methodSlots, typeName, name, key);
			case MethodSlotKnown(typeName, name, _): setStringPair(knownMethodSlots, typeName, name, key);
			case EnumValue(enumName, constructor, _): setStringIntPair(enumValues, enumName, constructor, key);
			default:
				if (fallbackKey != null)
					others.set(fallbackKey, key);
		}
		tables.push(switch request {
			case ConstInt(_, _): INTS;
			case ConstFloat(_, _): FLOATS;
			case ConstString(_, _): STRINGS;
			case TypeOf(_, _) | RefTo(_, _) | RuntimeHeader(_, _) | NativeStorage(_, _, _) | InterfaceType(_, _): TYPES;
			case GlobalSlot(_, _, _) | GlobalByName(_, _) | StringLiteral(_, _) | EnumValue(_, _, _): GLOBALS;
			case FunctionRef(_, _): FUNCTIONS;
			case FieldSlot(_, _, _) | MethodSlot(_, _, _) | MethodSlotKnown(_, _, _): CHECK;
		});
		return key;
	}

	static inline function byType(keys:Array<Int>, type:Int):Int
		return type < keys.length ? keys[type] : -1;

	static function setByType(keys:Array<Int>, type:Int, key:Int):Void {
		while (keys.length <= type)
			keys.push(-1);
		keys[type] = key;
	}

	static inline function getStringPair(outer:Map<String, Map<String, Int>>, first:String,
			second:String):Null<Int> {
		var inner = outer.get(first);
		return inner == null ? null : inner.get(second);
	}

	static function setStringPair(outer:Map<String, Map<String, Int>>, first:String, second:String, key:Int):Void {
		var inner = outer.get(first);
		if (inner == null) {
			inner = [];
			outer.set(first, inner);
		}
		inner.set(second, key);
	}

	static inline function getStringIntPair(outer:Map<String, Map<Int, Int>>, first:String,
			second:Int):Null<Int> {
		var inner = outer.get(first);
		return inner == null ? null : inner.get(second);
	}

	static function setStringIntPair(outer:Map<String, Map<Int, Int>>, first:String, second:Int, key:Int):Void {
		var inner = outer.get(first);
		if (inner == null) {
			inner = [];
			outer.set(first, inner);
		}
		inner.set(second, key);
	}

	static inline function getIntPair(outer:Map<Int, Map<Int, Int>>, first:Int, second:Int):Null<Int> {
		var inner = outer.get(first);
		return inner == null ? null : inner.get(second);
	}

	static function setIntPair(outer:Map<Int, Map<Int, Int>>, first:Int, second:Int, key:Int):Void {
		var inner = outer.get(first);
		if (inner == null) {
			inner = [];
			outer.set(first, inner);
		}
		inner.set(second, key);
	}

	static function otherKey(request:HlSymbolRequest):String
		return switch request {
			case RuntimeHeader(kind, _): "header\n" + ValueText.of(kind);
			case NativeStorage(type, layout,
				_): "storage\n" + compiler.ir.IrTypeIdentity.text(type) + "\n" + layout.size + "\n"
				+ layout.signed;
			case GlobalSlot(name, type, _): "global\n" + name + "\n" + compiler.ir.IrTypeIdentity.text(type);
			default: throw new InternalError('request ${ValueText.of(request)} has a key of its own');
		};
}
