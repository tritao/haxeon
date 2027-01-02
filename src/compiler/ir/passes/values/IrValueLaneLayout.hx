package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrScalarStorage;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrObjectTable;
import compiler.ir.IrTypeTools;
import compiler.ir.pipeline.TargetCapabilities;

/** A few native handles have different physical representations across the supported runtimes. */
enum IrValueLaneTarget {
	HashLink;
	Wasm32;
	WasmGc;
}

/** A leaf of an inline value, addressed within one element of a collection's two lanes. */
typedef IrValueLaneSlot = {
	final path:Array<String>;
	final type:IrType;
	final isPresence:Bool;
	/** This leaf is the non-null payload of a nullable primitive. */
	final nullablePayload:Bool;
	/** Scalar word or reference slot, according to `isReference`. */
	final index:Int;
	final isReference:Bool;
	/** Offset and width in bits within the first scalar word of element zero; zero for references. */
	final bitOffset:Int;
	final bitWidth:Int;
	final signed:Bool;
}

typedef IrValueLaneShape = {
	final scalarWordBits:Int;
	/** Bits between element starts. Flat records retain their C stride, which can end within a word. */
	final scalarStrideBits:Int;
	final scalarWords:Int;
	final references:Int;
	final cLayout:Bool;
	final slots:Array<IrValueLaneSlot>;
}

private typedef LaneLeaf = {
	final path:Array<String>;
	final type:IrType;
	final isPresence:Bool;
	final nullablePayload:Bool;
	final scalar:Null<{bits:Int, signed:Bool}>;
	/** Bit offset from the beginning of the containing Flat record. */
	final flatOffset:Int;
}

private enum LanePart {
	Leaf(value:LaneLeaf);
	Flat(size:Int, alignment:Int, leaves:Array<LaneLeaf>);
}

/**
 * Deterministic scalar/reference layout shared by inline collections and their backends. Managed references occupy a
 * separate lane. A Flat value occupies its exact C byte layout, including padding; this also holds for a Flat value
 * nested in a managed struct. Packed scalar fields and C records can cross a word boundary at later element indices.
 */
class IrValueLaneLayout {
	final objects:IrObjectTable;
	final pointerBits:Int;
	final target:IrValueLaneTarget;

	public function new(objects:IrObjectTable, pointerBits:Int, target:IrValueLaneTarget) {
		if (pointerBits != 32 && pointerBits != 64) throw new InternalError('Unsupported pointer width $pointerBits');
		this.objects = objects;
		this.pointerBits = pointerBits;
		this.target = target;
	}

	/** Lane layout configured from an immutable `TargetCapabilities` descriptor. */
	public static function forCapabilities(objects:IrObjectTable, capabilities:TargetCapabilities):IrValueLaneLayout
		return new IrValueLaneLayout(objects, capabilities.pointerBits, capabilities.lanes());

	/** A shared payload word width lets overlapping enum cases address the same scalar lane. */
	public function shape(type:IrType, ?payloadWordBits:Int):IrValueLaneShape {
		if (payloadWordBits != null && payloadWordBits != 32 && payloadWordBits != 64)
			throw new InternalError('Unsupported payload word width $payloadWordBits');
		var parts:Array<LanePart> = [];
		append(type, [], [], null, parts);
		var wordBits = 32;
		for (part in parts)
			switch part {
				case Leaf(leaf): if (leaf.scalar != null && leaf.scalar.bits > 32) wordBits = 64;
				case Flat(_, _, leaves):
					for (leaf in leaves) if (leaf.scalar != null && leaf.scalar.bits > 32) wordBits = 64;
			}
		if (payloadWordBits != null) {
			if (payloadWordBits < wordBits)
				throw new InternalError('Payload word width $payloadWordBits cannot hold a $wordBits-bit leaf');
			wordBits = payloadWordBits;
		}
		var slots:Array<IrValueLaneSlot> = [], scalarBits = 0, references = 0;
		for (part in parts)
			switch part {
				case Leaf(leaf):
					var scalar = leaf.scalar;
					if (scalar == null) {
						slots.push({
							path: leaf.path,
							type: leaf.type,
							isPresence: leaf.isPresence,
							nullablePayload: leaf.nullablePayload,
							index: references++,
							isReference: true,
							bitOffset: 0,
							bitWidth: 0,
							signed: false
						});
					} else {
						var offset = scalarBits % wordBits;
						if (offset + scalar.bits > wordBits) scalarBits += wordBits - offset;
						slots.push(scalarSlot(leaf, scalarBits, wordBits));
						scalarBits += scalar.bits;
					}
				case Flat(size, alignment, leaves):
					var aligned = align(scalarBits, alignment * 8);
					for (leaf in leaves) slots.push(scalarSlot(leaf, aligned + leaf.flatOffset, wordBits));
					scalarBits = aligned + size * 8;
			}
		var cLayout = switch type {
			case Obj(nameSym): var name = nameSym.name();
				isFlat(name);
			default: false;
		};
		var stride = cLayout ? scalarBits : align(scalarBits, wordBits);
		return {
			scalarWordBits: wordBits,
			scalarStrideBits: stride,
			scalarWords: Math.trunc((stride + wordBits - 1) / wordBits),
			references: references,
			cLayout: cLayout,
			slots: slots
		};
	}

	/** Capacity uses the bit stride, not rounded words per element: Flat records can share a word. */
	public static function scalarStorageWords(shape:IrValueLaneShape, length:Int):Int {
		if (length < 0) throw new InternalError('Negative value array capacity');
		var words = Math.fceil((length * 1.0 * shape.scalarStrideBits) / shape.scalarWordBits);
		if (words > 0x7fffffff) throw new InternalError('Value array scalar lane is too large');
		return Math.trunc(words);
	}

	/** Whether two shapes lay out the same lanes. */
	public static function sameShape(left:IrValueLaneShape, right:IrValueLaneShape):Bool {
		if (left.scalarWordBits != right.scalarWordBits || left.scalarStrideBits != right.scalarStrideBits
			|| left.scalarWords != right.scalarWords || left.references != right.references
			|| left.cLayout != right.cLayout
			|| left.slots.length != right.slots.length)
			return false;
		for (index in 0...left.slots.length) {
			var a = left.slots[index], b = right.slots[index];
			if (a.isPresence != b.isPresence || a.nullablePayload != b.nullablePayload || a.index != b.index
				|| a.isReference != b.isReference || a.bitOffset != b.bitOffset || a.bitWidth != b.bitWidth
				|| a.signed != b.signed || !compiler.ir.IrTypeIdentity.same(a.type, b.type)
				|| a.path.join(".") != b.path.join("."))
				return false;
		}
		return true;
	}

	public static function referenceStorageSlots(shape:IrValueLaneShape, length:Int):Int {
		if (length < 0) throw new InternalError('Negative value array capacity');
		var slots = length * 1.0 * shape.references;
		if (slots > 0x7fffffff) throw new InternalError('Value array reference lane is too large');
		return Math.trunc(slots);
	}

	function append(type:IrType, path:Array<String>, visiting:Array<String>, storage:Null<IrScalarStorage>,
			parts:Array<LanePart>):Void {
		switch type {
			case Nullable(Obj(nameSym)) if (isValue(nameSym.name())): var name = nameSym.name();
				parts.push(Leaf(presence(path)));
				append(Obj(SymbolTable.intern(name)), path, visiting, null, parts);
			case Obj(nameSym) if (isValue(nameSym.name())): var name = nameSym.name();
				if (visiting.indexOf(name) >= 0)
					throw new InternalError('Value layout contains a by-value cycle at "$name"');
				var object = requireValue(name), next = visiting.concat([name]), nativeLayout = object.nativeLayout;
				if (nativeLayout != null) {
					var leaves:Array<LaneLeaf> = [];
					appendFlat(object, path, visiting, 0, leaves);
					parts.push(Flat(nativeLayout.size, nativeLayout.alignment, leaves));
				} else
					for (field in object.fields)
						append(IrTypeTools.valueType(field.type), path.concat([field.name]), next,
							IrFieldStorage.nullable(field.type) ?? IrFieldStorage.scalar(field.type,
							field.nativeLayout), parts);
			case Nullable(inner) if (primitive(inner)):
				parts.push(Leaf(presence(path)));
				parts.push(Leaf({
					path: path,
					type: inner,
					isPresence: false,
					nullablePayload: true,
					scalar: scalar(inner, storage),
					flatOffset: 0
				}));
			case Void: throw new InternalError('Void cannot be stored in a value lane');
			default:
				parts.push(Leaf({
					path: path,
					type: type,
					isPresence: false,
					nullablePayload: false,
					scalar: scalar(type, storage),
					flatOffset: 0
				}));
		}
	}

	/** Preserve every nested C offset; no reference is permitted in a Flat record. */
	function appendFlat(object:IrObject, path:Array<String>, visiting:Array<String>, base:Int,
			leaves:Array<LaneLeaf>):Void {
		if (visiting.indexOf(object.name) >= 0)
			throw new InternalError('Value layout contains a by-value cycle at "${object.name}"');
		var next = visiting.concat([object.name]);
		for (field in object.fields) {
			var native = field.nativeLayout;
			if (native == null) throw new InternalError('Missing Flat field layout for "${object.name}.${field.name}"');
			var fieldPath = path.concat([field.name]), offset = base + native.offset;
			if (native.inlineRecord) {
				var child = switch IrTypeTools.valueType(field.type) {
					case Obj(nameSym): var name = nameSym.name();
						requireValue(name);
					default: throw new InternalError('Invalid Flat field "${object.name}.${field.name}"');
				};
				if (child.nativeLayout == null) throw new InternalError('Missing Flat layout for "${child.name}"');
				appendFlat(child, fieldPath, next, offset, leaves);
			} else {
				var representation = scalar(IrTypeTools.valueType(field.type),
					IrFieldStorage.scalar(field.type, field.nativeLayout));
				if (representation == null)
					throw new InternalError('Flat field "${object.name}.${field.name}" is not scalar');
				leaves.push({
					path: fieldPath,
					type: IrTypeTools.valueType(field.type),
					isPresence: false,
					nullablePayload: false,
					scalar: representation,
					flatOffset: offset * 8
				});
			}
		}
	}

	static function presence(path:Array<String>):LaneLeaf
		return {
			path: path,
			type: Bool,
			isPresence: true,
			nullablePayload: false,
			scalar: {bits: 8, signed: false},
			flatOffset: 0
		};

	static function scalarSlot(leaf:LaneLeaf, start:Int, wordBits:Int):IrValueLaneSlot {
		var scalar = leaf.scalar;
		if (scalar == null) throw new InternalError('Reference leaf cannot occupy the scalar lane');
		return {
			path: leaf.path,
			type: leaf.type,
			isPresence: leaf.isPresence,
			nullablePayload: leaf.nullablePayload,
			index: Math.trunc(start / wordBits),
			isReference: false,
			bitOffset: start % wordBits,
			bitWidth: scalar.bits,
			signed: scalar.signed
		};
	}

	static function align(bits:Int, alignment:Int):Int {
		if (alignment <= 0) throw new InternalError('Invalid lane alignment $alignment');
		var remainder = bits % alignment;
		return remainder == 0 ? bits : bits + alignment - remainder;
	}

	function isValue(name:String):Bool {
		var object = objects.get(name);
		return object != null && object.isValue;
	}

	function isFlat(name:String):Bool {
		var object = objects.get(name);
		return object != null && object.isValue && object.nativeLayout != null;
	}

	function requireValue(name:String):IrObject {
		var object = objects.get(name);
		if (object == null || !object.isValue) throw new InternalError('Missing value object "$name"');
		return object;
	}

	static function primitive(type:IrType):Bool return switch type {
		case I32 | I64 | Bool | F32 | F64: true;
		default: false;
	};

	function scalar(type:IrType, storage:Null<IrScalarStorage>):Null<{bits:Int, signed:Bool}> {
		var bits = switch type {
			case Bool: 8;
			case I32 | F32 | EnumTag(_): 32;
			case I64 | F64: 64;
			case RawPtr: pointerBits;
			case TypeRef: TargetCapabilities.typeRefBitsForLane(target, pointerBits);
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK):
				var callbackBits = TargetCapabilities.nativeCallbackScalarBitsForLane(target);
				if (callbackBits == null)
					return null;
				callbackBits;
			default: return null;
		};
		if (storage != null && ((switch (type) {
			case I32: true;
			default: false;
		}) || (switch (type) {
			case I64: true;
			default: false;
		}))) bits = storage.size * 8;
		return {bits: bits, signed: storage != null && storage.signed};
	}
}
