package compiler.ir.passes.objects;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.StdlibNames;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFieldStorage;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrValueId;
import compiler.ir.model.TypeKey;
import compiler.ir.names.IrRuntimeFailure;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Structure field access (docs/design/STRUCTURE_VALUES.md). IR generation writes a field of a structure value as one row,
 * `StructureGet` or `StructureSet`: when the object is exactly the record of the shape, which a literal makes, the field is read or
 * written in place; any other object, one `Dynamic` became the structure as or one kept across a reload, goes through the reader or
 * writer of the field's type, which fails on null and reads or writes the field by name as a `Dynamic` access does. HashLink keeps
 * the row to the end (`HlInstruction.StructGet`, one VM instruction; HL/C writes the test in C).
 *
 * IR generation binds each access to its reader or writer (`symbol`). This pass is the readers stage: it asks for the reader or writer of every access, before the checked casts are lowered so that
 * of each is lowered with the rest, and demotes (`IrStructureDemotion`) the accesses to fields the record does not declare as one
 * slot of their own type (`declaredPlain`). A stage that later changes how a record stores a field demotes the accesses to it
 * itself (`IrInlineEnumLowering`). The Wasm backend, which has no instruction for an access, runs it again over every access
 * (`demotesAll`), making any reader or writer the program lacks, as IR no pipeline ran on (a backend's portable input) has none.
 *
 * The readers and writers (`$structure:get:T`, `$structure:set:T`) are one per field type (`request`), made from their name.
 * Per function (`IrFunctionPass`): a rewrite depends on the function alone and the record declarations, which do not change
 * within a build.
 */
@:nullSafety(Strict)
class IrStructureAccess extends IrFunctionPass {
	public static inline final STAGE = "structure-readers";

	public static inline final LATE_STAGE = "structure-access";

	/** The helper kinds a rewrite asks for: the reader or the writer of a field type. */
	static inline final READ = 0;

	static inline final WRITE = 1;

	/** The kind of the stage's facts: how a shape's record stores a field, keyed `shape\u0001field`. */
	static inline final FIELD_STORAGE = 0;

	static inline final PREFIX = "$structure:";

	static final REWRITES = [IrOpcode.StructureGet, IrOpcode.StructureSet];

	/** The objects as the stage was given them, which its facts are computed from (`factsUnchanged`). */
	final objectList:Array<IrObject>;

	var objectMap:Null<Map<String, IrObject>> = null;
	var objectTable:Null<IrObjectTable> = null;
	final stageMemos:Null<IrStageMemos>;
	final builder:IrBodyBuilder;
	final demotion:IrStructureDemotion;

	/** This run, as the per-thread demotions of a parallel memoized run name it (`IrStructureWorker`). */
	final run:{} = {};

	@:processWide("per-thread structure demotion of parallel memoized runs, made again for each run")
	static final workers = new sys.thread.Tls<IrStructureWorker>();

	/** Whether every access is demoted (the Wasm backend's run), not only those to fields stored otherwise. */
	final demotesAll:Bool;

	/**
	 * The helpers asked for, by `helperKey`: every build asks again for each kept function's, so an ask names no string and the
	 * names are made once, in `finish`.
	 */
	final helpers:Map<Int, Bool> = [];

	/** Whether the last `finish` made a helper. */
	var madeAny = false;

	public function new(objects:Array<IrObject>, scratch:IrPassScratch, stageMemos:Null<IrStageMemos>,
			demotesAll:Bool) {
		this.demotesAll = demotesAll;
		this.objectList = objects;
		this.stageMemos = stageMemos;
		this.builder = scratch.bodyBuilder;
		this.demotion = new IrStructureDemotion(scratch);
	}

	function objectsTable():Map<String, IrObject> {
		var known = objectMap;
		if (known == null)
			objectMap = known = [for (object in objectList) object.name => object];
		return known;
	}

	function irObjectTable():IrObjectTable {
		var known = objectTable;
		if (known == null)
			objectTable = known = IrObjectTable.of(objectsTable());
		return known;
	}

	override public function prepareParallel():Void
		irObjectTable();

	/** Whether the last `finish` made a helper, which fails through `IrRuntimeFailure`. */
	public function madeHelpers():Bool
		return madeAny;

	/**
	 * What the access at `row` of `body` reaches besides its object (`IrReachability`): the `Dynamic` access its other objects
	 * take, then, for a field of a nullable scalar, the helper of the split form, which is null when the field is not one.
	 */
	public static inline function byName(opcode:IrOpcode):String
		return opcode == IrOpcode.StructureSet
			? StdlibNames.DYNAMIC_ACCESS_SET_FIELD : StdlibNames.DYNAMIC_ACCESS_FIELD;

	public static function splitHelper(body:IrBody, row:Int):Null<String> {
		var scalar = IrNullableScalarFlow.inner(IrStructureDemotion.accessedType(body, row));
		return scalar == null ? null : IrNullableScalarFlow.fieldHelperName(body.opcode(row) != IrOpcode.StructureSet,
			scalar);
	}

	/** Visits every function the access at `row` of `body` may reach: the `Dynamic` helper, the bound reader/writer, and any split-field helper. */
	public static inline function eachRequiredHelper(body:IrBody, row:Int, visit:String->Void):Void {
		visit(byName(body.opcode(row)));
		visit(helper(body, row));
		var split = splitHelper(body, row);
		if (split != null)
			visit(split);
	}

	/** The reader or writer the access at `row` of `body` is bound to (`IrAux.SymbolPair`, second entry). */
	public static inline function helper(body:IrBody, row:Int):String
		return compiler.ir.model.IrSymbol.at(body.auxInt(row, 1)).name;

	/** The name of the field the access at `row` of `body` reads or writes (`IrAux.SymbolPair`, first entry). */
	public static inline function fieldName(body:IrBody, row:Int):String
		return compiler.ir.model.IrSymbol.at(body.auxInt(row, 0)).name;

	/** The name of the reader (or, with `write`, the writer) of a field of type `type`. */
	public static function helperName(write:Bool, type:IrType):String
		return PREFIX + (write ? "set:" : "get:") + IrTypeIdentity.text(type);

	/**
	 * Whether the shape's record declares the field `name` as one slot of its own type (`plainFieldType`). Only such a field is
	 * read or written in place as the access's value is.
	 */
	inline function declaredPlain(shape:String, name:String):Bool
		return plainFieldType(irObjectTable(), shape, name) != null;

	/**
	 * The type the record of `shape` (or a base of it) declares the field `name` as, when it stores the field as one slot of that
	 * type: not split into a flag and a payload, at no integer width or signedness of its own, and holding no value object, which a
	 * record stores inline. Null for any other field, and for one the record does not declare.
	 */
	public static function plainFieldType(objects:IrObjectTable, shape:String, name:String):Null<IrType> {
		var current:Null<String> = shape;
		while (current != null) {
			var object = objects.get(current);
			if (object == null)
				return null;
			for (field in object.fields)
				if (field.name == name)
					return IrFieldStorage.scalar(field.type, field.nativeLayout) == null
						&& IrFieldStorage.nullable(field.type) == null
						&& !holdsValue(objects, field.type) ? field.type : null;
			current = object.base;
		}
		return null;
	}

	static function holdsValue(objects:IrObjectTable, type:IrType):Bool
		return switch type {
			case Obj(name):
				var object = objects.get(name);
				object != null && object.isValue;
			case Nullable(inner), Array(inner): holdsValue(objects, inner);
			default: false;
		};

	override public function rewrites():Null<Array<IrOpcode>>
		return REWRITES;

	/**
	 * A rewrite reads the program only through its facts, which are computed from the objects alone, and keeps its per-run state in
	 * the worker's demotion and scratch (`demotionFor`); the helpers it asks for are replayed on the main thread.
	 */
	override public function parallelMemoized():Bool
		return true;

	/** The facts are how the records store their fields: unchanged when the objects are. */
	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.sameObjects(objectList);

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	/** A rewrite needs nothing of the program's functions. */
	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {}

	/** The storage code of the field the key `shape\u0001field` names (`IrStructureDemotion.storageCode`). */
	override public function fact(kind:Int, key:String):Int {
		var split = key.indexOf("\u0001"), shape = key.substr(0, split), field = key.substr(split + 1);
		return IrStructureDemotion.storageCode(declaredPlain(shape, field),
			IrNullableScalarFlow.splitScalar(objectsTable(), shape, field));
	}

	/**
	 * The record `structure` is exactly, when a row of `body` converts a record of `shape` it makes (`NewObject`, `ValueInit`) to the
	 * structure (`ToVirtual`, as IR generation makes a literal's value); else a value that does not exist. An access to a field
	 * the record stores as one slot of the access's type reads or writes it in place on that record.
	 */
	public static function exactRecord(body:IrBody, structure:IrValueId, shape:String):IrValueId {
		var def = body.definingRow(body.resolve(structure));
		if (def < 0 || body.opcode(def) != IrOpcode.ToVirtual)
			return IrValueId.of(-1);
		var record = body.resolve(body.operand(def, 0));
		switch body.valueType(record) {
			case Obj(name) if (name == shape):
			default:
				return IrValueId.of(-1);
		}
		var made = body.definingRow(record);
		if (made < 0)
			return IrValueId.of(-1);
		var opcode = body.opcode(made);
		return opcode == IrOpcode.NewObject || opcode == IrOpcode.ValueInit ? record : IrValueId.of(-1);
	}

	/**
	 * Makes each access of `body` whose object is exactly a record (`exactRecord`) and that `folds` holds for a `FieldGet` or
	 * `FieldSet` on the record, then drops the conversions to the structure no row or binding reads any more, so a record
	 * that reaches nothing else is one `IrEscapeSroa` replaces by its fields. How many accesses it folded.
	 */
	public static function foldExactAccesses(body:IrBody, folds:(IrBody, Int) -> Bool):Int {
		var folded = 0, conversions:Null<Map<Int, Bool>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (IrStructureDemotion.isAccess(body.opcode(row))) {
					var structure = body.resolve(body.operand(row, 0)),
						exact = exactRecord(body, structure, IrStructureDemotion.shape(body, row));
					if (exact.exists() && folds(body, row)) {
						var write = body.opcode(row) == IrOpcode.StructureSet;
						body.setOperand(row, 0, exact);
						body.setOperation(row, write ? IrOpcode.FieldSet : IrOpcode.FieldGet, body.auxInt(row, 0));
						folded++;
						if (conversions == null)
							conversions = [];
						conversions.set(structure, false);
					}
				}
				row = body.nextRow(row);
			}
		}
		if (conversions != null)
			dropUnread(body, conversions);
		return folded;
	}

	/** Removes the conversions whose structure value (the keys of `unread`) no row or binding of `body` reads. */
	static function dropUnread(body:IrBody, unread:Map<Int, Bool>):Void {
		inline function read(value:IrValueId):Void {
			var resolved:Int = body.resolve(value);
			if (unread.exists(resolved))
				unread.set(resolved, true);
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row))
					read(body.operand(row, index));
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			read(body.bindingValue(index));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), output = body.output(row);
				if (output.exists() && unread.get(output) == false)
					body.removeRow(block, row);
				row = next;
			}
		}
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!fn.mayContain(IrOpcode.StructureGet) && !fn.mayContain(IrOpcode.StructureSet))
			return fn;
		// How a record stores its fields is read as the stage's facts, so a function's rewrite is made again when one changes.
		function storage(shape:String, field:String):Int
			return reader.read(FIELD_STORAGE, shape + "\u0001" + field);
		// Every non-folded access asks for its helper, once per field type and kind.
		var source = fn.encodedBody(), hasFoldable = false, asked:Null<Array<Int>> = null;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				if (IrStructureDemotion.isAccess(source.opcode(row))) {
					var shape = IrStructureDemotion.shape(source, row),
						field = fieldName(source, row);
					if (exactRecord(source, source.operand(row, 0), shape).exists()
						&& IrStructureDemotion.isPlain(storage(shape, field))) {
						hasFoldable = true;
					} else {
						var write = source.opcode(row) == IrOpcode.StructureSet,
							type = write
								? source.valueTypeId(source.operand(row, 1)) : source.valueTypeId(source.output(row)),
							key = helperKey(write, type);
						if (asked == null)
							asked = [];
						if (asked.indexOf(key) < 0) {
							asked.push(key);
							reader.request(write ? WRITE : READ, IrTypeIds.type(type), null);
						}
					}
				}
				row = source.nextRow(row);
			}
		}
		function plain(body:IrBody, row:Int):Bool
			return IrStructureDemotion.isPlain(storage(IrStructureDemotion.shape(body, row), fieldName(body, row)));
		var demotion = demotionFor(reader);
		if (hasFoldable) {
			var edited = source.forEditing(demotion == this.demotion ? builder : demotion.scratch.bodyBuilder);
			foldExactAccesses(edited, plain);
			fn = IrFunction.ofOwnedBody(edited);
		}
		function demotes(body:IrBody, row:Int):Bool
			return demotesAll || !plain(body, row);
		return demotion.demote(fn, demotes, storage);
	}

	/**
	 * The demotion a rewrite uses: the stage's own on the main thread, and on a worker of a parallel memoized run the worker's,
	 * with its own templates and scratch, made again when the thread last served another run.
	 */
	function demotionFor(reader:IrFactReader):IrStructureDemotion {
		if (!reader.isRecording())
			return demotion;
		var worker = workers.value;
		if (worker == null || worker.run != run) {
			worker = new IrStructureWorker(run, new IrStructureDemotion(IrPassScratch.worker()));
			workers.value = worker;
		}
		return worker.demotion;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		helpers.set(helperKey(kind == WRITE, IrTypeIds.id(type)), true);

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (!helpers.keys().hasNext()) {
			madeAny = false;
			return functions;
		}
		var result = functions.copy(), made:Array<{name:String, write:Bool, type:IrType}> = [];
		// The backend's run gets a program the readers stage made the helpers of, unless it was given IR no pipeline ran on.
		var present:Null<Map<String, Bool>> = demotesAll
			&& helpers.keys().hasNext() ? [for (fn in functions) fn.name => true] : null;
		for (key in helpers.keys()) {
			var write = key & 1 != 0, type = IrTypeIds.type(key >> 1), name = helperName(write, type);
			if (present == null || !present.exists(name))
				made.push({name: name, write: write, type: type});
		}
		made.sort((a, b) -> Reflect.compare(a.name, b.name));
		for (helper in made)
			result.push(IrFunctionStages.derived(STAGE, helper.name, this, IrFunctionStages.FROM_NAME, stageMemos,
				builder, _ -> {
					var made = byNameHelper(helper.name, helper.write, helper.type);
					made.encodedBody();
					made;
				}));
		madeAny = made.length > 0;
		return result;
	}

	/** A helper's key in `helpers` and `asked`: the field type's id and whether it writes. */
	static inline function helperKey(write:Bool, type:Int):Int
		return type << 1 | (write ? 1 : 0);

	/** The reader or writer `name` of the field type `type`: a null object fails; any other has its field read or set by name. */
	static function byNameHelper(name:String, write:Bool, type:IrType):IrFunction {
		var b = new IrBuilder(),
			receiver = b.argument("receiver", Dyn),
			field = b.argument("field", Bytes),
			value = write ? b.argument("value", type) : null,
			present = b.createBlock(),
			missing = b.createBlock();
		b.branch(b.equal(receiver, b.constNull(Dyn)), missing, present);
		b.select(missing);
		IrRuntimeFailure.fail(b, IrRuntimeFailure.NULL_ACCESS, "Null access");
		b.select(present);
		if (value != null) {
			b.call(StdlibNames.DYNAMIC_ACCESS_SET_FIELD, [receiver, field, b.toDyn(value)], Void);
			b.returnValue(b.constVoid());
		} else
			b.returnValue(b.safeCast(b.call(StdlibNames.DYNAMIC_ACCESS_FIELD, [receiver, field], Dyn), type));
		return b.finish(name, write ? Void : type,
			Provider(TypeKey.of(type),
			ProviderOperations.detailed(ProviderOperation.StructureAccess, write ? "set" : "get")));
	}
}

/** The demotion a worker thread uses for the parallel memoized run `run` of `IrStructureAccess`. */
private class IrStructureWorker {
	public final run:{};
	public final demotion:IrStructureDemotion;

	public function new(run:{}, demotion:IrStructureDemotion) {
		this.run = run;
		this.demotion = demotion;
	}
}
