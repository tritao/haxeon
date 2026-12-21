package compiler.ir.passes;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.Ir;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrFactReader;

/**
 * The target lowering (ADR 0003 layer 6): what a target makes of the operations the generator names the same way for every
 * target (`IrGenerator`, layer 4), the first stage of the IR passes. Per function (`IrFunctionPass`), on IR bodies, by the
 * target's profile (`TargetProfile`):
 *
 * - arrays that record their element type (`nativeArrayChecks`): a read or write of an array of Dynamic or nullable elements,
 *   which may be a view of an array of another element type, goes through the natives of any storage (`__array_get_any`,
 *   `__array_set_any`, `__array_<operation>_any`), unless it stores into the function's own new array (`IrBody.OWN_STORAGE`),
 *   and so does one of an array of shared references (`IrType.SharedRef`) unless the target's reference storage is uniform
 *   (`TargetProfile.uniformReferenceStorage`), where it stays a reference array's access; a
 *   cast of a Dynamic to an array of other elements checks them (`__array_check_cast`); an array of other references is
 *   allocated typed (`IrArrayFactory.NAME`), and so is an empty array of them (`IrArrayFactory.EMPTY_TYPED`);
 * - natives that join several strings and print a number without boxing it (`nativeStringFastPaths`): a concatenation of N
 *   parts is made of concatenations of up to eight (`__string_concat<N>`), and the text of an Int or a Float
 *   (`__std_string` or `runtime.ValueText.of` of its box) `__string_from_int` or `__string_from_f64`; elsewhere a
 *   concatenation is a chain of pairs;
 * - dynamic objects of the runtime's own (`dynamicObjectLiterals`): a Dynamic object literal is one of those
 *   (`__reflect_dynamic_object`) rather than the standard library's `runtime.DynamicObject`, and its fields are stored by the
 *   runtime's store for it (`__dynamic_object_set_field`), which no class's field reflection stands in for;
 * - value classes without a header (`headerlessValueClasses`): an array native hands one back as the element pointer it is, as
 *   it cannot box it into a Dynamic or cast it back;
 * - HashLink frame storage: `RawPtr.frameBytes` (`FRAME_BYTES`) is `IrHlFrameStorage.FRAME_BYTES`.
 *
 * A rewrite puts the rows it makes before the row it rewrites, at its position, and that row last, defining what it defined, so
 * its uses stay as they are. With `--verify-ir` each function is checked first to name nothing this stage makes
 * (`IrVerifier.verifyTargetFree`).
 */
@:allow(compiler.ir.passes)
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
	/** The runtime's store of a Dynamic object literal's own field, which field reflection leaves alone (`IrObjectReflection`). */
	public static inline final DYNAMIC_OBJECT_SET_FIELD = "__dynamic_object_set_field";

	final profile:TargetProfile;
	final indexRef:IrProgramIndex;
	final declarations:IrObjectTable;
	final verifyGenerated:Bool;

	public function new(profile:TargetProfile, index:IrProgramIndex, verifyGenerated:Bool) {
		this.profile = profile;
		indexRef = index;
		declarations = IrObjectTable.ofIndex(index);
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
			case "__string_from_int", "__string_from_f64", IrArrayFactory.NAME, IrArrayFactory.EMPTY_TYPED: true;
			default: false;
		};
	}

	public static function profileFlagsOf(profile:TargetProfile):Int
		return (profile.nativeArrayChecks ? 1 : 0) | (profile.nativeStringFastPaths ? 2 : 0)
			| (profile.dynamicObjectLiterals ? 4 : 0) | (profile.headerlessValueClasses ? 8 : 0)
			| (profile.kind == TargetKind.HashLink ? 16 : 0) | (profile.uniformReferenceStorage ? 32 : 0);

	function profileFlags():Int
		return profileFlagsOf(profile);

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

	/** Lowers a single synthesized function (e.g. a structure reader) through this stage's rules. */
	public static function lowerFunction(fn:IrFunction, profile:TargetProfile, index:IrProgramIndex,
			?builder:IrBodyBuilder):IrFunction {
		var pass = new IrTargetLowering(profile, index, false);
		return pass.lowerBody(fn, new IrFactReader(pass, null, null), builder);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		reader.read(PROFILE, "");
		if (verifyGenerated)
			IrVerifier.verifyTargetFree(fn, declarations);
		return lowerBody(fn, reader);
	}

	function lowerBody(fn:IrFunction, reader:IrFactReader, ?builder:IrBodyBuilder):IrFunction {
		var body = fn.encodedBody();
		var plan = rewritePlan(body, reader);
		if (plan == Unchanged)
			return fn;
		var edited = body.forEditing(builder != null ? builder : IrBodyBuilder.worker());
		if (plan == Appending)
			edited.prepareForAppend();
		new IrTargetBodyLowering(this, edited, reader).run();
		return IrFunction.ofOwnedBody(edited, fn);
	}

	/** A shared body needs room if any rewrite appends, even when the first one only overwrites. */
	function rewritePlan(body:IrBody, reader:IrFactReader):TargetRewrite {
		var plan = TargetRewrite.Unchanged;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var kind = rewriteKind(body, row, reader);
				if (kind != Unchanged) {
					if (kind == Appending || !body.frozen)
						return kind;
					plan = kind;
				}
				row = body.nextRow(row);
			}
		}
		return plan;
	}

	/** Classify the rewrite using the row and its inputs. Recheck when applying as earlier rows may change. */
	function rewriteKind(body:IrBody, row:Int, reader:IrFactReader):TargetRewrite {
		var arrays = profile.nativeArrayChecks;
		return switch body.opcode(row) {
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				if (name == STRING_CONCAT) {
					var count = body.operandCount(row);
					count <= 2 ? Unchanged : singleConcat(count) ? InPlace : Appending;
				} else if (name == "__std_string" || name == StdlibNames.VALUE_TEXT_OF)
					profile.nativeStringFastPaths && textOperand(body, row) != null ? InPlace : Unchanged;
				else if (name == StdlibNames.DYNAMIC_OBJECT_CREATE || name == StdlibNames.DYNAMIC_OBJECT_INITIALIZE)
					profile.dynamicObjectLiterals ? InPlace : Unchanged;
				else if (name == FRAME_BYTES)
					profile.kind == TargetKind.HashLink ? InPlace : Unchanged;
				else if (name == ARRAY_ALLOC_REF)
					arrays && typedElement(body.valueType(body.output(row))) != null ? InPlace : Unchanged;
				else if (name == IrArrayFactory.EMPTY)
					arrays && typedEmpty(body, row) ? InPlace : Unchanged;
				else if (arrays && anyArrayNative(body, row) != null)
					body.valueType(body.output(row)).match(Array(Nullable(_) | Structure(_))) ? Appending : InPlace;
				else
					Unchanged;
			case IrOpcode.ArrayGet:
				if (!arrays || !viewElement(body, body.operand(row, 0))) Unchanged;
				else body.valueType(body.output(row)).match(Dyn) ? InPlace : Appending;
			case IrOpcode.ArraySet:
				if (body.aux(row) == IrBody.OWN_STORAGE) InPlace;
				else arrays && viewElement(body, body.operand(row, 0)) ? Appending : Unchanged;
			case IrOpcode.SafeCast:
				if (arrays && checksArrayCast(body, row)) Appending;
				else profile.headerlessValueClasses && headerlessArrayElement(body, row, reader) ? InPlace : Unchanged;
			case IrOpcode.ToDyn:
				profile.dynamicObjectLiterals && isDynamicObject(body, body.operand(row, 0)) ? InPlace : Unchanged;
			default: Unchanged;
		};
	}

	inline function singleConcat(count:Int):Bool
		return profile.nativeStringFastPaths && count <= MAX_CONCAT_PARTS;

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

	/** The element of an array type allocated typed: a reference that is neither Dynamic, nullable, shared, nor a structure; else null. */
	static function typedElement(type:IrType):Null<IrType>
		return switch type {
			case Array(element) if (!IrTypeTools.isDynamic(element) && !element.match(Structure(_))): element;
			default: null;
		};

	/** Whether the empty array request `row` is of references allocated typed, as `ARRAY_ALLOC_REF`'s arrays are. */
	static function typedEmpty(body:IrBody, row:Int):Bool {
		var element = typedElement(body.valueType(body.output(row)));
		return element != null && IrArrayNatives.kindOf(element) == "ref";
	}

	/**
	 * Whether `array` dispatches on its storage: an array of Dynamic or nullable elements, which may be a view of an array of
	 * another element type, or one of shared references where reference storage is typed by its element.
	 */
	function viewElement(body:IrBody, array:IrValueId):Bool {
		var type = body.valueType(array);
		return IrTypeTools.mayViewOtherStorage(type) || !profile.uniformReferenceStorage
			&& type.match(Array(SharedRef));
	}

	/** The native of any storage the array native call `row` becomes, for a receiver that dispatches; else null. */
	function anyArrayNative(body:IrBody, row:Int):Null<String> {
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
		if (!IrTypeTools.isDynamic(body.valueType(source)))
			return false;
		// Structure arrays use dynamic storage, but a cast to one must still reject incompatible typed storage.
		switch body.valueType(body.output(row)) {
			case Array(element) if (!IrTypeTools.isDynamic(element)):
			default: return false;
		}
		var box = body.definingRow(source);
		if (box < 0 || body.opcode(box) != IrOpcode.ToDyn)
			return true;
		var checked = body.definingRow(body.operand(box, 0));
		return checked < 0 || body.opcode(checked) != IrOpcode.Call || body.symbol(checked).name != ARRAY_CHECK_CAST;
	}

	/** The value class `type` holds (itself, or its `Null`), read through the fact; null for any other type. */
	static function valueClassOf(type:IrType, reader:IrFactReader):Null<String>
		return switch type {
			case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name();
				reader.read(VALUE_CLASS, name) == 1 ? name : null;
			default: null;
		};

	/**
	 * Whether the cast `row` of a Dynamic to a headerless value class (or its `Null`) gets its operand from an array native's
	 * element, which the target holds as the element pointer it is.
	 */
	static function headerlessArrayElement(body:IrBody, row:Int, reader:IrFactReader):Bool {
		var source = body.operand(row, 0), made = body.definingRow(source);
		if (made < 0 || body.opcode(made) != IrOpcode.Call || !body.valueType(source).match(Dyn))
			return false;
		var name = body.symbol(made).name, target = body.valueType(body.output(row));
		return valueClassOf(target, reader) != null && target.match(Obj(_)) && StringTools.startsWith(name, "__array_")
			&& StringTools.endsWith(name, "_ref");
	}

	/** Whether `value` is made by a Dynamic object literal's `runtime.DynamicObject.create`. */
	static function isDynamicObject(body:IrBody, value:IrValueId):Bool {
		var made = body.definingRow(value);
		return made >= 0 && body.opcode(made) == IrOpcode.Call
			&& body.symbol(made).name == StdlibNames.DYNAMIC_OBJECT_CREATE;
	}
}

private enum abstract TargetRewrite(Int) {
	var Unchanged = 0;
	var InPlace = 1;
	var Appending = 2;
}

/** One function's body lowered for the target, in place (`IrTargetLowering`). */
private class IrTargetBodyLowering {
	final lowering:IrTargetLowering;
	final profile:TargetProfile;
	final body:IrBody;
	final reader:IrFactReader;

	/** The rows the body had before the lowering: the rows it makes are lowered as they are made, and not read again. */
	final rowLimit:Int;

	var uses:Null<Array<Int>> = null;
	final literalCreates:Array<Int> = [];
	var aliased = false;

	public function new(lowering:IrTargetLowering, body:IrBody, reader:IrFactReader) {
		this.lowering = lowering;
		profile = lowering.profile;
		this.body = body;
		this.reader = reader;
		rowLimit = body.rowLimit();
	}

	public function run():Void {
		var block = 0;
		while (block < body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (row < rowLimit && lowering.rewriteKind(body, row, reader) != Unchanged)
					lower(block, row);
				row = next;
			}
			block++;
		}
		// Keep create symbols visible while matching their boxes, regardless of block order.
		for (row in literalCreates)
			body.setOperation(row, IrOpcode.Call, symbol(IrTargetLowering.DYNAMIC_OBJECT_NATIVE));
		if (aliased)
			body.sweepAliases();
	}

	function lower(block:Int, row:Int):Void
		switch body.opcode(row) {
			case IrOpcode.Call: lowerCall(block, row);
			case IrOpcode.ArrayGet:
				lowerViewRead(block, row);
			case IrOpcode.ArraySet:
				if (body.aux(row) == IrBody.OWN_STORAGE)
					body.setAux(row, 0);
				else
					lowerViewWrite(block, row);
			case IrOpcode.SafeCast:
				if (profile.nativeArrayChecks && IrTargetLowering.checksArrayCast(body, row))
					checkArrayCast(block, row);
				else
					lowerHeaderlessCast(block, row);
			case IrOpcode.ToDyn:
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
			literalCreates.push(row);
			body.setValueType(body.output(row), body.typeId(Dyn));
		} else if (name == StdlibNames.DYNAMIC_OBJECT_INITIALIZE)
			body.setOperation(row, IrOpcode.Call, symbol(IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD));
		else if (name == IrTargetLowering.FRAME_BYTES)
			body.setOperation(row, IrOpcode.Call, symbol(IrHlFrameStorage.FRAME_BYTES));
		else if (name == "__array_alloc_ref")
			body.setOperation(row, IrOpcode.Call, symbol(IrArrayFactory.NAME));
		else if (name == IrArrayFactory.EMPTY)
			body.setOperation(row, IrOpcode.Call, symbol(IrArrayFactory.EMPTY_TYPED));
		else
			lowerAnyArrayNative(block, row);
	}

	/** A concatenation of N parts: concatenations of up to eight from the first part on where the runtime has them, else pairs. */
	function lowerConcat(block:Int, row:Int):Void {
		var count = body.operandCount(row);
		// A single native call already has the right operands in order. Keep its row and definition.
		if (lowering.singleConcat(count)) {
			body.setOperation(row, IrOpcode.Call, symbol(IrTargetLowering.STRING_CONCAT + count));
			return;
		}
		var parts = [for (index in 0...count) body.operand(row, index)],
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
		if (type.match(SharedRef | Nullable(Dyn))) {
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
			case Dyn, SharedRef: value;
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
		var name = lowering.anyArrayNative(body, row);
		if (name == null)
			return;
		switch body.valueType(body.output(row)) {
			case Array(Nullable(_) | Structure(_)):
				var where = body.position(row),
					array = emit(block, row, IrOpcode.Call, Array(Dyn), symbol(name),
						[for (index in 0...body.operandCount(row)) body.operand(row, index)], where);
				replace(block, row, IrOpcode.SafeCast, 0, [emit(block, row, IrOpcode.ToDyn, Dyn, 0, [array], where)]);
			default:
				body.setOperation(row, IrOpcode.Call, symbol(name));
		}
	}

	/** The cast of a headerless value class out of an array native's element (`IrTargetLowering.headerlessArrayElement`). */
	function lowerHeaderlessCast(block:Int, row:Int):Void {
		// The runtime hands back the stored element pointer, typed as it is.
		var source = body.operand(row, 0);
		if (useCount(source) != 1)
			return;
		body.setValueType(source, body.typeId(body.valueType(body.output(row))));
		body.alias(body.output(row), source);
		aliased = true;
		body.removeRow(block, row);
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
