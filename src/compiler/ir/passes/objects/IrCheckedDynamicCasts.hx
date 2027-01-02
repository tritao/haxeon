package compiler.ir.passes.objects;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrRuntimeFailure;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.ir.Ir;

/**
 * Check Dynamic-to-reference casts before target-specific casts, so failure remains catchable. Per function (`IrFunctionPass`),
 * on IR bodies: the rewrite reads, for each cast it meets, what the program declares of the object it casts to (`DECLARATION`),
 * and asks for the cast's helper. In a session the helpers are derived from that declaration (`IrFunctionStages.derived`).
 */
class IrCheckedDynamicCasts extends IrFunctionPass {
	public static inline final PREFIX = "$checked-dynamic-cast:";
	static inline final CHECK_NULLABLE = "$checked-dynamic-cast:check-nullable";
	static inline final REQUEST_CHECK_NULLABLE = 1;

	/** The fact of an object name: whether it is declared and a value object, with the flags of which casts are checked. */
	static inline final DECLARATION = 0;

	/** The objects by name (`IrProgramIndex`), which nothing here writes. */
	final indexRef:IrProgramIndex;
	final declarations:IrObjectTable;
	final helpers:Map<String, String> = [];
	final generated:Array<IrFunction> = [];
	final existingFunctions:Null<Array<IrFunction>>;
	var known:Null<IrFunctionIndex> = null;
	final checkObjects:Bool;
	final checkValueObjects:Bool;
	final checkFunctionCasts:Bool;
	final stage:String;
	final stageMemos:Null<IrStageMemos>;
	final builder:Null<IrBodyBuilder>;

	public static inline final STAGE = "checked-dynamic-casts";

	/** Whether `symbol` is the helper that throws when a value, its first argument, is neither null nor of a type, its second. */
	public static function isClassCheck(symbol:String):Bool
		return symbol == CHECK_NULLABLE;

	/** With `stageMemos` (and the `builder` of its bodies), the helpers are derived in the memo of `stage`. */
	public function new(index:IrProgramIndex, checkObjects:Bool, existingFunctions:Null<Array<IrFunction>>,
			checkValueObjects:Bool, checkFunctionCasts:Bool, stage:String = STAGE, ?stageMemos:IrStageMemos,
			?builder:IrBodyBuilder) {
		indexRef = index;
		declarations = IrObjectTable.ofIndex(index);
		this.existingFunctions = existingFunctions;
		this.checkObjects = checkObjects;
		this.checkValueObjects = checkValueObjects;
		this.checkFunctionCasts = checkFunctionCasts;
		this.stage = stage;
		this.stageMemos = stageMemos;
		this.builder = builder;
	}

	/** The stage run apart from a stage list; the helpers' failure is declared in `natives` when any was made. */
	public static function rewrite(functions:Array<IrFunction>, objects:Array<IrObject>, natives:Array<IrNative>,
			checkObjects:Bool, ?existingFunctions:Array<IrFunction>, checkValueObjects:Bool = false,
			checkFunctionCasts:Bool = false):Array<IrFunction> {
		var pass = new IrCheckedDynamicCasts(IrProgramIndex.ofTables(objects), checkObjects, existingFunctions,
			checkValueObjects, checkFunctionCasts),
			result = IrFunctionStages.apply(STAGE, pass, functions);
		if (pass.madeHelpers())
			IrRuntimeFailure.declare(natives);
		return result;
	}

	/** The functions the helpers must not be made again for: `functions`, after the existing ones. */
	function index(functions:Array<IrFunction>):Void {
		var existing = existingFunctions;
		known = existing == null ? new IrFunctionIndex(stage,
			functions) : IrFunctionIndex.over(stage, existing, functions);
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.SafeCast];

	override public function hasSummary():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void
		if (existingFunctions == null)
			known = names;
		else
			index(functions);

	override public function fact(kind:Int, key:String):Int {
		var declaration = declarations.get(key),
			flags = (checkObjects ? 1 : 0) | (checkValueObjects ? 2 : 0) | (checkFunctionCasts ? 4 : 0);
		return flags * 3 + (declaration == null ? 0 : declaration.isValue ? 2 : 1);
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var flags = (checkObjects ? 1 : 0) | (checkValueObjects ? 2 : 0) | (checkFunctionCasts ? 4 : 0);
		var sameO = stage.sameObjects(indexRef.objects());
		var sameF = stage.sameExtra(flags);
		return sameO && sameF;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction
		return rewriteBody(fn, reader);

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (kind == REQUEST_CHECK_NULLABLE)
			sharedNullableHelper();
		else
			helperFor(type);
	}

	override public function finishAppends():Bool
		return true;

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction>
		return generated;

	/** The object whose declaration decides a cast to `type`; empty for a type that names none. */
	static function castObject(type:IrType):String
		return switch type {
			case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name();
				name;
			default: "";
		};

	/**
	 * `rewrite` run apart from a stage list, in the stage `stage`: a checked cast becomes a call of its helper in place, in the body
	 * itself, or a copy when a cache holds it. The helpers are built as functions and encoded. With `stageMemos` each function's
	 * rewrite is derived from its version and the declarations it read (`IrFunctionStages.derived`), and so are the helpers.
	 * The helpers fail through `IrRuntimeFailure`, which is declared in `natives` when any was made.
	 */
	public static function rewriteBodies(stage:String, functions:Array<IrFunction>, index:IrProgramIndex,
			checkObjects:Bool, existingFunctions:Null<Array<IrFunction>>, checkValueObjects:Bool,
			checkFunctionCasts:Bool, natives:Null<Array<IrNative>>, builder:IrBodyBuilder,
			?stageMemos:IrStageMemos):Array<IrFunction> {
		var pass = new IrCheckedDynamicCasts(index, checkObjects, existingFunctions, checkValueObjects,
			checkFunctionCasts, stage, stageMemos, builder);
		pass.index(functions);
		if (stageMemos != null)
			stageMemos.stageFacts.run(stageMemos.database, stage, pass);
		var rewritten = [
			for (fn in functions)
				IrFunctionStages.derived(stage, fn.name, pass, stageMemos == null ? 0 : fn.version, stageMemos,
				builder, reader -> pass.rewriteBody(fn, reader))
		];
		if (natives != null && pass.madeHelpers())
			IrRuntimeFailure.declare(natives);
		return rewritten.concat(pass.generated);
	}

	/** `fn`'s body with its checked casts calling their helpers, which it asks for; `fn` itself when it has none. */
	function rewriteBody(fn:IrFunction, reader:IrFactReader):IrFunction {
		if (!fn.mayContain(IrOpcode.SafeCast))
			return fn;
		var body = fn.encodedBody(), dyn = IrTypeIds.id(Dyn), found = false;
		// Whether `row` is a cast from Dyn that is checked, reading what decides it.
		function checked(body:IrBody, row:Int):Bool {
			if (body.opcode(row) != IrOpcode.SafeCast || body.valueTypeId(body.operand(row, 0)) != dyn)
				return false;
			var type = body.valueType(body.output(row));
			reader.read(DECLARATION, castObject(type));
			return target(type) != null;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (checked(body, row))
					found = true;
				row = body.nextRow(row);
			}
		}
		if (!found)
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(body, workerBuilder),
			edited = edit.acquire(workerBuilder),
			cursor = new compiler.ir.IrBodyCursor(edited);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				var next = edited.nextRow(row);
				if (checked(edited, row)) {
					var type = edited.valueType(edited.output(row)),
						req = target(type);
					if (req != null && useSharedNullable(type, req)) {
						reader.request(REQUEST_CHECK_NULLABLE, Void);
						cursor.atPosition(block, row, edited.position(row));
						var typeVal = cursor.value("type", TypeRef);
						cursor.emit(IrOpcode.TypeValue, typeVal, edited.typeId(req.checked), []);
						cursor.emit(IrOpcode.Call, cursor.value("check", Void), IrSymbol.of(CHECK_NULLABLE).id,
							[edited.operand(row, 0), typeVal]);
					} else {
						reader.request(0, type);
						edited.setOperation(row, IrOpcode.Call, IrSymbol.of(PREFIX + IrTypeIdentity.text(type)).id);
					}
				}
				row = next;
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	function useSharedNullable(type:IrType, req:{checked:IrType, name:String, allowNull:Bool}):Bool {
		if (!req.allowNull)
			return false;
		return switch req.checked {
			case Function(_, _): false;
			case Obj(nameSym): var name = nameSym.name();
				var decl = declarations.get(name);
				decl != null && !decl.isValue;
			default: true;
		};
	}

	function sharedNullableHelper():Void {
		if (helpers.exists(CHECK_NULLABLE))
			return;
		helpers.set(CHECK_NULLABLE, CHECK_NULLABLE);
		var functions = known;
		if (functions == null)
			throw new InternalError("Checked casts made a helper before indexing the program");
		if (functions.exists(CHECK_NULLABLE))
			return;
		function make(reader:IrFactReader):IrFunction {
			var b = new IrBuilder(),
				input = b.argument("value", Dyn),
				expected = b.argument("expected", TypeRef),
				check = b.createBlock(),
				accepted = b.createBlock(),
				rejected = b.createBlock();
			b.branch(b.equal(input, b.constNull(Dyn)), accepted, check);
			b.select(check);
			b.branch(b.call("__std_is_of_type", [input, expected], Bool), accepted, rejected);
			b.select(accepted);
			b.returnVoid();
			// The message is made only when the cast fails: a cast that holds makes nothing, the first time too.
			b.select(rejected);
			b.call(IrRuntimeFailure.NAME, [b.constInt(IrRuntimeFailure.INVALID_CAST), b.constString("Invalid cast")],
				Void);
			b.unreachable();
			return b.finish(CHECK_NULLABLE, Void, Provider(Dyn, ProviderOperation.NullableCastCheck));
		}
		generated.push(IrFunctionStages.derived(stage, CHECK_NULLABLE, this, IrFunctionStages.FROM_NAME, stageMemos,
			builder, make));
	}

	/** What a checked cast from `Dyn` to `type` tests: the type, its name and whether null passes; null when it is not checked. */
	function target(type:IrType):Null<{checked:IrType, name:String, allowNull:Bool}>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var declaration = declarations.get(name);
				declaration != null && (checkObjects || (checkValueObjects && declaration.isValue)) ? {
					checked: type,
					name: name,
					allowNull: !declaration.isValue
				} : null;
			case Nullable(Obj(nameSym)): var name = nameSym.name();
				var declaration = declarations.get(name);
				checkValueObjects && declaration != null && declaration.isValue ? {
					checked: Obj(SymbolTable.intern(name)),
					name: name,
					allowNull: true
				} : null;
			case RawPtr:
				{checked: type, name: StdlibNames.RAW_BYTES, allowNull: true};
			// Null passes, as for every reference: what may not hold it is guarded where it is stored (`IrObjectReflection`).
			case Function(_, _) if (checkFunctionCasts):
				{checked: type, name: IrTypeIdentity.text(type), allowNull: true};
			case Nullable(inner = Function(_, _)) if (checkFunctionCasts):
				{checked: inner, name: IrTypeIdentity.text(inner), allowNull: true};
			case Virtual(nameSym): var name = nameSym.name();
				{
					checked: type, name: name, allowNull: true
				};
			// Where the target checks no cast itself, every reference a Dynamic can hold is checked as an object is.
			case Bytes if (checkObjects):
				{checked: type, name: "String", allowNull: true};
			case Nullable(Bytes) if (checkObjects):
				{checked: Bytes, name: "String", allowNull: true};
			case Enum(nameSym) if (checkObjects): var name = nameSym.name();
				{
					checked: type, name: name, allowNull: true
				};
			case Nullable(inner = Enum(nameSym)) if (checkObjects): var name = nameSym.name();
				{
					checked: inner, name: name, allowNull: true
				};
			default: null;
		};

	final helperByType:Map<Int, Null<String>> = [];

	/** Whether the pass made a helper, which fails through `IrRuntimeFailure`. */
	public function madeHelpers():Bool
		return helpers.keys().hasNext();

	/** The helper that checks a cast from `Dyn` to `type`, made the first time it is asked for; null when the cast is not checked. */
	function helperFor(type:IrType):Null<String> {
		var typeId = IrTypeIds.id(type);
		if (helperByType.exists(typeId))
			return helperByType.get(typeId);
		var request = target(type);
		if (request == null) {
			helperByType.set(typeId, null);
			return null;
		}
		var key = IrTypeIdentity.text(type), existing = helpers.get(key);
		if (existing != null) {
			helperByType.set(typeId, existing);
			return existing;
		}
		var name = PREFIX + key;
		helpers.set(key, name);
		helperByType.set(typeId, name);
		var functions = known;
		if (functions == null) throw new InternalError("Checked casts made a helper before indexing the program");
		if (functions.exists(name)) return name;
		var checked = request.checked, allowNull = request.allowNull;
		function make(reader:IrFactReader):IrFunction {
			reader.read(DECLARATION, castObject(type));
			var builder = new IrBuilder(),
				input = builder.argument("value", Dyn),
				check = builder.createBlock(),
				accepted = builder.createBlock(),
				rejected = builder.createBlock();
			if (!allowNull) builder.jump(check);
			else builder.branch(builder.equal(input, builder.constNull(Dyn)), accepted, check);
			builder.select(check);
			var test = switch checked {
				case Function(_, _): "__closure_is_of_type";
				default: "__std_is_of_type";
			};
			builder.branch(builder.call(test, [input, builder.typeValue(checked)], Bool), accepted, rejected);
			builder.select(accepted);
			builder.returnValue(builder.safeCast(input, type));
			builder.select(rejected);
			IrRuntimeFailure.fail(builder, IrRuntimeFailure.INVALID_CAST, "Invalid cast");
			return builder.finish(name, type, Provider(type, ProviderOperation.CheckedCast));
		}
		generated.push(IrFunctionStages.derived(stage, name, this, IrFunctionStages.FROM_NAME, stageMemos, builder,
			make));
		return name;
	}
}
