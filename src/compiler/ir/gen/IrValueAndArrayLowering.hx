package compiler.ir.gen;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.model.IrTypeTools;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.runtime.RuntimeType;
import compiler.types.typing.ValueEqualityGenerator;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.ValueCopyLayout;
import compiler.ir.gen.IrSsaVariables.IrLocalTypes;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrObjectField;
import compiler.core.StdlibNames;
import compiler.ir.gen.IrGenerator.OptionalFieldPlace;
import compiler.ir.gen.IrGenerator.ArrayValuePlace;

/** Value places (optional/flat/array), value copies, array operations, specialized equality, and observable fields. */
@:allow(compiler.ir.gen)
class IrValueAndArrayLowering {
	static inline final ObservableStateField:String = "$haxeonObservableState";

	static function flatValueObjectName(gen:IrGenerator, type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Class, name, []) if (gen.flatValueObjects.exists(name.name)): name.name;
			case TAbstract(_, _, representation): flatValueObjectName(gen, representation);
			case _: null;
		};

	static function flatObjectName(gen:IrGenerator, type:IrType):Null<String>
		return switch type {
			case Obj(name) if (gen.flatValueObjects.exists(name)): name;
			case _: null;
		};

	static function flatRawPointerProjection(gen:IrGenerator, expression:TypedExpression):Null<{
		pointer:TypedExpression,
		recordName:String,
		path:Array<String>
	}> {
		return switch expression.expression {
			case TCall("$rawptr.ref.flat", [pointer]):
				var recordName = flatValueObjectName(gen, expression.type);
				recordName == null ? null : {pointer: pointer, recordName: recordName, path: []};
			case TField(object, name):
				var projection = flatRawPointerProjection(gen, object);
				projection == null ? null : {
					pointer: projection.pointer,
					recordName: projection.recordName,
					path: projection.path.concat([name])
				};
			case TCast(inner), TAbiCast(inner): flatRawPointerProjection(gen, inner);
			case _: null;
		};
	}

	/** Find a field place inside a nullable value field without materializing an independent value copy. */
	static function optionalFieldPlace(gen:IrGenerator, expression:TypedExpression):Null<OptionalFieldPlace> {
		return switch expression.expression {
			case TLocal(local) if (gen.scratch.localOptionalPlaces.exists(local))
				: gen.scratch.localOptionalPlaces.get(local);
			case TLocal(local) if (gen.scratch.cells.exists(local) && expression.storageType != null
				&& isNullableValueType(gen, expression.storageType)):
				optionalCellPlace(gen, local, gen.scratch.cells.get(local) ?? "", false, expression.span);
			case TCaptured(name) if (gen.scratch.cellCaptures.exists(name) && expression.storageType != null
				&& isNullableValueType(gen, expression.storageType)):
				optionalCellPlace(gen, new TypedLocal(name), gen.captureCell(name), true, expression.span);
			case TCall("$value.place", [inner]): optionalFieldPlace(gen, inner);
			case TCast(inner), TAbiCast(inner):
				switch inner.expression {
					case TLocal(local) if (gen.scratch.cells.exists(local) && isNullableValueType(gen, inner.type)):
						optionalCellPlace(gen, local, gen.scratch.cells.get(local) ?? "", false, inner.span);
					case TCaptured(name) if (gen.scratch.cellCaptures.exists(name)
						&& isNullableValueType(gen, inner.type)):
						optionalCellPlace(gen, new TypedLocal(name), gen.captureCell(name), true, inner.span);
					case TField(owner, field) if (isNullableValueType(gen, inner.type)):
						var parent = optionalFieldPlace(gen, owner);
						parent == null ? {
							owner: owner, field: field, path: []
						} : {
							owner: parent.owner,
							field: parent.field,
							path: parent.path.concat([field]),
							checkedDepth: parent.checkedDepth
						};
					default: optionalFieldPlace(gen, inner);
				}
			case TField(parent,
				field) if (isValueType(gen, expression.type) || isNullableValueType(gen, expression.type)):
				var place = optionalFieldPlace(gen, parent);
				place == null ? null : {
					owner: place.owner,
					field: place.field,
					path: place.path.concat([field]),
					checkedDepth: place.checkedDepth
				};
			default: null;
		};
	}

	/** A nested value reached from an array slot needs the changed value written back to that slot. */
	static function arrayValuePlace(gen:IrGenerator, expression:TypedExpression):Null<ArrayValuePlace>
		return switch expression.expression {
			case TIndex(array, index): var element = switch array.type {
					case TArray(value): value;
					default: null;
				};
				element != null && (isValueType(gen, element) || isNullableValueType(gen, element)) ? {
					array: array,
					index: index,
					root: expression,
					elementType: element,
					path: []
				} : null;
			case TField(parent, field) if (isValueType(gen, expression.type)):
				var parentPlace = arrayValuePlace(gen, parent);
				parentPlace == null ? null : {
					array: parentPlace.array,
					index: parentPlace.index,
					root: parentPlace.root,
					elementType: parentPlace.elementType,
					path: parentPlace.path.concat([
						{
							name: field,
							type: expression.type
						}
					])
				};
			case TCast(inner), TAbiCast(inner): arrayValuePlace(gen, inner);
			case TCall("$value.place", [inner]): arrayValuePlace(gen, inner);
			default: null;
		};

	static function simpleArrayValuePath(gen:IrGenerator, place:ArrayValuePlace):Bool {
		for (part in place.path) {
			var valid = switch part.type {
				case TInstance(NominalKind.Class, name, _): gen.facts.valueClasses.exists(name.name);
				default: false;
			};
			if (!valid)
				return false;
		}
		return switch place.elementType {
			case TNullable(TInstance(NominalKind.Class, name, _)),
				TInstance(NominalKind.Class, name, _): gen.facts.valueClasses.exists(name.name);
			default: false;
		};
	}

	static function replaceArrayValueRoot(gen:IrGenerator, expression:TypedExpression, place:ArrayValuePlace,
			replacement:TypedExpression):TypedExpression
		return switch expression.expression {
			case TIndex(array, index) if (array == place.array && index == place.index): replacement;
			case TField(parent,
				field): new TypedExpression(TField(replaceArrayValueRoot(gen, parent, place, replacement),
				field), expression.type, expression.span);
			case TCast(inner): new TypedExpression(TCast(replaceArrayValueRoot(gen, inner, place, replacement)),
				expression.type, expression.span);
			case TAbiCast(inner): new TypedExpression(TAbiCast(replaceArrayValueRoot(gen, inner, place, replacement)),
				expression.type, expression.span);
			case TCall("$value.place",
				[inner]): new TypedExpression(TCall("$value.place",
				[replaceArrayValueRoot(gen, inner, place, replacement)]),
				expression.type, expression.span);
			default: expression;
		};

	/** Evaluate an array-backed receiver once and keep its root marked as a writable place. */
	static function lowerArrayValueReceiver(gen:IrGenerator, expression:TypedExpression, place:ArrayValuePlace,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var operands = IrExpressionLowering.lowerOperands(gen, [place.array, place.index], builder, localTypes),
			rootType = gen.lowerType(place.elementType),
			valueType = switch place.elementType {
				case TNullable(inner): inner;
				default: place.elementType;
			},
				rootLocal = new TypedLocal('$' + 'array-place-binding:${gen.scratch.arrayValuePlaceSerial++}');
		var previous = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
		var root = elementGet(gen, builder, operands[0], operands[1], rootType);
		builder.restoreSource(previous);
		if (!gen.sameIrType(rootType, gen.lowerType(valueType))) {
			var missing = builder.createBlock(),
				present = builder.createBlock(),
				rawLocal = new TypedLocal(rootLocal.text + ":nullable");
			localTypes.set(rawLocal, rootType);
			builder.store(rawLocal, root);
			builder.branch(builder.equal(builder.load(rawLocal, rootType), builder.constNull(rootType)), missing,
				present);
			builder.select(missing);
			builder.throwValue(builder.toDyn(builder.constString("Null access")));
			builder.select(present);
			root = builder.safeCast(builder.load(rawLocal, rootType), gen.lowerType(valueType));
		}
		localTypes.set(rootLocal, root.type);
		builder.store(rootLocal, root);
		var replacement = new TypedExpression(TLocal(rootLocal), valueType, place.root.span);
		return IrExpressionLowering.lowerExpression(gen, replaceArrayValueRoot(gen, expression, place, replacement),
			builder, localTypes);
	}

	/** The place of a cell's value: of `local`'s cell, or with `captured` of the cell the environment's field `local` holds. */
	static function optionalCellPlace(gen:IrGenerator, local:TypedLocal, cellClass:String, captured:Bool,
			span:compiler.core.Source.SourceSpan):OptionalFieldPlace {
		var marker = new TypedExpression(TLocal(local), TDynamic, span),
			owner = new TypedExpression(TCall(captured ? "$optional-cell-captured" : "$optional-cell-local", [marker]),
				TInstance(NominalKind.Class, DeclarationId.of(cellClass), []), span);
		return {owner: owner, field: "value", path: []};
	}

	static function valueRepresentationName(gen:IrGenerator, type:CompilerType):Null<String>
		return switch TypeRelations.abstractRepresentation(type) {
			case TInstance(NominalKind.Class, name, _) if (gen.facts.valueClasses.exists(name.name)): name.name;
			default: null;
		};

	static function isNullableValueType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(element): valueRepresentationName(gen, element) != null;
			default: false;
		};

	static function isValueType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _): gen.facts.valueClasses.exists(name.name);
			default: false;
		};

	static function optionalFieldCopy(gen:IrGenerator, expression:TypedExpression):Null<{
		owner:TypedExpression,
		field:String,
		value:TypedExpression
	}> {
		return switch expression.expression {
			case TCopy(value, _) if (isNullableValueType(gen, value.type)):
				switch value.expression {
					case TField(owner, field): {owner: owner, field: field, value: value};
					default: null;
				}
			default: null;
		};
	}

	/** A logical optional field that will be represented by inline slots. */
	static function optionalStoredFieldOwner(gen:IrGenerator, type:IrType, field:String):Null<String> {
		var name = switch type {
			case Obj(value): value;
			default: return null;
		};
		while (name != null) {
			var object = gen.inlineValueObjects.get(name);
			if (object == null)
				return null;
			for (candidate in object.fields)
				if (candidate.name == field)
					return switch candidate.type {
						case Nullable(Obj(value)) if (gen.facts.valueClasses.exists(value)): name;
						default: null;
					};
			name = object.base;
		}
		return null;
	}

	static function nullableFieldComparedWithNull(gen:IrGenerator, left:TypedExpression, right:TypedExpression):Null<{
		owner:TypedExpression,
		field:String
	}> {
		var candidate = IrSwitchLowering.isNullExpression(gen, left) ? right : IrSwitchLowering.isNullExpression(gen,
			right) ? left : null;
		if (candidate == null || !isNullableValueType(gen, candidate.type))
			return null;
		return switch candidate.expression {
			// Only a field stored inline has a presence slot to test: a generic class's erased object stores it as a
			// reference, which the ordinary null comparison tests.
			case TField(owner, field) if (optionalFieldPlace(gen, owner) != null
				|| optionalStoredFieldOwner(gen, gen.lowerType(owner.type), field) != null): {
					owner: owner,
					field: field
				};
			default: null;
		};
	}

	static function isInlineAtomic(gen:IrGenerator, type:IrType):Bool
		return switch type {
			case Obj(name): !gen.facts.valueClasses.exists(name);
			case Nullable(Obj(name)): !gen.facts.valueClasses.exists(name);
			default: true;
		};

	static function optionalFieldOwner(gen:IrGenerator, type:IrType, field:String):String {
		var name = switch type {
			case Obj(value): value;
			default: throw new InternalError('Optional field owner must be an object');
		};
		while (name != null) {
			var object = gen.inlineValueObjects.get(name);
			if (object == null)
				break;
			for (candidate in object.fields)
				if (candidate.name == field)
					return name;
			name = object.base;
		}
		throw new InternalError('Unknown optional field "$field"');
	}

	static function optionalPlaceGetter(gen:IrGenerator, place:OptionalFieldPlace, declaring:String,
			requested:IrType):String
		return optionalPlaceGetterByPath(gen, place.field, place.path, declaring, requested);

	static function optionalPlaceGetterByPath(gen:IrGenerator, fieldName:String, path:Array<String>, declaring:String,
			requested:IrType):String {
		if (path.length == 0)
			return IrOptionalFieldStorage.placeGetterName(declaring, fieldName, []);
		var owner = gen.inlineValueObjects.get(declaring),
			type:Null<IrType> = null;
		if (owner == null)
			throw new InternalError('Missing optional field owner "$declaring"');
		for (field in owner.fields)
			if (field.name == fieldName)
				type = field.type;
		for (part in path) {
			var name = switch type {
				case Obj(value), Nullable(Obj(value)): value;
				default: throw new InternalError('Invalid optional place path');
			}, object = gen.inlineValueObjects.get(name), next:Null<IrType> = null;
			if (object == null)
				throw new InternalError('Missing optional place value "$name"');
			for (field in object.fields)
				if (field.name == part)
					next = field.type;
			if (next == null)
				throw new InternalError('Missing optional place field "$name.$part"');
			type = next;
		}
		return switch [type, requested] {
			case [Nullable(Obj(name)), Obj(other)] if (name == other):
				IrOptionalFieldStorage.placeUnwrappedGetterName(declaring, fieldName, path);
			default: IrOptionalFieldStorage.placeGetterName(declaring, fieldName, path);
		};
	}

	/** Evaluate and validate the receiver before evaluating a write's right-hand side. */
	static function prepareOptionalFieldPlace(gen:IrGenerator, place:OptionalFieldPlace, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):{
				local:TypedLocal,
				type:IrType
			} {
		return prepareOptionalFieldPlaceFromOwner(gen,
			IrExpressionLowering.lowerExpression(gen, place.owner, builder, localTypes), place.field,
			place.path, place.checkedDepth ?? -1, builder, localTypes);
	}

	static function prepareOptionalFieldPlaceFromOwner(gen:IrGenerator, owner:IrValue, field:String,
			pathParts:Array<String>,
			checkedDepth:Int, builder:IrLocalsBuilder, localTypes:IrLocalTypes):{
				local:TypedLocal,
				type:IrType
			} {
		var ownerLocal = new TypedLocal('$' + 'optional-place-owner:${owner.id}');
		localTypes.set(ownerLocal, owner.type);
		builder.store(ownerLocal, owner);
		var declaring = gen.inlineValueObjects.get(optionalFieldOwner(gen, owner.type, field)),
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
				case Nullable(Obj(name)) if (gen.facts.valueClasses.exists(name)):
					if (checkedDepth < 0 || index >= checkedDepth) {
						var flag = builder.fieldGet(builder.load(ownerLocal, owner.type),
							IrInlineValueLayout.slotName(field, path, true), Bool),
							present = builder.createBlock(),
							missing = builder.createBlock();
						builder.branch(flag, present, missing);
						builder.select(missing);
						builder.throwValue(builder.toDyn(builder.constString("Null access")));
						builder.select(present);
					}
					fieldType = Obj(name);
				default:
			}
			if (index < pathParts.length) {
				var name = switch fieldType {
					case Obj(value): value;
					default: throw new InternalError("Invalid optional field path");
				}, object = gen.inlineValueObjects.get(name), component = pathParts[index], next:Null<IrType> = null;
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

	static function flatFieldAtPath(gen:IrGenerator, recordName:String, path:Array<String>):{
		offset:Int,
		field:IrObjectField
	} {
		if (path.length == 0)
			throw new InternalError('Empty Flat field path for "$recordName"');
		var currentName = recordName, offset = 0, selected:Null<IrObjectField> = null;
		for (index in 0...path.length) {
			var object = gen.flatValueObjects.get(currentName);
			if (object == null)
				throw new InternalError('Missing Flat value layout for "$currentName"');
			var field:Null<IrObjectField> = null;
			for (candidate in object.fields)
				if (candidate.name == path[index]) {
					field = candidate;
					break;
				}
			if (field == null)
				throw new InternalError('Missing Flat field "$currentName.${path[index]}"');
			var layout = field.nativeLayout;
			if (layout == null)
				throw new InternalError('Missing Flat field layout for "$currentName.${field.name}"');
			offset += layout.offset;
			selected = field;
			if (index + 1 < path.length) {
				if (!layout.inlineRecord)
					throw new InternalError('Flat field path traverses non-record field "$currentName.${field.name}"');
				var nested = flatObjectName(gen, field.type);
				if (nested == null)
					throw new InternalError('Flat inline field "$currentName.${field.name}" has no Flat value type');
				currentName = nested;
			}
		}
		if (selected == null)
			throw new InternalError('Empty Flat field path for "$recordName"');
		return {offset: offset, field: selected};
	}

	static function flatFieldPointer(gen:IrGenerator, pointer:IrValue, offset:Int, builder:IrLocalsBuilder):IrValue
		return offset == 0 ? pointer : builder.pointerOffset(pointer, builder.constInt(offset));

	static function lowerFlatValueLoad(gen:IrGenerator, name:String, pointer:IrValue, builder:IrLocalsBuilder,
			visiting:Array<String>):IrValue {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Recursive Flat value layout while loading "$name"');
		var object = gen.flatValueObjects.get(name);
		if (object == null)
			throw new InternalError('Missing Flat value layout for "$name"');
		var result = builder.valueInit(name),
			nextVisiting = visiting.concat([name]);
		for (field in object.fields) {
			var layout = field.nativeLayout;
			if (layout == null)
				throw new InternalError('Missing Flat field layout for "$name.${field.name}"');
			var fieldPointer = flatFieldPointer(gen, pointer, layout.offset, builder),
				value = if (layout.inlineRecord) {
					var nested = flatObjectName(gen, field.type);
					if (nested == null)
						throw new InternalError('Flat inline field "$name.${field.name}" has no Flat value type');
					lowerFlatValueLoad(gen, nested, fieldPointer, builder, nextVisiting);
				} else {
				if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
					throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "$name.${field.name}"');
				builder.memoryLoad(fieldPointer, IrTypeTools.valueType(field.type), layout.size, layout.signed);
			};
			builder.fieldSet(result, field.name, value);
		}
		return result;
	}

	static function lowerFlatValueStore(gen:IrGenerator, name:String, pointer:IrValue, value:IrValue,
			builder:IrLocalsBuilder,
			visiting:Array<String>):Void {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Recursive Flat value layout while storing "$name"');
		var object = gen.flatValueObjects.get(name);
		if (object == null)
			throw new InternalError('Missing Flat value layout for "$name"');
		var nextVisiting = visiting.concat([name]);
		for (field in object.fields) {
			var layout = field.nativeLayout;
			if (layout == null)
				throw new InternalError('Missing Flat field layout for "$name.${field.name}"');
			var fieldPointer = flatFieldPointer(gen, pointer, layout.offset, builder),
				fieldValue = builder.fieldGet(value, field.name, IrTypeTools.valueType(field.type));
			if (layout.inlineRecord) {
				var nested = flatObjectName(gen, field.type);
				if (nested == null)
					throw new InternalError('Flat inline field "$name.${field.name}" has no Flat value type');
				lowerFlatValueStore(gen, nested, fieldPointer, fieldValue, builder, nextVisiting);
			} else {
				if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
					throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "$name.${field.name}"');
				builder.memoryStore(fieldPointer, fieldValue, layout.size);
			}
		}
	}

	static function copyValue(gen:IrGenerator, builder:IrLocalsBuilder, source:IrValue, layout:ValueCopyLayout,
			localTypes:IrLocalTypes):IrValue {
		var previous = builder.beginGenerated(IrGenerator.ValueCopyReason);
		var copy = copyFields(gen, builder, source, layout, localTypes);
		builder.restoreSource(previous);
		return copy;
	}

	static function copyFields(gen:IrGenerator, builder:IrLocalsBuilder, source:IrValue, layout:ValueCopyLayout,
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
			objectType:IrType = Obj(layout.name);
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
					var unwrapped = gen.abiBoundaryCast(builder, builder.load(valueLocal, fieldType), Obj(nested.name)),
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
	static function lowerArraySort(gen:IrGenerator, array:TypedExpression, comparator:TypedExpression,
			span:compiler.core.Source.SourceSpan,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var element = switch array.type {
			case TArray(value): value;
			default: throw new InternalError("Array.sort requires an array");
		};
		return lowerArraySortValues(gen, element, gen.lowerType(comparator.type), span.start,
			IrExpressionLowering.lowerExpression(gen, array, builder, localTypes),
			IrExpressionLowering.lowerExpression(gen, comparator, builder, localTypes), builder,
			localTypes);
	}

	static function lowerArraySortValues(gen:IrGenerator, element:CompilerType, comparatorType:IrType, spanStart:Int,
			arrayValue:IrValue,
			comparatorValue:IrValue, builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var elementType = gen.lowerType(element),
			suffix = Std.string(spanStart);
		var arrayType:IrType = Array(gen.lowerArrayElement(element));
		var comparatorArguments = switch comparatorType {
			case Function(arguments, _): arguments;
			default: throw new InternalError("Array.sort comparator must be a function");
		};
		function local(role:String, type:IrType):TypedLocal {
			var name = new TypedLocal('$' + 'sort-$role:$suffix');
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
			return elementGet(gen, builder, array, index, elementType);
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

	static function lowerNullableEnumEquality(gen:IrGenerator, a:TypedExpression, b:TypedExpression, left:IrValue,
			right:IrValue,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue
		return lowerNullableEnumEqualityFlags(gen, IrSwitchLowering.isNullableEnumExpression(gen, a),
			IrSwitchLowering.isNullableEnumExpression(gen, b), left, right,
			builder, localTypes);

	static function lowerNullableEnumEqualityFlags(gen:IrGenerator, leftNull:Bool, rightNull:Bool, left:IrValue,
			right:IrValue,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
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

	/** A copy used directly as a receiver has no surviving place to receive its writes. */
	static function temporaryValueCopy(gen:IrGenerator, value:TypedExpression):Bool
		return switch value.expression {
			case TCopy(_, _): true;
			case TCast(inner), TAbiCast(inner): temporaryValueCopy(gen, inner);
			default: false;
		};

	static function lowerObservableFieldRead(gen:IrGenerator, object:TypedExpression, field:String, fieldBit:Int,
			resultType:IrType,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue
		return lowerObservableFieldReadValue(gen,
			IrExpressionLowering.lowerExpression(gen, object, builder, localTypes), field, fieldBit, resultType,
			builder, localTypes);

	static function lowerObservableFieldReadValue(gen:IrGenerator, receiverValue:IrValue, field:String, fieldBit:Int,
			resultType:IrType,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var serial = gen.scratch.observableAccessSerial++,
			receiverLocal = new TypedLocal('$' + 'observable-read-owner:$serial'),
			sourceLocal = new TypedLocal('$' + 'observable-read-source:$serial'),
			sourceType:IrType = Obj(StdlibNames.OBSERVABLE_SOURCE);
		localTypes.set(receiverLocal, receiverValue.type);
		localTypes.set(sourceLocal, sourceType);
		builder.store(receiverLocal, receiverValue);
		var trackingBlock = builder.createBlock(),
			readBlock = builder.createBlock();
		builder.branch(builder.call(StdlibNames.IS_TRACKING, [], Bool), trackingBlock, readBlock);
		builder.select(trackingBlock);
		builder.store(sourceLocal,
			builder.fieldGet(builder.load(receiverLocal, receiverValue.type), ObservableStateField, sourceType));
		var initializeBlock = builder.createBlock(),
			recordBlock = builder.createBlock();
		builder.branch(builder.equal(builder.load(sourceLocal, sourceType), builder.constNull(sourceType)),
			initializeBlock, recordBlock);
		builder.select(initializeBlock);
		var count = builder.methodCall(builder.load(receiverLocal, receiverValue.type), "$haxeonObservableFieldCount",
			[], I32);
		builder.store(sourceLocal,
			builder.call(StdlibNames.CREATE_OBSERVABLE_SOURCE, [count], sourceType));
		builder.fieldSet(builder.load(receiverLocal, receiverValue.type), ObservableStateField,
			builder.load(sourceLocal, sourceType));
		builder.jump(recordBlock);
		builder.select(recordBlock);
		builder.call(StdlibNames.RECORD_OBSERVABLE_READ, [
			builder.load(sourceLocal, sourceType),
			builder.constInt(fieldBit)
		], Void);
		builder.jump(readBlock);
		builder.select(readBlock);
		return builder.fieldGet(builder.load(receiverLocal, receiverValue.type), field, resultType);
	}

	static function isCurrentObject(gen:IrGenerator, expression:TypedExpression):Bool
		return switch expression.expression {
			case TLocal(local) if (local == TypedLocal.RECEIVER): true;
			case TCast(inner), TAbiCast(inner): isCurrentObject(gen, inner);
			default: false;
		};

	static function observableFieldChanged(gen:IrGenerator, type:CompilerType, before:IrValue, after:IrValue,
			builder:IrLocalsBuilder,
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
				if (gen.facts.enumEquatableTypes.exists(name.name))
					builder.equal(builder.call(compiler.types.typing.EnumEqualityGenerator.equalsName(type),
						[
							before,
							after
						], Bool),
						builder.constBool(false));
				else builder.constBool(true);
			case TString, TNullable(TString):
				builder.equal(builder.call("__string_equal", [before, after], Bool), builder.constBool(false));
			case _:
				builder.equal(builder.equal(before, after), builder.constBool(false));
		};
	}

	static function lowerObservableFieldWrite(gen:IrGenerator, receiver:IrValue, field:String, fieldBit:Int,
			fieldType:CompilerType,
			before:IrValue, after:IrValue,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var serial = gen.scratch.observableAccessSerial++,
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
		var sourceType:IrType = Obj(StdlibNames.OBSERVABLE_SOURCE),
			sourceLocal = new TypedLocal('$' + 'observable-write-source:$serial');
		localTypes.set(sourceLocal, sourceType);
		builder.store(sourceLocal,
			builder.fieldGet(builder.load(receiverLocal, receiver.type), ObservableStateField, sourceType));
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
			case Obj(name): name + "." + field;
			default: field;
		};
		builder.throwValue(builder.toDyn(builder.constString("Cannot write Observable field " + sourceLabel
			+ " from a non-owner thread")));
		builder.select(trackingBlock);
		builder.throwValue(builder.toDyn(builder.constString("Cannot write Observable field " + field
			+ " inside a reactive tracking scope")));
		builder.select(allowedBlock);
		builder.fieldSet(builder.load(receiverLocal, receiver.type), field, builder.load(afterLocal, afterType));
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

	static function arrayAllocatorName(gen:IrGenerator, element:CompilerType):String
		return "__array_alloc_" + RuntimeType.requireArrayName(element);

	/** Whether an array of `type` is a value array, whose operations need the element's declared value semantics. */
	static function arrayValueElement(gen:IrGenerator, type:IrType):Bool
		return IrValueArrayProgramRewrite.holdsValueObjects(type, name -> {
			var object = gen.inlineValueObjects.get(name);
			object != null && object.isValue;
		});

	static function emptyReadOnlyArrayElement(gen:IrGenerator, value:TypedExpression,
			target:CompilerType):Null<CompilerType> {
		switch value.expression {
			case TArrayLiteral(values) if (values.length == 0):
			default:
				return null;
		}
		var element = switch target {
			case TAbstract(id, _, TArray(element)) if (id.name == "haxe.ds.ReadOnlyArray"): element;
			default: return null;
		};
		return arrayValueElement(gen, gen.lowerArrayElement(element)) ? null : element;
	}

	static function lowerEmptyReadOnlyArray(gen:IrGenerator, builder:IrLocalsBuilder, element:CompilerType):IrValue {
		var elementType = gen.lowerType(element),
			elementIr = gen.lowerArrayElement(element),
			arrayType:IrType = Array(elementIr),
			allocator = gen.profile.nativeArrayChecks && RuntimeType.requireArrayName(element) == "ref"
				&& !IrTypeTools.isDynamic(elementType) ? IrArrayFactory.NAME : arrayAllocatorName(gen, element);
		return builder.call(IrArrayFactory.emptyHelperName(allocator, elementIr), [], arrayType);
	}

	static function lowerArrayAllocation(gen:IrGenerator, builder:IrLocalsBuilder, element:CompilerType,
			length:IrValue):IrValue {
		var elementType = gen.lowerType(element),
			arrayType:IrType = Array(gen.lowerArrayElement(element));
		if (gen.profile.nativeArrayChecks && RuntimeType.requireArrayName(element) == "ref"
			&& !IrTypeTools.isDynamic(elementType))
			return builder.call(IrArrayFactory.NAME, [length], arrayType);
		return builder.call(arrayAllocatorName(gen, element), [length], arrayType);
	}

	static function arrayElementType(gen:IrGenerator, array:IrValue):Null<IrType>
		return switch array.type {
			case Array(element): element;
			default: null;
		};

	/** Reads one element. Array<Dynamic> views dispatch on the storage element type; a nested
	 * array is checked unless the target's storage records the element type of the arrays it holds
	 * (`TargetProfile.typedNestedArrayStorage`).
	 */
	static function elementGet(gen:IrGenerator, builder:IrLocalsBuilder, array:IrValue, index:IrValue,
			type:IrType):IrValue {
		var element = arrayElementType(gen, array);
		if (!gen.profile.nativeArrayChecks || element == null)
			return builder.arrayGet(array, index, type);
		if (IrTypeTools.isDynamic(element)) {
			var value = builder.call("__array_get_any", [array, index], Dyn);
			return (switch (type) {
				case Dyn: true;
				default: false;
			}) ? value : gen.abiBoundaryCast(builder, value, type);
		}
		var value = builder.arrayGet(array, index, type);
		return switch type {
			case Array(inner) if (!IrTypeTools.isDynamic(inner) && !gen.profile.typedNestedArrayStorage):
				gen.checkedCast(builder, builder.toDyn(value), type);
			default: value;
		};
	}

	/** Writes one element; Array<Dynamic> writes convert to the storage element type. */
	static function elementSet(gen:IrGenerator, builder:IrLocalsBuilder, array:IrValue, index:IrValue,
			value:IrValue):Void {
		if (gen.profile.nativeArrayChecks && IrTypeTools.isDynamic(arrayElementType(gen, array)))
			builder.call("__array_set_any", [array, index, builder.toDyn(value)], Void);
		else
			builder.arraySet(array, index, value);
	}

	static function arrayNativeName(gen:IrGenerator, element:CompilerType, operation:String):String
		return gen.profile.nativeArrayChecks
			&& IrTypeTools.isDynamic(gen.lowerType(element))
			? '__array_${operation}_any' : RuntimeType.arrayNative(element,
			operation);

	static function nullableScalarEquality(gen:IrGenerator, left:TypedExpression, right:TypedExpression):Bool {
		if (IrSwitchLowering.isNullExpression(gen, left) || IrSwitchLowering.isNullExpression(gen, right))
			return false;
		var leftType = gen.lowerType(left.type), rightType = gen.lowerType(right.type);
		if (!IrTypeIdentity.same(leftType, rightType))
			return false;
		return isNullableScalar(leftType);
	}

	static function isNullableScalar(type:IrType):Bool
		return switch type {
			case Nullable(I32 | I64 | F32 | F64 | Bool): true;
			default: false;
		};

	/** Dynamic reactive values use ordinary dynamic equality, with a reflexive Float NaN case. */
	static function lowerDynamicChangeEquality(gen:IrGenerator, left:IrValue, right:IrValue, builder:IrLocalsBuilder,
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
	static function lowerFloatMapKeyEquality(gen:IrGenerator, left:IrValue, right:IrValue, builder:IrLocalsBuilder,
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
	static function lowerNullableScalarEquality(gen:IrGenerator, left:IrValue, right:IrValue, builder:IrLocalsBuilder,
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
		return type.match(Dyn) || isNullableScalar(type) || arrayValueElement(gen, type)
			|| IrSwitchLowering.isEnumType(gen, element);
	}

	/** Use the element's equality when its storage does not support a direct comparison. */
	static function lowerValueArrayIndexOf(gen:IrGenerator, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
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
				Dyn) : elementGet(gen, builder, source, index, valueType),
			needleValue = builder.load(needleLocal, needle.type),
			previous = builder.beginGenerated("value-array-index-equality"),
			equal = switch valueType {
				case Nullable(_) if (isNullableScalar(valueType)): lowerNullableScalarEquality(gen, value, needleValue,
					builder, localTypes);
				case Dyn: builder.call("__dynamic_equal", [value, needleValue], Bool);
				default:
					builder.call(IrSwitchLowering.isEnumType(gen, element)
						? compiler.types.typing.EnumEqualityGenerator.equalsName(element)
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

	static function lowerValueArrayRemove(gen:IrGenerator, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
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
		if (valueType.match(Dyn) || isNullableScalar(valueType)) {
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
			builder.call("__value_array_remove_at", [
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

	static function lowerArrayNativeCall(gen:IrGenerator, builder:IrLocalsBuilder, element:CompilerType,
			operation:String,
			arguments:Array<IrValue>,
			resultType:IrType):IrValue {
		var nativeName = arrayNativeName(gen, element, operation);
		// The any-array natives return Array<Dynamic>, even when the source array has a nullable element type.
		// Preserve that ABI in IR, then restore the semantic type at the call boundary.
		switch resultType {
			case Array(Nullable(_)) if (gen.profile.nativeArrayChecks && IrTypeTools.isDynamic(gen.lowerType(element))):
				var value = builder.call(nativeName, arguments, Array(Dyn));
				return gen.referenceResultCast(builder, value, resultType);
			default:
		}
		var nativeResult = RuntimeType.requireArrayName(element) == "ref" ? switch resultType {
			case Array(_): return builder.call(nativeName, arguments, resultType);
			// The runtime hands back the stored element pointer, which a headerless value class cannot be cast from.
			case Obj(_) if (IrMapLowering.isHeaderlessValueClass(gen, element)): return builder.call(nativeName,
				arguments, resultType);
			case Obj(_), Enum(_), ManagedBytes, Abstract(_), Virtual(_), Function(_, _), Nullable(_): Dyn;
			default: resultType;
		} : resultType;
		return gen.referenceResultCast(builder, builder.call(nativeName, arguments, nativeResult), resultType);
	}
}
