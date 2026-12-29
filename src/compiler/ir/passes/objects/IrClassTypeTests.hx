package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

import compiler.ir.Ir;

/**
 * Type tests through class ids (docs/design/INTERFACE_VALUES.md): in a build whose class ids are the program's
 * (`IrClassIdState.ofProgram`), a test of a value against a class or an interface the program declares, `__std_is_of_type`,
 * `__std_is_exact_type` or `__exception_matches` with a constant type, calls a helper made for that type instead of the runtime's test.
 * The helper reads the value's class id (`CLASS_ID`) and compares it: with one id for an exact test, with the range of a class's
 * subclasses (the ids number the class tree in preorder, `IrClassIds.numberClasses`), with the ranges of an interface's implementors.
 * A value with no id (-1: null, a number, an enum, a closure, or an object of a class the build numbered none for, such as one made
 * by reflection) takes the runtime's test, so every answer is the runtime's. A live HashLink session keeps the runtime's test
 * throughout (`IrPipeline.numbersClasses`): a reload hands it objects whose ids an earlier build gave. A session keeps each helper
 * with the ranges it was made from (`PLANS`), with the store, so a build whose ranges hold makes none again, after a restart too.
 */
class IrClassTypeTests extends IrFunctionPass {
	public static inline final STAGE = "class-type-tests";
	/** Each helper with the ranges it was made from, by the helper's name, kept with the store. */
	@:processWide("a contribution's declaration, only ever read")
	public static final PLANS = new compiler.ir.reuse.IrStageMemos.IrKeptKey<IrClassTypeTestPlan>("ir-type-test-plans",
		IrClassTypeTestPlan.same, IrClassTypeTestPlan.write, IrClassTypeTestPlan.read);

	public static inline final PREFIX = "$type-test:";
	public static inline final RANGE_PREFIX = "$type-test-range:";
	static inline final INSTANCE_CLASS_PREFIX = "$type-test:__std_is_of_type:class:";
	static inline final CATCH_CLASS_PREFIX = "$type-test:__exception_matches:class:";

	/** If `symbol` is a class-id helper for an instance or catch class test, returns the tested class name; else null. */
	public static function matchedClass(symbol:String):Null<String> {
		if (!StringTools.startsWith(symbol, PREFIX))
			return null;
		if (StringTools.startsWith(symbol, CATCH_CLASS_PREFIX))
			return symbol.removePrefix(CATCH_CLASS_PREFIX);
		if (StringTools.startsWith(symbol, INSTANCE_CLASS_PREFIX))
			return symbol.removePrefix(INSTANCE_CLASS_PREFIX);
		return null;
	}

	/** Whether `symbol` is the helper that tests a value, its first argument, against a class, its second, by a range of class ids. */
	public static function isRangeTest(symbol:String):Bool
		return symbol == RANGE_PREFIX + "__std_is_of_type" || symbol == RANGE_PREFIX + "__std_is_exact_type";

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

	/** Lower/upper bounds of a single-range class/interface type test (`-1` when not a single range). */
	static inline final RANGE_LOW = 1;
	static inline final RANGE_HIGH = 2;

	/** The runtime tests a helper stands for, by the helper kind: an instance test, a catch's, an exact test. */
	static final TESTS = ["__std_is_of_type", "__exception_matches", "__std_is_exact_type"];

	static inline final EXACT = 2;

	final objects:IrObjectTable;
	final interfaces:Map<String, IrInterface>;
	final index:IrProgramIndex;
	final classIds:Map<String, Int>;
	final subtrees:Map<String, IrClassRange>;
	final plans:Null<compiler.query.ComputedQueryKind<IrClassTypeTestPlan>>;
	final database:Null<compiler.query.QueryDatabase>;
	final builder:Null<IrBodyBuilder>;
	final made:Map<String, Bool> = [];
	final helpers:Array<IrFunction> = [];

	/**
	 * In a session (`memos`), a helper whose ranges hold is last build's own (`PLANS`); without, every run makes its helpers.
	 * `classIds` must be numbered from the tree (`IrClassIdState.subtrees`).
	 */
	public function new(index:IrProgramIndex, classIds:IrClassIdState, ?memos:compiler.ir.reuse.IrStageMemos,
			?builder:IrBodyBuilder) {
		this.index = index;
		objects = IrObjectTable.ofIndex(index);
		interfaces = index.interfacesByName();
		this.classIds = classIds.ids;
		var ranges = classIds.subtrees;
		if (ranges == null)
			throw new InternalError("Class type tests need the class ids of a numbered tree");
		subtrees = ranges;
		plans = memos == null ? null : PLANS.of(memos);
		database = memos == null ? null : memos.database;
		this.builder = builder;
	}

	/** Whether the run made any helper, which then reads `CLASS_ID`. */
	public function madeHelpers():Bool
		return helpers.length > 0;

	static function helperName(kind:Int, type:IrType):String
		return PREFIX + TESTS[kind] + ":" + switch type {
			case Obj(nameSym): var name = nameSym.name();
				"class:" + name;
			case Virtual(nameSym): var name = nameSym.name();
				"interface:" + name;
			default: throw new InternalError('No type test helper for ${compiler.ir.IrTypeIdentity.text(type)}');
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
			case Obj(nameSym): var name = nameSym.name();
				"class:" + name;
			case Virtual(nameSym): var name = nameSym.name();
				"interface:" + name;
			default: null;
		};

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		if (!fn.mayContain(IrOpcode.TypeValue) || !fn.mayContain(IrOpcode.Call))
			return 0;
		var body = fn.encodedBody();
		for (row in body.rows())
			if (testedType(body, row) != null)
				return 1;
		return 0;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameObjects = stage.sameObjects(index.objects());
		var sameInterfaces = stage.sameInterfaces(index.interfaces());
		return sameObjects && sameInterfaces;
	}

	/**
	 * A class the program declares, not a value and not a built-in one; an interface it declares that is not a value capability (those
	 * are the compiler's, which the runtime's test does not see either).
	 */
	override public function fact(kind:Int, key:String):Int {
		if (kind == RANGE_LOW || kind == RANGE_HIGH) {
			var exact = StringTools.startsWith(key, "exact:"),
				inner = exact ? key.removePrefix("exact:") : key,
				parts = inner.splitOnce(":") ?? {before: "", after: inner},
				name = parts.after;
			var type:Null<IrType> = switch parts.before {
				case "class": Obj(SymbolTable.intern(name));
				case "interface": Virtual(SymbolTable.intern(name));
				default: null;
			};
			if (type == null)
				return -1;
			var ranges = covered(classIds, subtrees, index, exact, type);
			return ranges.length == 2 ? (kind == RANGE_LOW ? ranges[0] : ranges[1]) : -1;
		}
		var parts = key.splitOnce(":") ?? {before: "", after: key}, name = parts.after;
		return switch parts.before {
			case "class":
				var object = objects.get(name);
				object != null && !object.isValue && !IrClassIds.BUILTIN_CLASSES.contains(name) ? 1 : 0;
			case "interface":
				interfaces.exists(name) ? 1 : 0;
			default: 0;
		};
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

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
					var rangeKey = kind == EXACT ? "exact:" + key : key,
						low = reader.read(RANGE_LOW, rangeKey),
						high = reader.read(RANGE_HIGH, rangeKey);
					if (body == null) {
						body = source.forEditing(IrBodyBuilder.worker());
						cursor = new IrBodyCursor(body);
					}
					var editing:IrBody = cast body, at:IrBodyCursor = cast cursor;
					if (low >= 0 && high > low) {
						var rangeHelper = RANGE_PREFIX + TESTS[kind];
						reader.request(kind, Void, rangeHelper);
						at.atPosition(block, row, editing.position(row));
						var lowVal = at.value("low", I32);
						at.emit(IrOpcode.ConstInt, lowVal, low, []);
						var highVal = at.value("high", I32);
						at.emit(IrOpcode.ConstInt, highVal, high, []);
						at.replace(block, row, IrOpcode.Call, IrSymbol.of(rangeHelper).id,
							[editing.operand(row, 0), editing.operand(row, 1), lowVal, highVal]);
					} else {
						reader.request(kind, type);
						at.replace(block, row, IrOpcode.Call, IrSymbol.of(helperName(kind, type)).id,
							[editing.operand(row, 0)]);
					}
				}
				row = next;
			}
		}
		return body == null ? fn : IrFunction.ofOwnedBody(body);
	}

	/** The helper of `kind` and `type`: last build's while its ranges hold (`holds`), so a body edit makes none again. */
	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (name != null && StringTools.startsWith(name, RANGE_PREFIX)) {
			if (made.exists(name))
				return;
			made.set(name, true);
			helpers.push(rangeHelperOf(name, kind));
			return;
		}
		var helper = helperName(kind, type);
		if (made.exists(helper))
			return;
		made.set(helper, true);
		var kept = plans,
			session = database,
			key = IrSymbol.of(helper).functionKey(),
			plan = kept == null ? null : kept.kept(key);
		if (plan == null || !holds(plan.ranges, kind, type)) {
			var ranges = rangesOf(kind, type);
			plan = new IrClassTypeTestPlan(ranges, helperOf(helper, kind, type, ranges));
		}
		if (kept != null && session != null)
			plan = kept.put(session, key, plan);
		helpers.push(plan.helper);
	}

	override public function finishAppends():Bool
		return true;

	/** The helpers asked for, after the functions; a plan no build asks for goes with the kind's sweep. */
	override public function finishAppended(functions:haxe.ds.ReadOnlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction>
		return helpers;

	static function provider(kind:Int, type:IrType):IrFunctionKind
		return Provider(type, ProviderOperations.detailed(ProviderOperation.ClassTypeTest, TESTS[kind]));

	function rangesOf(kind:Int, type:IrType):Array<Int>
		return covered(classIds, subtrees, index, kind == EXACT, type);

	/**
	 * The class ids `type` covers, as sorted half-open ranges flattened (`low, high, ...`): one class for an `exact` test, a class and the
	 * classes under it (one range in the preorder numbering, `subtrees`), or an interface's implementors. Empty for a type no class with
	 * an id is. Shared with the backends' runtime type tests, which answer for types no call names as a constant.
	 */
	public static function covered(classIds:Map<String, Int>, subtrees:Map<String, IrClassRange>, index:IrProgramIndex,
			exact:Bool,
			type:IrType):Array<Int> {
		var ranges:Array<Int> = [];
		switch type {
			case Obj(nameSym) if (exact): var name = nameSym.name();
				var id = classIds.get(name);
				if (id != null)
					ranges = [id, id + 1];
			case Obj(nameSym): var name = nameSym.name();
				var subtree = subtrees.get(name);
				if (subtree != null && subtree.first < subtree.end)
					ranges = [subtree.first, subtree.end];
			case Virtual(nameSym): var name = nameSym.name();
				var ids:Array<Int> = [];
				for (object in index.implementorsOf(name)) {
					var id = object.isValue ? null : classIds.get(object.name);
					if (id != null)
						ids.push(id);
				}
				ids.sort((left, right) -> left - right);
				for (id in ids) {
					var last = ranges.length;
					if (last > 0 && ranges[last - 1] == id)
						ranges[last - 1] = id + 1;
					else if (last == 0 || ranges[last - 1] < id) {
						ranges.push(id);
						ranges.push(id + 1);
					}
				}
			default:
		}
		return ranges;
	}

	/**
	 * Whether `ranges` are what `rangesOf` gives `type` in this build, without allocating: for an interface, every implementor's id lies
	 * in them and they cover no other.
	 */
	function holds(ranges:Array<Int>, kind:Int, type:IrType):Bool {
		switch type {
			case Obj(nameSym) if (kind == EXACT): var name = nameSym.name();
				var id = classIds.get(name);
				return id == null ? ranges.length == 0 : ranges.length == 2 && ranges[0] == id && ranges[1] == id + 1;
			case Obj(nameSym): var name = nameSym.name();
				var subtree = subtrees.get(name);
				return subtree == null || subtree.first == subtree.end ? ranges.length == 0 : ranges.length == 2
					&& ranges[0] == subtree.first && ranges[1] == subtree.end;
			case Virtual(nameSym): var name = nameSym.name();
				var covered = 0, matched = 0, at = 0;
				while (at < ranges.length) {
					covered += ranges[at + 1] - ranges[at];
					at += 2;
				}
				for (object in index.implementorsOf(name)) {
					var id = object.isValue ? null : classIds.get(object.name);
					if (id == null)
						continue;
					if (!inside(ranges, id))
						return false;
					matched++;
				}
				return matched == covered;
			default:
				return ranges.length == 0;
		}
	}

	/** Whether `id` lies in one of `ranges` (flattened, sorted). */
	static function inside(ranges:Array<Int>, id:Int):Bool {
		var low = 0, high = ranges.length >> 1;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (id < ranges[middle * 2])
				high = middle;
			else if (id >= ranges[middle * 2 + 1])
				low = middle + 1;
			else
				return true;
		}
		return false;
	}

	/**
	 * Shared helper for single-range class/interface type tests: avoids emitting a separate per-class wrapper
	 * function for every tested class while keeping the exact same `CLASS_ID` range check and fallback.
	 */
	function rangeHelperOf(name:String, kind:Int):IrFunction {
		var b = new IrBuilder(),
			value = b.argument("value", Dyn),
			typeVal = b.argument("type", TypeRef),
			low = b.argument("low", I32),
			high = b.argument("high", I32),
			id = b.call(CLASS_ID, [value], I32),
			numbered = b.createBlock(),
			unnumbered = b.createBlock(),
			below = b.createBlock(),
			from = b.createBlock(),
			inside = b.createBlock(),
			above = b.createBlock();
		b.branch(b.less(id, b.constInt(0)), unnumbered, numbered);
		b.select(unnumbered);
		b.returnValue(b.call(TESTS[kind], [value, typeVal], Bool));
		b.select(numbered);
		b.branch(b.less(id, low), below, from);
		b.select(below);
		b.returnValue(b.constBool(false));
		b.select(from);
		b.branch(b.less(id, high), inside, above);
		b.select(inside);
		b.returnValue(b.constBool(true));
		b.select(above);
		b.returnValue(b.constBool(false));
		return b.finish(name, Bool,
			Provider(Dyn, ProviderOperations.detailed(ProviderOperation.ClassRangeTest, TESTS[kind])));
	}

	/**
	 * The helper `name`: the value's class id against `ranges`, by binary search; the runtime's test (`TESTS[kind]`) for a value with
	 * none.
	 */
	function helperOf(name:String, kind:Int, type:IrType, ranges:Array<Int>):IrFunction {
		var b = new IrBuilder(),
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
		function search(low:Int, high:Int):Void {
			if (high - low == 1) {
				var below = b.createBlock(), from = b.createBlock(), inside = b.createBlock(), above = b.createBlock();
				b.branch(b.less(id, b.constInt(ranges[low * 2])), below, from);
				b.select(below);
				answer(false);
				b.select(from);
				b.branch(b.less(id, b.constInt(ranges[low * 2 + 1])), inside, above);
				b.select(inside);
				answer(true);
				b.select(above);
				answer(false);
				return;
			}
			var middle = (low + high) >> 1, left = b.createBlock(), right = b.createBlock();
			b.branch(b.less(id, b.constInt(ranges[middle * 2])), left, right);
			b.select(left);
			search(low, middle);
			b.select(right);
			search(middle, high);
		}
		if (ranges.length == 0)
			answer(false);
		else
			search(0, ranges.length >> 1);
		return b.finish(name, Bool, provider(kind, type));
	}
}

/** A type test helper and the ranges it was made from (`IrClassTypeTests.holds`). */
class IrClassTypeTestPlan {
	public final ranges:Array<Int>;
	public final helper:IrFunction;

	public function new(ranges:Array<Int>, helper:IrFunction) {
		this.ranges = ranges;
		this.helper = helper;
	}

	public static function same(left:IrClassTypeTestPlan, right:IrClassTypeTestPlan):Bool {
		if (left.helper != right.helper || left.ranges.length != right.ranges.length)
			return false;
		for (index in 0...left.ranges.length)
			if (left.ranges[index] != right.ranges[index])
				return false;
		return true;
	}

	/** Writes the ranges and the helper, which the store then holds. */
	public static function write(plan:IrClassTypeTestPlan, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(plan.ranges.length);
		for (bound in plan.ranges)
			output.int(bound);
		output.int(table.numberOf(plan.helper));
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrClassTypeTestPlan {
		var ranges = [for (_ in 0...input.int()) input.int()];
		return new IrClassTypeTestPlan(ranges, table.loadedAt(input.int()));
	}
}
