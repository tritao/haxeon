package compiler.ir.passes.values;

import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;

/**
 * A lane storage primitive (`IrValueLaneRuntime.primitives`): the physical addressing and barriers each target implements as a native
 * under the lane runtime's policy. A native is one when its runtime symbol is the operation's (`storageOperation`).
 */
enum abstract IrLaneStorageOperation(Int) to Int {
	var Length = 0;
	var Capacity = 1;
	var HasValidity = 2;
	var PublishLength = 3;
	var ReplaceCapacity = 4;
	var NewLike = 5;
	var Compatible = 6;
	var Fail = 7;
	var ClearScalars = 8;
	var ClearReferences = 9;
	var CopyScalars = 10;
	var CopyReferences = 11;
	var SwapScalars = 12;
	var SwapReferences = 13;
	var ReadValidity = 14;
	var WriteValidity = 15;

	/** How many operations there are: their values are `0...COUNT`. */
	public static inline final COUNT = 16;
}

/**
 * Structural policy for scalar/reference lane arrays. The storage primitives own GC barriers and
 * physical addressing; these functions own bounds, growth, overlap, validity and publication order.
 * The same SSA functions are consumed by Wasm and the native-runtime C generator.
 *
 * Each function declares its role (`IrFunctionKind.ValueLaneRuntime`) and each primitive is recognized by its runtime symbol
 * (`storageOperation`); their names (`name`, `storageName`) are only their linkage.
 */
class IrValueLaneRuntime {
	static inline final PREFIX = "$lane-runtime:";
	static inline final PRIMITIVE = "$lane-storage:";
	static inline final STORAGE_SYMBOL = "__lane_storage_";
	static final array:IrType = Array(Dyn);

	public static function functions(roundSmallCapacity:Bool = true):Array<IrFunction> return [
		capacityFor(roundSmallCapacity), reserve(), prepareWrite(), clearElement(), clearRange(), move(),
		resize(), insert(), removeAt(),
		copy(), slice(), concat(), splice(), reverse()
	];

	/** The words of `role`, as its function's name spells them: `capacity-for`, `remove-at`. */
	public static function roleName(role:IrValueLaneRole):String
		return switch role {
			case CapacityFor: "capacity-for";
			case Reserve: "reserve";
			case PrepareWrite: "prepare-write";
			case ClearElement: "clear-element";
			case ClearRange: "clear-range";
			case Move: "move";
			case Resize: "resize";
			case Insert: "insert";
			case RemoveAt: "remove-at";
			case Copy: "copy";
			case Slice: "slice";
			case Concat: "concat";
			case Splice: "splice";
			case Reverse: "reverse";
		};

	/** The linkage name of the function of `role`. */
	public static function name(role:IrValueLaneRole):String
		return PREFIX + roleName(role);

	/** The words of primitive `operation`, as its names spell them: `has-validity`, `copy-scalars`. */
	public static function storageText(operation:IrLaneStorageOperation):String
		return switch operation {
			case IrLaneStorageOperation.Length: "length";
			case IrLaneStorageOperation.Capacity: "capacity";
			case IrLaneStorageOperation.HasValidity: "has-validity";
			case IrLaneStorageOperation.PublishLength: "publish-length";
			case IrLaneStorageOperation.ReplaceCapacity: "replace-capacity";
			case IrLaneStorageOperation.NewLike: "new-like";
			case IrLaneStorageOperation.Compatible: "compatible";
			case IrLaneStorageOperation.Fail: "fail";
			case IrLaneStorageOperation.ClearScalars: "clear-scalars";
			case IrLaneStorageOperation.ClearReferences: "clear-references";
			case IrLaneStorageOperation.CopyScalars: "copy-scalars";
			case IrLaneStorageOperation.CopyReferences: "copy-references";
			case IrLaneStorageOperation.SwapScalars: "swap-scalars";
			case IrLaneStorageOperation.SwapReferences: "swap-references";
			case IrLaneStorageOperation.ReadValidity: "read-validity";
			case IrLaneStorageOperation.WriteValidity: "write-validity";
		};

	/** The linkage name of primitive `operation`'s native. */
	public static function storageName(operation:IrLaneStorageOperation):String
		return PRIMITIVE + storageText(operation);

	/** The runtime symbol of primitive `operation`, which identifies its native (`storageOperation`). */
	public static function storageSymbol(operation:IrLaneStorageOperation):String
		return STORAGE_SYMBOL + storageText(operation).split("-").join("_");

	/** The primitive `native` implements, by its runtime symbol, or null when it is none. */
	public static function storageOperation(native:IrNative):Null<IrLaneStorageOperation> {
		if (!StringTools.startsWith(native.symbol, STORAGE_SYMBOL))
			return null;
		for (index in 0...IrLaneStorageOperation.COUNT) {
			var operation:IrLaneStorageOperation = cast index;
			if (native.symbol == storageSymbol(operation))
				return operation;
		}
		return null;
	}

	/** The arguments and result of primitive `operation`, which the verifier checks its native against. */
	public static function storageSignature(operation:IrLaneStorageOperation):{arguments:Array<IrType>,
		result:IrType} return switch operation {
			case IrLaneStorageOperation.Length, IrLaneStorageOperation.Capacity: {arguments: [array], result: I32};
			case IrLaneStorageOperation.HasValidity: {arguments: [array], result: Bool};
			case IrLaneStorageOperation.PublishLength: {arguments: [array, I32], result: Void};
			case IrLaneStorageOperation.ReplaceCapacity: {arguments: [array, I32, Bool], result: Void};
			case IrLaneStorageOperation.NewLike: {arguments: [array, I32], result: array};
			case IrLaneStorageOperation.Compatible: {arguments: [array, array], result: Bool};
			case IrLaneStorageOperation.Fail: {arguments: [I32], result: Void};
			case IrLaneStorageOperation.ClearScalars, IrLaneStorageOperation.ClearReferences,
				IrLaneStorageOperation.SwapScalars,
				IrLaneStorageOperation.SwapReferences: {arguments: [array, I32, I32], result: Void};
			case IrLaneStorageOperation.CopyScalars,
				IrLaneStorageOperation.CopyReferences: {arguments: [array, I32, array, I32, I32], result: Void};
			case IrLaneStorageOperation.ReadValidity: {arguments: [array, I32], result: Bool};
			case IrLaneStorageOperation.WriteValidity: {arguments: [array, I32, Bool], result: Void};
		};

	public static function primitives():Array<IrNative>
		return [for (index in 0...IrLaneStorageOperation.COUNT) {
			var operation:IrLaneStorageOperation = cast index, signature = storageSignature(operation);
			({
				name: storageName(operation),
				library: "haxeon_runtime",
				symbol: storageSymbol(operation),
				arguments: signature.arguments,
				result: signature.result
			}:IrNative);
		}];

	public static function program(roundSmallCapacity:Bool = true):IrProgram {
		var result = new IrProgram(name(IrValueLaneRole.Reserve));
		result.functions = functions(roundSmallCapacity);
		result.natives = primitives();
		IrVerifier.verify(result);
		return result;
	}

	static function finish(b:IrBuilder, role:IrValueLaneRole, result:IrType):IrFunction
		return b.finish(name(role), result, ValueLaneRuntime(role));
	static function primitive(b:IrBuilder, operation:IrLaneStorageOperation, args:Array<IrValue>, result:IrType):IrValue
		return b.call(storageName(operation), args, result);
	static function call(b:IrBuilder, role:IrValueLaneRole, args:Array<IrValue>, result:IrType = Void):IrValue
		return b.call(name(role), args, result);
	static function length(b:IrBuilder, a:IrValue):IrValue return primitive(b, IrLaneStorageOperation.Length, [a], I32);
	static function publish(b:IrBuilder, a:IrValue, size:IrValue):Void primitive(b,
		IrLaneStorageOperation.PublishLength, [
			a,
			size
		], Void);
	static function newLike(b:IrBuilder, a:IrValue, size:IrValue):IrValue return primitive(b,
		IrLaneStorageOperation.NewLike, [
			a,
			size
		],
		array);

	static function guard(b:IrBuilder, valid:IrValue, error:Int):Void {
		var yes = b.createBlock(), no = b.createBlock();
		b.branch(valid, yes, no);
		b.select(no);
		// The primitive throws the error's message on every target.
		primitive(b, IrLaneStorageOperation.Fail, [b.constInt(error)], Void);
		b.unreachable();
		b.select(yes);
	}

	/** Select without evaluating either branch twice or relying on mutable IR registers. */
	static function choose(b:IrBuilder, condition:IrValue, yes:() -> IrValue, no:() -> IrValue):IrValue {
		var a = b.createBlock(), z = b.createBlock(), join = b.createBlock();
		b.branch(condition, a, z);
		b.select(a);
		var x = yes(), xp = b.currentBlock().id;
		b.jump(join);
		b.select(z);
		var y = no(), yp = b.currentBlock().id;
		b.jump(join);
		b.select(join);
		return b.phi(x.type, [{block: xp, value: x}, {block: yp, value: y}]);
	}

	static function when(b:IrBuilder, condition:IrValue, body:() -> Void):Void {
		var work = b.createBlock(), done = b.createBlock();
		b.branch(condition, work, done);
		b.select(work);
		body();
		b.jump(done);
		b.select(done);
	}

	static function loop(b:IrBuilder, first:IrValue, end:IrValue, body:(IrValue) -> Void):Void {
		var incoming:Array<IrPhiInput> = [{block: b.currentBlock().id, value: first}],
			header = b.createBlock(),
			work = b.createBlock(),
			done = b.createBlock();
		b.jump(header);
		b.select(header);
		var index = b.phi(I32, incoming);
		b.branch(b.less(index, end), work, done);
		b.select(work);
		body(index);
		var next = b.add(index, b.constInt(1));
		incoming.push({block: b.currentBlock().id, value: next});
		b.jump(header);
		b.select(done);
	}

	/**
	 * The capacity that holds `required` elements: the one the array has when that is enough, else twice it, or `required` when
	 * that is more. Appending so copies each element once on average and allocates about two slots for each, and a reservation, a
	 * copy or a literal, whose size is known, gets the capacity it asks for.
	 */
	static function capacityFor(roundSmallCapacity:Bool):IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			required = b.argument("capacity", I32),
			capacity = primitive(b, IrLaneStorageOperation.Capacity, [a], I32),
			done = b.createBlock(),
			grow = b.createBlock();
		b.branch(b.lessEqual(required, capacity), done, grow);
		b.select(done);
		b.returnValue(capacity);
		b.select(grow);
		// Doubling a capacity past half the range would overflow: the array then grows to what it needs.
		var doubled = choose(b, b.less(b.constInt(0x3fffffff), capacity), () -> required,
			() -> b.add(capacity, capacity)),
			next = choose(b, b.less(doubled, required), () -> required, () -> doubled);
		// A native lane is a block of its own, so the smallest hold a few elements.
		if (roundSmallCapacity) next = choose(b, b.less(next, b.constInt(4)), () -> b.constInt(4), () -> next);
		b.returnValue(next);
		return finish(b, IrValueLaneRole.CapacityFor, I32);
	}

	static function reserve():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			required = b.argument("capacity", I32),
			capacity = call(b, IrValueLaneRole.CapacityFor, [a, required], I32);
		primitive(b, IrLaneStorageOperation.ReplaceCapacity, [a, capacity, b.constBool(false)], Void);
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.Reserve, Void);
	}

	/** All conversions and leaf snapshots precede this transaction. No allocation follows its commit. */
	static function prepareWrite():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			index = b.argument("index", I32),
			inserting = b.argument("insert", Bool),
			references = b.argument("references", Bool),
			size = length(b, a),
			insertBlock = b.createBlock(),
			storeBlock = b.createBlock(),
			done = b.createBlock();
		b.branch(inserting, insertBlock, storeBlock);
		b.select(insertBlock);
		guard(b, b.less(size, b.constInt(0x7fffffff)), 2);
		var next = b.add(size, b.constInt(1)), capacity = call(b, IrValueLaneRole.CapacityFor, [a, next], I32);
		primitive(b, IrLaneStorageOperation.ReplaceCapacity, [a, capacity, references], Void);
		var position = call(b, IrValueLaneRole.Insert, [a, index], I32), inserted = b.currentBlock().id;
		b.jump(done);
		// A store stays inside the array (ADR 0031); its capacity may still change, to hold references the lanes lacked.
		b.select(storeBlock);
		guard(b, b.lessEqual(b.constInt(0), index), 0);
		guard(b, b.less(index, size), 0);
		var storeCapacity = call(b, IrValueLaneRole.CapacityFor, [a, size], I32);
		primitive(b, IrLaneStorageOperation.ReplaceCapacity, [a, storeCapacity, references], Void);
		var stored = b.currentBlock().id;
		b.jump(done);
		b.select(done);
		b.returnValue(b.phi(I32, [{block: inserted, value: position}, {block: stored, value: index}]));
		return finish(b, IrValueLaneRole.PrepareWrite, I32);
	}

	static function clearElement():IrFunction {
		var b = new IrBuilder(), a = b.argument("array", array), index = b.argument("index", I32);
		guard(b, b.lessEqual(b.constInt(0), index), 0);
		guard(b, b.less(index, length(b, a)), 0);
		call(b, IrValueLaneRole.ClearRange, [a, index, b.constInt(1)]);
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.ClearElement, Void);
	}

	static function clearRange():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			first = b.argument("first", I32),
			count = b.argument("count", I32);
		primitive(b, IrLaneStorageOperation.ClearScalars, [a, first, count], Void);
		primitive(b, IrLaneStorageOperation.ClearReferences, [a, first, count], Void);
		when(b, primitive(b, IrLaneStorageOperation.HasValidity, [a], Bool),
			() -> loop(b, first, b.add(first, count), index -> primitive(b, IrLaneStorageOperation.WriteValidity, [
				a,
				index,
				b.constBool(false)
			], Void)));
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.ClearRange, Void);
	}

	static function move():IrFunction {
		var b = new IrBuilder(),
			to = b.argument("target", array),
			target = b.argument("target-index", I32),
			from = b.argument("source", array),
			source = b.argument("source-index", I32),
			count = b.argument("count", I32);
		primitive(b, IrLaneStorageOperation.CopyScalars, [to, target, from, source, count], Void);
		primitive(b, IrLaneStorageOperation.CopyReferences, [to, target, from, source, count], Void);
		when(b, primitive(b, IrLaneStorageOperation.HasValidity, [from], Bool), () -> {
			var backward = choose(b, b.equal(to, from), () -> b.less(source, target), () -> b.constBool(false));
			loop(b, b.constInt(0), count, index -> {
				var offset = choose(b, backward, () -> b.sub(b.sub(count, b.constInt(1)), index), () -> index),
					valid = primitive(b, IrLaneStorageOperation.ReadValidity, [from, b.add(source, offset)], Bool);
				primitive(b, IrLaneStorageOperation.WriteValidity, [to, b.add(target, offset), valid], Void);
			});
		});
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.Move, Void);
	}

	static function resize():IrFunction {
		var b = new IrBuilder(), a = b.argument("array", array), size = b.argument("length", I32);
		guard(b, b.lessEqual(b.constInt(0), size), 1);
		var old = length(b, a), grow = b.createBlock(), shrink = b.createBlock(), done = b.createBlock();
		b.branch(b.less(old, size), grow, shrink);
		b.select(grow);
		call(b, IrValueLaneRole.Reserve, [a, size]);
		b.jump(done);
		b.select(shrink);
		call(b, IrValueLaneRole.ClearRange, [a, size, b.sub(old, size)]);
		b.jump(done);
		b.select(done);
		publish(b, a, size);
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.Resize, Void);
	}

	static function insert():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			input = b.argument("position", I32),
			size = length(b, a);
		guard(b, b.less(size, b.constInt(0x7fffffff)), 2);
		var adjusted = choose(b, b.less(input, b.constInt(0)), () -> b.add(input, size), () -> input),
			positive = choose(b, b.less(adjusted, b.constInt(0)), () -> b.constInt(0), () -> adjusted),
			position = choose(b, b.less(size, positive), () -> size, () -> positive),
			next = b.add(size, b.constInt(1));
		call(b, IrValueLaneRole.Reserve, [a, next]);
		publish(b, a, next);
		// The slots past the length are clear (`resize` publishes them as they are), so only an insertion before the end has
		// elements to move and a slot to clear: an append has neither.
		when(b, b.less(position, size), () -> {
			call(b, IrValueLaneRole.Move, [a, b.add(position, b.constInt(1)), a, position, b.sub(size, position)]);
			call(b, IrValueLaneRole.ClearRange, [a, position, b.constInt(1)]);
		});
		b.returnValue(position);
		return finish(b, IrValueLaneRole.Insert, I32);
	}

	static function removeAt():IrFunction {
		var b = new IrBuilder(), a = b.argument("array", array), index = b.argument("index", I32), size = length(b, a);
		guard(b, b.lessEqual(b.constInt(0), index), 0);
		guard(b, b.less(index, size), 0);
		var next = b.add(index, b.constInt(1));
		call(b, IrValueLaneRole.Move, [a, index, a, next, b.sub(size, next)]);
		call(b, IrValueLaneRole.Resize, [a, b.sub(size, b.constInt(1))]);
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.RemoveAt, Void);
	}

	static function copy():IrFunction {
		var b = new IrBuilder(), a = b.argument("array", array), size = length(b, a), result = newLike(b, a, size);
		call(b, IrValueLaneRole.Move, [result, b.constInt(0), a, b.constInt(0), size]);
		b.returnValue(result);
		return finish(b, IrValueLaneRole.Copy, array);
	}

	static function slice():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			start = b.argument("start", I32),
			end = b.argument("end", I32),
			size = length(b, a);
		function bound(value:IrValue):IrValue {
			var relative = choose(b, b.less(value, b.constInt(0)), () -> b.add(value, size), () -> value),
				positive = choose(b, b.less(relative, b.constInt(0)), () -> b.constInt(0), () -> relative);
			return choose(b, b.less(size, positive), () -> size, () -> positive);
		}
		var first = bound(start),
			last = bound(end),
			stop = choose(b, b.less(last, first), () -> first, () -> last),
			count = b.sub(stop, first),
			result = newLike(b, a, count);
		call(b, IrValueLaneRole.Move, [result, b.constInt(0), a, first, count]);
		b.returnValue(result);
		return finish(b, IrValueLaneRole.Slice, array);
	}

	static function concat():IrFunction {
		var b = new IrBuilder(), a = b.argument("left", array), z = b.argument("right", array);
		guard(b, primitive(b, IrLaneStorageOperation.Compatible, [a, z], Bool), 3);
		var left = length(b, a), right = length(b, z);
		guard(b, b.lessEqual(right, b.sub(b.constInt(0x7fffffff), left)), 2);
		var result = newLike(b, a, b.add(left, right));
		call(b, IrValueLaneRole.Move, [result, b.constInt(0), a, b.constInt(0), left]);
		call(b, IrValueLaneRole.Move, [result, left, z, b.constInt(0), right]);
		b.returnValue(result);
		return finish(b, IrValueLaneRole.Concat, array);
	}

	static function splice():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			input = b.argument("position", I32),
			requested = b.argument("length", I32),
			size = length(b, a),
			empty = b.createBlock(),
			check = b.createBlock(),
			remove = b.createBlock();
		b.branch(b.less(requested, b.constInt(0)), empty, check);
		b.select(check);
		b.branch(b.less(size, input), empty, remove);
		b.select(empty);
		b.returnValue(newLike(b, a, b.constInt(0)));
		b.select(remove);
		var relative = choose(b, b.less(input, b.constInt(0)), () -> b.add(input, size), () -> input),
			position = choose(b, b.less(relative, b.constInt(0)), () -> b.constInt(0), () -> relative),
			available = b.sub(size, position),
			count = choose(b, b.less(available, requested), () -> available, () -> requested),
			result = newLike(b, a, count),
			next = b.add(position, count);
		call(b, IrValueLaneRole.Move, [result, b.constInt(0), a, position, count]);
		call(b, IrValueLaneRole.Move, [a, position, a, next, b.sub(size, next)]);
		call(b, IrValueLaneRole.Resize, [a, b.sub(size, count)]);
		b.returnValue(result);
		return finish(b, IrValueLaneRole.Splice, array);
	}

	static function reverse():IrFunction {
		var b = new IrBuilder(),
			a = b.argument("array", array),
			size = length(b, a),
			end = b.div(size, b.constInt(2)),
			withBitmap = b.createBlock(),
			withoutBitmap = b.createBlock(),
			done = b.createBlock();
		b.branch(primitive(b, IrLaneStorageOperation.HasValidity, [a], Bool), withBitmap, withoutBitmap);
		function swaps(validity:Bool):Void loop(b, b.constInt(0), end, left -> {
			var right = b.sub(b.sub(size, b.constInt(1)), left);
			if (validity) {
				var l = primitive(b, IrLaneStorageOperation.ReadValidity, [a, left], Bool),
					r = primitive(b, IrLaneStorageOperation.ReadValidity, [a, right], Bool);
				primitive(b, IrLaneStorageOperation.SwapScalars, [a, left, right], Void);
				primitive(b, IrLaneStorageOperation.SwapReferences, [a, left, right], Void);
				primitive(b, IrLaneStorageOperation.WriteValidity, [a, left, r], Void);
				primitive(b, IrLaneStorageOperation.WriteValidity, [a, right, l], Void);
			} else {
				primitive(b, IrLaneStorageOperation.SwapScalars, [a, left, right], Void);
				primitive(b, IrLaneStorageOperation.SwapReferences, [a, left, right], Void);
			}
		});
		b.select(withBitmap);
		swaps(true);
		b.jump(done);
		b.select(withoutBitmap);
		swaps(false);
		b.jump(done);
		b.select(done);
		b.returnValue(b.constVoid());
		return finish(b, IrValueLaneRole.Reverse, Void);
	}
}
