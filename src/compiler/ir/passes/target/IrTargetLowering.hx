package compiler.ir.passes.target;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.verify.IrVerifier;

/**
 * The target lowering (ADR 0003 layer 6): what a target makes of the operations the generator names the same way for every
 * target (`IrGenerator`, layer 4), the first stage of the IR passes. Per function (`IrFunctionPass`), on IR bodies, by the
 * target's profile (`TargetProfile`):
 *
 * - arrays that record their element type (`nativeArrayChecks`): a read or write of an array of Dynamic or nullable elements,
 *   which may be a view of an array of another element type, goes through the natives of any storage (`__array_get_any`,
 *   `__array_set_any`, `__array_<operation>_any`), unless it stores into the function's own new array (`IrBody.OWN_STORAGE`); a
 *   cast of a Dynamic to an array of other elements checks them (`__array_check_cast`); an array of other references is
 *   allocated typed (`IrArrayFactory.NAME`);
 * - natives that join several strings and print a number without boxing it (`nativeStringFastPaths`): a concatenation of N
 *   parts is made of concatenations of up to eight (`__string_concat<N>`), and the text of an Int or a Float
 *   (`__std_string` or `runtime.ValueText.of` of its box) `__string_from_int` or `__string_from_f64`; elsewhere a
 *   concatenation is a chain of pairs;
 * - dynamic objects of the runtime's own (`dynamicObjectLiterals`): a Dynamic object literal is one of those
 *   (`__reflect_dynamic_object`) rather than the standard library's `runtime.DynamicObject`;
 * - value classes without a header (`headerlessValueClasses`): a map holds one in a one-element array, and an array native
 *   hands one back as the element pointer it is, as neither can box it into a Dynamic or cast it back;
 * - HashLink frame storage: `RawPtr.frameBytes` (`FRAME_BYTES`) is `IrHlFrameStorage.FRAME_BYTES`.
 *
 * A rewrite puts the rows it makes before the row it rewrites, at its position, and that row last, defining what it defined, so
 * its uses stay as they are. With `--verify-ir` each function is checked first to name nothing this stage makes
 * (`IrVerifier.verifyTargetFree`).
 */
@:nullSafety(Strict)
@:allow(compiler.ir.passes.target)
class IrTargetLowering extends IrFunctionPass {
	public static inline final STAGE = "target-lowering";

	/** `RawPtr.frameBytes(size)` in generated IR: `size` bytes in the caller's frame, on the targets that declare it. */
	public static inline final FRAME_BYTES = "$frame-bytes";

	/** The fact of the run: the profile's flags, which every rewrite reads. */
	static inline final PROFILE = 0;

	/** The fact of an object name: 1 for a value class. */
	static inline final VALUE_CLASS = 1;

	static inline final STRING_CONCAT = "__string_concat";

	/** The most parts one of the runtime's concatenation natives joins (`__string_concat8`). */
	static inline final MAX_CONCAT_PARTS = 8;

	static inline final ARRAY_ALLOC_REF = "__array_alloc_ref";
	static inline final ARRAY_CHECK_CAST = "__array_check_cast";
	static inline final DYNAMIC_OBJECT_NATIVE = "__reflect_dynamic_object";
	static inline final DYNAMIC_OBJECT_SET_FIELD = "__reflect_set_field";

	final profile:TargetProfile;
	final indexRef:IrProgramIndex;
	final declarations:Map<String, IrObject>;
	final verifyGenerated:Bool;

	public function new(profile:TargetProfile, index:IrProgramIndex, verifyGenerated:Bool) {
		this.profile = profile;
		indexRef = index;
		declarations = index.objectsByName();
		this.verifyGenerated = verifyGenerated;
	}

	/**
		The names only this stage makes, which generated IR must not name (`IrVerifier.verifyTargetFree`). The natives of
		any storage (`__array_<operation>_any`) are not among them: every target has them, and the generator calls them
		itself where the element is `Dynamic`.
	**/
	public static function isTargetName(name:String):Bool {
		if (StringTools.startsWith(name, "$hl:") || StringTools.startsWith(name, "$wasm"))
			return true;
		if (StringTools.startsWith(name, STRING_CONCAT))
			return name != STRING_CONCAT;
		return switch name {
			case "__string_from_int", "__string_from_f64", IrArrayFactory.NAME: true;
			default: StringTools.startsWith(name, IrArrayFactory.EMPTY_TYPED_PREFIX);
		};
	}

	function profileFlags():Int
		return (profile.nativeArrayChecks ? 1 : 0) | (profile.nativeStringFastPaths ? 2 : 0)
			| (profile.dynamicObjectLiterals ? 4 : 0) | (profile.headerlessValueClasses ? 8 : 0)
			| (profile.kind == TargetKind.HashLink ? 16 : 0);

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.Call, IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.SafeCast, IrOpcode.ToDyn];

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case PROFILE: profileFlags();
			default:
				var declaration = declarations.get(key);
				declaration != null && declaration.isValue ? 1 : 0;
		};

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameObjects(indexRef.objects()) && stage.sameExtra(profileFlags());

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		reader.read(PROFILE, "");
		if (verifyGenerated)
			IrVerifier.verifyTargetFree(fn);
		var body = fn.encodedBody();
		if (!lowers(body, reader))
			return fn;
		var edited = body.forEditing(IrBodyBuilder.worker());
		new IrTargetBodyLowering(this, edited, reader).run();
		return IrFunction.ofOwnedBody(edited);
	}

	/** Whether any row of `body` is one this target rewrites. */
	function lowers(body:IrBody, reader:IrFactReader):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (rewritesRow(body, row, reader))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Whether row `row` is one this target rewrites, from the row and the values it reads alone. */
	function rewritesRow(body:IrBody, row:Int, reader:IrFactReader):Bool {
		var arrays = profile.nativeArrayChecks;
		return switch body.opcode(row) {
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				if (name == STRING_CONCAT)
					body.operandCount(row) > 2;
				else if (name == "__std_string" || name == StdlibNames.VALUE_TEXT_OF)
					profile.nativeStringFastPaths && textOperand(body, row) != null;
				else if (name == StdlibNames.DYNAMIC_OBJECT_CREATE || name == StdlibNames.DYNAMIC_OBJECT_INITIALIZE)
					profile.dynamicObjectLiterals;
				else if (name == FRAME_BYTES)
					profile.kind == TargetKind.HashLink;
				else if (name == ARRAY_ALLOC_REF)
					arrays && typedElement(body.valueType(body.output(row))) != null;
				else if (StringTools.startsWith(name, IrArrayFactory.EMPTY_PREFIX))
					arrays && typedEmptyName(body, row) != null;
				else if (isMapSet(name))
					profile.headerlessValueClasses && body.operandCount(row) == 3
						&& valueClassOf(body.valueType(body.operand(row, 2)), reader) != null;
				else
					arrays && anyArrayNative(body, row) != null;
			case IrOpcode.ArrayGet:
				body.aux(row) == IrBody.SHARED_REFERENCE_STORAGE || arrays && viewElement(body, body.operand(row, 0));
			case IrOpcode.ArraySet:
				body.aux(row) == IrBody.OWN_STORAGE || body.aux(row) == IrBody.SHARED_REFERENCE_STORAGE
					|| arrays && viewElement(body, body.operand(row, 0));
			case IrOpcode.SafeCast:
				arrays && checksArrayCast(body, row)
					|| profile.headerlessValueClasses && headerlessCastSource(body, row, reader) != NONE;
			case IrOpcode.ToDyn:
				profile.dynamicObjectLiterals && isDynamicObject(body, body.operand(row, 0));
			default: false;
		};
	}

	// What the rules match, read off the row and the rows that define its operands.

	/** The Int or Float a text call's operand boxes, when that box is made right before the call and read by it alone. */
	static function textOperand(body:IrBody, row:Int):Null<IrValueId> {
		if (body.operandCount(row) != 1 || !IrTypeIdentity.same(body.valueType(body.output(row)), Bytes))
			return null;
		var boxed = body.operand(row, 0), box = body.definingRow(boxed);
		if (box < 0 || box != body.previousRow(row) || body.opcode(box) != IrOpcode.ToDyn
			|| !body.valueType(boxed).match(Dyn))
			return null;
		var value = body.operand(box, 0);
		return switch body.valueType(value) {
			case I32, F64: value;
			default: null;
		};
	}

	/** The element of an array type allocated typed: a reference that is neither Dynamic nor nullable; else null. */
	static function typedElement(type:IrType):Null<IrType>
		return switch type {
			case Array(element) if (!IrTypeTools.isDynamic(element)): element;
			default: null;
		};

	/** The typed empty array helper the empty array helper call `row` becomes; null when it stays. */
	static function typedEmptyName(body:IrBody, row:Int):Null<String> {
		var element = typedElement(body.valueType(body.output(row)));
		return element != null && body.symbol(row).name == IrArrayFactory.emptyHelperName(ARRAY_ALLOC_REF, element)
			? IrArrayFactory.emptyHelperName(IrArrayFactory.NAME, element) : null;
	}

	/** Whether `array` is an array of Dynamic or nullable elements, which may be a view of an array of another element type. */
	static inline function viewElement(body:IrBody, array:IrValueId):Bool
		return IrTypeTools.mayViewOtherStorage(body.valueType(array));

	/** The native of any storage the array native call `row` becomes, for a receiver that may be a view; else null. */
	static function anyArrayNative(body:IrBody, row:Int):Null<String> {
		var name = body.symbol(row).name;
		return StringTools.startsWith(name, "__array_") && StringTools.endsWith(name, "_ref") && name != ARRAY_ALLOC_REF
			&& body.operandCount(row) > 0 && viewElement(body, body.operand(row, 0))
			? name.substr(0, name.length - "ref".length) + "any" : null;
	}

	/**
	 * Whether the cast `row` of a Dynamic to an array of elements that are neither Dynamic nor nullable checks them: unless its
	 * operand is the box of an array `__array_check_cast` has checked already.
	 */
	static function checksArrayCast(body:IrBody, row:Int):Bool {
		var source = body.operand(row, 0);
		if (!IrTypeTools.isDynamic(body.valueType(source)) || typedElement(body.valueType(body.output(row))) == null)
			return false;
		var box = body.definingRow(source);
		if (box < 0 || body.opcode(box) != IrOpcode.ToDyn)
			return true;
		var checked = body.definingRow(body.operand(box, 0));
		return checked < 0 || body.opcode(checked) != IrOpcode.Call || body.symbol(checked).name != ARRAY_CHECK_CAST;
	}

	static inline function isMapSet(name:String):Bool
		return StringTools.startsWith(name, "__map_") && StringTools.endsWith(name, "_ref_set");

	/** The value class `type` holds (itself, or its `Null`), read through the fact; null for any other type. */
	static function valueClassOf(type:IrType, reader:IrFactReader):Null<String>
		return switch type {
			case Obj(name), Nullable(Obj(name)): reader.read(VALUE_CLASS, name) == 1 ? name : null;
			default: null;
		};

	static inline final NONE = 0;
	static inline final MAP_GET = 1;
	static inline final MAP_WALK_VALUE = 2;
	static inline final ARRAY_NATIVE = 3;

	/**
	 * Where the cast `row` of a Dynamic to a headerless value class (or its `Null`) gets its operand: a map lookup, a map walk's
	 * value or an array native's element, which the target holds in a way of its own; else `NONE`.
	 */
	static function headerlessCastSource(body:IrBody, row:Int, reader:IrFactReader):Int {
		var source = body.operand(row, 0), made = body.definingRow(source);
		if (made < 0 || body.opcode(made) != IrOpcode.Call || !body.valueType(source).match(Dyn))
			return NONE;
		var name = body.symbol(made).name, target = body.valueType(body.output(row));
		if (valueClassOf(target, reader) == null)
			return NONE;
		if (StringTools.startsWith(name, "__map_"))
			return StringTools.endsWith(name, "_ref_get") ? MAP_GET : StringTools.endsWith(name, "_ref_value")
				? MAP_WALK_VALUE : NONE;
		return target.match(Obj(_)) && StringTools.startsWith(name, "__array_") && StringTools.endsWith(name, "_ref")
			? ARRAY_NATIVE : NONE;
	}

	/** Whether `value` is made by a Dynamic object literal's `runtime.DynamicObject.create`. */
	static function isDynamicObject(body:IrBody, value:IrValueId):Bool {
		var made = body.definingRow(value);
		return made >= 0 && body.opcode(made) == IrOpcode.Call
			&& body.symbol(made).name == StdlibNames.DYNAMIC_OBJECT_CREATE;
	}
}

/** One function's body lowered for the target, in place (`IrTargetLowering`). */
@:nullSafety(Strict)
private class IrTargetBodyLowering {
	final lowering:IrTargetLowering;
	final profile:TargetProfile;
	final body:IrBody;
	final reader:IrFactReader;

	/** The rows the body had before the lowering: the rows it makes are lowered as they are made, and not read again. */
	final rowLimit:Int;

	var uses:Null<Array<Int>> = null;
	final literalBoxes = new Map<Int, Bool>();
	var aliased = false;
	var nextBlock = -1;

	public function new(lowering:IrTargetLowering, body:IrBody, reader:IrFactReader) {
		this.lowering = lowering;
		profile = lowering.profile;
		this.body = body;
		this.reader = reader;
		rowLimit = body.rowLimit();
	}

	public function run():Void {
		// A Dynamic object literal's box is matched by the object it boxes, as the object's `create` is rewritten first.
		if (profile.dynamicObjectLiterals)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.ToDyn
						&& IrTargetLowering.isDynamicObject(body, body.operand(row, 0)))
						literalBoxes.set(row, true);
					row = body.nextRow(row);
				}
			}
		// A map lookup splits its block, whose rows after it move to a block of their own, read in turn.
		var block = 0;
		while (block < body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (row < rowLimit && (literalBoxes.exists(row) || lowering.rewritesRow(body, row, reader)))
					lower(block, row);
				row = next;
			}
			block++;
		}
		if (aliased)
			body.sweepAliases();
	}

	function lower(block:Int, row:Int):Void
		switch body.opcode(row) {
			case IrOpcode.Call: lowerCall(block, row);
			case IrOpcode.ArrayGet:
				if (body.aux(row) == IrBody.SHARED_REFERENCE_STORAGE) {
					body.setAux(row, 0);
					if (profile.kind != TargetKind.HashLink && profile.nativeArrayChecks
						&& IrTargetLowering.viewElement(body, body.operand(row, 0)))
						lowerViewRead(block, row);
				} else
					lowerViewRead(block, row);
			case IrOpcode.ArraySet:
				if (body.aux(row) == IrBody.OWN_STORAGE)
					body.setAux(row, 0);
				else if (body.aux(row) == IrBody.SHARED_REFERENCE_STORAGE) {
					body.setAux(row, 0);
					if (profile.kind != TargetKind.HashLink && profile.nativeArrayChecks
						&& IrTargetLowering.viewElement(body, body.operand(row, 0)))
						lowerViewWrite(block, row);
				} else
					lowerViewWrite(block, row);
			case IrOpcode.SafeCast:
				if (profile.nativeArrayChecks && IrTargetLowering.checksArrayCast(body, row))
					checkArrayCast(block, row);
				else
					lowerHeaderlessCast(block, row);
			case IrOpcode.ToDyn if (literalBoxes.exists(row)):
				// The literal is the runtime's object, a Dynamic already.
				body.alias(body.output(row), body.operand(row, 0));
				aliased = true;
				body.removeRow(block, row);
			default:
				throw new InternalError('IR target lowering has no rewrite of ${body.opcode(row)}');
		}

	function lowerCall(block:Int, row:Int):Void {
		var name = body.symbol(row).name;
		if (name == "__string_concat")
			lowerConcat(block, row);
		else if (name == "__std_string" || name == StdlibNames.VALUE_TEXT_OF) {
			var value = IrTargetLowering.textOperand(body, row);
			if (value == null || useCount(body.operand(row, 0)) != 1)
				return;
			var box = body.definingRow(body.operand(row, 0));
			body.setOperand(row, 0, value);
			body.setOperation(row, IrOpcode.Call,
				symbol(body.valueType(value).match(I32) ? "__string_from_int" : "__string_from_f64"));
			body.removeRow(block, box);
		} else if (name == StdlibNames.DYNAMIC_OBJECT_CREATE) {
			body.setOperation(row, IrOpcode.Call, symbol("__reflect_dynamic_object"));
			body.setValueType(body.output(row), body.typeId(Dyn));
		} else if (name == StdlibNames.DYNAMIC_OBJECT_INITIALIZE)
			body.setOperation(row, IrOpcode.Call, symbol("__reflect_set_field"));
		else if (name == IrTargetLowering.FRAME_BYTES)
			body.setOperation(row, IrOpcode.Call, symbol(IrHlFrameStorage.FRAME_BYTES));
		else if (name == "__array_alloc_ref")
			body.setOperation(row, IrOpcode.Call, symbol(IrArrayFactory.NAME));
		else if (StringTools.startsWith(name, IrArrayFactory.EMPTY_PREFIX))
			body.setOperation(row, IrOpcode.Call, symbol(IrTargetLowering.typedEmptyName(body, row) ?? name));
		else if (StringTools.startsWith(name, "__map_"))
			boxMapValue(block, row);
		else
			lowerAnyArrayNative(block, row);
	}

	/** A concatenation of N parts: concatenations of up to eight from the first part on where the runtime has them, else pairs. */
	function lowerConcat(block:Int, row:Int):Void {
		var count = body.operandCount(row),
			parts = [for (index in 0...count) body.operand(row, index)],
			most = profile.nativeStringFastPaths ? IrTargetLowering.MAX_CONCAT_PARTS - 1 : 1,
			joined = parts[0],
			index = 1,
			where = body.position(row);
		while (true) {
			var take = Std.int(Math.min(count - index, most)), group = [joined];
			for (offset in 0...take)
				group.push(parts[index + offset]);
			index += take;
			var name = group.length == 2 ? "__string_concat" : "__string_concat" + group.length;
			if (index == count) {
				replace(block, row, IrOpcode.Call, symbol(name), group);
				return;
			}
			joined = emit(block, row, IrOpcode.Call, Bytes, symbol(name), group, where);
		}
	}

	/** A read of an array that may be a view: the native of any storage, then the cast of what it gives to the read's type. */
	function lowerViewRead(block:Int, row:Int):Void {
		var type = body.valueType(body.output(row));
		if (type.match(Dyn)) {
			body.setOperation(row, IrOpcode.Call, symbol("__array_get_any"));
			return;
		}
		var value = emit(block, row, IrOpcode.Call, Dyn, symbol("__array_get_any"),
			[body.operand(row, 0), body.operand(row, 1)], body.position(row));
		castDynamic(block, row, value, type);
	}

	/** Makes `row` the cast of the Dynamic `value` to `type`, as a boundary cast does (`IrGenerator.abiBoundaryCast`). */
	function castDynamic(block:Int, row:Int, value:IrValueId, type:IrType):Void {
		var nullable = IrTypeTools.nullableElement(type);
		if (nullable != null && nullable.match(Dyn)) {
			replace(block, row, IrOpcode.ToDyn, 0, [value]);
			return;
		}
		var made = replace(block, row, IrOpcode.SafeCast, 0, [value]);
		if (profile.nativeArrayChecks && IrTargetLowering.checksArrayCast(body, made))
			checkArrayCast(block, made);
	}

	/** A write to an array that may be a view: the value boxed, then the native of any storage, which converts it. */
	function lowerViewWrite(block:Int, row:Int):Void {
		var value = body.operand(row, 2), where = body.position(row);
		var boxed = switch body.valueType(value) {
			case Dyn: value;
			case Void: emit(block, row, IrOpcode.ConstNull, Dyn, 0, [], where);
			default: emit(block, row, IrOpcode.ToDyn, Dyn, 0, [value], where);
		};
		body.beginRow();
		body.pushOperand(body.operand(row, 0));
		body.pushOperand(body.operand(row, 1));
		body.pushOperand(boxed);
		body.linkBefore(block, row,
			body.endRow(IrOpcode.Call, body.newValue("", body.typeId(Void)), symbol("__array_set_any"), where));
		body.removeRow(block, row);
	}

	/**
	 * The cast `row` of a Dynamic to an array of other elements checks them: the value cast, boxed and viewed as an array of
	 * Dynamic is checked against the element type, and the checked array boxed is what `row` casts.
	 */
	function checkArrayCast(block:Int, row:Int):Void {
		var type = body.valueType(body.output(row)), where = body.position(row);
		var element = switch type {
			case Array(element): element;
			default: throw new InternalError('IR array check of a cast to $type');
		};
		var typed = emit(block, row, IrOpcode.SafeCast, type, 0, [body.operand(row, 0)], where),
			view = emit(block, row, IrOpcode.SafeCast, Array(Dyn), 0,
				[emit(block, row, IrOpcode.ToDyn, Dyn, 0, [typed], where)],
				where),
			elementType = emit(block, row, IrOpcode.TypeValue, TypeRef, body.typeId(element), [], where),
			checked = emit(block, row, IrOpcode.Call, Array(Dyn), symbol("__array_check_cast"), [view, elementType],
				where);
		body.setOperand(row, 0, emit(block, row, IrOpcode.ToDyn, Dyn, 0, [checked], where));
	}

	/** An array native whose receiver may be a view: the native of any storage, which gives an array of Dynamic elements. */
	function lowerAnyArrayNative(block:Int, row:Int):Void {
		var name = IrTargetLowering.anyArrayNative(body, row);
		if (name == null)
			return;
		switch body.valueType(body.output(row)) {
			case Array(Nullable(_)):
				var where = body.position(row),
					array = emit(block, row, IrOpcode.Call, Array(Dyn), symbol(name),
						[for (index in 0...body.operandCount(row)) body.operand(row, index)], where);
				replace(block, row, IrOpcode.SafeCast, 0, [emit(block, row, IrOpcode.ToDyn, Dyn, 0, [array], where)]);
			default:
				body.setOperation(row, IrOpcode.Call, symbol(name));
		}
	}

	/** A map store of a headerless value class: the value in a new one-element array, which the map holds as a Dynamic. */
	function boxMapValue(block:Int, row:Int):Void {
		var value = body.operand(row, 2), type = body.valueType(value), where = body.position(row);
		var box = emit(block, row, IrOpcode.Call, Array(type),
			symbol(profile.nativeArrayChecks ? IrArrayFactory.NAME : "__array_alloc_ref"),
			[emit(block, row, IrOpcode.ConstInt, I32, 1, [], where)], where);
		var index = emit(block, row, IrOpcode.ConstInt, I32, 0, [], where);
		body.beginRow();
		body.pushOperand(box);
		body.pushOperand(index);
		body.pushOperand(value);
		body.linkBefore(block, row, body.endRow(IrOpcode.ArraySet, IrValueId.of(-1), 0, where));
		body.setOperand(row, 2, emit(block, row, IrOpcode.ToDyn, Dyn, 0, [box], where));
	}

	/** The cast of a headerless value class out of the storage of a map or an array (`IrTargetLowering.headerlessCastSource`). */
	function lowerHeaderlessCast(block:Int, row:Int):Void {
		var source = body.operand(row, 0), kind = IrTargetLowering.headerlessCastSource(body, row, reader);
		if (kind == IrTargetLowering.ARRAY_NATIVE) {
			// The runtime hands back the stored element pointer, typed as it is.
			if (useCount(source) != 1)
				return;
			body.setValueType(source, body.typeId(body.valueType(body.output(row))));
			body.alias(body.output(row), source);
			aliased = true;
			body.removeRow(block, row);
		} else if (kind == IrTargetLowering.MAP_WALK_VALUE)
			unboxMapValue(block, row, source);
		else if (kind == IrTargetLowering.MAP_GET)
			lookUpMapValue(block, row, source);
	}

	/** Makes `row` the value class out of the one-element array the Dynamic `stored` is (`boxMapValue`). */
	function unboxMapValue(block:Int, row:Int, stored:IrValueId):Void {
		var type = body.valueType(body.output(row)), where = body.position(row);
		var element = switch type {
			case Nullable(element): element;
			default: type;
		};
		var array = emit(block, row, IrOpcode.SafeCast, Array(element), 0, [stored], where);
		if (profile.nativeArrayChecks)
			checkArrayCast(block, body.definingRow(array));
		var index = emit(block, row, IrOpcode.ConstInt, I32, 0, [], where);
		if (type.match(Nullable(_)))
			replace(block, row, IrOpcode.ToDyn, 0,
				[emit(block, row, IrOpcode.ArrayGet, element, 0, [array, index], where)]);
		else
			replace(block, row, IrOpcode.ArrayGet, 0, [array, index]);
	}

	/**
	 * A map lookup of a headerless value class: null when the map has no entry, else the value out of its array. The rows after
	 * the lookup move to a block that joins the two, after the present and the missing block.
	 */
	function lookUpMapValue(block:Int, row:Int, stored:IrValueId):Void {
		var type = body.valueType(body.output(row)), where = body.position(row), headId = body.blockId(block);
		if (nextBlock < 0)
			for (index in 0...body.blockCount())
				if (body.blockId(index) >= nextBlock)
					nextBlock = body.blockId(index) + 1;
		var presentId = nextBlock++, missingId = nextBlock++, afterId = nextBlock++;
		retargetSuccessorPhis(block, row, headId, afterId);
		body.addBlock(block + 1, presentId);
		body.addBlock(block + 2, missingId);
		body.addBlock(block + 3, afterId);
		var present = block + 1, missing = block + 2, after = block + 3, tail = body.nextRow(row);
		if (tail >= 0)
			body.moveTail(block, tail, after);
		var missingValue = body.newValue("", body.typeId(type)), presentValue = body.newValue("", body.typeId(type));
		// The lookup's block tests for no entry.
		var isNull = emit(block, -1, IrOpcode.Equal, Bool, 0, [
			stored,
			emit(block, -1, IrOpcode.ConstNull, Dyn, 0, [], where)
		],
			where);
		body.beginRow();
		body.pushOperand(isNull);
		var targets = body.pushInt(missingId);
		body.pushInt(presentId);
		body.linkBefore(block, -1, body.endRow(IrOpcode.Branch, IrValueId.of(-1), targets, where));
		// The present block unboxes the entry; the missing block gives null.
		body.beginRow();
		body.pushOperand(stored);
		var unboxed = body.endRow(IrOpcode.SafeCast, presentValue, 0, where);
		body.linkBefore(present, -1, unboxed);
		body.beginRow();
		body.linkBefore(present, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), afterId, where));
		unboxMapValue(present, unboxed, stored);
		body.beginRow();
		body.linkBefore(missing, -1, body.endRow(IrOpcode.ConstNull, missingValue, 0, where));
		body.beginRow();
		body.linkBefore(missing, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), afterId, where));
		// The join defines what the lookup did.
		body.beginRow();
		body.pushOperand(missingValue);
		body.pushOperand(presentValue);
		var start = body.pushInt(missingId);
		body.pushInt(presentId);
		body.linkBefore(after, body.firstRow(after), body.endRow(IrOpcode.Phi, body.output(row), start, where));
		body.removeRow(block, row);
	}

	/** Makes every phi input from block id `from`, in each block the rows of `block` after `row` leave to, come from `to`. */
	function retargetSuccessorPhis(block:Int, row:Int, from:Int, to:Int):Void {
		var successors:Array<Int> = [], next = body.nextRow(row);
		while (next >= 0) {
			for (index in 0...body.successorCount(next))
				successors.push(body.successor(next, index));
			next = body.nextRow(next);
		}
		for (index in 0...body.blockCount())
			if (successors.indexOf(body.blockId(index)) >= 0) {
				var phi = body.firstRow(index);
				while (phi >= 0 && body.opcode(phi) == IrOpcode.Phi) {
					for (input in 0...body.operandCount(phi))
						if (body.auxInt(phi, input) == from)
							body.setAuxInt(phi, input, to);
					phi = body.nextRow(phi);
				}
			}
	}

	// Making rows.

	/** A row of `opcode` reading `operands` with auxiliary field `aux`, defining a new value of `type`, linked before `before`. */
	function emit(block:Int, before:Int, opcode:IrOpcode, type:IrType, aux:Int, operands:Array<IrValueId>,
			where:IrPosition):IrValueId {
		var output = body.newValue("", body.typeId(IrTypeTools.valueType(type)));
		body.beginRow();
		for (operand in operands)
			body.pushOperand(operand);
		body.linkBefore(block, before, body.endRow(opcode, output, aux, where));
		return output;
	}

	/** Puts a row of `opcode` reading `operands` in place of `row`, defining what it did at its position; gives the new row. */
	function replace(block:Int, row:Int, opcode:IrOpcode, aux:Int, operands:Array<IrValueId>):Int {
		body.beginRow();
		for (operand in operands)
			body.pushOperand(operand);
		var made = body.endRow(opcode, body.output(row), aux, body.position(row));
		body.linkBefore(block, row, made);
		body.removeRow(block, row);
		return made;
	}

	inline function symbol(name:String):Int
		return IrSymbol.of(name).id;

	/** How many rows and bindings read `value`, as the body was before the lowering. */
	function useCount(value:IrValueId):Int {
		var counts = uses;
		if (counts == null) {
			counts = [for (_ in 0...body.valueLimit()) 0];
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					for (index in 0...body.operandCount(row))
						counts[body.operand(row, index)]++;
					row = body.nextRow(row);
				}
			}
			for (index in 0...body.bindingCount())
				counts[body.bindingValue(index)]++;
			uses = counts;
		}
		return (value:Int) < counts.length ? counts[value] : 0;
	}
}
