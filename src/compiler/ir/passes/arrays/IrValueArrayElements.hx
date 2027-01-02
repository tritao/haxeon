package compiler.ir.passes.arrays;

import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite.IrValueArrayRequests;
import compiler.ir.passes.nullability.IrNullableScalarFlow;

/**
 * Typed element boundaries, lowered to scalar call components when the backend supports them. Each helper declares the boundary it is
 * (a `ProviderOperation` of the element, `isBoundary`); its name is only a unique linkage name, which no pass reads for
 * what the helper is.
 */
class IrValueArrayElements {
	public static inline final PREFIX = "$value-array:element:";

	/**
	 * Whether `operation` (a provider's operation without its detail, `IrProviders.base`) is an element boundary: what the scalar
	 * lowering expands at its calls (`IrValueArrayScalarLowering`) and the scalar call ABI lets take lanes (`IrScalarAbiEligibility`).
	 */
	public static function isBoundary(operation:String):Bool
		return switch operation {
			case ProviderOperation.ValueArrayGet, ProviderOperation.ValueArraySet, ProviderOperation.ValueArrayPush,
				ProviderOperation.ValueArrayInsert, ProviderOperation.ValueArrayUnshift,
				ProviderOperation.ValueArrayPop,
				ProviderOperation.ValueArrayShift, ProviderOperation.ValueArrayIteratorNext,
				ProviderOperation.ValueArrayPlaceRead,
				ProviderOperation.ValueArrayPlaceWrite: true;
			default: isOptionalBoundary(operation);
		};

	/** Whether `operation` is a boundary of an array of optional value objects (`IrValueArrayOptionalComponents`). */
	public static function isOptionalBoundary(operation:String):Bool
		return switch operation {
			case ProviderOperation.ValueArrayOptionalGet, ProviderOperation.ValueArrayOptionalSet,
				ProviderOperation.ValueArrayOptionalPush, ProviderOperation.ValueArrayOptionalInsert,
				ProviderOperation.ValueArrayOptionalUnshift, ProviderOperation.ValueArrayOptionalPop,
				ProviderOperation.ValueArrayOptionalShift: true;
			default: false;
		};

	final element:IrType;
	/** Physical value carried at element boundaries; the array itself retains its logical element type. */
	public final storage:IrType;
	final helpers:IrValueArraySlotHelpers;
	final bridge:IrValueArrayBridge;
	final suffix:String;
	var iteratorUsed:Bool = false;

	public function new(element:IrType, helpers:IrValueArraySlotHelpers, bridge:IrValueArrayBridge) {
		this.element = element;
		this.helpers = helpers;
		this.bridge = bridge;
		storage = bridge.storage;
		suffix = std.encoding.Base64.encode(IrTypeCodec.encode(element));
	}

	public function getName():String return PREFIX + "get:" + suffix;
	public function setName():String return PREFIX + "set:" + suffix;
	public function pushName():String return PREFIX + "push:" + suffix;
	public function insertName():String return PREFIX + "insert:" + suffix;
	public function unshiftName():String return PREFIX + "unshift:" + suffix;
	public function popName():String return PREFIX + "pop:" + suffix;
	public function shiftName():String return PREFIX + "shift:" + suffix;
	public function iteratorNewName():String return PREFIX + "iterator-new:" + suffix;
	public function iteratorArrayName():String return PREFIX + "iterator-array:" + suffix;
	public function iteratorAdvanceName():String return PREFIX + "iterator-advance:" + suffix;
	public function iteratorNextName():String return PREFIX + "iterator-next:" + suffix;
	/** Told when a rewrite uses the iterator (`IrValueArrayRequests`), while a memoized rewrite runs. */
	public var observer:Null<IrValueArrayRequests> = null;

	public function useIterator():Void {
		var observe = observer;
		if (observe != null)
			observe.iterator();
		iteratorUsed = true;
	}
	public function natives():Array<IrNative> return !iteratorUsed ? [] : [
		{
			name: iteratorNewName(),
			library: "haxeon_runtime",
			symbol: "__value_iterator_new",
			arguments: [Array(element)],
			result: Iterator(element)
		},
		{
			name: iteratorArrayName(),
			library: "haxeon_runtime",
			symbol: "__value_iterator_array",
			arguments: [Iterator(element)],
			result: Array(element)
		},
		{
			name: iteratorAdvanceName(),
			library: "haxeon_runtime",
			symbol: "__value_iterator_advance",
			arguments: [Iterator(element)],
			result: I32
		}
	];
	public static function spliceNativeName(element:IrType):String
		return "$value-array:native-splice:" + std.encoding.Base64.encode(IrTypeCodec.encode(element));

	public function functions():Array<IrFunction> {
		var result:Array<IrFunction> = [];
		emit((name, build) -> result.push(build()));
		return result;
	}

	public function emit(add:(name:String, build:() -> IrFunction) -> Void):Void {
		var arrayType:IrType = Array(element),
			scalar = IrNullableScalarFlow.inner(element);
		inline function readNullableScalar(builder:IrBuilder, array:IrValue, index:IrValue, inner:IrType):IrValue {
			var flag = builder.call(helpers.getter(helpers.slot([], true)), [array, index], Bool),
				payload = builder.call(helpers.getter(helpers.slot([], false, true)), [array, index], inner);
			return builder.call(IrNullableScalarFlow.fieldHelperName(true, inner), [flag, payload], element);
		}
		inline function writeNullableScalar(builder:IrBuilder, array:IrValue, index:IrValue, value:IrValue,
				inner:IrType):Void {
			var absent = builder.equal(value, builder.constNull(element)),
				present = builder.equal(absent, builder.constBool(false)),
				payload = builder.call(IrNullableScalarFlow.fieldHelperName(false, inner), [value], inner);
			builder.call(helpers.setter(helpers.slot([], false, true)), [array, index, payload], Void);
			builder.call(helpers.setter(helpers.slot([], true)), [array, index, present], Void);
		}
		add(getName(), () -> {
			var get = new IrBuilder(),
				array = get.argument("array", arrayType),
				index = get.argument("index", I32);
			get.call(helpers.checker([], false), [array, index], Void);
			var inner = scalar;
			get.returnValue(inner != null ? readNullableScalar(get, array, index, inner)
				: bridge.readValue(get, array, index, storage, []));
			get.finish(getName(), storage, Provider(element, ProviderOperation.ValueArrayGet));
		});
		add(setName(), () -> {
			var set = new IrBuilder(),
				target = set.argument("array", arrayType),
				position = set.argument("index", I32),
				value = set.argument("value", storage);
			set.call("__value_array_check_index", [target, position], Void);
			var inner = scalar;
			if (inner != null)
				writeNullableScalar(set, target, position, value, inner);
			else {
				bridge.writeValue(set, target, position, value, storage, []);
				set.call("__value_array_mark", [target, position], Void);
			}
			set.returnValue(set.constVoid());
			set.finish(setName(), Void, Provider(element, ProviderOperation.ValueArraySet));
		});
		add(pushName(), () -> {
			var push = new IrBuilder(),
				pushArray = push.argument("array", arrayType),
				pushValue = push.argument("value", storage),
				length = push.freshValue("$array-length", I32);
			push.setArraySize(length, pushArray, "value-array-push");
			// A set stays inside the array (ADR 0031): a push is an insert at the end.
			var appended = push.call("__value_array_insert_empty", [pushArray, length], I32);
			// The element's index is the one just made, so the write needs none of a set's checks.
			var inner = scalar;
			if (inner != null)
				writeNullableScalar(push, pushArray, appended, pushValue, inner);
			else {
				bridge.writeValue(push, pushArray, appended, pushValue, storage, []);
				push.call("__value_array_mark", [pushArray, appended], Void);
			}
			push.returnValue(push.add(length, push.constInt(1)));
			push.finish(pushName(), I32, Provider(element, ProviderOperation.ValueArrayPush));
		});
		add(insertName(), () -> {
			var insert = new IrBuilder(),
				insertArray = insert.argument("array", arrayType),
				insertPosition = insert.argument("position", I32),
				insertValue = insert.argument("value", storage);
			var inserted = insert.call("__value_array_insert_empty", [insertArray, insertPosition], I32);
			insert.call(setName(), [insertArray, inserted, insertValue], Void);
			insert.returnValue(insert.constVoid());
			insert.finish(insertName(), Void, Provider(element, ProviderOperation.ValueArrayInsert));
		});
		add(unshiftName(), () -> {
			var unshift = new IrBuilder(),
				unshiftArray = unshift.argument("array", arrayType),
				unshiftValue = unshift.argument("value", storage),
				unshiftLength = unshift.freshValue("$array-length", I32);
			unshift.call(insertName(), [unshiftArray, unshift.constInt(0), unshiftValue], Void);
			unshift.setArraySize(unshiftLength, unshiftArray, "value-array-unshift");
			unshift.returnValue(unshiftLength);
			unshift.finish(unshiftName(), I32, Provider(element, ProviderOperation.ValueArrayUnshift));
		});
		add(popName(), () -> {
			var pop = new IrBuilder(),
				popArray = pop.argument("array", arrayType),
				popLength = pop.freshValue("$array-length", I32);
			pop.setArraySize(popLength, popArray, "value-array-pop");
			switch storage {
				case EnumTag(_):
					var absent = pop.createBlock(), present = pop.createBlock();
					pop.branch(pop.equal(popLength, pop.constInt(0)), absent, present);
					pop.select(absent);
					pop.returnValue(pop.constNull(storage));
					pop.select(present);
				default:
			}
			var popIndex = pop.sub(popLength, pop.constInt(1)),
				popValue = pop.call(getName(), [popArray, popIndex], storage);
			pop.call("__value_array_remove_at", [popArray, popIndex], Void);
			pop.returnValue(popValue);
			pop.finish(popName(), storage, Provider(element, ProviderOperation.ValueArrayPop));
		});
		add(shiftName(), () -> {
			var shift = new IrBuilder(),
				shiftArray = shift.argument("array", arrayType),
				shiftIndex = shift.constInt(0),
				shiftValue:IrValue;
			switch storage {
				case EnumTag(_):
					var length = shift.freshValue("$array-length", I32),
						absent = shift.createBlock(),
						present = shift.createBlock();
					shift.setArraySize(length, shiftArray, "value-array-shift");
					shift.branch(shift.equal(length, shift.constInt(0)), absent, present);
					shift.select(absent);
					shift.returnValue(shift.constNull(storage));
					shift.select(present);
				default:
			}
			shiftValue = shift.call(getName(), [shiftArray, shiftIndex], storage);
			shift.call("__value_array_remove_at", [shiftArray, shiftIndex], Void);
			shift.returnValue(shiftValue);
			shift.finish(shiftName(), storage, Provider(element, ProviderOperation.ValueArrayShift));
		});
		if (iteratorUsed)
			add(iteratorNextName(), () -> {
				var next = new IrBuilder(),
					iterator = next.argument("iterator", Iterator(element)),
					iteratorArray = next.call(iteratorArrayName(), [iterator], arrayType),
					iteratorIndex = next.call(iteratorAdvanceName(), [iterator], I32);
				next.call(helpers.checker([], false), [iteratorArray, iteratorIndex], Void);
				var inner = scalar;
				next.returnValue(inner != null ? readNullableScalar(next, iteratorArray, iteratorIndex, inner)
					: bridge.readValue(next, iteratorArray, iteratorIndex, storage, []));
				next.finish(iteratorNextName(), storage, Provider(element, ProviderOperation.ValueArrayIteratorNext));
			});
	}
}
