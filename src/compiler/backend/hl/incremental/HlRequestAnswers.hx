package compiler.backend.hl.incremental;

/**
 * The answers one build's tables and function layout give the requests (`HlRequestKeys`), each worked out the first time a
 * function being relocated asks it. Asking a request adds what it names to the tables, as lowering does, so the tables hold
 * everything a kept function names.
 */
class HlRequestAnswers {
	/** The answer of a field without a slot, or of a native field with no narrow storage. */
	public static inline final NONE = -1;

	/** The answer of a function, a static field or a method the program does not have. */
	public static inline final GONE = -2;

	public final keys:HlRequestKeys;

	final symbols:HlSymbolTable;
	final functions:Map<String, Int>;
	final answered:Array<Bool>;
	final values:Array<Int>;

	/**
	 * With `continued`, the answers of a build whose tables `symbols` extends, with a function layout that goes on from its own:
	 * what it answered stays the answer but for what `refresh` finds (`HlLoweredTables`).
	 */
	public function new(keys:HlRequestKeys, symbols:HlSymbolTable, functions:Map<String, Int>,
			?continued:HlRequestAnswers) {
		this.keys = keys;
		this.symbols = symbols;
		this.functions = functions;
		answered = continued == null ? [] : continued.answered.copy();
		values = continued == null ? [] : continued.values.copy();
	}

	public inline function answer(key:Int):Int {
		if (key < answered.length && answered[key])
			return values[key];
		return answerSlow(key);
	}

	/** Returns the already-computed answer for `key` without mutating state (safe for concurrent read-only workers). */
	public inline function answeredValue(key:Int):Int
		return values[key];

	function answerSlow(key:Int):Int {
		var value = ask(keys.request(key));
		if (key >= answered.length) {
			answered.resize(keys.count);
			values.resize(keys.count);
		}
		answered[key] = true;
		values[key] = value;
		return value;
	}

	/**
	 * Asks again every request about the objects `objects`, which were defined again or are gone, and about the static fields
	 * `fields` and the functions `names`, which one of the two builds lacks. Returns, by its number, whether each request may have
	 * another answer than in the build these continue, or null when none may.
	 *
	 * A request that build never answered here counts as one that may: the function that made it while it was lowered recorded the
	 * answer itself (`HlLoweredFunction.requests`), which only relocating it again compares with this build's.
	 */
	public function refresh(objects:Array<String>, fields:Array<String>, names:Array<String>):Null<Array<Bool>> {
		var found:Null<Array<Bool>> = null;
		function again(key:Int):Void {
			if (key < 0)
				return;
			var known = key < answered.length && answered[key], now = ask(keys.request(key));
			if (known && now == values[key])
				return;
			if (key >= answered.length) {
				answered.resize(keys.count);
				values.resize(keys.count);
			}
			answered[key] = true;
			values[key] = now;
			var marks = found;
			if (marks == null) {
				marks = [];
				found = marks;
			}
			if (key >= marks.length)
				marks.resize(keys.count);
			marks[key] = true;
		}
		for (name in objects)
			keys.eachOfObject(name, again);
		for (name in fields)
			again(keys.ofGlobal(name));
		for (name in names)
			again(keys.ofFunction(name));
		return found;
	}

	/** Leaves `key` to be asked again when a function next has it: the tables no longer hold its answer. */
	public function forget(key:Int):Void
		if (key < answered.length)
			answered[key] = false;

	function ask(request:HlSymbolRequest):Int
		return switch request {
			case ConstInt(value, _): symbols.internInt(value);
			case ConstFloat(value, _): symbols.internFloat(value);
			case ConstString(value, _): symbols.internString(value);
			case TypeOf(type, _): symbols.internTypeId(type, keys.typeKey(type));
			case RefTo(type, _): symbols.internReferenceId(type, keys.typeKey(type));
			case RuntimeHeader(kind, _): symbols.internRuntimeHeader(kind);
			case NativeStorage(type, layout, _):
				var index = symbols.internNarrowStorage(type, layout);
				index == null ? NONE : index;
			case GlobalSlot(name, type, _): symbols.internGlobal(name, type);
			case GlobalByName(name, _): symbols.findGlobal(name) ?? GONE;
			case StringLiteral(value, _): symbols.internStringConstant(value);
			case EnumValue(enumName, constructor, _): symbols.internEnumConstant(enumName, constructor);
			case FunctionRef(name, _):
				var index = functions.get(name);
				index == null ? GONE : index;
			case FieldSlot(owner, name, _):
				var index = symbols.objectFieldIndex(owner, name);
				index == null ? NONE : index;
			case MethodSlot(typeName, name, _): symbols.objectMethodIndex(typeName, name) ?? GONE;
			case InterfaceType(interfaceName, _): symbols.interfaceType(interfaceName);
			case MethodSlotKnown(typeName, name, _): HlSymbolRequest.HlRemap.methodSlotAnswer(symbols, typeName, name);
		};
}
