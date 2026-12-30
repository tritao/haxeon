package compiler.types;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.syntax.ArgumentFlags;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/** Explicit conversion required to assign one semantic type to another. */
enum ConversionPlan {
	Identity;
	IntToFloat;
	IntToInt64;

	/** A Float32 widened to a Float, which holds every Float32 exactly (ADR 0024). */
	Float32ToFloat;

	/** An Int8, UInt8, Int16 or UInt16 widened to a number type that holds all its values (ADR 0024). */
	IntegerWidening;
	FromDynamic;
	AbstractCast;
	ReferenceCast;
	ToDynamic;
	ToInterface(name:String);
	WrapNullable;
	UnwrapNullable;

	/** A nullable Int, Float, Bool or Int64 read as the plain type: null becomes the type's default (0, 0.0, false), as in Haxe. */
	UnwrapNullableDefault;

	/**
	 * A structure, class or interface instance seen as another structure, or an array of structures as an array of another
	 * (`StructureRelations`): the same object, retyped, never copied.
	 */
	StructureView;

	Incompatible;
}

/** Two anonymous structures whose comparison is in progress. */
class FieldPair {
	public final left:Array<compiler.types.Type.AnonymousField>;
	public final right:Array<compiler.types.Type.AnonymousField>;

	public function new(left:Array<compiler.types.Type.AnonymousField>,
			right:Array<compiler.types.Type.AnonymousField>) {
		this.left = left;
		this.right = right;
	}
}

/** All semantic equality, assignability, and implicit-conversion decisions. */
class TypeRelations {
	final declarations:DeclarationIndex;
	final structures:StructureRelations;

	public function new(declarations:DeclarationIndex) {
		this.declarations = declarations;
		structures = new StructureRelations(declarations, this);
	}

	public function conversion(actual:CompilerType,
			expected:CompilerType):ConversionPlan {
		actual = Monomorphs.follow(actual);
		expected = Monomorphs.follow(expected);
		// A null where a type variable is expected is wrapped as a null of that type, which the variable's type replaces when it is
		// settled (`Some(null)`, before what the value meets fixes the parameter); it does not fill the variable.
		if (Monomorphs.isUnbound(expected) && actual.match(TNull))
			return WrapNullable;
		if (Monomorphs.isUnbound(actual) || Monomorphs.isUnbound(expected))
			return Identity;
		if (equals(actual, expected))
			return Identity;
		if (isNativeValue(actual) || isNativeValue(expected))
			return Incompatible;
		if ((switch (actual) {
			case TInt: true;
			default: false;
		}) && (switch (expected) {
			case TFloat: true;
			default: false;
		}))
			return IntToFloat;
		if ((switch (actual) {
			case TInt: true;
			default: false;
		}) && (switch (expected) {
			case TInt64: true;
			default: false;
		}))
			return IntToInt64;
		if (actual.match(TNativeScalar("f32")) && expected.match(TFloat))
			return Float32ToFloat;
		if (widensInteger(actual, expected))
			return IntegerWidening;
		if ((switch (actual) {
			case TDynamic: true;
			default: false;
		}))
			return switch expected {
			case TNull, TVoid, TNever: Incompatible;
			default: FromDynamic;
		};
		if ((switch (actual) {
			case TNull: true;
			default: false;
		}) && acceptsNull(expected))
			return WrapNullable;
		// An enum value, or a type parameter's of an enum, is an `EnumValue` boxed as it is for `Dynamic`, which the abstract holds.
		if (isEnumValueType(expected) && convertsToEnumValue(actual))
			return ToDynamic;
		if (abstractConversion(actual, expected))
			return AbstractCast;
		// Reading a nullable number as the number is a conversion toward an expected type, never part of assignability: a
		// conditional or array literal mixing Null<Int> and Int stays Null<Int>, so its null is kept.
		switch actual {
			case TNullable(element) if (hasNullDefault(expected) && !conversion(element, expected).match(Incompatible)):
				return UnwrapNullableDefault;
			default:
		}
		if (!isAssignableCore(actual, expected, false))
			return Incompatible;
		switch actual {
			case TNullable(element) if ((acceptsNull(expected) || isTypeParameter(expected))
				&& isAssignable(element, expected)):
				return UnwrapNullable;
			default:
		}
		// The same descriptor typed as the wider type value, as a class reference upcast is: a local declared `Enum<Dynamic>`
		// holds any enum, and a generic call on it is made at `Dynamic`.
		if (widensTypeValue(actual, expected))
			return ReferenceCast;
		return switch expected {
			case TDynamic: ToDynamic;
			// Past `equals`, a structure is expected of another structure or an instance, an array of structures of another.
			case TAnonymous(_, _): StructureView;
			case TArray(expectedElement) if (switch actual {
				case TArray(actualElement): structureElements(actualElement, expectedElement);
				default: false;
			}): StructureView;
			// Dropping a path's write grant changes its semantic type while keeping
			// the same descriptor reference, just like a class reference upcast.
			case TKeyPath(_, _, _): ReferenceCast;
			case TInstance(kind, name, _):
				switch kind {
					case NominalKind.Interface:
						switch actual {
							case TInstance(actualKind, _, _):
								switch actualKind {
									case NominalKind.Class, NominalKind.Interface,
										NominalKind.Enum: ToInterface(name.name);
									default: Identity;
								}
							default: Identity;
						}
					default: ReferenceCast;
				}
			case TFunction(_, _, _): ReferenceCast;
			case TNullable(_): WrapNullable;
			default: Identity;
		};
	}

	/**
	 * Whether `type` is `EnumValue`, Haxe's value of some enum (`std.EnumValue`): declared as an interface, which no type
	 * implements, it is a value boxed as for `Dynamic`, and lowers to one.
	 */
	public static function isEnumValueType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Interface, nominal, _): nominal == DeclarationId.ENUM_VALUE;
			default: false;
		};

	/**
	 * Whether a value of `actual` converts to `EnumValue`: an enum's, or a type parameter's bound by `EnumValue`; a `Null` of
	 * either, as `Null<T>` is a `T` (null safety checks the null).
	 */
	function convertsToEnumValue(actual:CompilerType):Bool
		return switch actual {
			case TNullable(inner): convertsToEnumValue(inner);
			case TInstance(NominalKind.Enum, _, _): true;
			case TTypeParameter(_, _): declarations.typeParameterBounds(actual).any(isEnumValueType);
			default: false;
		};

	/**
	 * Whether the type value `actual` is also one of `expected`: a class or enum value is its declaration's descriptor whatever
	 * its type argument, which only the typer knows, so any one is a `Class<Dynamic>` (`Enum<Dynamic>`), as in Haxe; and every
	 * type value is a `TypeValue` of its type (or of `Dynamic`).
	 */
	static function widensTypeValue(actual:CompilerType, expected:CompilerType):Bool
		return switch [actual, expected] {
			case [TAbstract(name, [_], _), TAbstract(expectedName, [TDynamic], _)]
				if (name == expectedName && compiler.types.typing.TypeValues.isTypeValueKind(name.name)):
				true;
			case [TAbstract(name, [argument], _), TAbstract(expectedName, [expectedArgument], _)]
				if (expectedName.name == compiler.core.StdlibNames.TYPE_VALUE
				&& compiler.types.typing.TypeValues.isTypeValueKind(name.name)
				&& (expectedArgument.match(TDynamic) || equals(argument, expectedArgument))):
				true;
			default: false;
		};

	public function isAssignable(actual:CompilerType, expected:CompilerType):Bool {
		actual = Monomorphs.follow(actual);
		expected = Monomorphs.follow(expected);
		// An empty type variable takes the other side's type where the value is converted (ConversionResolver.coerce).
		if (Monomorphs.isUnbound(actual) || Monomorphs.isUnbound(expected))
			return true;
		if (actual.match(TNever))
			return true;
		if (IterationProtocol.name(expected) != null)
			return actual.match(TNull) || TypeRelations.equals(actual, expected)
				|| IterationProtocol.conforms(declarations, this, actual, expected);
		if (isNativeValue(actual) || isNativeValue(expected))
			return equals(actual, expected);
		if (StructProperties.isConstraintType(expected))
			return false;
		if (actual.match(TNull) && acceptsNull(expected))
			return true;
		if (equals(actual, expected))
			return true;
		return isAssignableCore(actual, expected, true);
	}

	function isAssignableCore(actual:CompilerType, expected:CompilerType, checkConversionPrefixes:Bool):Bool {
		if (!checkConversionPrefixes) {
			if (actual.match(TNever))
				return true;
			if (IterationProtocol.name(expected) != null)
				return actual.match(TNull) || IterationProtocol.conforms(declarations, this, actual, expected);
			if (StructProperties.isConstraintType(expected))
				return false;
		}
		switch [actual, expected] {
			case [TKeyPath(root, value, true), TKeyPath(otherRoot, otherValue, false)]:
				return equals(root, otherRoot) && equals(value, otherValue);
			default:
		}
		if (widensTypeValue(actual, expected))
			return true;
		if (checkConversionPrefixes && actual.match(TDynamic))
			return switch expected {
				case TNull, TVoid, TNever: false;
				default: true;
			};
		switch actual {
			// `Null<T>` is a `T`, as Haxe unifies them: what reading a null gives depends on what `T` stands for.
			case TNullable(element):
				if ((acceptsNull(expected) || isTypeParameter(expected)) && isAssignable(element, expected))
					return true;
			default:
		}
		if (checkConversionPrefixes && abstractConversion(actual, expected))
			return true;
		// Only an enum value is an `EnumValue`, whatever else declares it.
		if (isEnumValueType(expected))
			return checkConversionPrefixes ? convertsToEnumValue(actual) : false;
		switch actual {
			case TTypeParameter(_, _):
				// A type parameter's value is a value of each of its constraints (`T:Res` where a `Res` is expected), as Haxe unifies it.
				for (bound in declarations.typeParameterBounds(actual))
					if (isAssignable(bound, expected))
						return true;
			default:
		}
		return switch expected {
			case TDynamic: true;
			case TInstance(expectedKind, _, _):
				switch actual {
					case TInstance(actualKind, _, _):
						switch expectedKind {
							case NominalKind.Class:
								switch actualKind {
									case NominalKind.Class: nominalReaches(actual, expected);
									default: false;
								}
							case NominalKind.Interface:
								switch actualKind {
									case NominalKind.Class, NominalKind.Interface: nominalReaches(actual, expected);
									case NominalKind.Enum: satisfiesConstraint(actual, expected);
									default: false;
								}
							default: false;
						}
					default: false;
				}
			case TAnonymous(_, _): structures.converts(actual, expected);
			case TNullable(expectedElement):
				switch actual {
					case TNull: true;
					default: isAssignable(actual, expectedElement);
				}
			case TArray(expectedElement):
				switch actual {
					case TArray(actualElement): equals(actualElement, expectedElement)
						|| structureElements(actualElement, expectedElement)
						|| sameNullableReference(actualElement, expectedElement);
					default: false;
				}
			case TIterator(expectedElement):
				switch actual {
					case TIterator(actualElement): equals(actualElement, expectedElement);
					default: false;
				}
			case TFunction(expectedArguments, expectedResult, expectedFlags):
				switch actual {
					case TFunction(actualArguments, actualResult, actualFlags):
						if (FunctionTypes.hasUnit(expectedArguments) || FunctionTypes.hasUnit(actualArguments)) {
							var expectedKept = FunctionTypes.withoutUnits(expectedArguments, expectedFlags),
								actualKept = FunctionTypes.withoutUnits(actualArguments, actualFlags);
							expectedArguments = expectedKept.arguments;
							expectedFlags = expectedKept.flags;
							actualArguments = actualKept.arguments;
							actualFlags = actualKept.flags;
						}
						// A function whose argument is required cannot stand for one a call may omit it from (Haxe's `Cant_force_optional`),
						// nor one that keeps an argument for one that does not.
						if (actualArguments.length != expectedArguments.length
							|| !ArgumentFlags.accepts(FunctionTypes.escapingOnFunctions(actualArguments, actualFlags),
							FunctionTypes.escapingOnFunctions(expectedArguments, expectedFlags))
							|| !resultConverts(actualResult, expectedResult)) false;
						else {
							var compatible = true;
							for (index in 0...actualArguments.length)
								if (!convertsInFunction(expectedArguments[index], actualArguments[index]))
									compatible = false;
							compatible;
						}
					default: false;
				}
			default: false;
		};
	}

	/**
	 * Whether a function's argument or result of type `actual` stands for `expected` in a function type: assignable, or an Int
	 * read as a Float or a nullable number read as the number (`Int->Void` takes a `Float->Void`, `Null<Int>->Void` an
	 * `Int->Void`), which Haxe unifies there. The function value is converted by an adapter (ConversionResolver.functionAdapter).
	 */
	/**
	 * Whether a function's result of type `actual` stands for `expected`: as an argument does, or any result for `Void`,
	 * which the adapter drops (`run(values.push)` where `run` takes a `String->Void`), as Haxe unifies them.
	 */
	function resultConverts(actual:CompilerType, expected:CompilerType):Bool
		return expected.match(TVoid) || convertsInFunction(actual, expected);

	public function convertsInFunction(actual:CompilerType, expected:CompilerType):Bool
		return isAssignable(actual, expected)
			|| conversion(actual,
			expected).match(IntToFloat | Float32ToFloat | IntegerWidening | UnwrapNullableDefault);

	/**
	 * Whether `left` and `right` are a reference type that holds null and its `Null<>`, either way round: one storage, so an array of
	 * one is an array of the other, as Haxe unifies them (`[].push(list.shift())` passed as an `Array<String>`). An enum is not one:
	 * its values may be stored inline.
	 */
	function sameNullableReference(left:CompilerType, right:CompilerType):Bool
		return switch [left, right] {
			case [TNullable(inner), _]: holdsNullItself(inner) && equals(inner, right);
			case [_, TNullable(inner)]: holdsNullItself(inner) && equals(left, inner);
			default: false;
		};

	function holdsNullItself(type:CompilerType):Bool
		return acceptsNull(type) && switch type {
			case TInstance(NominalKind.Enum, _, _): false;
			default: true;
		};

	/**
	 * Whether an array of `actual` stands for an array of `expected`: structures that stand for each other, as one value does, or
	 * arrays or nullables of them, as Haxe's variance in type parameters is (`Array<{a:Int, b:Int}>` for `Array<{a:Int}>`). It is
	 * unsound, in Haxe too: a narrower value written through the view is later read through the wider type, as a field it lacks.
	 */
	function structureElements(actual:CompilerType, expected:CompilerType):Bool
		return switch [Monomorphs.follow(actual), Monomorphs.follow(expected)] {
			case [left = TAnonymous(_, _), right = TAnonymous(_, _)]:
				StructureRelations.sameFields(left, right) || structures.converts(left, right);
			case [TArray(actualElement), TArray(expectedElement)]: withVariance(actualElement, expectedElement);
			case [TNullable(actualElement), TNullable(expectedElement)]: withVariance(actualElement, expectedElement);
			default: false;
		};

	/** The same type, or one whose structures stand for the other's (`structureElements`): Haxe's `with_variance`. */
	public function withVariance(actual:CompilerType, expected:CompilerType):Bool
		return equals(actual, expected) || structureElements(actual, expected);

	/** The field `name` of a structure, or a class's or interface's public member as one (`StructureRelations.fieldOf`), or null. */
	public function structureFieldOf(type:CompilerType, name:String):Null<compiler.types.Type.AnonymousField>
		return structures.fieldOf(Monomorphs.follow(type), name);

	/** Why `actual` does not stand for the structure `expected` (`StructureRelations.explain`), or null. */
	public function structureMismatch(actual:CompilerType, expected:CompilerType):Null<String>
		return structures.explain(Monomorphs.follow(actual), Monomorphs.follow(expected));

	/** Struct conformance in a generic constraint selects the specialized implementation. */
	public function satisfiesConstraint(actual:CompilerType, expected:CompilerType):Bool {
		actual = Monomorphs.follow(actual);
		expected = Monomorphs.follow(expected);
		switch actual {
			case TTypeParameter(_, _):
				return equals(actual, expected) || declarations.typeParameterSatisfies(actual, expected);
			case _:
		}
		switch expected {
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.REFERENCE):
				// Dynamic satisfies a bound unchecked, as for every other bound.
				return actual.match(TDynamic) || hasIdentity(actual);
			// Every enum is a value of one, without declaring it; nothing else is, whatever it declares.
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.ENUM_VALUE):
				return actual.match(TDynamic | TInstance(NominalKind.Enum, _,
					_) | TNullable(TInstance(NominalKind.Enum, _, _))) || isEnumValueType(actual);
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.NUMERIC):
				return switch actual {
					case TDynamic, TInt, TInt64, TFloat,
						TNativeScalar("f32" | "i8" | "u8" | "i16" | "u16" | "u32" | "u64"):
						true;
					default: false;
				};
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.SIGNED):
				return switch actual {
					case TDynamic, TInt, TInt64, TFloat, TNativeScalar("f32" | "i8" | "i16"): true;
					default: false;
				};
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.INTEGER):
				return switch actual {
					case TDynamic, TInt, TInt64, TNativeScalar("i8" | "u8" | "i16" | "u16" | "u32" | "u64"): true;
					default: false;
				};
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.FLOATING):
				return switch actual {
					case TDynamic, TFloat, TNativeScalar("f32"): true;
					default: false;
				};
			case _:
		}
		var valueCapability = switch expected {
			case TInstance(NominalKind.Interface, name,
				_) if (name == DeclarationId.EQUATABLE || name == DeclarationId.HASHABLE
				|| name == DeclarationId.COMPARABLE): true;
			default: false;
		};
		// An order is declared or written field by field: an array and a key path have none.
		var ordered = switch expected {
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.COMPARABLE): true;
			default: false;
		};
		if (ordered && (switch actual {
			case TArray(_) | TKeyPath(_, _, _): true;
			default: false;
		}))
			return false;
		// `Void` is the unit type: its one value equals itself, and a payload of it adds nothing to a hash.
		if (valueCapability && actual.match(TVoid))
			return true;
		switch actual {
			case TAbstract(name, _, _) if (!valueCapability && declarations.enumAbstracts.existsById(name.symbol)):
				var declaration = declarations.enumAbstracts.getById(name.symbol);
				if (declaration.conformances != null)
					for (conformance in declaration.conformances) {
						var resolved = declarations.resolve(conformance, declaration.span);
						if (equals(resolved, expected) || nominalReaches(resolved, expected))
							return true;
					}
			default:
		}
		if (StructProperties.isConstraintType(expected))
			return StructProperties.satisfies(declarations, actual, representationConstraintName(expected));
		if (valueCapability)
			switch actual {
				case TInstance(NominalKind.Class, _, _) if (!isStruct(actual)):
					// A type value (`Class<T>`, `Enum<T>`, `TypeValue<T>`) conforms through the descriptor it holds.
					return !ordered && compiler.types.typing.TypeValues.isDescriptor(actual);
				case TInstance(NominalKind.Interface, _, _):
					// An interface that extends Equatable compares its values through their dynamic type (equality
					// through an interface); none hashes, since hashing has no such dispatch.
					return (switch expected {
						case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.EQUATABLE): true;
						default: false;
					}) && nominalReaches(actual, expected);
				case TInt, TInt64, TBool, TFloat, TString, TNativeScalar(_), TKeyPath(_, _, _):
					return true;
				case TAbstract(name, _, representation):
					return !declarations.declaresEqualityOperatorById(name)
						&& satisfiesConstraint(representation, expected);
				case TNullable(element):
					return satisfiesConstraint(element, expected);
				case TAnonymous(_, _):
					// A structure is a reference and compares by identity, as in Haxe: value equality and hashing come
					// only from a declared value type.
					return false;
				case TArray(element):
					return (switch expected {
						case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.EQUATABLE): true;
						default: false;
					}) && satisfiesConstraint(element, expected);
				case TInstance(NominalKind.Enum, name, arguments):
					var declaration = declarations.enums.getById(name.symbol);
					if (declaration == null)
						return false;
					var hasPayload = false;
					for (constructor in declaration.cases)
						if (constructor.params.length > 0)
							hasPayload = true;
					if (!hasPayload)
						return true;
					var conformances = declaration.conformances;
					if (conformances != null) {
						var substitutions:Map<String, CompilerType> = [];
						for (index in 0...declaration.typeParameters.length)
							substitutions.set(declaration.typeParameters[index],
								index < arguments.length ? arguments[index] : CompilerTypes.typeParameter(name,
								declaration.typeParameters[index]));
						for (conformance in conformances) {
							var resolved = declarations.resolve(conformance, declaration.span, substitutions);
							if (equals(resolved, expected) || nominalReaches(resolved, expected))
								return true;
						}
					}
					return false;
				default:
			}
		switch actual {
			case TInstance(NominalKind.Enum, name, arguments) if ((switch expected {
				case TInstance(NominalKind.Interface, _, _): true;
				default: false;
			})): var declaration = declarations.enums.headerById(name.symbol);
			if (declaration == null)
				return false;
			var conformances = declaration.conformances;
			if (conformances == null)
				return false;
			var substitutions:Map<String, CompilerType> = [];
			for (index in 0...declaration.typeParameters.length)
				substitutions.set(declaration.typeParameters[index],
					index < arguments.length ? arguments[index] : CompilerTypes.typeParameter(name,
					declaration.typeParameters[index]));
			for (conformance in conformances) {
				var resolved = declarations.resolve(conformance, declaration.span, substitutions);
				if (equals(resolved, expected) || nominalReaches(resolved, expected))
					return true;
			}
			return false;
			default:
		}
		if (isStructType(actual))
			switch expected {
				case TInstance(NominalKind.Interface, _, _):
					return nominalReaches(actual, expected);
				default:
			}
		return isAssignable(actual, expected);
	}

	public function constraintFailure(actual:CompilerType, expected:CompilerType):Null<String> {
		switch expected {
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.REFERENCE):
				return '${compiler.semantic.SemanticSignature.display(actual)} has no identity: only a class, or an interface that extends Reference, does';
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.ENUM_VALUE):
				return '${compiler.semantic.SemanticSignature.display(actual)} is no enum';
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.NUMERIC):
				return '${compiler.semantic.SemanticSignature.display(actual)} is not a numeric type';
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.SIGNED):
				return '${compiler.semantic.SemanticSignature.display(actual)} is not a signed numeric type';
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.INTEGER):
				return '${compiler.semantic.SemanticSignature.display(actual)} is not an integer type';
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.FLOATING):
				return '${compiler.semantic.SemanticSignature.display(actual)} is not a floating-point type';
			case _:
		}
		if (structureCapabilityFailure(actual, expected))
			return 'a structure compares by identity; use a struct that implements ${compiler.semantic.SemanticSignature.display(expected)}';
		if (!StructProperties.isConstraintType(expected)
			|| StructProperties.satisfies(declarations, actual, representationConstraintName(expected)))
			return null;
		var constraintName = representationConstraintName(expected),
			property = constraintName == StructProperties.FLAT_TYPE_NAME ? "Flat" : "Portable",
			fieldPath = StructProperties.failurePath(declarations, actual, constraintName);
		// A type that is not Flat itself, rather than through a field, has an empty path.
		return fieldPath == null || fieldPath == ""
			? 'type ${compiler.semantic.SemanticSignature.display(actual)} is not $property'
			: 'field "$fieldPath" is not $property';
	}

	/** Whether `actual` misses a value capability (`expected`) because it is a structure, which has none (`isStructure`). */
	public function structureCapabilityFailure(actual:CompilerType, expected:CompilerType):Bool {
		var capability = switch expected {
			case TInstance(NominalKind.Interface, name,
				_) if (name == DeclarationId.EQUATABLE || name == DeclarationId.HASHABLE
				|| name == DeclarationId.COMPARABLE): true;
			default: false;
		};
		return capability && isStructure(actual);
	}

	/** Whether `type` is a structure, or a nullable or plain abstract one: a reference with identity equality only. */
	public static function isStructure(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TNullable(element) | TAbstract(_, _, element): isStructure(element);
			case TAnonymous(_, _): true;
			default: false;
		};

	static function representationConstraintName(type:CompilerType):String
		return switch type {
			case TInstance(NominalKind.Interface, name, _): name.name;
			case _: throw new InternalError('Not a representation constraint: $type');
		};

	public static function equals(left:CompilerType, right:CompilerType):Bool
		return equalsWithin(left, right, null);

	/**
	 * Whether `actual` stands for `expected` in a method's signature, as an override's result does for the inherited one's, or
	 * the inherited method's argument for the override's: the same type, except that a function type in that place may differ in
	 * its escape marks (ADR 0015) the way a value of it converts. Its arguments compare the other way round, so a callback that
	 * promises not to keep its own argument stands for one that may. A mark changes no layout or dispatch, unlike every other
	 * difference, which stays exact; inside any other type (`Array<F>`) marks compare exactly too.
	 */
	public static function standsInSignature(actual:CompilerType, expected:CompilerType):Bool {
		if (equals(actual, expected))
			return true;
		return switch [Monomorphs.follow(actual), Monomorphs.follow(expected)] {
			case [TNullable(actualElement), TNullable(expectedElement)]: standsInSignature(actualElement,
				expectedElement);
			case [
				TFunction(actualArguments, actualResult, actualFlags),
				TFunction(expectedArguments, expectedResult,
					expectedFlags)
			]:
				var actualKept = FunctionTypes.withoutUnits(actualArguments, actualFlags),
					expectedKept = FunctionTypes.withoutUnits(expectedArguments, expectedFlags);
				var actualMarks = FunctionTypes.escapingOnFunctions(actualKept.arguments, actualKept.flags),
					expectedMarks = FunctionTypes.escapingOnFunctions(expectedKept.arguments, expectedKept.flags);
				if (actualKept.arguments.length != expectedKept.arguments.length
					|| !ArgumentFlags.accepts(actualMarks, expectedMarks))
					return false;
				for (index in 0...actualKept.arguments.length)
					if (ArgumentFlags.isOptional(actualMarks, index) != ArgumentFlags.isOptional(expectedMarks, index)
						|| !standsInSignature(expectedKept.arguments[index], actualKept.arguments[index]))
						return false;
				standsInSignature(actualResult, expectedResult);
			default: false;
		};
	}

	/**
	 * `G<A>` is accepted where `G<Dynamic>` is expected, as in Haxe. Every instantiation of a generic class or interface shares
	 * one erased layout, so a `Dynamic` type argument stands for any argument; only the expected side may be `Dynamic`, and only
	 * as a whole argument. The other direction (`G<Dynamic>` where `G<A>` is expected) still needs a cast. A `@:generic` class has
	 * no erased layout, so `NominalInheritance.reaches` does not ask this for one (`NominalInheritance.isGenericClass`).
	 */
	public static function equalsWithDynamicArguments(actual:CompilerType, expected:CompilerType):Bool {
		switch actual {
			case TInstance(kind, name, arguments):
				switch expected {
					case TInstance(expectedKind, expectedName, expectedArguments):
						if (kind != expectedKind
							|| name != expectedName || arguments.length != expectedArguments.length)
							return false;
						var sawDynamic = false;
						for (index in 0...arguments.length) {
							if ((switch (expectedArguments[index]) {
								case TDynamic: true;
								default: false;
							})) {
								sawDynamic = true;
								continue;
							}
							if (!equals(arguments[index], expectedArguments[index]))
								return false;
						}
						return sawDynamic;
					default:
				}
			default:
		}
		return false;
	}

	/**
	 * `visiting` lists the pairs of anonymous structures being compared. A structure can contain itself, so meeting
	 * a pair again on the way down means the comparison has come full circle without finding a difference: it holds.
	 * The list is allocated only when the first anonymous structure is reached.
	 */
	static function equalsWithin(left:CompilerType, right:CompilerType, visiting:Null<Array<FieldPair>>):Bool {
		// A filled type variable is the type it holds; an empty one equals only itself.
		left = Monomorphs.follow(left);
		right = Monomorphs.follow(right);
		if (runtime.EnumOf.enumIndex(left) != runtime.EnumOf.enumIndex(right))
			return false;
		return switch left {
			case TInt | TInt64 | TBool | TFloat | TString | TBytes | THlBytes | TDynamic | TNever | TRange | TVoid
				| TNull:
				true;
			case TInstance(kind, name, arguments):
				switch right {
					case TInstance(otherKind, other, otherArguments):
						kind == otherKind && name == other
							&& (arguments == otherArguments || sameTypes(arguments, otherArguments, visiting));
					default: false;
				}
			case TAbstract(name, arguments, _):
				switch right {
					case TAbstract(other, otherArguments, _):
						name == other
							&& (arguments == otherArguments || sameTypes(arguments, otherArguments, visiting));
					default: false;
				}
			case TQuantity(dims):
				switch right {
					case TQuantity(other): DimensionAlgebra.equals(dims, other);
					default: false;
				}
			case TTypeParameter(owner, name):
				switch right {
					case TTypeParameter(otherOwner, otherName): owner == otherOwner && name == otherName;
					default: false;
				}
			case TNativeScalar(name):
				switch right {
					case TNativeScalar(other): name == other;
					default: false;
				}
			case TNativeAbstract(name):
				switch right {
					case TNativeAbstract(other): name == other;
					default: false;
				}
			case TNullable(element):
				switch right {
					case TNullable(other): equalsWithin(element, other, visiting);
					default: false;
				}
			case TArray(element):
				switch right {
					case TArray(other): equalsWithin(element, other, visiting);
					default: false;
				}
			case TIterator(element):
				switch right {
					case TIterator(other): equalsWithin(element, other, visiting);
					default: false;
				}
			case TMap(key, value):
				switch right {
					case TMap(otherKey, otherValue):
						equalsWithin(key, otherKey, visiting) && equalsWithin(value, otherValue, visiting);
					default: false;
				}
			case TFunction(arguments, result, flags): sameFunction(right, arguments, result, flags, visiting);
			case TKeyPath(root, value, writable):
				switch right {
					case TKeyPath(otherRoot, otherValue, otherWritable):
						writable == otherWritable
							&& equalsWithin(root, otherRoot, visiting)
							&& equalsWithin(value, otherValue, visiting);
					default: false;
				}
			case TAnonymous(_, fields):
				switch right {
					case TAnonymous(_, otherFields): sameAnonymousFields(fields, otherFields, visiting);
					default: false;
				}
			case TMonomorph(cell):
				switch right {
					case TMonomorph(other): cell == other;
					default: false;
				}
		};
	}

	static function sameTypes(left:Array<CompilerType>, right:Array<CompilerType>,
			visiting:Null<Array<FieldPair>>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (!equalsWithin(left[index], right[index], visiting))
				return false;
		return true;
	}

	static function sameAnonymousFields(left:Array<compiler.types.Type.AnonymousField>,
			right:Array<compiler.types.Type.AnonymousField>,
			visiting:Null<Array<FieldPair>>):Bool {
		// Types resolved from one declaration share their field array, which settles most comparisons at once.
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		var inProgress = visiting == null ? [] : visiting;
		for (pair in inProgress)
			if (pair.left == left && pair.right == right)
				return true;
		inProgress.push(new FieldPair(left, right));
		var same = true;
		for (field in left) {
			var found = false;
			for (candidate in right)
				if (candidate.name == field.name) {
					if (candidate.optional != field.optional
						|| candidate.isFinal != field.isFinal
						|| (candidate.readOnly == true) != (field.readOnly == true)
						|| candidate.readAccess != field.readAccess
						|| candidate.writeAccess != field.writeAccess
						|| !equalsWithin(field.type, candidate.type, inProgress)) {
						same = false;
						break;
					}
					found = true;
					break;
				}
			if (!same)
				break;
			if (!found) {
				same = false;
				break;
			}
		}
		inProgress.pop();
		return same;
	}

	static function sameFunction(type:CompilerType, arguments:Array<CompilerType>, result:CompilerType,
			flags:Array<Int>, visiting:Null<Array<FieldPair>>):Bool
		return switch type {
			case TFunction(otherArguments, otherResult, otherFlags):
				if (FunctionTypes.hasUnit(arguments) || FunctionTypes.hasUnit(otherArguments)) {
					var kept = FunctionTypes.withoutUnits(arguments, flags),
						otherKept = FunctionTypes.withoutUnits(otherArguments, otherFlags);
					arguments = kept.arguments;
					flags = kept.flags;
					otherArguments = otherKept.arguments;
					otherFlags = otherKept.flags;
				}
				if (arguments.length != otherArguments.length
					|| !ArgumentFlags.sameFlags(FunctionTypes.escapingOnFunctions(arguments, flags),
					FunctionTypes.escapingOnFunctions(otherArguments, otherFlags))) false;
				else {
					var same = true;
					for (index in 0...arguments.length)
						if (!equalsWithin(arguments[index], otherArguments[index], visiting))
							same = false;
					same && equalsWithin(result, otherResult, visiting);
				}
			default: false;
		};

	/** Whether a catch of `type` takes every thrown value as it was thrown, as Haxe's `catch (e:Dynamic)` and `catch (e:Any)` do. */
	public static function catchesEveryValue(type:CompilerType):Bool
		return switch type {
			case TDynamic: true;
			case TAbstract(declaration, _, _): declaration.name == StdlibNames.ANY;
			default: false;
		};

	public static function isReference(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation): isReference(representation);
			case TString, TBytes, THlBytes, TDynamic, TNativeAbstract(_), TAnonymous(_, _), TArray(_), TIterator(_),
				TFunction(_, _, _), TMap(_, _),
				TKeyPath(_, _, _): true;
			case TInstance(kind, _, _): kind != NominalKind.NativeValue;
			default: false;
		};

	/** Reference types hold null, except value classes and structs: their values are copied into their storage. */
	static function isTypeParameter(type:CompilerType):Bool
		return switch type {
			case TTypeParameter(_, _): true;
			default: false;
		};

	function acceptsNull(type:CompilerType):Bool
		return isReference(type) && !isValueClass(type);

	/**
	 * Whether a nullable of `type` reads as `type` with a default for null, as Haxe does on static targets: `var x:Int = map.get(k)`
	 * is 0 when the key is absent. Structs and value classes have no such default and stay explicit.
	 */
	public static function hasNullDefault(type:CompilerType):Bool
		return switch type {
			case TInt | TFloat | TBool | TInt64: true;
			default: false;
		};

	/** Whether `type` is a value class or a struct with non-null value semantics. */
	public function isValueClass(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _):
				var declaration = declarations.classes.headerById(name.symbol);
				if (declaration == null) false;
				else {
					var found = declaration.isStruct == true;
					for (entry in declaration.metadata)
						if (entry.name == "value")
							found = true;
					found;
				}
			default: false;
		};

	function isStructType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _): var declaration = declarations.classes.headerById(name.symbol);
				declaration != null && declaration.isStruct == true;
			default: false;
		};

	public inline function isStruct(type:CompilerType):Bool
		return isStructType(type);

	/** The runtime representation shared by transparent abstract layers. */
	public static function abstractRepresentation(type:CompilerType):CompilerType
		return switch type {
			case TAbstract(_, _, representation): abstractRepresentation(representation);
			default: type;
		};

	/** `Null<V>` for a value class V, which cannot be stored in an inline field. */
	public function isNullableValueClass(type:CompilerType):Bool
		return switch type {
			case TNullable(element): isValueClass(abstractRepresentation(element));
			default: false;
		};

	/**
	 * The values of a narrow integer type, which computes in an Int and wraps at its width (ADR 0024): `Int8`, `UInt8`,
	 * `Int16` and `UInt16`. Null for any other type.
	 */
	public static function narrowIntegerRange(type:CompilerType):Null<{min:Int, max:Int}>
		return switch type {
			case TNativeScalar("i8"): {min: -128, max: 127};
			case TNativeScalar("u8"): {min: 0, max: 255};
			case TNativeScalar("i16"): {min: -32768, max: 32767};
			case TNativeScalar("u16"): {min: 0, max: 65535};
			default: null;
		};

	static final KIND_I8 = {bits: 8, signed: true};
	static final KIND_U8 = {bits: 8, signed: false};
	static final KIND_I16 = {bits: 16, signed: true};
	static final KIND_U16 = {bits: 16, signed: false};
	static final KIND_I32 = {bits: 32, signed: true};
	static final KIND_U32 = {bits: 32, signed: false};
	static final KIND_I64 = {bits: 64, signed: true};
	static final KIND_U64 = {bits: 64, signed: false};

	/** The width and signedness of an integer type: Int, Int64 or a sized integer (ADR 0024). Null for any other type. */
	public static function integerKind(type:CompilerType):Null<{bits:Int, signed:Bool}>
		return switch type {
			case TNativeScalar("i8"): KIND_I8;
			case TNativeScalar("u8"): KIND_U8;
			case TNativeScalar("i16"): KIND_I16;
			case TNativeScalar("u16"): KIND_U16;
			case TInt: KIND_I32;
			case TNativeScalar("u32"): KIND_U32;
			case TInt64: KIND_I64;
			case TNativeScalar("u64"): KIND_U64;
			default: null;
		};

	/** UInt32 and UInt64: the integer types that compare, divide and shift right as unsigned. */
	public static function isUnsignedInteger(type:CompilerType):Bool {
		var kind = integerKind(type);
		return kind != null && !kind.signed && kind.bits >= 32;
	}

	/** The integer type of `bits` bits and that signedness. */
	static function integerType(bits:Int, signed:Bool):CompilerType
		return switch bits {
			case 8: signed ? CompilerTypes.NATIVE_SCALAR_I8 : CompilerTypes.NATIVE_SCALAR_U8;
			case 16: signed ? CompilerTypes.NATIVE_SCALAR_I16 : CompilerTypes.NATIVE_SCALAR_U16;
			case 32: signed ? TInt : CompilerTypes.NATIVE_SCALAR_U32;
			default: signed ? TInt64 : CompilerTypes.NATIVE_SCALAR_U64;
		};

	/** Whether every value of the integer kind `narrow` is one of `wide`. */
	static function holdsInteger(wide:{bits:Int, signed:Bool}, narrow:{bits:Int, signed:Bool}):Bool
		return wide.signed == narrow.signed ? wide.bits >= narrow.bits : wide.signed && wide.bits > narrow.bits;

	/**
	 * The type of an operation on two integers: the smallest of Int8, UInt8, Int16, UInt16, Int, UInt32, Int64 and UInt64
	 * that holds the values of both, so `Int + UInt32` is an Int64. Null when none does (Int64 with UInt64).
	 */
	public static function integerJoin(left:CompilerType, right:CompilerType):Null<CompilerType> {
		var a = integerKind(left), b = integerKind(right);
		if (a == null || b == null)
			return null;
		var bits = 8;
		while (bits <= 64) {
			for (signed in [true, false]) {
				var candidate = {bits: bits, signed: signed};
				if (holdsInteger(candidate, a) && holdsInteger(candidate, b))
					return integerType(bits, signed);
			}
			bits *= 2;
		}
		return null;
	}

	/**
	 * Whether every value of the integer type `narrow`, other than Int, is a value of the number type `wider` unchanged:
	 * an integer type that holds it, a Float for up to 32 bits and a Float32 for up to 16. Int keeps its own conversions.
	 */
	public static function widensInteger(narrow:CompilerType, wider:CompilerType):Bool {
		if (narrow.match(TInt))
			return false;
		var kind = integerKind(narrow);
		if (kind == null || equals(narrow, wider))
			return false;
		var target = integerKind(wider);
		if (target != null)
			return holdsInteger(target, kind);
		return switch wider {
			case TFloat: kind.bits <= 32;
			case TNativeScalar("f32"): kind.bits <= 16;
			default: false;
		};
	}

	static function isNativeValue(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.NativeValue, _, _): true;
			default: false;
		};

	/**
	 * Whether `type`'s values are objects with identity, which `T:Reference` asks for (ADR 0013): a class, an interface
	 * extending `Reference` (only classes implement one), or a type parameter bounded by one of those. A struct, enum,
	 * abstract, function, string, number, array or `Dynamic` is not.
	 */
	public function hasIdentity(type:CompilerType):Bool {
		type = Monomorphs.follow(type);
		var reference = CompilerTypes.REFERENCE_INTERFACE;
		return switch type {
			case TInstance(NominalKind.Class, _, _): !isStruct(type);
			case TInstance(NominalKind.Interface, name, _): name == DeclarationId.REFERENCE
				|| nominalReaches(type, reference);
			case TTypeParameter(_, _): declarations.typeParameterSatisfies(type, reference);
			case _: false;
		};
	}

	function nominalReaches(actual:CompilerType, expected:CompilerType):Bool {
		return declarations.inheritance.reaches(actual, expected);
	}

	/**
	 * Whether `actual` and `expected` are an anonymous dimensional `TQuantity(dims)` and a parameterless
	 * dimensional `abstract(Float)` with the exact same canonical dimension vector (in either direction).
	 */
	public function isQuantityAbstractConversion(actual:CompilerType, expected:CompilerType):Bool {
		return switch [Monomorphs.follow(actual), Monomorphs.follow(expected)] {
			case [TQuantity(dims), TAbstract(id, args, TFloat)] if (args.length == 0):
				var targetDims = declarations.dimensionOfAbstract(id.name);
				targetDims != null && DimensionAlgebra.equals(dims, targetDims);
			case [TAbstract(id, args, TFloat), TQuantity(dims)] if (args.length == 0):
				var sourceDims = declarations.dimensionOfAbstract(id.name);
				sourceDims != null && DimensionAlgebra.equals(sourceDims, dims);
			default: false;
		};
	}

	function abstractConversion(actual:CompilerType, expected:CompilerType):Bool {
		switch [actual, expected] {
			case [TQuantity(_), TAbstract(_, args, TFloat)] if (args.length == 0):
				return isQuantityAbstractConversion(actual, expected);
			case [TAbstract(_, args, TFloat), TQuantity(_)] if (args.length == 0):
				return isQuantityAbstractConversion(actual, expected);
			default:
		}
		return declarations.conversions.allows(actual, expected);
	}
}
