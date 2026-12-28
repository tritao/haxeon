package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrInstructions;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.semantic.GenericSpecializationPolicy;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedLocal;

/**
 * Type lowering, ABI boundary conversions, narrow-integer wrapping, and runtime type-test helpers for `IrGenerator`.
 */
@:allow(compiler.ir.gen)
class IrTypeLowering {
	/**
	 * Values whose HashLink representation does not begin with an `hl_type *`
	 * must be boxed before crossing a native `_DYN` parameter. GC-managed
	 * references already have the dynamic header and must retain their identity.
	 */
	static function requiresDynamicBox(type:IrType):Bool
		return switch type {
			case Abstract(_), Bytes, ManagedBytes, TypeRef, Iterator(_): true;
			default: false;
		};

	static function referenceCastType(type:IrType):Bool
		return switch type {
			case Obj(_), Virtual(_), Structure(_), Function(_, _), Array(_), Abstract(_), ManagedBytes: true;
			default: false;
		};

	/**
	 * A cast of a Dynamic to `target`. A cast to an array type checks the elements on a target whose arrays record their element
	 * type (`IrTargetLowering`), not here.
	 */
	static inline function checkedCast(builder:IrBuilder, value:IrValue, target:IrType):IrValue
		return builder.safeCast(value, target);

	/**
	 * A `Null` of the sized integer type `width` as a Dynamic: null, or a box of its width, as the sized value boxes (ADR
	 * 0024 decision 5). Its own box is its compute type's.
	 */
	static function boxNullableSized(gen:IrGenerator, value:IrValue, width:IrType, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var result = builder.internalLocal('sized-box');
		localTypes.set(result, Dyn);
		builder.store(result, builder.constNull(Dyn));
		var present = builder.createBlock(), after = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(value.type)), after, present);
		builder.select(present);
		builder.store(result, IrInstructions.toDynSized(builder, abiBoundaryCast(gen, builder, value,
			IrTypeTools.valueType(width)), width));
		builder.jump(after);
		builder.select(after);
		return builder.load(result, Dyn);
	}

	static function abiBoundaryCast(gen:IrGenerator, builder:IrBuilder, value:IrValue, target:IrType):IrValue {
		if (sameIrType(value.type, target))
			return value;
		// A shared reference is a reference held as a Dynamic: any reference, or a Dynamic holding one, becomes one unchecked.
		if (target.match(Dyn | SharedRef))
			return builder.toDyn(value, target);
		var nullableTarget = IrTypeTools.nullableElement(target);
		if (nullableTarget != null) {
			// A primitive boxes straight into its nullable type; any other dynamic value is cast, which converts a box of
			// another kind, so that a Null<Int> holds an Int box or null.
			if (sameIrType(value.type, nullableTarget))
				return builder.toDyn(value, target);
			return builder.safeCast(IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value), target);
		}
		if (IrTypeTools.isDynamic(value.type))
			return checkedCast(builder, value, target);
		if (referenceCastType(value.type) && referenceCastType(target))
			return checkedCast(builder, builder.toDyn(value), target);
		throw new InternalError('Unsupported ABI boundary cast from ${value.type} to $target');
	}

	static function referenceResultCast(gen:IrGenerator, builder:IrBuilder, value:IrValue, target:IrType):IrValue {
		if (sameIrType(value.type, target))
			return value;
		return abiBoundaryCast(gen, builder, IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value), target);
	}

	static function sameIrType(left:IrType, right:IrType):Bool
		return switch left {
			case Obj(nameSym): var name = nameSym.name();
				switch right {
					case Obj(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Enum(nameSym): var name = nameSym.name();
				switch right {
					case Enum(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Abstract(nameSym): var name = nameSym.name();
				switch right {
					case Abstract(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Virtual(nameSym): var name = nameSym.name();
				switch right {
					case Virtual(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Structure(nameSym): var name = nameSym.name();
				switch right {
					case Structure(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Nullable(element): switch right {
					case Nullable(other): sameIrType(element, other);
					default: false;
				};
			case Array(element): switch right {
					case Array(other): sameIrType(element, other);
					default: false;
				};
			case Iterator(element): switch right {
					case Iterator(other): sameIrType(element, other);
					default: false;
				};
			case Function(arguments, result): switch right {
					case Function(otherArguments, otherResult):
						if (arguments.length != otherArguments.length || !sameIrType(result, otherResult)) false;
						else {
							var same = true;
							for (index in 0...arguments.length)
								if (!sameIrType(arguments[index], otherArguments[index]))
									same = false;
							same;
						}
					default: false;
				};
			default: IrTypeIdentity.same(left, right);
		};

	/**
	 * `lowered`, the value of an expression of type `type`, as a Dynamic. A sized value boxes from its width, not its
	 * register's type (ADR 0024 step 6).
	 */
	static function boxTyped(gen:IrGenerator, type:CompilerType, lowered:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var nullable = nullableWidth(gen, type);
		return nullable != null ? boxNullableSized(gen, lowered, nullable, builder,
			localTypes) : IrInstructions.toDynSized(builder, lowered, lowerArrayElement(gen, type));
	}

	/** Whether a value of `type` boxes differently from its register's type: a sized integer, or a `Null` of one. */
	static function boxesByWidth(gen:IrGenerator, type:CompilerType):Bool
		return nullableWidth(gen, type) != null || IrTypeTools.isIntegerStorage(lowerArrayElement(gen, type));

	/** The sized integer type a `Null` of `type` holds, or null when `type` is no `Null` of one. */
	static function nullableWidth(gen:IrGenerator, type:CompilerType):Null<IrType>
		return switch type {
			case TNullable(inner) if (IrTypeTools.isIntegerStorage(lowerArrayElement(gen, inner))):
				lowerArrayElement(gen, inner);
			default: null;
		};

	static function isUnsigned32(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation): isUnsigned32(representation);
			case TNativeScalar("u32" | "c_uint"): true;
			default: false;
		};

	static function usesDeclaredEquality(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(element): usesDeclaredEquality(gen, element);
			case TInstance(_, name, _): gen.facts.equatableTypeIds.exists(name.symbol);
			default: false;
		};

	static function isValueClassType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(element): isValueClassType(gen, element);
			case TInstance(_, name, _): gen.facts.valueClassIds.exists(name.symbol);
			default: false;
		};

	/** Whether `source` is an object type extending the object type `target`, so the conversion cannot fail. */
	static function isUpcast(gen:IrGenerator, source:IrType, target:IrType):Bool {
		var targetId = switch target {
			case Obj(nameSym): var name = nameSym.name();
				SymbolTable.known(name);
			default: return false;
		};
		if (targetId.isNone())
			return false;
		var current = switch source {
			case Obj(nameSym): var name = nameSym.name();
				gen.facts.classBaseId(SymbolTable.known(name));
			default: return false;
		};
		while (!current.isNone()) {
			if (current == targetId)
				return true;
			current = gen.facts.classBaseId(current);
		}
		return false;
	}

	/** Use a typed dispatch ABI only when the instantiated interface signature differs from its erased contract. */
	static function typedInterfaceForCall(gen:IrGenerator, type:CompilerType, method:String, result:IrType,
			arguments:Array<IrType>):Null<String> {
		var name:Null<String> = switch type {
			case TInstance(NominalKind.Interface, interfaceName, _): interfaceName.name;
			case TNullable(inner),
				TAbstract(_, _, inner): return typedInterfaceForCall(gen, inner, method, result, arguments);
			default: null;
		};
		if (name == null)
			return null;
		function find(current:String, visited:Map<String, Bool>):Null<compiler.types.TypedAst.TypedInterfaceMethod> {
			if (visited.exists(current))
				return null;
			visited.set(current, true);
			var declaration = gen.facts.typedInterfaceContract(current);
			if (declaration == null)
				return null;
			for (candidate in declaration.methods)
				if (candidate.name == method)
					return candidate;
			for (base in declaration.bases) {
				var candidate = find(base, visited);
				if (candidate != null)
					return candidate;
			}
			return null;
		}
		var contract = find(name, []);
		if (contract == null || contract.arguments.length != arguments.length)
			return null;
		if (!IrVerifier.sameType(lowerResult(gen, contract.result), result))
			return name;
		for (index in 0...arguments.length)
			if (!IrVerifier.sameType(lowerType(gen, contract.arguments[index]), arguments[index]))
				return name;
		return null;
	}

	/** Whether a method of a value of `type` can run a subclass's or an implementing class's method: a class (not a value type) or an interface. */
	static function dispatchesVirtually(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(inner): dispatchesVirtually(gen, inner);
			case TInstance(NominalKind.Class, name, _): !gen.facts.valueClassIds.exists(name.symbol);
			case TInstance(NominalKind.Interface, _, _): true;
			default: false;
		};

	static function isIdentityReference(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isIdentityReference(gen, inner);
			case TInstance(NominalKind.Class, name, _): !gen.facts.valueClassIds.exists(name.symbol);
			case TInstance(NominalKind.Interface, _, _): true;
			case TAnonymous(name, _): !gen.facts.isValueClass(name);
			default: false;
		};

	/**
	 * Whether `input`, a `Dynamic`, is of the runtime type `target` as `kind` tests: what `TTypeTest` lowers to, and each arm of
	 * the test against a type held as a value (`IrTypeDescriptors.isInstance`), so the two agree.
	 */
	static function typeTest(gen:IrGenerator, builder:IrBuilder, input:IrValue, target:CompilerType,
			kind:TypeTestKind):IrValue {
		var intrinsic = switch kind {
			case Instance: "__std_is_of_type";
			case Exact: "__std_is_exact_type";
		};
		var origin = switch target {
			case TInstance(NominalKind.Class, name, _) if (gen.facts.genericClassIds.exists(name.symbol)): name.name;
			default: null;
		};
		if (origin != null)
			return builder.call(IrGenericOwnerErasure.typeTestName(origin, kind == Exact), [input], Bool);
		var tested = switch target {
			case TInstance(NominalKind.Enum, name, _): IrType.Enum(SymbolTable.intern(name.name));
			// A number type of a width tests as that width's runtime type, which its boxes have (ADR 0024 decision 5).
			default: lowerArrayElement(gen, target);
		};
		return builder.call(intrinsic, [input, builder.typeValue(tested)], Bool);
	}

	/** The runtime name of enum type `type`, which its IR type and values carry (`EnumRuntimeType.name`). */
	static function enumRuntimeName(type:CompilerType):String {
		var name = compiler.types.typing.enums.EnumRuntimeType.name(type);
		if (name == null)
			throw new InternalError("Expected an enum type");
		return name;
	}

	static function lowerType(gen:IrGenerator, type:CompilerType):IrType
		return switch type {
			// The typer replaces every type variable before a body leaves it (Monomorphs).
			case TMonomorph(cell): throw new InternalError('Internal error: the type of ${cell.origin} reached IR generation unresolved');
			case TAbstract(declaration, _, _) if (isRawPointer(declaration)): RawPtr;
			case TAbstract(declaration, _,
				_) if (GenericSpecializationPolicy.isSharedReferenceDeclaration(declaration)):
				SharedRef;
			case TAbstract(_, _, representation): lowerType(gen, representation);
			case TInt: I32;
			case TInt64: I64;
			case TBool: Bool;
			case TFloat | TQuantity(_): F64;
			case TNativeScalar("f32"): F32;
			case TNativeScalar("i64" | "u64" | "c_long" | "c_ulong" | "c_long_long" | "c_ulong_long" | "c_size"): I64;
			case TNativeScalar("c_bool"): Bool;
			case TNativeScalar(_): I32;
			case TString: Bytes;
			case TBytes: ManagedBytes;
			case THlBytes: RawPtr;
			case TDynamic: Dyn;
			case TNativeAbstract(name): Abstract(SymbolTable.intern(name));
			// It makes no value. Where one is expected the expression takes that type instead (`ConversionResolver`); a statement's
			// stays Never, which control flow reads to know that nothing runs after it.
			case TNever: Void;
			case TRange: Array(I32);
			case TVoid: Void;
			case TTypeParameter(owner,
				name): throw new InternalError('Unsubstituted type parameter "$owner.$name" reached IR lowering');
			case TInstance(kind, name, arguments):
				switch kind {
					case NominalKind.Class:
						// An owner alias is made only for a generic class with type arguments, so a class without any needs no signature string.
						var physical = arguments.length == 0
							? null : gen.ownerAlias(type);
						(physical == null
							&& isErasedGenericOwner(gen, type))
							? Dyn : Obj(SymbolTable.intern(physical == null ? name.name : physical));
					// `EnumValue` is an enum value boxed as for `Dynamic` (`TypeRelations.isEnumValueType`).
					case NominalKind.Interface: name == DeclarationId.ENUM_VALUE
						? Dyn : Virtual(SymbolTable.intern(name.name));
					case NominalKind.Enum: IrType.Enum(SymbolTable.intern(enumRuntimeName(type)));
					case NominalKind.NativeValue: throw new InternalError('Native value record "$name" cannot be lowered as a managed value');
					default: throw new InternalError('Unknown nominal kind $kind');
				}
			case TMap(key, value): Obj(SymbolTable.intern(IrMapLowering.specializedMapOwner(gen, key, value)));
			case TKeyPath(root, value,
				_): Obj(SymbolTable.intern(compiler.types.KeyPathType.descriptorName(root, value)));
			case TNull: Void;
			// Preserve the payload type in IR so stored optionals can acquire a flag and inline layout. The
			// existing backends still use the boxed dynamic representation until that lowering is implemented.
			case TNullable(element):
				var representation = TypeRelations.abstractRepresentation(element);
				switch representation {
					case TInstance(NominalKind.Class, name,
						_) if (gen.facts.valueClassIds.exists(name.symbol))
						: Nullable(lowerType(gen, representation));
					default: TypeRelations.isReference(element)
						? lowerType(gen, element) : nullablePrimitive(lowerType(gen, element));
				}
			case TArray(element): Array(lowerArrayElement(gen, element));
			case TIterator(element): Iterator(lowerArrayElement(gen, element));
			case TFunction(arguments, result, _): Function([
				for (argument in arguments)
					if (!argument.match(TVoid)) lowerType(gen, argument)
			],
				lowerResult(gen, result));
			// A value-type record or a closed structure (ADR 0040) is its record object type; an open or live structure is Structure(name).
			case TAnonymous(name, _): (gen.facts.isValueClass(name)
				|| !gen.isOpenStructure(name)) ? Obj(SymbolTable.intern(name)) : Structure(SymbolTable.intern(name));
		};

	/**
	 * The IR type a function's result is declared with: a sized integer keeps its width, as an array element does, so a box
	 * made from the result (a dynamic call, a closure called through `Dynamic`) holds the value (ADR 0024 step 6); a call's
	 * value is held in the compute type (`IrTypeTools.valueType`).
	 */
	static function lowerResult(gen:IrGenerator, result:CompilerType):IrType
		return lowerArrayElement(gen, result);

	/** The IR type an array keeps `element` as: a sized integer keeps its width and signedness (ADR 0024 decision 7). */
	static function lowerArrayElement(gen:IrGenerator, element:CompilerType):IrType
		return switch TypeRelations.abstractRepresentation(element) {
			case TNativeScalar("i8"): I8;
			case TNativeScalar("u8"): U8;
			case TNativeScalar("i16"): I16;
			case TNativeScalar("u16"): U16;
			case TNativeScalar("u32"): U32;
			case TNativeScalar("u64"): U64;
			default: lowerType(gen, element);
		};

	/**
	 * Whether `type` reaches its members through the erased owner: a generic class at `Dynamic`; never a generic struct, whose layout
	 * at `Dynamic` is that of every reference.
	 */
	static function isErasedGenericOwner(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, arguments) if (gen.facts.genericClassIds.exists(name.symbol)
				&& !gen.facts.valueClassIds.exists(name.symbol)):
				var erased = false;
				for (argument in arguments)
					if ((switch (argument) {
						case TDynamic: true;
						default: false;
					}))
						erased = true;
				erased;
			default: false;
		};

	static function erasedOwnerOperation(type:CompilerType, operation:String, member:String):String
		return switch type {
			case TInstance(NominalKind.Class, name, _): compiler.semantic.GeneratedNames.erasedOperation(name.name,
				operation, member);
			default: throw new InternalError("Erased generic operation requires a class owner");
		};

	static function directBaseMethod(gen:IrGenerator, name:String, localTypes:IrLocalTypes):Bool {
		var current = switch localTypes.get(TypedLocal.RECEIVER) {
			case Obj(valueSym): var value = valueSym.name();
				SymbolTable.known(value);
			default: compiler.core.Symbol.SymbolId.NONE;
		};
		while (!current.isNone()) {
			current = gen.facts.classBaseId(current);
			if (!current.isNone() && StringTools.startsWith(name, current.name() + "."))
				return true;
		}
		return false;
	}

	/** `Nullable` of a boxed primitive, `Dyn` for anything else a nullable can hold. */
	static function nullablePrimitive(element:IrType):IrType
		return switch element {
			case I32, I64, F64, F32, Bool: Nullable(element);
			default: Dyn;
		};

	static function isRawPointer(declaration:DeclarationId):Bool
		return StringTools.endsWith(declaration.name, "RawPtr");

	static function unreachableValue(type:IrType, builder:IrBuilder):IrValue
		return switch type {
			case I32: builder.constInt(0);
			case Bool: builder.constBool(false);
			case F64: builder.constFloat(0.0);
			case Void: builder.constVoid();
			default: builder.constNull(type);
		};

	/** `value` after an increment (`delta` > 0) or a decrement by `one`, wrapped at the width of a narrow `type`. */
	static function stepped(gen:IrGenerator, type:CompilerType, value:IrValue, one:IrValue, delta:Int,
			builder:IrBuilder):IrValue
		return wrapNarrow(gen, delta > 0 ? builder.add(value, one) : builder.sub(value, one), type, builder);

	/**
	 * `value`, an Int that a narrow integer type's operation computed, wrapped at its width: sign-extended for Int8 and
	 * Int16, masked for UInt8 and UInt16 (ADR 0024). Any other type's value is returned as it is.
	 */
	static function wrapNarrow(gen:IrGenerator, value:IrValue, type:CompilerType, builder:IrBuilder):IrValue
		return switch type {
			case TNativeScalar("i8"): builder.shiftRight(builder.shiftLeft(value, builder.constInt(24)),
				builder.constInt(24));
			case TNativeScalar("i16"): builder.shiftRight(builder.shiftLeft(value, builder.constInt(16)),
				builder.constInt(16));
			case TNativeScalar("u8"): builder.bitAnd(value, builder.constInt(0xff));
			case TNativeScalar("u16"): builder.bitAnd(value, builder.constInt(0xffff));
			case TNativeScalar(name) if (cLongBits(gen, name) == 32):
				var shifted = builder.shiftLeft(value, builder.constInt(32));
				name == "c_long" ? builder.shiftRight(shifted,
					builder.constInt(32)) : builder.unsignedShiftRight(shifted,
					builder.constInt(32));
			default: value;
		};

	/**
	 * The bits of a C type held in an I64 (`c_long`, `c_ulong`, `c_size`) on the program's native ABI, 0 for any other type.
	 * Where they are 32, a value of the type is wrapped to them, as a narrow integer's is to its width: a C record would store
	 * no more, and the value is the same in a local, a field and a C call.
	 */
	static function cLongBits(gen:IrGenerator, name:String):Int {
		if ((name != "c_long" && name != "c_ulong" && name != "c_size") || gen.facts.nativeAbiTarget == "")
			return 0;
		var abi = gen.nativeAbi;
		if (abi == null)
			gen.nativeAbi = abi = compiler.ffi.hxi.HxiAbi.forTarget(gen.facts.nativeAbiTarget);
		return name == "c_size" ? abi.pointerBits : abi.longBits;
	}

	static function incrementOne(type:CompilerType, builder:IrBuilder):IrValue
		return switch type {
			case TInt, TNativeScalar("i8" | "u8" | "i16" | "u16" | "u32"): builder.constInt(1);
			case TInt64, TNativeScalar("u64"): builder.constInt(1, I64);
			case TNativeScalar("f32"): builder.constFloat(1.0, F32);
			default: builder.constFloat(1.0);
		};
}
