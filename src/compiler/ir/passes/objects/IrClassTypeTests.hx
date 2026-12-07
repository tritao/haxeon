package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.StdlibNames;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBodyCursor;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrFunction.IrFunctionKind;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.TypeKey;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

import compiler.ir.model.Ir;

/**
 * Type tests through class ids (docs/design/INTERFACE_VALUES.md): in a build whose class ids are the program's
 * (`IrClassIdState.ofProgram`), a test of a value against a class or an interface the program declares, `__std_is_of_type`,
 * `__std_is_exact_type` or `__exception_matches` with a constant type, calls a helper made for that type instead of the runtime's test.
 * The helper reads the value's class id (`CLASS_ID`) and compares it: with one id for an exact test, with the range of a class's
 * subclasses (the ids number the class tree in preorder, `IrClassIds.numberClasses`), with the ranges of an interface's implementors.
 * A value with no id (-1: null, a number, an enum, a closure, or an object of a class the build numbered none for, such as one made
 * by reflection) takes the runtime's test, so every answer is the runtime's. A live build keeps the runtime's test throughout: its
 * ids are its session's, and it can hold objects of another generation.
 */
@:nullSafety(Strict)
class IrClassTypeTests extends IrFunctionPass {
	public static inline final STAGE = "class-type-tests";
	public static inline final PREFIX = "$type-test:";

	/** The class id of a value, or -1 when it is no object of a class (null, a number, an enum, a closure); each backend lowers it. */
	public static inline final CLASS_ID = "__object_class_id";

	/** The declaration of `CLASS_ID`, which a program with type test helpers has. */
	public static final CLASS_ID_NATIVE:IrNative = {
		name: CLASS_ID,
		library: "haxeon_runtime",
		symbol: CLASS_ID,
		arguments: [Dyn],
		result: I32
	};

	/** The fact of a type, by `key`: whether a test of it takes a helper (1) or stays the runtime's (0). */
	static inline final ELIGIBLE = 0;

	/** The runtime tests a helper stands for, by the helper kind: an instance test, a catch's, an exact test. */
	static final TESTS = ["__std_is_of_type", "__exception_matches", "__std_is_exact_type"];

	static inline final EXACT = 2;

	final objects:Map<String, IrObject>;
	final interfaces:Map<String, IrInterface>;
	final index:IrProgramIndex;
	final classIds:Map<String, Int>;
	final builder:Null<IrBodyBuilder>;
	final made:Map<String, Bool> = [];
	final helpers:Array<IrFunction> = [];
	var children:Null<Map<String, Array<String>>> = null;

	public function new(index:IrProgramIndex, classIds:Map<String, Int>, ?builder:IrBodyBuilder) {
		this.index = index;
		objects = index.objectsByName();
		interfaces = index.interfacesByName();
		this.classIds = classIds;
		this.builder = builder;
	}

	/** Whether the run made any helper, which then reads `CLASS_ID`. */
	public function madeHelpers():Bool
		return helpers.length > 0;

	static function helperName(kind:Int, type:IrType):String
		return PREFIX + TESTS[kind] + ":" + switch type {
			case Obj(name): "class:" + name;
			case Virtual(name): "interface:" + name;
			default: throw new InternalError('No type test helper for ${Std.string(type)}');
		};

	static function kindOf(symbol:String):Int
		return TESTS.indexOf(symbol);

	/** The type a test row tests against, when it is a constant (`TypeValue`), else null. */
	static function testedType(body:IrBody, row:Int):Null<IrType> {
		if (body.opcode(row) != IrOpcode.Call || body.operandCount(row) != 2 || kindOf(body.symbol(row).name) < 0)
			return null;
		var defining = body.definingRow(body.operand(row, 1));
		return defining >= 0 && body.opcode(defining) == IrOpcode.TypeValue ? body.typeOperand(defining) : null;
	}

	static function keyOf(type:IrType):Null<String>
		return switch type {
			case Obj(name): "class:" + name;
			case Virtual(name): "interface:" + name;
			default: null;
		};

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody();
		for (row in body.rows())
			if (testedType(body, row) != null)
				return 1;
		return 0;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	/**
	 * A class the program declares, not a value and not a built-in one; an interface it declares that is not a value capability (those
	 * are the compiler's, which the runtime's test does not see either).
	 */
	override public function fact(kind:Int, key:String):Int {
		var colon = key.indexOf(":"), name = key.substr(colon + 1);
		return switch key.substr(0, colon) {
			case "class":
				var object = objects.get(name);
				object != null && !object.isValue && !IrClassIds.BUILTIN_CLASSES.contains(name) ? 1 : 0;
			case "interface":
				interfaces.exists(name) && !isValueCapability(name) ? 1 : 0;
			default: 0;
		};
	}

	static function isValueCapability(name:String):Bool
		return name == StdlibNames.EQUATABLE || name == StdlibNames.HASHABLE || name == StdlibNames.COMPARABLE
			|| name == StdlibNames.DIFFABLE;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		var source = fn.encodedBody(), body:Null<IrBody> = null, cursor:Null<IrBodyCursor> = null;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				var next = source.nextRow(row), type = testedType(source, row), key = type == null ? null : keyOf(type);
				var kind = type == null ? -1 : kindOf(source.symbol(row).name);
				// An exact test of an interface stays the runtime's: no class is one.
				if (type != null && key != null && !(kind == EXACT && type.match(Virtual(_)))
					&& reader.read(ELIGIBLE, key) == 1) {
					reader.request(kind, type);
					if (body == null) {
						body = source.forEditing(builder);
						cursor = new IrBodyCursor(body);
					}
					var editing:IrBody = cast body, at:IrBodyCursor = cast cursor;
					at.replace(block, row, IrOpcode.Call, IrSymbol.of(helperName(kind, type)).id,
						[editing.operand(row, 0)]);
				}
				row = next;
			}
		}
		return body == null ? fn : IrFunction.ofOwnedBody(body);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		var helper = helperName(kind, type);
		if (made.exists(helper))
			return;
		made.set(helper, true);
		helpers.push(helperOf(helper, kind, type));
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return helpers.length == 0 ? functions : functions.concat(helpers);

	static function provider(kind:Int, type:IrType):IrFunctionKind
		return Provider(TypeKey.of(type), ProviderOperations.detailed(ProviderOperation.ClassTypeTest, TESTS[kind]));

	/** The ids `type` covers, as sorted half-open ranges: a class's subclasses, an interface's implementors, or one class. */
	function rangesOf(kind:Int, type:IrType):Array<{low:Int, high:Int}> {
		var ids:Array<Int> = [];
		switch type {
			case Obj(name) if (kind == EXACT):
				var id = classIds.get(name);
				if (id != null)
					ids.push(id);
			case Obj(name):
				var pending = [name];
				while (pending.length > 0) {
					var current:String = cast pending.pop(),
						id = classIds.get(current),
						under = subclasses().get(current);
					if (id != null)
						ids.push(id);
					if (under != null)
						for (subclass in under)
							pending.push(subclass);
				}
			case Virtual(name):
				for (object in index.implementorsOf(name)) {
					var id = classIds.get(object.name);
					if (!object.isValue && id != null)
						ids.push(id);
				}
			default:
		}
		ids.sort((left, right) -> left - right);
		var ranges:Array<{low:Int, high:Int}> = [];
		for (id in ids) {
			var last = ranges.length == 0 ? null : ranges[ranges.length - 1];
			if (last != null && last.high == id)
				ranges[ranges.length - 1] = {low: last.low, high: id + 1};
			else if (last == null || last.high < id)
				ranges.push({low: id, high: id + 1});
		}
		return ranges;
	}

	function subclasses():Map<String, Array<String>> {
		var known = children;
		if (known != null)
			return known;
		var made:Map<String, Array<String>> = [];
		for (object in objects)
			if (!object.isValue && object.base != null) {
				var base:String = cast object.base, list = made.get(base);
				if (list == null)
					made.set(base, list = []);
				list.push(object.name);
			}
		children = made;
		return made;
	}

	/**
	 * The helper `name`: the value's class id against the ranges of `type`, by binary search; the runtime's test (`TESTS[kind]`) for a
	 * value with none.
	 */
	function helperOf(name:String, kind:Int, type:IrType):IrFunction {
		var ranges = rangesOf(kind, type),
			b = new IrBuilder(),
			value = b.argument("value", Dyn),
			id = b.call(CLASS_ID, [value], I32),
			numbered = b.createBlock(),
			unnumbered = b.createBlock();
		b.branch(b.less(id, b.constInt(0)), unnumbered, numbered);
		b.select(unnumbered);
		b.returnValue(b.call(TESTS[kind], [value, b.typeValue(type)], Bool));
		b.select(numbered);
		function answer(result:Bool):Void
			b.returnValue(b.constBool(result));
		if (ranges.length == 0) {
			answer(false);
			return b.finish(name, Bool, provider(kind, type));
		}
		function search(low:Int, high:Int):Void {
			if (high - low == 1) {
				var range = ranges[low],
					below = b.createBlock(),
					from = b.createBlock(),
					inside = b.createBlock(),
					above = b.createBlock();
				b.branch(b.less(id, b.constInt(range.low)), below, from);
				b.select(below);
				answer(false);
				b.select(from);
				b.branch(b.less(id, b.constInt(range.high)), inside, above);
				b.select(inside);
				answer(true);
				b.select(above);
				answer(false);
				return;
			}
			var middle = (low + high) >> 1, left = b.createBlock(), right = b.createBlock();
			b.branch(b.less(id, b.constInt(ranges[middle].low)), left, right);
			b.select(left);
			search(low, middle);
			b.select(right);
			search(middle, high);
		}
		search(0, ranges.length);
		return b.finish(name, Bool, provider(kind, type));
	}
}
