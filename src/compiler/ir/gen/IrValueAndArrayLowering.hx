package compiler.ir.gen;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.arrays.IrValueArrayElementRewrite;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.IrTypeTools;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.runtime.RuntimeType;
import compiler.types.typing.generators.ValueEqualityGenerator;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.ValueCopyLayout;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.Ir.IrValue;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrObjectFieldNativeLayout;
import compiler.core.StdlibNames;

/** Value places (optional/flat/array), value copies, array operations, specialized equality, and observable fields. */
@:allow(compiler.ir.gen)
class IrValueAndArrayLowering {
	/** The field an Observable object keeps its tracking state in, null until a tracked read of one of its fields. */
	public static inline final ObservableStateField:String = "$haxeonObservableState";

	/**
	 * The method a tracked read of an Observable object's field calls with the field's bit: one per Observable class
	 * (`IrProgramAssembler`), which makes the object's tracking state on its first tracked read and records the read. A read site
	 * holds only the branch on `ReactiveRuntime.isTracking` and the call.
	 */
	public static inline final ObservableReadMethod:String = "$haxeonObservableRead";

	static function flatValueObjectName(gen:IrGenerator, type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Class, name, []) if (gen.flatValueObjects.exists(name.symbol)): name.name;
			case TAbstract(_, _, representation): flatValueObjectName(gen, representation);
			case _: null;
		};

	static function flatObjectName(gen:IrGenerator, type:IrType):Null<String>
		return switch type {
			case Obj(nameSym) if (gen.hasFlatValueObject(nameSym.name())): var name = nameSym.name();
				name;
			case _: null;
		};

	/** The object that holds a value struct of `type`, a generic one's specialization for its arguments; null for another type. */
	static function valueRepresentationName(gen:IrGenerator, type:CompilerType):Null<String> {
		var stored = TypeRelations.abstractRepresentation(type);
		return switch stored {
			case TInstance(NominalKind.Class, name, arguments) if (gen.facts.valueClassIds.exists(name.symbol)):
				(arguments.length == 0 ? null : gen.ownerAlias(stored)) ?? name.name;
			default: null;
		};
	}

	static function isNullableValueType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(element): valueRepresentationName(gen, element) != null;
			default: false;
		};

	static function isValueType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _): gen.facts.valueClassIds.exists(name.symbol);
			default: false;
		};

	/** The class along `type`'s bases that declares `field` as an optional value (`Null` of a value class), or null. */
	static function optionalStoredFieldOwner(gen:IrGenerator, type:IrType, field:String):Null<String> {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		while (name != null) {
			var object = gen.inlineValueObject(name);
			if (object == null)
				return null;
			for (candidate in object.fields)
				if (candidate.name == field)
					return switch candidate.type {
						case Nullable(Obj(valueSym)) if (gen.facts.isValueClass(valueSym.name())): name;
						default: null;
					};
			name = object.base;
		}
		return null;
	}

	static function isInlineAtomic(gen:IrGenerator, type:IrType):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				!gen.facts.isValueClass(name);
			case Nullable(Obj(nameSym)): var name = nameSym.name();
				!gen.facts.isValueClass(name);
			default: true;
		};

	static function optionalFieldOwner(gen:IrGenerator, type:IrType, field:String):String {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError('Optional field owner must be an object');
		};
		while (name != null) {
			var object = gen.inlineValueObject(name);
			if (object == null)
				break;
			for (candidate in object.fields)
				if (candidate.name == field)
					return name;
			name = object.base;
		}
		throw new InternalError('Unknown optional field "$field"');
	}

	/** Evaluate and validate the receiver before evaluating a write's right-hand side. */
	static function prepareOptionalFieldPlaceFromOwner(gen:IrGenerator, owner:IrValue, field:String,
			pathParts:Array<String>,
			checkedDepth:Int, builder:IrBuilder, localTypes:IrLocalTypes):{
				local:TypedLocal,
				type:IrType
			} {
		var ownerLocal = new TypedLocal('$' + 'optional-place-owner:${owner.id}');
		localTypes.set(ownerLocal, owner.type);
		builder.store(ownerLocal, owner);
		var declaring = gen.inlineValueObject(optionalFieldOwner(gen, owner.type, field)),
			fieldType:Null<IrType> = null;
		if (declaring == null)
			throw new InternalError('Missing optional field owner');
		for (candidate in declaring.fields)
			if (candidate.name == field)
				fieldType = candidate.type;
		if (fieldType == null)
			throw new InternalError('Missing optional field "$field"');
		var path:Array<String> = [];
		for (index in 0...pathParts.length + 1) {
			switch fieldType {
				case Nullable(Obj(nameSym)) if (gen.facts.isValueClass(nameSym.name())): var name = nameSym.name();
					if (checkedDepth < 0 || index >= checkedDepth) {
						var flag = builder.fieldGet(builder.load(ownerLocal, owner.type),
							IrOptionalFieldPlaces.present(field, path), Bool),
							present = builder.createBlock(),
							missing = builder.createBlock();
						builder.branch(flag, present, missing);
						builder.select(missing);
						builder.throwValue(builder.toDyn(builder.constString("Null access")));
						builder.select(present);
					}
					fieldType = Obj(SymbolTable.intern(name));
				default:
			}
			if (index < pathParts.length) {
				var name = switch fieldType {
					case Obj(valueSym): var value = valueSym.name();
						value;
					default: throw new InternalError("Invalid optional field path");
				}, object = gen.inlineValueObject(name), component = pathParts[index], next:Null<IrType> = null;
				if (object == null || !object.isValue)
					throw new InternalError('Invalid optional value path through "$name"');
				for (candidate in object.fields)
					if (candidate.name == component)
						next = candidate.type;
				if (next == null)
					throw new InternalError('Unknown optional value field "$name.$component"');
				path.push(component);
				fieldType = next;
			}
		}
		return {local: ownerLocal, type: owner.type};
	}

	static function flatFieldAtPath(gen:IrGenerator, recordName:String, path:Array<String>,
			places:Null<FlatPlaces>):{
				offset:Int,
				field:IrObjectField,
				layout:IrObjectFieldNativeLayout
			} {
		var currentName = recordName, offset = 0;
		for (index in 0...path.length) {
			var object = flatObject(gen, currentName, places),
				field = object.fields.find(candidate -> candidate.name == path[index]);
			if (field == null)
				throw new InternalError('Missing Flat field "$currentName.${path[index]}"');
			var layout = flatFieldLayout(gen, currentName, field, path.slice(0, index), places);
			offset += layout.offset;
			if (index + 1 == path.length)
				return {offset: offset, field: field, layout: layout};
			if (!layout.inlineRecord)
				throw new InternalError('Flat field path traverses non-record field "$currentName.${field.name}"');
			currentName = nestedFlatName(gen, currentName, field, places);
		}
		throw new InternalError('Empty Flat field path for "$recordName"');
	}

	/** The object of the Flat value `name`, which has a native layout unless `places` says where its scalars lie. */
	static function flatObject(gen:IrGenerator, name:String, places:Null<FlatPlaces>):IrObject
		return (places == null ? gen.flatValueObject(name) : gen.inlineValueObject(name))
			?? throw new InternalError('Missing Flat value layout for "$name"');

	/**
	 * How `field`, of the Flat value `owner` at `path` in the value read or written, is stored. With `places` a scalar's offset is
	 * from that whole value, and a nested value's is 0, so that offsets add up along a path either way.
	 */
	static function flatFieldLayout(gen:IrGenerator, owner:String, field:IrObjectField, path:Array<String>,
			places:Null<FlatPlaces>):IrObjectFieldNativeLayout {
		var layout = places == null ? field.nativeLayout : places.layout(path.concat([field.name]));
		return layout ?? throw new InternalError('Missing Flat field layout for "$owner.${field.name}"');
	}

	static function flatFieldPointer(gen:IrGenerator, pointer:IrValue, offset:Int, builder:IrBuilder):IrValue
		return offset == 0 ? pointer : builder.pointerOffset(pointer, builder.constInt(offset));

	/**
	 * The Flat value `name` at `pointer`. Every field is read before the value is made: making it may collect, and the memory,
	 * which a finalizer may own, is not kept by a raw pointer to it.
	 */
	static function lowerFlatValueLoad(gen:IrGenerator, name:String, pointer:IrValue, builder:IrBuilder,
			visiting:Array<String>, ?places:FlatPlaces):IrValue {
		var scalars:Array<IrValue> = [];
		loadFlatScalars(gen, name, pointer, builder, visiting, scalars, places, []);
		scalars.reverse();
		return makeFlatValue(gen, name, builder, scalars, places, []);
	}

	/** The nested Flat value at `path` in the Flat value `name` at `pointer`, or that whole value for an empty path. */
	static function lowerFlatValueAtPath(gen:IrGenerator, name:String, path:Array<String>, pointer:IrValue,
			builder:IrBuilder, places:Null<FlatPlaces>):IrValue {
		var value = lowerFlatValueLoad(gen, name, pointer, builder, [], places), current = name;
		for (component in path) {
			var field = flatObject(gen, current, places).fields.find(candidate -> candidate.name == component);
			if (field == null)
				throw new InternalError('Missing Flat field "$current.$component"');
			value = builder.fieldGet(value, component, IrTypeTools.valueType(field.type));
			current = nestedFlatName(gen, current, field, places);
		}
		return value;
	}

	/** Adds each scalar of the Flat value `name` at `pointer` to `scalars`, in field order, those of nested values in place. */
	static function loadFlatScalars(gen:IrGenerator, name:String, pointer:IrValue, builder:IrBuilder,
			visiting:Array<String>, scalars:Array<IrValue>, places:Null<FlatPlaces>, path:Array<String>):Void {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Recursive Flat value layout while loading "$name"');
		var object = flatObject(gen, name, places);
		var nextVisiting = visiting.concat([name]);
		for (field in object.fields) {
			var fieldPath = path.concat([field.name]),
				optional = places == null ? null : places.optional(fieldPath);
			if (optional != null) {
				var presentPointer = flatFieldPointer(gen, pointer, optional.offset, builder);
				scalars.push(builder.memoryLoad(presentPointer, I32, 1, false));
				var innerScalar = optional.scalar;
				if (innerScalar != null) {
					var innerType = switch IrTypeTools.valueType(field.type) {
						case Nullable(inner): inner;
						default: IrTypeTools.valueType(field.type);
					};
					var valuePointer = flatFieldPointer(gen, pointer, innerScalar.offset, builder);
					scalars.push(builder.memoryLoad(valuePointer, innerType, innerScalar.size, innerScalar.signed));
				} else {
					var innerName = switch IrTypeTools.valueType(field.type) {
						case Nullable(Obj(sym)): sym.name();
						default: throw new InternalError('Optional flat field "$name.${field.name}" has no struct type');
					};
					loadFlatScalars(gen, innerName, pointer, builder, nextVisiting, scalars, places, fieldPath);
				}
				continue;
			}
			var layout = flatFieldLayout(gen, name, field, path, places);
			var fieldPointer = flatFieldPointer(gen, pointer, layout.offset, builder);
			if (layout.inlineRecord)
				loadFlatScalars(gen, nestedFlatName(gen, name, field, places), fieldPointer, builder, nextVisiting,
					scalars, places, fieldPath);
			else {
				if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
					throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "$name.${field.name}"');
				scalars.push(builder.memoryLoad(fieldPointer, IrTypeTools.valueType(field.type), layout.size,
					layout.signed));
			}
		}
	}

	/** A value `name` of the scalars `loadFlatScalars` read, taken from the end of `scalars`. */
	static function makeFlatValue(gen:IrGenerator, name:String, builder:IrBuilder, scalars:Array<IrValue>,
			places:Null<FlatPlaces>, path:Array<String>):IrValue {
		var object = flatObject(gen, name, places);
		var result = builder.valueInit(name);
		for (field in object.fields) {
			var fieldPath = path.concat([field.name]),
				optional = places == null ? null : places.optional(fieldPath);
			if (optional != null) {
				var present = scalars.pop();
				if (present == null)
					throw new InternalError('Flat optional field "$name.${field.name}" is missing its presence scalar');
				var fieldType = IrTypeTools.valueType(field.type),
					slotLocal = new TypedLocal('$' + 'flat-opt-load:${present.id}'),
					presentBlock = builder.createBlock(),
					doneBlock = builder.createBlock();
				builder.store(slotLocal, builder.constNull(fieldType));
				builder.branch(builder.equal(present, builder.constInt(0)), doneBlock, presentBlock);
				builder.select(presentBlock);
				var innerValue = if (optional.scalar != null) {
					var popped = scalars.pop();
					if (popped == null)
						throw new InternalError('Flat optional scalar "$name.${field.name}" is missing its value');
					popped;
				} else {
					var innerName = switch fieldType {
						case Nullable(Obj(sym)): sym.name();
						default: throw new InternalError('Optional flat field "$name.${field.name}" has no struct type');
					};
					makeFlatValue(gen, innerName, builder, scalars, places, fieldPath);
				};
				builder.store(slotLocal, gen.abiBoundaryCast(builder, innerValue, fieldType));
				builder.jump(doneBlock);
				builder.select(doneBlock);
				builder.fieldSet(result, field.name, builder.load(slotLocal, fieldType));
				continue;
			}
			var layout = flatFieldLayout(gen, name, field, path, places),
				value = layout.inlineRecord ? makeFlatValue(gen, nestedFlatName(gen, name, field, places), builder,
					scalars, places, fieldPath) : scalars.pop();
			if (value == null)
				throw new InternalError('Flat value "$name" has fewer scalars than fields');
			builder.fieldSet(result, field.name, value);
		}
		return result;
	}

	static function nestedFlatName(gen:IrGenerator, owner:String, field:IrObjectField,
			places:Null<FlatPlaces>):String {
		var nested = places == null ? flatObjectName(gen, field.type) : switch field.type {
			case Obj(name): name.name();
			case _: null;
		};
		if (nested == null)
			throw new InternalError('Flat inline field "$owner.${field.name}" has no Flat value type');
		return nested;
	}

	static function lowerFlatValueStore(gen:IrGenerator, name:String, pointer:IrValue, value:IrValue,
			builder:IrBuilder, visiting:Array<String>, ?places:FlatPlaces, ?at:Array<String>):Void {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Recursive Flat value layout while storing "$name"');
		var object = flatObject(gen, name, places), path = at ?? [];
		var nextVisiting = visiting.concat([name]);
		for (field in object.fields) {
			var fieldPath = path.concat([field.name]),
				optional = places == null ? null : places.optional(fieldPath),
				fieldValue = builder.fieldGet(value, field.name, IrTypeTools.valueType(field.type));
			if (optional != null) {
				lowerFlatOptionalStore(gen, optional, IrTypeTools.valueType(field.type), pointer, fieldValue, builder,
					nextVisiting, places, fieldPath);
				continue;
			}
			var layout = flatFieldLayout(gen, name, field, path, places);
			var fieldPointer = flatFieldPointer(gen, pointer, layout.offset, builder);
			if (layout.inlineRecord)
				lowerFlatValueStore(gen, nestedFlatName(gen, name, field, places), fieldPointer, fieldValue, builder,
					nextVisiting, places, fieldPath);
			else {
				if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
					throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "$name.${field.name}"');
				builder.memoryStore(fieldPointer, fieldValue, layout.size);
			}
		}
	}

	/** Stores an optional flat field at `pointer + optional.offset`, zeroing all bytes first so absent payloads compare equal. */
	static function lowerFlatOptionalStore(gen:IrGenerator, optional:compiler.ir.gen.FlatPlaces.FlatOptionalPlace,
			fieldType:IrType, pointer:IrValue, value:IrValue, builder:IrBuilder, visiting:Array<String>,
			places:Null<FlatPlaces>, fieldPath:Array<String>):Void {
		var zeroByte = builder.constInt(0);
		if (optional.size <= 16) {
			for (i in 0...optional.size)
				builder.memoryStore(flatFieldPointer(gen, pointer, optional.offset + i, builder), zeroByte, 1);
		} else {
			var idxLocal = new TypedLocal('$' + 'flat-opt-zero:${value.id}'),
				loopHead = builder.createOpenBlock(),
				loopBody = builder.createBlock(),
				loopDone = builder.createBlock();
			builder.store(idxLocal, builder.constInt(0));
			builder.jump(loopHead);
			builder.select(loopHead);
			var idx = builder.load(idxLocal, I32);
			builder.branch(builder.less(idx, builder.constInt(optional.size)), loopBody, loopDone);
			builder.select(loopBody);
			var bytePtr = builder.pointerOffset(flatFieldPointer(gen, pointer, optional.offset, builder), idx);
			builder.memoryStore(bytePtr, zeroByte, 1);
			builder.store(idxLocal, builder.add(idx, builder.constInt(1)));
			builder.jump(loopHead);
			builder.seal(loopHead);
			builder.select(loopDone);
		}
		var presentBlock = builder.createBlock(),
			doneBlock = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(fieldType)), doneBlock, presentBlock);
		builder.select(presentBlock);
		builder.memoryStore(flatFieldPointer(gen, pointer, optional.offset, builder), builder.constInt(1), 1);
		var innerType = switch fieldType {
			case Nullable(inner): inner;
			default: fieldType;
		};
		var unwrapped = gen.abiBoundaryCast(builder, value, innerType),
			innerScalar = optional.scalar;
		if (innerScalar != null)
			builder.memoryStore(flatFieldPointer(gen, pointer, innerScalar.offset, builder), unwrapped,
				innerScalar.size);
		else {
			var innerName = switch innerType {
				case Obj(sym): sym.name();
				default: throw new InternalError('Optional flat field "${fieldPath.join(".")}" has no struct type');
			};
			lowerFlatValueStore(gen, innerName, pointer, unwrapped, builder, visiting, places, fieldPath);
		}
		builder.jump(doneBlock);
		builder.select(doneBlock);
	}

	static function copyValue(gen:IrGenerator, builder:IrBuilder, source:IrValue, layout:ValueCopyLayout,
			localTypes:IrLocalTypes):IrValue {
		var previous = builder.beginGenerated(IrGenerator.ValueCopyReason);
		var copy = copyFields(gen, builder, source, layout, localTypes);
		builder.restoreSource(previous);
		return copy;
	}

	static function copyFields(gen:IrGenerator, builder:IrBuilder, source:IrValue, layout:ValueCopyLayout,
			localTypes:IrLocalTypes):IrValue {
		if (!copyMayBranch(gen, layout)) {
			var direct = builder.valueInit(layout.name);
			for (field in layout.fields) {
				var value = builder.fieldGet(source, field.name, gen.lowerType(field.type));
				if (field.nested != null)
					value = copyFields(gen, builder, value, field.nested, localTypes);
				builder.fieldSet(direct, field.name, value);
			}
			return direct;
		}
		var copy = builder.valueInit(layout.name),
			sourceLocal = new TypedLocal('$' + 'copy-source:${source.id}'),
			copyLocal = new TypedLocal('$' + 'copy-result:${copy.id}'),
			objectType:IrType = Obj(SymbolTable.intern(layout.name));
		localTypes.set(sourceLocal, objectType);
		localTypes.set(copyLocal, objectType);
		builder.store(sourceLocal, source);
		builder.store(copyLocal, copy);
		for (field in layout.fields) {
			var fieldType = gen.lowerType(field.type),
				value = builder.fieldGet(builder.load(sourceLocal, objectType), field.name, fieldType),
				nested = field.nested;
			if (nested != null) {
				var nullable = switch field.type {
					case TNullable(_): true;
					default: false;
				};
				if (nullable) {
					var valueLocal = new TypedLocal('$' + 'copy-nullable:${value.id}'),
						missing = builder.createBlock(),
						present = builder.createBlock(),
						done = builder.createBlock();
					localTypes.set(valueLocal, fieldType);
					builder.store(valueLocal, value);
					builder.branch(builder.equal(value, builder.constNull(fieldType)), missing, present);
					builder.select(missing);
					builder.fieldSet(builder.load(copyLocal, objectType), field.name, builder.constNull(fieldType));
					builder.jump(done);
					builder.select(present);
					var unwrapped = gen.abiBoundaryCast(builder, builder.load(valueLocal, fieldType),
						Obj(SymbolTable.intern(nested.name))),
						copied = copyFields(gen, builder, unwrapped, nested, localTypes);
					builder.fieldSet(builder.load(copyLocal, objectType), field.name,
						gen.abiBoundaryCast(builder, copied, fieldType));
					builder.jump(done);
					builder.select(done);
					continue;
				}
				value = copyFields(gen, builder, value, nested, localTypes);
			}
			builder.fieldSet(builder.load(copyLocal, objectType), field.name, value);
		}
		return builder.load(copyLocal, objectType);
	}

	static function copyMayBranch(gen:IrGenerator, layout:ValueCopyLayout):Bool {
		for (field in layout.fields)
			if (field.nested != null) {
				switch field.type {
					case TNullable(_):
						return true;
					default:
				}
				if (copyMayBranch(gen, field.nested))
					return true;
			}
		return false;
	}

	/** Insertion-sorted runs of this length seed the merge passes of `Array.sort`. */
	static inline final arraySortRun = 8;

	/**
	 * Lowers `Array.sort` to a stable bottom-up merge sort: insertion sort over runs of `arraySortRun` elements, then
	 * passes that merge neighbouring runs of doubling width. A merge copies its left run into one scratch array of the
	 * element type and merges it with the right run back into the array, so the right run's tail is already in place
	 * when the left run empties; a pair whose left run already ends at or before its right run's head is skipped. Ties
	 * take the left element, so equal elements keep their order. Elements stay typed: the comparator receives them through
	 * the ABI boundary casts it declares, and the scratch array has the element's own storage, so nothing is boxed.
	 */
	static function lowerArraySortValues(gen:IrGenerator, element:CompilerType, comparatorType:IrType, place:String,
			arrayValue:IrValue,
			comparatorValue:IrValue, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var elementType = gen.lowerType(element);
		var arrayType:IrType = Array(gen.lowerArrayElement(element));
		var comparatorArguments = switch comparatorType {
			case Function(arguments, _): arguments;
			default: throw new InternalError("Array.sort comparator must be a function");
		};
		function local(role:String, type:IrType):TypedLocal {
			var name = new TypedLocal('$' + 'sort-$role:$place');
			localTypes.set(name, type);
			return name;
		}
		var arrayLocal = local("array", arrayType),
			comparatorLocal = local("comparator", comparatorType),
			scratchLocal = local("scratch", arrayType),
			lengthLocal = local("length", I32),
			widthLocal = local("width", I32),
			lowLocal = local("low", I32),
			middleLocal = local("middle", I32),
			highLocal = local("high", I32),
			leftLocal = local("left", I32),
			rightLocal = local("right", I32),
			outLocal = local("out", I32),
			keyLocal = local("key", elementType);
		inline function int(name:TypedLocal):IrValue
			return builder.load(name, I32);
		inline function sorted():IrValue
			return builder.load(arrayLocal, arrayType);
		inline function scratch():IrValue
			return builder.load(scratchLocal, arrayType);
		inline function increment(name:TypedLocal):Void
			builder.store(name, builder.add(int(name), builder.constInt(1)));
		// Whether `cmp(a, b) > 0`, that is `a` sorts after `b`.
		function after(a:IrValue, b:IrValue):IrValue {
			var order = builder.callClosure(builder.load(comparatorLocal, comparatorType), [
				gen.abiBoundaryCast(builder, a, comparatorArguments[0]),
				gen.abiBoundaryCast(builder, b, comparatorArguments[1])
			], I32);
			return builder.less(builder.constInt(0), order);
		}
		function at(array:IrValue, index:IrValue):IrValue
			return elementGet(gen, builder, array, index, elementType, element);
		builder.store(arrayLocal, arrayValue);
		builder.store(comparatorLocal, comparatorValue);
		builder.store(lengthLocal, builder.arraySize(sorted()));

		// Insertion sort over each run [low, high).
		var runCondition = builder.createOpenBlock(),
			runBody = builder.createBlock(),
			runShortEnd = builder.createBlock(),
			runFullEnd = builder.createBlock(),
			insertCondition = builder.createOpenBlock(),
			insertBody = builder.createBlock(),
			scanCondition = builder.createOpenBlock(),
			scanCompare = builder.createBlock(),
			shift = builder.createBlock(),
			insert = builder.createBlock(),
			runNext = builder.createBlock(),
			mergeEntry = builder.createBlock(),
			done = builder.createBlock();
		builder.store(lowLocal, builder.constInt(0));
		builder.jump(runCondition);
		builder.select(runCondition);
		builder.branch(builder.less(int(lowLocal), int(lengthLocal)), runBody, mergeEntry);
		builder.select(runBody);
		builder.branch(builder.less(builder.constInt(arraySortRun), builder.sub(int(lengthLocal), int(lowLocal))),
			runFullEnd, runShortEnd);
		builder.select(runFullEnd);
		builder.store(highLocal, builder.add(int(lowLocal), builder.constInt(arraySortRun)));
		builder.store(leftLocal, builder.add(int(lowLocal), builder.constInt(1)));
		builder.jump(insertCondition);
		builder.select(runShortEnd);
		builder.store(highLocal, int(lengthLocal));
		builder.store(leftLocal, builder.add(int(lowLocal), builder.constInt(1)));
		builder.jump(insertCondition);
		builder.select(insertCondition);
		builder.branch(builder.less(int(leftLocal), int(highLocal)), insertBody, runNext);
		builder.select(insertBody);
		builder.store(keyLocal, at(sorted(), int(leftLocal)));
		builder.store(rightLocal, builder.sub(int(leftLocal), builder.constInt(1)));
		builder.jump(scanCondition);
		builder.select(scanCondition);
		builder.branch(builder.lessEqual(int(lowLocal), int(rightLocal)), scanCompare, insert);
		builder.select(scanCompare);
		builder.branch(after(at(sorted(), int(rightLocal)), builder.load(keyLocal, elementType)), shift, insert);
		builder.select(shift);
		var scan = int(rightLocal);
		elementSet(gen, builder, sorted(), builder.add(scan, builder.constInt(1)), at(sorted(), scan));
		builder.store(rightLocal, builder.sub(scan, builder.constInt(1)));
		builder.jump(scanCondition);
		builder.select(insert);
		elementSet(gen, builder, sorted(), builder.add(int(rightLocal), builder.constInt(1)),
			builder.load(keyLocal, elementType));
		increment(leftLocal);
		builder.jump(insertCondition);
		builder.select(runNext);
		builder.store(lowLocal, int(highLocal));
		builder.jump(runCondition);

		// Merge passes; the scratch array holds one left run, which is shorter than the array.
		var mergeSetup = builder.createBlock(),
			passBody = builder.createOpenBlock(),
			pairCondition = builder.createOpenBlock(),
			pairBody = builder.createBlock(),
			pairFullEnd = builder.createBlock(),
			pairShortEnd = builder.createBlock(),
			pairCheck = builder.createBlock(),
			copyStart = builder.createBlock(),
			copyCondition = builder.createOpenBlock(),
			copyBody = builder.createBlock(),
			mergeStart = builder.createBlock(),
			mergeCondition = builder.createOpenBlock(),
			mergeRight = builder.createBlock(),
			mergeCompare = builder.createBlock(),
			takeRight = builder.createBlock(),
			takeLeft = builder.createBlock(),
			pairNext = builder.createBlock(),
			passNext = builder.createBlock();
		builder.select(mergeEntry);
		builder.branch(builder.less(builder.constInt(arraySortRun), int(lengthLocal)), mergeSetup, done);
		builder.select(mergeSetup);
		builder.store(scratchLocal, lowerArrayAllocation(gen, builder, element, int(lengthLocal)));
		builder.store(widthLocal, builder.constInt(arraySortRun));
		builder.jump(passBody);
		builder.select(passBody);
		builder.store(lowLocal, builder.constInt(0));
		builder.jump(pairCondition);
		// A pair exists while a right run starts before the end: width < length - low.
		builder.select(pairCondition);
		builder.branch(builder.less(int(widthLocal), builder.sub(int(lengthLocal), int(lowLocal))), pairBody, passNext);
		builder.select(pairBody);
		builder.store(middleLocal, builder.add(int(lowLocal), int(widthLocal)));
		builder.branch(builder.less(int(widthLocal), builder.sub(int(lengthLocal), int(middleLocal))), pairFullEnd,
			pairShortEnd);
		builder.select(pairFullEnd);
		builder.store(highLocal, builder.add(int(middleLocal), int(widthLocal)));
		builder.jump(pairCheck);
		builder.select(pairShortEnd);
		builder.store(highLocal, int(lengthLocal));
		builder.jump(pairCheck);
		builder.select(pairCheck);
		builder.branch(after(at(sorted(), builder.sub(int(middleLocal), builder.constInt(1))),
			at(sorted(), int(middleLocal))), copyStart, pairNext);
		builder.select(copyStart);
		builder.store(leftLocal, builder.constInt(0));
		builder.jump(copyCondition);
		builder.select(copyCondition);
		builder.branch(builder.less(builder.add(int(lowLocal), int(leftLocal)), int(middleLocal)), copyBody,
			mergeStart);
		builder.select(copyBody);
		elementSet(gen, builder, scratch(), int(leftLocal), at(sorted(), builder.add(int(lowLocal), int(leftLocal))));
		increment(leftLocal);
		builder.jump(copyCondition);
		builder.select(mergeStart);
		builder.store(leftLocal, builder.constInt(0));
		builder.store(rightLocal, int(middleLocal));
		builder.store(outLocal, int(lowLocal));
		builder.jump(mergeCondition);
		// Once the left run is empty the rest of the right run is already in place.
		builder.select(mergeCondition);
		builder.branch(builder.less(int(leftLocal), int(widthLocal)), mergeRight, pairNext);
		builder.select(mergeRight);
		builder.branch(builder.less(int(rightLocal), int(highLocal)), mergeCompare, takeLeft);
		builder.select(mergeCompare);
		builder.branch(after(at(scratch(), int(leftLocal)), at(sorted(), int(rightLocal))), takeRight, takeLeft);
		builder.select(takeRight);
		elementSet(gen, builder, sorted(), int(outLocal), at(sorted(), int(rightLocal)));
		increment(rightLocal);
		increment(outLocal);
		builder.jump(mergeCondition);
		builder.select(takeLeft);
		elementSet(gen, builder, sorted(), int(outLocal), at(scratch(), int(leftLocal)));
		increment(leftLocal);
		increment(outLocal);
		builder.jump(mergeCondition);
		builder.select(pairNext);
		builder.store(lowLocal, int(highLocal));
		builder.jump(pairCondition);
		builder.select(passNext);
		builder.store(widthLocal, builder.add(int(widthLocal), int(widthLocal)));
		builder.branch(builder.less(int(widthLocal), int(lengthLocal)), passBody, done);
		builder.select(done);
		return builder.constVoid();
	}

	static function lowerNullableEnumEqualityFlags(gen:IrGenerator, leftNull:Bool, rightNull:Bool, left:IrValue,
			right:IrValue,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var leftLocal = new TypedLocal('$' + 'nullable-enum-left:${left.id}'),
			rightLocal = new TypedLocal('$' + 'nullable-enum-right:${right.id}'),
			resultLocal = new TypedLocal('$' + 'nullable-enum-equal:${left.id}'),
			nullBlock = builder.createBlock(),
			nonNullBlock = builder.createBlock();
		var otherNullBlock = leftNull && rightNull ? builder.createBlock() : null,
			bothNonNullBlock = leftNull && rightNull ? builder.createBlock() : null,
			joinBlock = builder.createBlock();
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		localTypes.set(resultLocal, Bool);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		var nullableValue = leftNull ? builder.load(leftLocal, left.type) : builder.load(rightLocal, right.type);
		builder.branch(builder.equal(nullableValue, builder.constNull(nullableValue.type)), nullBlock, nonNullBlock);
		builder.select(nullBlock);
		var nullResult = if (leftNull && rightNull) {
			var other = leftNull ? builder.load(rightLocal, right.type) : builder.load(leftLocal, left.type);
			builder.equal(other, builder.constNull(other.type));
		} else builder.constBool(false);
		builder.store(resultLocal, nullResult);
		builder.jump(joinBlock);
		builder.select(nonNullBlock);
		if (leftNull && rightNull) {
			var other = builder.load(rightLocal, right.type),
				otherNull = otherNullBlock ?? throw new InternalError("No block for a null right side"),
				bothNonNull = bothNonNullBlock ?? throw new InternalError("No block for two non-null sides");
			builder.branch(builder.equal(other, builder.constNull(other.type)), otherNull, bothNonNull);
			builder.select(otherNull);
			builder.store(resultLocal, builder.constBool(false));
			builder.jump(joinBlock);
			builder.select(bothNonNull);
			builder.store(resultLocal,
				builder.equal(builder.enumIndex(builder.load(leftLocal, left.type)),
				builder.enumIndex(builder.load(rightLocal, right.type))));
			builder.jump(joinBlock);
		} else {
			builder.store(resultLocal,
				builder.equal(builder.enumIndex(builder.load(leftLocal, left.type)),
				builder.enumIndex(builder.load(rightLocal, right.type))));
			builder.jump(joinBlock);
		}
		builder.select(joinBlock);
		return builder.load(resultLocal, Bool);
	}

	/**
	 * The generic class an Observable field's owner is reached through when the receiver is a `Dyn` of one whose type
	 * arguments are erased (`IrGenerator.isErasedGenericOwner`): its fields and methods are then reached through the erased
	 * operations, which dispatch to the physical class. Null when the receiver is the object itself.
	 */
	static function erasedObservableOwner(gen:IrGenerator, receiver:IrValue, ownerType:CompilerType):Null<CompilerType>
		return receiver.type.match(Dyn) && gen.isErasedGenericOwner(ownerType) ? ownerType : null;

	static function observableOwnerGet(gen:IrGenerator, builder:IrBuilder, owner:IrValue, erased:Null<CompilerType>,
			field:String, type:IrType):IrValue
		return erased == null ? builder.fieldGet(owner, field, type) : builder.call(gen.erasedOwnerOperation(erased,
			"get", field), [owner], type);

	static function lowerObservableFieldReadValue(gen:IrGenerator, receiverValue:IrValue, ownerType:CompilerType,
			field:String, fieldBit:Int, resultType:IrType, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var serial = gen.scratch.observableAccessSerial++,
			receiverLocal = new TypedLocal('$' + 'observable-read-owner:$serial'),
			erased = erasedObservableOwner(gen, receiverValue, ownerType);
		localTypes.set(receiverLocal, receiverValue.type);
		builder.store(receiverLocal, receiverValue);
		var trackingBlock = builder.createBlock(),
			readBlock = builder.createBlock();
		builder.branch(builder.call(StdlibNames.IS_TRACKING, [], Bool), trackingBlock, readBlock);
		builder.select(trackingBlock);
		if (erased == null)
			builder.methodCall(builder.load(receiverLocal, receiverValue.type), ObservableReadMethod,
				[builder.constInt(fieldBit)], Void);
		else
			builder.call(gen.erasedOwnerOperation(erased, "call", ObservableReadMethod), [
				builder.load(receiverLocal, receiverValue.type),
				builder.constInt(fieldBit)
			], Void);
		builder.jump(readBlock);
		builder.select(readBlock);
		return observableOwnerGet(gen, builder, builder.load(receiverLocal, receiverValue.type), erased, field,
			resultType);
	}

	static function observableFieldChanged(gen:IrGenerator, type:CompilerType, before:IrValue, after:IrValue,
			builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		if (switch before.type {
			case F32 | F64 | Nullable(F32 | F64): true;
			default: false;
		})
			return builder.equal(lowerFloatMapKeyEquality(gen, before, after, builder, localTypes),
			builder.constBool(false));
		if (gen.usesDeclaredEquality(type))
			return builder.equal(builder.call(ValueEqualityGenerator.equalsName(type), [before, after], Bool),
				builder.constBool(false));
		if (gen.isValueClassType(type))
			return builder.constBool(true);
		return switch type {
			case TDynamic:
				builder.equal(builder.call("__dynamic_equal", [builder.toDyn(before), builder.toDyn(after)], Bool),
					builder.constBool(false));
			case TInstance(NominalKind.Enum, name, _) | TNullable(TInstance(NominalKind.Enum, name, _)):
				if (gen.facts.enumEquatableTypeIds.exists(name.symbol))
					builder.equal(builder.call(compiler.types.typing.enums.EnumEqualityGenerator.equalsName(type),
						[
							before,
							after
						], Bool),
						builder.constBool(false));
				else builder.constBool(true);
			case TString, TNullable(TString):
				builder.equal(builder.call("__string_equal", [before, after], Bool), builder.constBool(false));
			case _ if (isNullableScalar(before.type)):
				builder.equal(lowerNullableScalarEquality(gen, before, after, builder, localTypes),
					builder.constBool(false));
			case _:
				builder.equal(builder.equal(before, after), builder.constBool(false));
		};
	}

	static function lowerObservableFieldWrite(gen:IrGenerator, receiver:IrValue, ownerType:CompilerType, field:String,
			fieldBit:Int, fieldType:CompilerType, before:IrValue, after:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var erased = erasedObservableOwner(gen, receiver, ownerType),
			serial = gen.scratch.observableAccessSerial++,
			receiverLocal = new TypedLocal('$' + 'observable-write-owner:$serial'),
			beforeLocal = new TypedLocal('$' + 'observable-write-before:$serial'),
			afterLocal = new TypedLocal('$' + 'observable-write-after:$serial'),
			beforeType = before.type,
			afterType = after.type;
		localTypes.set(receiverLocal, receiver.type);
		localTypes.set(beforeLocal, beforeType);
		localTypes.set(afterLocal, afterType);
		builder.store(receiverLocal, receiver);
		builder.store(beforeLocal, before);
		builder.store(afterLocal, after);
		var changed = observableFieldChanged(gen, fieldType, builder.load(beforeLocal, beforeType),
			builder.load(afterLocal, afterType), builder, localTypes),
			changedLocal = new TypedLocal('$' + 'observable-write-changed:$serial'),
			doneBlock = builder.createBlock();
		localTypes.set(changedLocal, Bool);
		builder.store(changedLocal, changed);
		var sourceType:IrType = Obj(SymbolTable.intern(StdlibNames.OBSERVABLE_SOURCE)),
			sourceLocal = new TypedLocal('$' + 'observable-write-source:$serial');
		localTypes.set(sourceLocal, sourceType);
		builder.store(sourceLocal,
			observableOwnerGet(gen, builder, builder.load(receiverLocal, receiver.type), erased, ObservableStateField,
			sourceType));
		var statusLocal = new TypedLocal('$' + 'observable-write-status:$serial');
		localTypes.set(statusLocal, I32);
		builder.store(statusLocal, builder.call(StdlibNames.OBSERVABLE_WRITE_STATUS, [
			builder.load(sourceLocal, sourceType),
			builder.constInt(fieldBit),
			builder.toDyn(builder.load(receiverLocal, receiver.type))
		], I32));
		var blockedBlock = builder.createBlock(),
			allowedBlock = builder.createBlock(),
			wrongThreadBlock = builder.createBlock(),
			trackingBlock = builder.createBlock();
		builder.branch(builder.equal(builder.load(statusLocal, I32), builder.constInt(0)), allowedBlock, blockedBlock);
		builder.select(blockedBlock);
		builder.branch(builder.equal(builder.load(statusLocal, I32), builder.constInt(2)), wrongThreadBlock,
			trackingBlock);
		builder.select(wrongThreadBlock);
		var sourceLabel = switch receiver.type {
			case Obj(nameSym): var name = nameSym.name();
				name + "." + field;
			default: field;
		};
		builder.throwValue(builder.toDyn(builder.constString("Cannot write Observable field " + sourceLabel
			+ " from a non-owner thread")));
		builder.select(trackingBlock);
		builder.throwValue(builder.toDyn(builder.constString("Cannot write Observable field " + field
			+ " inside a reactive tracking scope")));
		builder.select(allowedBlock);
		if (erased == null)
			builder.fieldSet(builder.load(receiverLocal, receiver.type), field, builder.load(afterLocal, afterType));
		else
			builder.call(gen.erasedOwnerOperation(erased, "set", field), [
				builder.load(receiverLocal, receiver.type),
				builder.load(afterLocal, afterType)
			], Void);
		var invalidateBlock = builder.createBlock();
		builder.branch(builder.load(changedLocal, Bool), invalidateBlock, doneBlock);
		builder.select(invalidateBlock);
		builder.call(StdlibNames.INVALIDATE_OBSERVABLE, [
			builder.load(sourceLocal, sourceType),
			builder.constInt(fieldBit)
		], Void);
		builder.jump(doneBlock);
		builder.select(doneBlock);
		return builder.load(beforeLocal, beforeType);
	}

	/** Whether an array of `type` is a value array, whose operations need the element's declared value semantics. */
	static function arrayValueElement(gen:IrGenerator, type:IrType):Bool
		return IrValueArrayProgramRewrite.holdsValueObjects(type, name -> {
			var object = gen.inlineValueObject(name);
			object != null && object.isValue;
		});

	/**
	 * The empty `ReadOnlyArray` of `element`, a request that names no storage (`IrArrayFactory.EMPTY`): the array factory
	 * picks its singleton after storage selection, typed where a target's arrays record their element type (`IrTargetLowering`).
	 */
	static function lowerEmptyReadOnlyArray(gen:IrGenerator, builder:IrBuilder, element:CompilerType):IrValue
		return builder.call(IrArrayFactory.EMPTY, [], Array(gen.lowerArrayElement(element)));

	/** A new array of `element`; its exact element type stays on the `NewArray` instruction into every backend. */
	static function lowerArrayAllocation(gen:IrGenerator, builder:IrBuilder, element:CompilerType,
			length:IrValue):IrValue
		return builder.newArray(length, Array(gen.lowerArrayElement(element)));

	static function arrayElementType(gen:IrGenerator, array:IrValue):Null<IrType>
		return switch array.type {
			case Array(element): element;
			default: null;
		};

	/**
	 * Reads one element. A read of an array of Dynamic (or nullable) elements, which may be a view of an array of another
	 * element type, dispatches on its storage where the target's arrays record their element type (`IrTargetLowering`).
	 */
	static inline function elementGet(gen:IrGenerator, builder:IrBuilder, array:IrValue, index:IrValue,
			type:IrType, ?elementType:CompilerType):IrValue {
		var nonNull = gen.scratch.strictNullSafety && elementType != null
			&& !compiler.types.typing.NullSafety.acceptsNull(elementType)
			&& compiler.ir.pipeline.IrProgramDeclarations.isNonNullReferenceIrType(type);
		return builder.arrayGet(array, index, type, nonNull);
	}

	/** Writes one element; a target converts a write through an Array<Dynamic> view to its storage's element type (`IrTargetLowering`). */
	static inline function elementSet(gen:IrGenerator, builder:IrBuilder, array:IrValue, index:IrValue,
			value:IrValue):Void
		builder.arraySet(array, index, value);

	static function isNullableScalar(type:IrType):Bool
		return switch type {
			case Nullable(I32 | I64 | F32 | F64 | Bool): true;
			default: false;
		};

	/** Dynamic reactive values use ordinary dynamic equality, with a reflexive Float NaN case. */
	static function lowerDynamicChangeEquality(gen:IrGenerator, left:IrValue, right:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var id = gen.scratch.arrayValuePlaceSerial++,
			leftLocal = new TypedLocal('$' + 'change-left:$id'),
			rightLocal = new TypedLocal('$' + 'change-right:$id'),
			resultLocal = new TypedLocal('$' + 'change-result:$id'),
			equalBlock = builder.createBlock(),
			leftTypeBlock = builder.createBlock(),
			rightTypeBlock = builder.createBlock(),
			leftNanBlock = builder.createBlock(),
			rightNanBlock = builder.createBlock(),
			unequalBlock = builder.createBlock(),
			done = builder.createBlock();
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		localTypes.set(resultLocal, Bool);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		function eq(a:TypedLocal, b:TypedLocal):IrValue
			return builder.call("__dynamic_equal", [builder.load(a, left.type), builder.load(b, right.type)], Bool);
		builder.branch(eq(leftLocal, rightLocal), equalBlock, leftTypeBlock);
		builder.select(leftTypeBlock);
		builder.branch(builder.call("__std_is_of_type", [builder.load(leftLocal, left.type), builder.typeValue(F64)],
			Bool), rightTypeBlock, unequalBlock);
		builder.select(rightTypeBlock);
		builder.branch(builder.call("__std_is_of_type", [builder.load(rightLocal, right.type), builder.typeValue(F64)],
			Bool), leftNanBlock, unequalBlock);
		builder.select(leftNanBlock);
		var leftFloat = builder.safeCast(builder.load(leftLocal, left.type), F64);
		builder.branch(builder.equal(leftFloat, leftFloat), unequalBlock, rightNanBlock);
		builder.select(rightNanBlock);
		var rightFloat = builder.safeCast(builder.load(rightLocal, right.type), F64);
		builder.branch(builder.equal(rightFloat, rightFloat), unequalBlock, equalBlock);
		builder.select(equalBlock);
		builder.store(resultLocal, builder.constBool(true));
		builder.jump(done);
		builder.select(unequalBlock);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	/** Map Float equivalence includes NaNs while preserving null and signed-zero behavior. */
	static function lowerFloatMapKeyEquality(gen:IrGenerator, left:IrValue, right:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var id = gen.scratch.arrayValuePlaceSerial++,
			resultLocal = new TypedLocal('$' + 'float-map-key-equality:$id'),
			leftLocal = new TypedLocal('$' + 'float-map-key-left:$id'),
			rightLocal = new TypedLocal('$' + 'float-map-key-right:$id'),
			equalBlock = builder.createBlock(),
			checkLeft = builder.createBlock(),
			checkRight = builder.createBlock(),
			unequalBlock = builder.createBlock(),
			done = builder.createBlock();
		localTypes.set(resultLocal, Bool);
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		function equal(a:TypedLocal, b:TypedLocal):IrValue {
			var first = builder.load(a, left.type),
				second = builder.load(b, right.type);
			return switch first.type {
				case Nullable(_): lowerNullableScalarEquality(gen, first, second, builder, localTypes);
				default: builder.equal(first, second);
			};
		}
		builder.branch(equal(leftLocal, rightLocal), equalBlock, checkLeft);
		builder.select(checkLeft);
		builder.branch(equal(leftLocal, leftLocal), unequalBlock, checkRight);
		builder.select(checkRight);
		builder.branch(equal(rightLocal, rightLocal), unequalBlock, equalBlock);
		builder.select(equalBlock);
		builder.store(resultLocal, builder.constBool(true));
		builder.jump(done);
		builder.select(unequalBlock);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	/** Typed nullable scalar equality compares payloads, preserving IEEE float equality and null semantics. */
	static function lowerNullableScalarEquality(gen:IrGenerator, left:IrValue, right:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var inner = switch left.type {
			case Nullable(value): value;
			default: throw new InternalError("Expected nullable scalar");
		}, id = gen.scratch.arrayValuePlaceSerial++, resultLocal = new TypedLocal('$' + 'nullable-equality:$id'),
			leftLocal = new TypedLocal('$' + 'nullable-equality-left:$id'), rightLocal = new TypedLocal('$'
			+ 'nullable-equality-right:$id'), absent = builder.createBlock(), present = builder.createBlock(),
			compare = builder.createBlock(), missing = builder.createBlock(), done = builder.createBlock();
		localTypes.set(resultLocal, Bool);
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		builder.branch(builder.equal(builder.load(leftLocal, left.type), builder.constNull(left.type)), absent,
			present);
		builder.select(absent);
		builder.store(resultLocal, builder.equal(builder.load(rightLocal, right.type), builder.constNull(right.type)));
		builder.jump(done);
		builder.select(present);
		builder.branch(builder.equal(builder.load(rightLocal, right.type), builder.constNull(right.type)), missing,
			compare);
		builder.select(missing);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(compare);
		builder.store(resultLocal,
			builder.equal(builder.safeCast(builder.load(leftLocal, left.type), inner),
			builder.safeCast(builder.load(rightLocal, right.type), inner)));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	static function usesArraySearchEquality(gen:IrGenerator, element:CompilerType):Bool {
		var type = gen.lowerType(element);
		return type.match(Dyn | SharedRef | Structure(_)) || isNullableScalar(type) || arrayValueElement(gen, type)
			|| IrSwitchLowering.isEnumType(gen, element);
	}

	/** Use the element's equality when its storage does not support a direct comparison. */
	static function lowerValueArrayIndexOf(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes,
			element:CompilerType,
			arguments:Array<IrValue>):IrValue {
		var array = arguments[0],
			needle = arguments[1],
			id = gen.scratch.arrayValuePlaceSerial++,
			arrayLocal = new TypedLocal('$' + 'value-index-array:$id'),
			needleLocal = new TypedLocal('$' + 'value-index-needle:$id'),
			indexLocal = new TypedLocal('$' + 'value-index-position:$id'),
			resultLocal = new TypedLocal('$' + 'value-index-result:$id'),
			check = builder.createOpenBlock(),
			body = builder.createBlock(),
			found = builder.createBlock(),
			next = builder.createBlock(),
			done = builder.createBlock(),
			valueType = gen.lowerType(element);
		localTypes.set(arrayLocal, array.type);
		localTypes.set(needleLocal, needle.type);
		localTypes.set(indexLocal, I32);
		localTypes.set(resultLocal, I32);
		builder.store(arrayLocal, array);
		builder.store(needleLocal, needle);
		builder.store(indexLocal, builder.constInt(0));
		builder.store(resultLocal, builder.constInt(-1));
		builder.jump(check);
		builder.select(check);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(arrayLocal, array.type))), body, done);
		builder.select(body);
		var source = builder.load(arrayLocal, array.type),
			index = builder.load(indexLocal, I32),
			value = valueType.match(Dyn) ? builder.call("__array_get_any", [source, index],
				Dyn) : elementGet(gen, builder, source, index, valueType, element),
			needleValue = builder.load(needleLocal, needle.type),
			previous = builder.beginGenerated("value-array-index-equality"),
			equal = switch valueType {
				case Nullable(_) if (isNullableScalar(valueType)): lowerNullableScalarEquality(gen, value, needleValue,
					builder, localTypes);
				// A shared reference may be a String, which compares by its text.
				case Dyn, SharedRef: builder.call("__dynamic_equal", [value, needleValue], Bool);
				// Structure views must read through their storage but retain reference equality.
				case Structure(_): builder.equal(value, needleValue);
				default:
					builder.call(IrSwitchLowering.isEnumType(gen, element)
						? compiler.types.typing.enums.EnumEqualityGenerator.equalsName(element)
						: ValueEqualityGenerator.equalsName(element), [value, needleValue], Bool);
			};
		builder.restoreSource(previous);
		builder.branch(equal, found, next);
		builder.select(found);
		builder.store(resultLocal, builder.load(indexLocal, I32));
		builder.jump(done);
		builder.select(next);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(check);
		builder.select(done);
		return builder.load(resultLocal, I32);
	}

	static function lowerValueArrayRemove(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes,
			element:CompilerType,
			arguments:Array<IrValue>):IrValue {
		var array = arguments[0],
			id = gen.scratch.arrayValuePlaceSerial++,
			arrayLocal = new TypedLocal('$' + 'value-remove-array:$id'),
			foundLocal = new TypedLocal('$' + 'value-remove-position:$id'),
			resultLocal = new TypedLocal('$' + 'value-remove-result:$id'),
			found = builder.createBlock(),
			inBounds = builder.createBlock(),
			missing = builder.createBlock(),
			done = builder.createBlock();
		localTypes.set(arrayLocal, array.type);
		localTypes.set(foundLocal, I32);
		localTypes.set(resultLocal, Bool);
		builder.store(arrayLocal, array);
		builder.store(foundLocal, lowerValueArrayIndexOf(gen, builder, localTypes, element, arguments));
		builder.branch(builder.less(builder.constInt(-1), builder.load(foundLocal, I32)), found, missing);
		builder.select(found);
		// User equality can change the array. Never pass a stale index to a lane
		// operation after the matching comparison returns.
		builder.branch(builder.less(builder.load(foundLocal, I32),
			builder.arraySize(builder.load(arrayLocal, array.type))), inBounds, missing);
		builder.select(inBounds);
		var valueType = gen.lowerType(element);
		if (valueType.match(Dyn | SharedRef | Structure(_)) || isNullableScalar(valueType)) {
			// Keep the storage representation and uninitialized value-array slots intact.
			builder.call("__array_remove_at_any", [builder.load(arrayLocal, array.type), builder.load(foundLocal, I32)],
				Void);
		} else if (IrSwitchLowering.isEnumType(gen, element))
			lowerArrayNativeCall(gen, builder, element, "splice", [
				builder.load(arrayLocal, array.type),
				builder.load(foundLocal, I32),
				builder.constInt(1)
			], gen.lowerType(TArray(element)));
		else
			builder.call(IrValueArrayElementRewrite.REMOVE_AT, [
				builder.load(arrayLocal, array.type),
				builder.load(foundLocal, I32)
			],
				Void);
		builder.store(resultLocal, builder.constBool(true));
		builder.jump(done);
		builder.select(missing);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	static function lowerArrayNativeCall(gen:IrGenerator, builder:IrBuilder, element:CompilerType,
			operation:String,
			arguments:Array<IrValue>,
			resultType:IrType):IrValue {
		var nativeName = RuntimeType.arrayNative(element, operation);
		// A reference element comes back as a Dynamic, cast at the call boundary. A target whose arrays of Dynamic elements may be
		// views calls their natives of any storage, and one whose value classes have no header takes the element pointer as it is
		// (`IrTargetLowering`).
		var nativeResult = RuntimeType.requireArrayName(element) == "ref" ? switch resultType {
			case Array(_): return builder.call(nativeName, arguments, resultType);
			case Obj(_), Enum(_), ManagedBytes, Abstract(_), Virtual(_), Structure(_), Function(_, _), Nullable(_): Dyn;
			default: resultType;
		} : resultType;
		return gen.referenceResultCast(builder, builder.call(nativeName, arguments, nativeResult), resultType);
	}
}
