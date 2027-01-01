package compiler.backend.wasm;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectFieldNativeLayout;
import compiler.ir.Ir.IrObjectNativeLayout;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrTypeTools;

private typedef WasmInlineSlot = {
	final path:Array<String>;
	final presence:Bool;
	final offset:Int;
	final size:Int;
	final signed:Bool;
}
private typedef WasmInlineLayout = {
	final size:Int;
	final alignment:Int;
	final slots:Array<WasmInlineSlot>;
}

typedef WasmFieldLayout = {
	final name:String;
	final offset:Int;
	final type:IrType;
	final nativeLayout:Null<IrObjectFieldNativeLayout>;
	@:optional final scalarStorage:Null<compiler.ir.Ir.IrScalarStorage>;
}

typedef WasmObjectLayout = {
	final name:String;
	final size:Int;
	final fields:Array<WasmFieldLayout>;
	final nativeLayout:Null<IrObjectNativeLayout>;
}

typedef WasmEnumLayout = {
	final name:String;
	final size:Int;
	final cases:Array<Array<IrType>>;
}

/** One authoritative linear-memory layout for all managed Haxeon values. */
class WasmLayout {
	public final program:IrProgram;
	public final runtimeTypeIds:WasmTypeIdPlan;

	public static inline final HEADER_SIZE = 8;

	/** Flat objects reserve two words after the type id for an optional owner and byte offset. */
	public static inline final FLAT_HEADER_SIZE = 16;

	public static inline final ARRAY_LENGTH_OFFSET = 8;
	public static inline final ARRAY_CAPACITY_OFFSET = 12;
	public static inline final ARRAY_DATA_POINTER_OFFSET = 16;

	/** Runtime type id of the storage element, the Wasm counterpart of HashLink's `varray.at`. */
	public static inline final ARRAY_ELEMENT_TYPE_OFFSET = 20;

	public static inline final ARRAY_HEADER_SIZE = 24;

	/** Extended header for inline value arrays. Ordinary arrays retain the 24-byte header. */
	public static inline final VALUE_ARRAY_MARKER = 0x56414c41;
	public static inline final VALUE_ARRAY_FORWARD_MARKER = 0x56414657;
	public static inline final VALUE_ARRAY_MARKER_OFFSET = 4;
	public static inline final VALUE_ARRAY_SCALAR_STRIDE_OFFSET = 24;
	public static inline final VALUE_ARRAY_REFERENCE_STRIDE_OFFSET = 28;
	public static inline final VALUE_ARRAY_REFERENCE_DATA_OFFSET = 32;
	public static inline final VALUE_ARRAY_VALIDITY_OFFSET = 36;
	public static inline final VALUE_ARRAY_READ_BRIDGE_OFFSET = 40;
	public static inline final VALUE_ARRAY_WRITE_BRIDGE_OFFSET = 44;
	public static inline final VALUE_ARRAY_ACCEPTS_BRIDGE_OFFSET = 48;
	public static inline final VALUE_ARRAY_FORWARD_HEADER_OFFSET = 52;
	public static inline final VALUE_ARRAY_HEADER_SIZE = 56;
	/** Semantic Iterator<T> type id; iterator objects otherwise share one GC-scanned kind. */
	public static inline final ITERATOR_TYPE_OFFSET = 4;
	public static inline final ITERATOR_ARRAY_OFFSET = 8;
	public static inline final ITERATOR_POSITION_OFFSET = 12;
	public static inline final ITERATOR_SIZE = 16;
	public static inline final DYN_PAYLOAD_OFFSET = 4;
	public static inline final DYN_I32_SIZE = 8;
	public static inline final DYN_I64_SIZE = 16;
	public static inline final DYN_F64_SIZE = 16;
	/**
	 * A walk record: after the type id, the record the map took when it moved its entries, and the block of positions it
	 * dropped (0 for every position). That block is a leaf: after the type id, the count, then the positions.
	 */
	public static inline final MAP_WALK_NEXT_OFFSET = 8;
	public static inline final MAP_WALK_DROPS_OFFSET = 12;
	public static inline final MAP_WALK_SIZE = 16;
	public static inline final MAP_WALK_DROPS_COUNT_OFFSET = 4;
	public static inline final MAP_WALK_DROPS_DATA_OFFSET = 8;
	/** A root frame's size in bytes: frames follow each other from the root stack's base, so it is where the next one starts. */
	public static inline final ROOT_FRAME_SIZE_OFFSET = 0;
	public static inline final ROOT_COUNT_OFFSET = 4;
	public static inline final ROOT_VALUES_OFFSET = 8;
	public static inline final ROOT_RESERVE = 65536;
	public static inline final GC_BLOCK_HEADER_SIZE = 8;
	/** The block's size including the header, a multiple of 8, with the flags below in its three low bits. */
	public static inline final GC_BLOCK_SIZE_FLAGS_OFFSET = 0;
	/**
		An allocated block's payload address, with `GC_BLOCK_OWNED_ARRAY` set on a reference array's backing block,
		whose last word then holds the owning array. A free block links to the next one here.
	 **/
	public static inline final GC_BLOCK_OWNER_OFFSET = 4;
	public static inline final GC_BLOCK_SIZE_MASK = -8;
	public static inline final GC_BLOCK_OWNED_ARRAY = 1;
	/** What an array backing block is allocated with beyond its elements, for the owning array. */
	public static inline final GC_BLOCK_OWNER_WORD_SIZE = 4;
	public static inline final GC_BLOCK_ALLOCATED = 1;
	public static inline final GC_BLOCK_MARKED = 2;
	public static inline final GC_BLOCK_SCAN_REFERENCES = 4;
	public static inline final GC_BLOCK_CLEAR_SCAN_MASK = -5;
	public static inline final GC_MIN_ALLOCATION_BUDGET = 262144;

	// hx_heap in native/wasm/heap.c: wasm32 heap state, owned by the linked C runtime (docs/design/WASM_LINEAR_RUNTIME.md).
	public static inline final HEAP_STATE_HEAP_START = 0;
	public static inline final HEAP_STATE_HEAP_TOP = 4;
	public static inline final HEAP_STATE_BUDGET = 8;
	public static inline final HEAP_STATE_FLAGS = 20;
	public static inline final HEAP_STATE_ALLOCATION_COUNT = 24;
	public static inline final HEAP_STATE_ALLOCATION_BYTES = 28;
	public static inline final HEAP_STATE_LARGEST_ALLOCATION = 32;
	public static inline final HEAP_STATE_COLLECTION_COUNT = 36;
	/** The bytes of hx_heap before its card table; the table follows them. */
	public static inline final HEAP_STATE_SIZE = 40 + 128 * 4 + 12 * 4;

	public static inline final HEAP_STATE_CARDS = HEAP_STATE_SIZE;
	public static inline final HEAP_CARD_SHIFT = 9;
	public static inline final HEAP_CARD_COUNT = 65536;
	public static inline final HEAP_FLAG_STRESS = 1;
	public static inline final HEAP_FLAG_STATS = 2;
	public static inline final HEAP_FLAG_GENERATIONAL = 4;

	public final objects:Map<String, WasmObjectLayout> = [];
	public final enums:Map<String, WasmEnumLayout> = [];
	final logicalObjects:SymbolMap<IrObject>;
	final valueLayout:WasmValueLayout;

	public function new(program:IrProgram, ?logicalProgram:IrProgram, ?runtimeTypeIds:WasmTypeIdPlan) {
		this.program = program;
		this.runtimeTypeIds = runtimeTypeIds == null ? WasmTypeIdPlan.forProgram(program) : runtimeTypeIds;
		var logical = logicalProgram == null ? program : logicalProgram;
		logicalObjects = new SymbolMap<IrObject>();
		for (object in logical.objects)
			logicalObjects.set(SymbolTable.intern(object.name), object);
		valueLayout = new WasmValueLayout(logical);
		for (object in program.objects)
			buildObjectLayout(object, []);
		for (enumDecl in program.enums)
			enums.set(enumDecl.name, enumLayout(enumDecl));
	}

	public function object(name:String):WasmObjectLayout {
		var layout = objects.get(name);
		if (layout == null)
			throw new InternalError('Unknown Wasm object layout "$name"');
		return layout;
	}

	public function field(objectName:String, fieldName:String):WasmFieldLayout {
		for (field in object(objectName).fields)
			if (field.name == fieldName)
				return field;
		throw new InternalError('Unknown field "$objectName.$fieldName" in Wasm layout');
	}

	public function enumType(name:String):WasmEnumLayout {
		var layout = enums.get(name);
		if (layout == null)
			throw new InternalError('Unknown Wasm enum layout "$name"');
		return layout;
	}

	public static function enumLayout(enumDecl:IrEnum):WasmEnumLayout {
		var maxPayload = 0;
		for (constructor in enumDecl.cases) {
			var offset = HEADER_SIZE + 4;
			for (type in constructor.params)
				offset = align(offset, alignmentOf(type)) + sizeOf(type);
			var payload = offset - (HEADER_SIZE + 4);
			if (payload > maxPayload)
				maxPayload = payload;
		}
		return {
			name: enumDecl.name,
			size: align(HEADER_SIZE + 4 + maxPayload, 8),
			cases: [for (constructor in enumDecl.cases) constructor.params]
		};
	}

	function buildObjectLayout(object:IrObject, visiting:Array<String>):WasmObjectLayout {
		var existing = objects.get(object.name);
		if (existing != null)
			return existing;
		if (visiting.indexOf(object.name) >= 0)
			throw new InternalError('Cyclic Wasm object inheritance at "${object.name}"');
		var nextVisiting = visiting.copy();
		nextVisiting.push(object.name);
		var nativeLayout = object.nativeLayout;
		if (nativeLayout != null) {
			var fields:Array<WasmFieldLayout> = [for (field in object.fields) {
				var native = field.nativeLayout;
				if (native == null)
					throw new InternalError('Flat Wasm object "${object.name}" is missing native field layout "${field.name}"');
				{
					name: field.name,
					offset: FLAT_HEADER_SIZE + native.offset,
					type: IrTypeTools.valueType(field.type),
					nativeLayout: native
				};
			}];
			var result:WasmObjectLayout = {
				name: object.name,
				size: align(FLAT_HEADER_SIZE + nativeLayout.size, 8),
				fields: fields,
				nativeLayout: nativeLayout
			};
			objects.set(object.name, result);
			return result;
		}
		var offset = HEADER_SIZE, fields:Array<WasmFieldLayout> = [];
		if (object.base != null) {
			var baseDecl:Null<IrObject> = null;
			for (candidate in program.objects)
				if (candidate.name == object.base)
					baseDecl = candidate;
			if (baseDecl == null)
				throw new InternalError('Unknown Wasm base object "${object.base}" for "${object.name}"');
			var base = buildObjectLayout(baseDecl, nextVisiting);
			fields = base.fields.copy();
			offset = base.size;
		}
		var logical = logicalObject(object.name), declared = logical == null ? object.fields : logical.fields;
		for (field in declared) {
			var valueObject = switch IrTypeTools.valueType(field.type) {
				case Obj(nameSym): var name = nameSym.name();
					logicalObject(name);
				default: null;
			},
				isInline = valueObject != null && valueObject.isValue,
				physical = isInline ? valueLayout.fields([field]) : [field];
			if (valueObject != null && valueObject.isValue) {
				var shape = inlineLayout(valueObject.name, []),
					slots = valueLayout.leaves(IrTypeTools.valueType(field.type));
				if (slots.length != shape.slots.length || physical.length != slots.length)
					throw new InternalError('Mismatched inline value layout "${object.name}.${field.name}"');
				offset = align(offset, shape.alignment);
				for (index in 0...slots.length) {
					var part = physical[index], slot = slots[index], placement = shape.slots[index];
					if (slot.path.join(".") != placement.path.join(".") || slot.isPresence != placement.presence)
						throw new InternalError('Mismatched inline value path "${object.name}.${part.name}"');
					fields.push({
						name: part.name,
						offset: offset + placement.offset,
						type: IrTypeTools.valueType(part.type),
						nativeLayout: null,
						scalarStorage: {size: placement.size, signed: placement.signed}
					});
				}
				offset += shape.size;
			} else for (part in physical) {
				// A field takes the bytes its declared width stores, as an inline value's slot does; a payload is held whole.
				var held = IrTypeTools.valueType(part.type),
					storage = compiler.ir.IrFieldStorage.scalar(part.type, part.nativeLayout),
					size = storage == null ? sizeOf(held) : storage.size;
				offset = align(offset, storage == null ? alignmentOf(held) : size);
				fields.push({
					name: part.name,
					offset: offset,
					type: held,
					nativeLayout: null,
					scalarStorage: storage
				});
				offset += size;
			}
		}
		var result:WasmObjectLayout = {
			name: object.name,
			size: align(offset, 8),
			fields: fields,
			nativeLayout: null
		};
		objects.set(object.name, result);
		return result;
	}

	inline function logicalObject(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : logicalObjects.get(id);
	}

	/** Scalar fields use their declared width; nested Flat records retain all C offsets and padding. */
	function inlineLayout(name:String, visiting:Array<String>):WasmInlineLayout {
		if (visiting.indexOf(name) >= 0) throw new InternalError('Cyclic inline Wasm value "$name"');
		var object = logicalObject(name);
		if (object == null || !object.isValue) throw new InternalError('Missing inline Wasm value "$name"');
		var nativeLayout = object.nativeLayout;
		if (nativeLayout != null) {
			var slots:Array<WasmInlineSlot> = [];
			for (slot in valueLayout.leaves(Obj(SymbolTable.intern(name)))) {
				var native = valueLayout.nativeLeaf(Obj(SymbolTable.intern(name)), slot);
				if (native == null) throw new InternalError('Missing native leaf for "$name"');
				slots.push({
					path: slot.path,
					presence: slot.isPresence,
					offset: native.offset,
					size: native.size,
					signed: native.signed
				});
			}
			return {size: nativeLayout.size, alignment: nativeLayout.alignment, slots: slots};
		}
		var offset = 0, maximum = 1, slots:Array<WasmInlineSlot> = [], next = visiting.concat([name]);
		for (field in object.fields) {
			var childName:Null<String> = switch IrTypeTools.valueType(field.type) {
				case Obj(childSym), Nullable(Obj(childSym)): var child = childSym.name();
					var declaration = logicalObject(child);
					declaration != null && declaration.isValue ? child : null;
				default: null;
			};
			if (childName != null) {
				var optional = switch IrTypeTools.valueType(field.type) {
					case Nullable(_): true;
					default: false;
				};
				if (optional) {
					slots.push({path: [field.name], presence: true, offset: offset++, size: 1, signed: false});
				}
				var nested = inlineLayout(childName, next);
				offset = align(offset, nested.alignment);
				if (nested.alignment > maximum) maximum = nested.alignment;
				for (slot in nested.slots) slots.push({
					path: [field.name].concat(slot.path),
					presence: slot.presence,
					offset: offset + slot.offset,
					size: slot.size,
					signed: slot.signed
				});
				offset += nested.size;
			} else {
				var storage = compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout),
					size = storage == null ? sizeOf(IrTypeTools.valueType(field.type)) : storage.size,
					alignment = size > 8 ? 8 : size;
				if (alignment < 1) throw new InternalError('Invalid inline field "$name.${field.name}"');
				offset = align(offset, alignment);
				if (alignment > maximum) maximum = alignment;
				slots.push({
					path: [field.name],
					presence: false,
					offset: offset,
					size: size,
					signed: storage != null && storage.signed
				});
				offset += size;
			}
		}
		return {size: align(offset, maximum), alignment: maximum, slots: slots};
	}

	public function enumField(typeName:String, constructor:Int, field:Int):{type:IrType, offset:Int} {
		var layout = enumType(typeName);
		if (constructor < 0 || constructor >= layout.cases.length)
			throw new InternalError('Unknown constructor $constructor in Wasm enum layout "$typeName"');
		var params = layout.cases[constructor];
		if (field < 0 || field >= params.length)
			throw new InternalError('Unknown field $field in Wasm enum constructor $constructor of "$typeName"');
		var offset = HEADER_SIZE + 4;
		for (index in 0...field)
			offset = align(offset, alignmentOf(params[index])) + sizeOf(params[index]);
		offset = align(offset, alignmentOf(params[field]));
		return {type: params[field], offset: offset};
	}

	/** Bytes a slot holding `type` takes: a sized integer is held in its compute type (`IrTypeTools.valueType`). */
	public static function sizeOf(type:IrType):Int
		return switch type {
			case I64 | U64: 8;
			case F64: 8;
			case Void: 0;
			default: 4;
		};

	/** Bytes between elements of an array that keeps `type`: a sized integer at its own width. */
	public static function arrayStride(type:IrType):Int
		return switch type {
			case F64 | I64 | U64: 8;
			case I8 | U8: 1;
			case I16 | U16: 2;
			default: 4;
		};

	public static function arrayAllocationSize(type:IrType, length:Int):Int
		return ARRAY_HEADER_SIZE + arrayStride(type) * length;

	public static inline final STRING_LENGTH_OFFSET = 8;
	public static inline final STRING_DATA_OFFSET = 16;

	/**
	 * A string block's size beyond its bytes: the header, and a byte after them that the zeroing allocator leaves NUL,
	 * so native code can borrow a string's bytes as a C string, as on HashLink.
	 */
	public static inline final STRING_BLOCK_OVERHEAD = STRING_DATA_OFFSET + 1;

	public static inline final BYTES_VIEW_MARKER_OFFSET = 4;
	public static inline final BYTES_VIEW_OWNER_OFFSET = 16;
	public static inline final BYTES_VIEW_DATA_OFFSET = 20;
	public static inline final BYTES_VIEW_ROOTS_OFFSET = 24;
	public static inline final BYTES_VIEW_SIZE = 32;
	public static inline final BYTES_VIEW_MAGIC = 0x48565756;
	public static inline final CLOSURE_FUNCTION_OFFSET = 8;
	public static inline final CLOSURE_SIGNATURE_OFFSET = 4;
	public static inline final STATIC_CLOSURE_FUNCTION_OFFSET = 0;
	public static inline final STATIC_CLOSURE_SIGNATURE_OFFSET = 4;
	public static inline final STATIC_CLOSURE_SIZE = 8;
	public static inline final CLOSURE_RECEIVER_OFFSET = 12;
	public static inline final CLOSURE_SIZE = 16;

	/** Reserved header tag so runtime reflection can distinguish bound closures from objects. */
	public static inline final CLOSURE_TYPE_ID = 0x484C4346;

	public static function alignmentOf(type:IrType):Int
		return switch type {
			case F64 | I64 | U64: 8;
			default: 4;
		};

	static function align(value:Int, boundary:Int):Int
		return (value + boundary - 1) & ~(boundary - 1);
}
