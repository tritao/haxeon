package compiler.ir.passes.nullability;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;

/**
 * Preserve the payload width of a nullable native scalar on every field store. On IR bodies (docs/design/IR_CORE_COLUMNS.md,
 * migration): a store is preceded in place by a call of the width's normalizer, whose functions are built and encoded later.
 */
class IrNullableScalarFields {
	final objectList:Array<IrObject>;
	final objects:IrObjectTable;
	final helpers = new SymbolMap<IrFunction>();

	public function new(declarations:IrProgramIndex) {
		objectList = declarations.objects();
		objects = IrObjectTable.ofIndex(declarations);
	}

	/** All program object declarations seen by this pass. */
	public function objectsList():Array<IrObject>
		return objectList;

	/**
	 * `functions` with their stores normalized, read as their bodies: a function that changes becomes its edited body, owned by
	 * the next stage; the normalizers come last.
	 */
	public function rewrite(functions:Array<IrFunction>, ?builder:IrBodyBuilder):Array<IrFunction> {
		return compiler.ir.pipeline.IrFunctionStages.apply("nullable-scalar-fields",
			new IrNullableScalarFieldsPass(this, builder), functions);
	}

	/** The rewritten functions with the normalizers made, which come last. */
	public function withHelpers(rewritten:Array<IrFunction>):Array<IrFunction> {
		var sorted = [for (helper in helpers) helper];
		if (sorted.length == 0)
			return rewritten;
		sorted.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		var out = rewritten.copy();
		for (helper in sorted)
			out.push(helper);
		return out;
	}

	/**
	 * The field a store row of `body` writes, when it has a nullable scalar storage: read through `reader`'s fact of the field
	 * (`IrNullableScalarFieldsPass`) when given.
	 */
	public function narrowedField(body:IrBody, row:Int, ?reader:compiler.ir.reuse.IrFactReader):Null<IrObjectField> {
		if (body.opcode(row) != IrOpcode.FieldSet)
			return null;
		var type = body.valueType(body.operand(row, 0)), name = body.symbol(row).name;
		if (reader != null)
			switch type {
				case Obj(objectSym): var object = objectSym.name();
					reader.read(IrNullableScalarFieldsPass.FIELD, object + "\u0001" + name);
				default:
			}
		var field = findField(type, name);
		return field != null && IrFieldStorage.nullable(field.type) != null ? field : null;
	}

	/** The fact of a store into `name` of an object of class `object`: 0 when it keeps no nullable scalar, else its storage. */
	public function storageCode(object:String, name:String):Int {
		var field = findField(Obj(SymbolTable.intern(object)), name),
			storage = field == null ? null : IrFieldStorage.nullable(field.type);
		if (field == null || storage == null)
			return 0;
		var wide = switch IrTypeTools.valueType(field.type) {
			case Nullable(I64): 2;
			default: 0;
		};
		return 1 + wide + (storage.signed ? 4 : 0) + storage.size * 8;
	}

	public function rewriteBody(body:IrBody, ?reader:compiler.ir.reuse.IrFactReader):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var field = narrowedField(body, row, reader);
				var storage = field == null ? null : IrFieldStorage.nullable(field.type);
				if (field != null && storage != null) {
					if (reader != null)
						reader.request(storage.size * 2 + (storage.signed ? 1 : 0), IrTypeTools.valueType(field.type));
					var helper = helperFor(IrTypeTools.valueType(field.type), storage),
						normalized = body.newValue("$nullable-scalar", body.typeId(IrTypeTools.valueType(field.type)));
					body.beginRow();
					body.pushOperand(body.operand(row, 1));
					body.linkBefore(block, row,
						body.endRow(IrOpcode.Call, normalized, IrSymbol.of(helper).id, body.position(row)));
					body.setOperand(row, 1, normalized);
				}
				row = body.nextRow(row);
			}
		}
	}

	public function needsRewrite(body:IrBody, ?reader:compiler.ir.reuse.IrFactReader):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (narrowedField(body, row, reader) != null)
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	public function helperFor(type:IrType, storage:IrScalarStorage):String {
		var element = switch type {
			case Nullable(I32): I32;
			case Nullable(I64): I64;
			default: throw new InternalError('Invalid nullable scalar field type $type');
		};
		var bits = (switch (element) {
			case I64: true;
			default: false;
		}) ? 64 : 32, width = storage.size * 8;
		if (width <= 0 || width >= bits)
			throw new InternalError('Invalid nullable scalar width $width for $type');
		var name = '$' + 'nullable-scalar-normalize:' + bits + ':' + width + ':' + storage.signed;
		var id = SymbolTable.intern(name);
		if (helpers.exists(id))
			return name;
		var builder = new IrBuilder(), value = builder.argument("value", type);
		var absent = builder.createBlock(),
			present = builder.createBlock(),
			same = builder.createBlock(),
			changed = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(type)), absent, present);
		builder.select(absent);
		builder.returnValue(value);
		builder.select(present);
		var raw = builder.safeCast(value, element),
			shift = builder.constInt(bits - width),
			shifted = builder.shiftLeft(raw, shift),
			normalized = storage.signed ? builder.shiftRight(shifted, shift) : builder.unsignedShiftRight(shifted,
				shift);
		builder.branch(builder.equal(raw, normalized), same, changed);
		builder.select(same);
		builder.returnValue(value);
		builder.select(changed);
		builder.returnValue(builder.toDyn(normalized, type));
		helpers.set(id, builder.finish(name, type, NullableScalar(element, Normalize(storage.size, storage.signed))));
		return name;
	}

	function findField(type:IrType, name:String):Null<IrObjectField> {
		var objectName:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		while (objectName != null) {
			var object = objects.get(objectName);
			if (object == null)
				return null;
			for (field in object.fields)
				if (field.name == name)
					return field;
			objectName = object.base;
		}
		return null;
	}

}

/**
 * `IrNullableScalarFields.rewrite` per function (`IrFunctionPass`) on bodies: a function's summary says whether it stores a
 * nullable Int at all; the rewrite reads, for each field it stores to, the field's nullable scalar storage (`FIELD`), and asks for
 * the normalizer of each width it stores.
 */
class IrNullableScalarFieldsPass extends compiler.ir.pipeline.IrFunctionPass {
	public static inline final FIELD = 0;

	static inline final STORES = 1;

	final fields:IrNullableScalarFields;
	final builder:Null<IrBodyBuilder>;

	public function new(fields:IrNullableScalarFields, ?builder:IrBodyBuilder) {
		this.fields = fields;
		this.builder = builder;
	}

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.FieldSet];

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		if (!fn.mayContain(IrOpcode.FieldSet))
			return 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldSet)
					switch body.valueType(body.operand(row, 1)) {
						case Nullable(I32 | I64):
							return STORES;
						default:
					}
				row = body.nextRow(row);
			}
		}
		return 0;
	}

	/** It reads the function alone, unlike the helpers `request` makes. */
	override public function parallelSummarize():Bool
		return true;

	override public function parallelMemoizedSummarize():Bool
		return true;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.sameObjects(fields.objectsList());

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int {
		var parts = key.splitOnce("\u0001") ?? {before: "", after: key};
		return fields.storageCode(parts.before, parts.after);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		if (summary != STORES)
			return fn;
		var body = fn.encodedBody();
		if (!fields.needsRewrite(body, reader))
			return fn;
		var edit = IrBodyEdit.open(body, builder);
		fields.rewriteBody(edit.acquire(builder), reader);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		fields.helperFor(type, {size: kind >> 1, signed: kind & 1 == 1});

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return fields.withHelpers(functions);
}
