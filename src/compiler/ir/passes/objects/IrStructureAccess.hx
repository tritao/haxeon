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
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeIds;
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

	final objects:Map<String, IrObject>;
	final stageMemos:Null<IrStageMemos>;
	final builder:IrBodyBuilder;
	final demotion:IrStructureDemotion;

	/** Whether every access is demoted (the Wasm backend's run), not only those to fields stored otherwise. */
	final demotesAll:Bool;

	/**
	 * The helpers asked for, by `helperKey`: every build asks again for each kept function's, so an ask names no string and the
	 * names are made once, in `finish`.
	 */
	final helpers:Map<Int, Bool> = [];

	/** Whether the last `finish` made a helper. */
	var madeAny = false;

	/** The helper keys one rewrite has asked for, so a function asks for each once. */
	final asked:Array<Int> = [];

	public function new(objects:Array<IrObject>, scratch:IrPassScratch, stageMemos:Null<IrStageMemos>,
			demotesAll:Bool) {
		this.demotesAll = demotesAll;
		this.objects = [for (object in objects) object.name => object];
		this.stageMemos = stageMemos;
		this.builder = scratch.bodyBuilder;
		this.demotion = new IrStructureDemotion(scratch);
	}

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
	 * Whether the shape's record declares the field the access at `row` of `body` reaches as one slot of its own type: not split into
	 * a flag and a payload, at no integer width or signedness of its own, and holding no value object, which a record stores inline.
	 * Only such a field is read or written in place as the access's value is.
	 */
	function declaredPlain(shape:String, name:String):Bool {
		var current:Null<String> = shape;
		while (current != null) {
			var object = objects.get(current);
			if (object == null)
				return false;
			for (field in object.fields)
				if (field.name == name)
					return IrFieldStorage.scalar(field.type, field.nativeLayout) == null
						&& IrFieldStorage.nullable(field.type) == null && !holdsValue(field.type);
			current = object.base;
		}
		return false;
	}

	function holdsValue(type:IrType):Bool
		return switch type {
			case Obj(name):
				var object = objects.get(name);
				object != null && object.isValue;
			case Nullable(inner), Array(inner): holdsValue(inner);
			default: false;
		};

	override public function rewrites():Null<Array<IrOpcode>>
		return REWRITES;

	/** A rewrite needs nothing of the program's functions. */
	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {}

	/** The storage code of the field the key `shape\u0001field` names (`IrStructureDemotion.storageCode`). */
	override public function fact(kind:Int, key:String):Int {
		var split = key.indexOf("\u0001"), shape = key.substr(0, split), field = key.substr(split + 1);
		return IrStructureDemotion.storageCode(declaredPlain(shape, field),
			IrNullableScalarFlow.splitScalar(objects, shape, field));
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!fn.mayContain(IrOpcode.StructureGet) && !fn.mayContain(IrOpcode.StructureSet))
			return fn;
		// Every access asks for its helper, once per field type and kind.
		var source = fn.encodedBody();
		asked.truncate(0);
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				if (IrStructureDemotion.isAccess(source.opcode(row))) {
					var write = source.opcode(row) == IrOpcode.StructureSet,
						type = write
							? source.valueTypeId(source.operand(row, 1)) : source.valueTypeId(source.output(row)),
						key = helperKey(write, type);
					if (asked.indexOf(key) < 0) {
						asked.push(key);
						reader.request(write ? WRITE : READ, IrTypeIds.type(type), null);
					}
				}
				row = source.nextRow(row);
			}
		}
		// How a record stores its fields is read as the stage's facts, so a function's rewrite is made again when one changes.
		function storage(shape:String, field:String):Int
			return reader.read(FIELD_STORAGE, shape + "\u0001" + field);
		function demotes(body:IrBody, row:Int):Bool
			return demotesAll
				|| !IrStructureDemotion.isPlain(storage(IrStructureDemotion.shape(body, row), fieldName(body, row)));
		return demotion.demote(fn, demotes, storage);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		helpers.set(helperKey(kind == WRITE, IrTypeIds.id(type)), true);

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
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
