package compiler.ir.passes.arrays;

import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite.IrValueArrayRequests;
import compiler.ir.passes.values.IrValueLaneReference;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrFunction.IrValueArraySlotOperation;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneShape;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneSlot;
import runtime.EnumOf;

typedef IrValueArraySlotCopy = {
	final source:Int;
	final target:Int;
	final type:IrType;
}
typedef IrValueArraySubslot = {
	final index:Int;
	final slot:IrValueLaneSlot;
}

/** Field accessors for an array place: each call keeps the array and index live, never a pointer into a lane. */
class IrValueArraySlotHelpers {
	final namespace:Int;
	final element:IrType;
	final shape:IrValueLaneShape;
	final access:IrValueArrayAccess;
	final checks:Array<{name:String, path:Array<String>, includeSelf:Bool}> = [];
	final optionalWrites:Array<{name:String, path:Array<String>, type:IrType}> = [];
	final scalarChecks:Array<{name:String, type:IrType}> = [];
	var built = false;

	/** Told each check a rewrite asks for (`IrValueArrayRequests`), while a memoized rewrite runs. */
	public var observer:Null<IrValueArrayRequests> = null;

	/** What every helper's name ends with: the element, as the element helpers name it (`IrValueArrayElements`). */
	final suffix:String;

	public function new(namespace:Int, element:IrType, shape:IrValueLaneShape) {
		this.namespace = namespace;
		this.element = element;
		this.shape = shape;
		this.access = new IrValueArrayAccess(shape.scalarWordBits);
		suffix = ":" + std.encoding.Base64.encode(compiler.ir.codec.IrTypeCodec.encode(element));
	}

	/** The prefix of the helpers' names, which name what each does, so a rewrite's calls name the same helper whatever else asks. */
	public static inline final PREFIX = "$value-array-slot:";

	/** The helper's name: its namespace, which keeps two rewrites of one element apart, what it does, and the element. */
	function nameOf(what:String):String
		return PREFIX + namespace + ":" + what + suffix;

	static function pathText(path:Array<String>):String
		return path.join("/");

	public function getter(slot:Int):String {
		checkSlot(slot);
		return nameOf('get:$slot');
	}

	public function setter(slot:Int):String {
		checkSlot(slot);
		return nameOf('set:$slot');
	}

	/** Request a check before evaluating the rest of a place operation. */
	public function checker(path:Array<String>, includeSelf:Bool):String {
		var observe = observer;
		if (observe != null)
			observe.check(path, includeSelf);
		for (index in 0...checks.length)
			if (checks[index].includeSelf == includeSelf
				&& samePath(checks[index].path, path)) return checks[index].name;
		if (built) throw new InternalError("Value lane place checks must be requested before generating helpers");
		var symbol = nameOf((includeSelf ? "check-self:" : "check:") + pathText(path));
		checks.push({name: symbol, path: path.copy(), includeSelf: includeSelf});
		return symbol;
	}

	/** Store an optional scalar from already-evaluated presence and payload components. */
	public function optionalSetter(path:Array<String>, type:IrType):String {
		var observe = observer;
		if (observe != null)
			observe.optionalSetter(path, type);
		var presence = slot(path, true), payload = slot(path, false, true);
		if (!EnumOf.enumEq(shape.slots[presence].type, Bool) || !EnumOf.enumEq(shape.slots[payload].type, type))
			throw new InternalError('Wrong optional scalar lane type for ${path.join(".")}');
		for (index in 0...optionalWrites.length)
			if (samePath(optionalWrites[index].path, path) && IrVerifier.sameType(optionalWrites[index].type, type))
				return optionalWrites[index].name;
		if (built) throw new InternalError("Optional lane writes must be requested before generating helpers");
		var symbol = nameOf('optional-set:${pathText(path)}:${compiler.ir.IrTypeIdentity.text(type)}');
		optionalWrites.push({name: symbol, path: path.copy(), type: type});
		return symbol;
	}

	/** Unwrap a saved optional scalar without rereading its array place after intervening calls. */
	public function requireScalar(type:IrType):String {
		var observe = observer;
		if (observe != null)
			observe.requireScalar(type);
		switch type {
			case I32, I64, F32, F64, Bool:
			default: throw new InternalError('Invalid optional scalar payload $type');
		}
		for (index in 0...scalarChecks.length)
			if (IrVerifier.sameType(scalarChecks[index].type, type)) return scalarChecks[index].name;
		if (built) throw new InternalError("Optional scalar checks must be requested before generating helpers");
		var symbol = nameOf('require:${compiler.ir.IrTypeIdentity.text(type)}');
		scalarChecks.push({name: symbol, type: type});
		return symbol;
	}

	static function samePath(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length) return false;
		for (index in 0...left.length) if (left[index] != right[index]) return false;
		return true;
	}

	/** Resolve a logical field projection without confusing an optional's flag with its payload. */
	public function slot(path:Array<String>, presence:Bool = false, nullablePayload:Bool = false):Int {
		var found = findSlot(path, presence, nullablePayload);
		if (found < 0) throw new InternalError('Missing value lane path ${path.join(".")}');
		return found;
	}

	/** Like `slot`, returning -1 when no slot matches instead of throwing. */
	public function findSlot(path:Array<String>, presence:Bool = false, nullablePayload:Bool = false):Int {
		var found = -1;
		for (index in 0...shape.slots.length) {
			var candidate = shape.slots[index];
			if (candidate.isPresence != presence || candidate.nullablePayload != nullablePayload
				|| candidate.path.length != path.length)
				continue;
			var same = true;
			for (part in 0...path.length) if (candidate.path[part] != path[part]) {
				same = false;
				break;
			}
			if (!same) continue;
			if (found >= 0) throw new InternalError('Ambiguous value lane path ${path.join(".")}');
			found = index;
		}
		return found;
	}

	/** The slot that alone holds the field at `path`, read as a `type`; -1 when the field takes several, or is held as another type. */
	public function leafSlot(path:Array<String>, type:IrType):Int {
		var found = -1;
		for (index in 0...shape.slots.length) {
			var candidate = shape.slots[index];
			if (!isPrefix(path, candidate.path, true))
				continue;
			if (found >= 0 || candidate.path.length != path.length || candidate.isPresence || candidate.nullablePayload
				|| !IrVerifier.sameType(candidate.type, type))
				return -1;
			found = index;
		}
		return found;
	}

	/** Match all leaves of two value projections, returning null when their slot shapes differ. */
	public function tryCopySlots(source:Array<String>, target:Array<String>):Null<Array<IrValueArraySlotCopy>> {
		var result:Array<IrValueArraySlotCopy> = [];
		for (targetIndex in 0...shape.slots.length) {
			var targetSlot = shape.slots[targetIndex];
			if (!isPrefix(target, targetSlot.path, true)) continue;
			var sourcePath = source.concat(targetSlot.path.slice(target.length));
			var sourceIndex = findSlot(sourcePath, targetSlot.isPresence, targetSlot.nullablePayload);
			if (sourceIndex < 0)
				return null;
			var sourceSlot = shape.slots[sourceIndex];
			if (!compatibleSlots(sourceSlot, targetSlot))
				return null;
			result.push({source: sourceIndex, target: targetIndex, type: targetSlot.type});
		}
		var sourceCount = 0;
		for (candidate in shape.slots) if (isPrefix(source, candidate.path, true)) sourceCount++;
		if (sourceCount != result.length)
			return null;
		return result;
	}

	/** Match all leaves of two value projections, including optional flags and payload slots. */
	public function copySlots(source:Array<String>, target:Array<String>):Array<IrValueArraySlotCopy> {
		var result = tryCopySlots(source, target);
		if (result == null)
			throw new InternalError('Incompatible value lane projections ${source.join(".")} and ${target.join(".")}');
		return result;
	}

	public function subtree(path:Array<String>):Array<IrValueArraySubslot> {
		return [for (index in 0...shape.slots.length) if (isPrefix(path, shape.slots[index].path, true))
			{
				index: index, slot: shape.slots[index]
			}];
	}

	static function compatibleSlots(left:IrValueLaneSlot, right:IrValueLaneSlot):Bool
		return IrVerifier.sameType(left.type, right.type) && left.isReference == right.isReference
			&& left.bitWidth == right.bitWidth && left.signed == right.signed;

	/** Generate one typed read and write function per lane leaf. Neither function allocates a value box. */
	public function functions():Array<IrFunction> {
		var result:Array<IrFunction> = [];
		emit((name, build) -> result.push(build()));
		return result;
	}

	/** Registers each lane helper by name with its lazy builder, declaring all native operations they need. */
	public function emit(add:(name:String, build:() -> IrFunction) -> Void):Void {
		built = true;
		for (index in 0...shape.slots.length) {
			var slot = shape.slots[index];
			access.declareRead(slot);
			access.declareWrite(slot);
			if (slot.isPresence)
				for (other in 0...shape.slots.length)
					if (other != index && isPrefix(slot.path, shape.slots[other].path, true))
						access.declareClear(shape.slots[other]);
			add(getter(index), () -> {
				var read = new IrBuilder(),
					readArray = read.argument("array", Array(element)),
					readIndex = read.argument("index", I32);
				read.returnValue(access.read(read, readArray, readIndex, slot));
				read.finish(getter(index), slot.type, ValueArraySlot(namespace, element,
					Read(index, slot.path.copy(), IrValueLaneReference.isCarrier(slot.type))));
			});
			add(setter(index), () -> {
				var write = new IrBuilder(),
					writeArray = write.argument("array", Array(element)),
					writeIndex = write.argument("index", I32),
					value = write.argument("value", slot.type);
				if (slot.isPresence) {
					var present = write.createBlock(), absent = write.createBlock(), done = write.createBlock();
					write.branch(value, present, absent);
					write.select(present);
					access.write(write, writeArray, writeIndex, slot, value);
					write.jump(done);
					write.select(absent);
					for (other in 0...shape.slots.length)
						if (other != index && isPrefix(slot.path, shape.slots[other].path, true))
							access.clear(write, writeArray, writeIndex, shape.slots[other]);
					access.write(write, writeArray, writeIndex, slot, value);
					write.jump(done);
					write.select(done);
				} else
					access.write(write, writeArray, writeIndex, slot, value);
				write.returnValue(write.constVoid());
				write.finish(setter(index), Void, ValueArraySlot(namespace, element,
					Write(index, slot.path.copy(), IrValueLaneReference.isCarrier(slot.type))));
			});
		}
		for (requestIndex in 0...checks.length) {
			var request = checks[requestIndex];
			add(request.name, () -> {
				var builder = new IrBuilder(),
					array = builder.argument("array", Array(element)),
					index = builder.argument("index", I32);
				builder.call("__value_array_validate", [array, index], Void);
				for (slot in shape.slots)
					if (slot.isPresence && isPrefix(slot.path, request.path, request.includeSelf)) {
						var present = access.read(builder, array, index, slot),
							yes = builder.createBlock(),
							no = builder.createBlock();
						builder.branch(present, yes, no);
						builder.select(no);
						builder.throwValue(builder.toDyn(builder.constString("Null access")));
						builder.select(yes);
					}
				builder.returnValue(builder.constVoid());
				builder.finish(request.name, Void,
					ValueArraySlot(namespace, element, Check(request.path.copy(), request.includeSelf)));
			});
		}
		for (requestIndex in 0...optionalWrites.length) {
			var request = optionalWrites[requestIndex];
			add(request.name, () -> {
				var builder = new IrBuilder(),
					array = builder.argument("array", Array(element)),
					index = builder.argument("index", I32),
					present = builder.argument("present", Bool),
					payload = builder.argument("payload", request.type),
					yes = builder.createBlock(),
					no = builder.createBlock(),
					done = builder.createBlock();
				builder.branch(present, yes, no);
				builder.select(yes);
				builder.call(setter(slot(request.path, false, true)), [array, index, payload], Void);
				builder.call(setter(slot(request.path, true)), [array, index, builder.constBool(true)], Void);
				builder.jump(done);
				builder.select(no);
				builder.call(setter(slot(request.path, true)), [array, index, builder.constBool(false)], Void);
				builder.jump(done);
				builder.select(done);
				builder.returnValue(builder.constVoid());
				builder.finish(request.name, Void,
					ValueArraySlot(namespace, element, OptionalWrite(request.path.copy(), request.type)));
			});
		}
		for (requestIndex in 0...scalarChecks.length) {
			var request = scalarChecks[requestIndex];
			add(request.name, () -> {
				var type = request.type,
					builder = new IrBuilder(),
					present = builder.argument("present", Bool),
					payload = builder.argument("payload", type),
					yes = builder.createBlock(),
					no = builder.createBlock();
				builder.branch(present, yes, no);
				builder.select(yes);
				builder.returnValue(payload);
				builder.select(no);
				builder.throwValue(builder.toDyn(builder.constString("Null access")));
				builder.finish(request.name, type, ValueArraySlot(namespace, element, RequireScalar(type)));
			});
		}
	}

	/** Call after `functions()`, which collects precisely the native operations those functions use. */
	public function natives():Array<IrNative> {
		if (!built) throw new InternalError("Value lane helpers must be generated before collecting natives");
		var result = access.natives();
		if (checks.length > 0) result.push({
			name: "__value_array_validate",
			library: "haxeon_runtime",
			symbol: "__value_array_validate",
			arguments: [Array(Dyn), I32],
			result: Void
		});
		return result;
	}

	static function isPrefix(prefix:Array<String>, path:Array<String>, includeSelf:Bool):Bool {
		if (prefix.length > path.length || (!includeSelf && prefix.length == path.length)) return false;
		for (index in 0...prefix.length) if (prefix[index] != path[index]) return false;
		return true;
	}

	function checkSlot(slot:Int):Void {
		if (slot < 0 || slot >= shape.slots.length) throw new InternalError('Invalid value lane slot $slot');
	}

}
