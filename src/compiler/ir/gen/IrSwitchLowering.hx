package compiler.ir.gen;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchStep;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodySwitchArm;
import compiler.types.TypedBody.TypedBodySwitchArrayElement;
import compiler.types.TypedBody.TypedBodySwitchPredicate;
import compiler.types.TypedBody.TypedExprId;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrBlockId;
import compiler.ir.Ir.IrValue;
import compiler.ir.Ir.IrType;

/** Switch array/tuple patterns, enum predicates, and switch type/nullability predicates. */
@:allow(compiler.ir.gen)
class IrSwitchLowering {
	// An integer switch becomes a table from this many constants, spanning at most this many values per constant and in all.
	static inline final MIN_INT_TABLE_CASES = 3;

	static inline final INT_TABLE_SPREAD = 4;

	static inline final MAX_INT_TABLE_SIZE = 4096;

	static function lowerSwitchArrayPattern(gen:IrGenerator, body:TypedBody,
			elements:Array<TypedBodySwitchArrayElement>, subjectLocal:TypedLocal, subjectType:IrType, tuple:Bool,
			caseIndex:Int, checkBlock:IrBlockId, matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		builder.select(checkBlock);
		var firstElement = elements.length == 0 ? matchBlock : builder.createBlock();
		// A tuple pattern has the subject's length by typing, so only an array's length is tested.
		if (tuple)
			builder.jump(firstElement);
		else
			builder.branch(builder.equal(builder.arraySize(builder.load(subjectLocal, subjectType)),
				builder.constInt(elements.length)), firstElement,
				nextBlock);
		var elementCheck = firstElement;
		for (index in 0...elements.length) {
			var elementPattern = elements[index],
				successBlock = index + 1 == elements.length ? matchBlock : builder.createBlock();
			builder.select(elementCheck);
			if (elementPattern.isCatchAll)
				builder.jump(successBlock);
			else {
				var elementCompilerType = body.types[elementPattern.type],
					elementType = gen.lowerType(elementCompilerType),
					elementValue = switchElement(gen, builder, subjectLocal, subjectType, tuple, index, elementType);
				if (elementPattern.constructorIndex >= 0) {
					// Include the subject local in the compiler-generated name.  Case and
					// element indices restart for every switch, so using only those indices
					// lets two array-pattern switches in one function alias the same mutable
					// local.  The final local type then depends on whichever switch was
					// lowered last, and CFG verification quite correctly rejects an earlier
					// store with the wrong type.
					var elementLocal =
						new TypedLocal('$' + 'switch-array-pattern:${subjectLocal.text}:$caseIndex:$index');
					localTypes.set(elementLocal, elementType);
					builder.store(elementLocal, elementValue);
					// A constructor pattern does not match null, including inside a tuple/array.
					if (isNullableEnumType(gen, elementCompilerType)) {
						var nonNullBlock = builder.createBlock();
						builder.branch(builder.equal(elementValue, builder.constNull(elementType)), nextBlock,
							nonNullBlock);
						builder.select(nonNullBlock);
						elementValue = builder.load(elementLocal, elementType);
					}
					var matches = builder.equal(builder.enumIndex(elementValue),
						builder.constInt(elementPattern.constructorIndex));
					if (elementPattern.predicates.length == 0)
						builder.branch(matches, successBlock, nextBlock);
					else {
						var predicateBlock = builder.createBlock();
						builder.branch(matches, predicateBlock, nextBlock);
						lowerEnumPredicates(gen, body, elementLocal, elementType, elementPattern.constructorIndex,
							elementPattern.predicates, predicateBlock,
							successBlock, nextBlock, builder, localTypes);
					}
				} else {
					var valueId = elementPattern.valueExpr;
					if (valueId == TypedExprId.NONE)
						throw new InternalError("Array switch pattern has neither a binding nor a value");
					var expected = IrBodyLowering.lowerExpr(gen, body, valueId, builder, localTypes),
						matches = if (IrBodyLowering.isNullExpr(body, valueId)) builder.equal(elementValue,
							builder.constNull(elementType));
					else if (isStringPatternType(gen, body.types[body.exprTypeAt(valueId)]))
						builder.call("__string_equal", [
							elementValue,
							expected
						], Bool);
					else if (IrValueAndArrayLowering.isNullableScalar(elementValue.type))
						IrValueAndArrayLowering.lowerNullableScalarEquality(gen, elementValue, expected, builder,
							localTypes);
					else builder.equal(elementValue, expected);
					builder.branch(matches, successBlock, nextBlock);
				}
			}
			elementCheck = successBlock;
		}
	}

	/**
	 * Where a switch without a default over a nullable enum, or over a tuple, runs out of arms. Typing checked that the arms
	 * cover every non-null value and every null below the subject (SwitchNullCoverage), so only a null subject, or a null
	 * tuple element the decision starts from, gets here. Haxe's matcher reads its enum index, which fails with a null access,
	 * so this throws the same.
	 */
	static function throwUnmatchedNull(gen:IrGenerator, builder:IrBuilder):Void
		builder.throwValue(builder.toDyn(builder.constString("Null access")));

	/** The local a tuple subject's element `index` is evaluated into. */
	static function tupleElementLocal(gen:IrGenerator, subject:TypedLocal, index:Int):TypedLocal
		return gen.scratch.derivedLocal(subject, '${subject.text}:$index');

	/** Element `index` of an array pattern's subject: read from the array, or from its local for a tuple. */
	static function switchElement(gen:IrGenerator, builder:IrBuilder, subjectLocal:TypedLocal, subjectType:IrType,
			tuple:Bool, index:Int,
			type:IrType, ?elementType:CompilerType):IrValue
		return tuple ? builder.load(tupleElementLocal(gen, subjectLocal, index),
			type) : IrValueAndArrayLowering.elementGet(gen, builder,
			builder.load(subjectLocal, subjectType), builder.constInt(index), type, elementType);

	static function lowerSwitchArrayPatternBindings(gen:IrGenerator, body:TypedBody,
			elements:Array<TypedBodySwitchArrayElement>, subjectLocal:TypedLocal, subjectType:IrType, tuple:Bool,
			spanFile:compiler.core.Source.SourceFile, spanStart:Int, spanEnd:Int, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		for (index in 0...elements.length) {
			var elementPattern = elements[index],
				patternType = body.types[elementPattern.type],
				elementValue = switchElement(gen, builder, subjectLocal, subjectType, tuple, index,
					gen.lowerType(patternType), patternType);
			if (elementPattern.subjectBinding >= 0) {
				var elementSubject = body.locals[elementPattern.subjectBinding];
				localTypes.set(elementSubject, elementValue.type);
				builder.debugLocalCoords(elementSubject, spanFile, spanStart, spanEnd, spanEnd);
				gen.initializeLocal(elementSubject, elementValue, builder, localTypes);
			}
			for (binding in elementPattern.bindings) {
				localTypes.set(binding.local, gen.lowerType(binding.type));
				builder.debugLocalCoords(binding.local, spanFile, spanStart, spanEnd, spanEnd);
				gen.initializeLocal(binding.local,
					lowerEnumBinding(gen, builder, elementValue, elementPattern.constructorIndex,
					binding), builder, localTypes);
			}
		}
	}

	static function lowerEnumPredicates(gen:IrGenerator, body:TypedBody, subjectLocal:TypedLocal, subjectType:IrType,
			constructorIndex:Int, predicates:haxe.ds.ReadOnlyArray<TypedBodySwitchPredicate>, firstBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var checkBlock = firstBlock;
		for (index in 0...predicates.length) {
			var predicate = predicates[index],
				predicateType = body.types[predicate.type],
				fieldStorageType = body.types[predicate.fieldStorageType];
			builder.select(checkBlock);
			var field = gen.abiBoundaryCast(builder, switchStepsValue(gen, builder,
				enumPayload(gen, builder, builder.load(subjectLocal, subjectType), constructorIndex, predicate.index,
				gen.lowerType(fieldStorageType)), predicate.path), gen.lowerType(predicateType));
			var nestedConstructorIndex = predicate.nestedConstructorIndex,
				patternValue = predicate.valueExpr;
			// Nested payload constructors, enum constants and string constants need the same null rejection.
			if ((isNullableEnumType(gen, predicateType) || isNullableStringType(gen, predicateType))
				&& (nestedConstructorIndex != null
				|| (patternValue != TypedExprId.NONE && !IrBodyLowering.isNullExpr(body, patternValue)))) {
				var nonNullLocal = new TypedLocal('$' + 'enum-pattern-nonnull:${builder.currentBlock().id}:$index'),
					fieldType = field.type,
					nonNullBlock = builder.createBlock();
				localTypes.set(nonNullLocal, fieldType);
				builder.store(nonNullLocal, field);
				builder.branch(builder.equal(field, builder.constNull(fieldType)), nextBlock, nonNullBlock);
				builder.select(nonNullBlock);
				field = builder.load(nonNullLocal, fieldType);
			}
			var matches = if (nestedConstructorIndex != null) builder.equal(builder.enumIndex(field),
				builder.constInt(nestedConstructorIndex));
			else if (predicate.arrayLength >= 0) builder.equal(builder.arraySize(field),
				builder.constInt(predicate.arrayLength));
			else {
				if (patternValue == TypedExprId.NONE)
					throw new InternalError("Equality payload predicate has no value");
				var expected = IrBodyLowering.lowerExpr(gen, body, patternValue, builder, localTypes);
				if (isStringPatternType(gen, predicateType) && !IrBodyLowering.isNullExpr(body, patternValue))
					builder.call("__string_equal", [field, expected], Bool);
				else if (isEnumType(gen, predicateType) && !IrBodyLowering.isNullExpr(body, patternValue))
					builder.equal(builder.enumIndex(field), builder.enumIndex(expected));
				else if (!IrBodyLowering.isNullExpr(body, patternValue)
					&& IrValueAndArrayLowering.isNullableScalar(field.type))
					IrValueAndArrayLowering.lowerNullableScalarEquality(gen, field, expected, builder, localTypes);
				else
					builder.equal(field, expected);
			}
			checkBlock = index + 1 == predicates.length ? matchBlock : builder.createBlock();
			builder.branch(matches, checkBlock, nextBlock);
		}
	}

	static function lowerEnumBinding(gen:IrGenerator, builder:IrBuilder, subject:IrValue, constructorIndex:Int,
			binding:TypedSwitchBinding):IrValue {
		var field = enumPayload(gen, builder, subject, constructorIndex, binding.index,
			gen.lowerType(binding.fieldStorageType));
		return gen.abiBoundaryCast(builder, switchStepsValue(gen, builder, field, binding.path),
			gen.lowerType(binding.type));
	}

	/**
		Follows a nested pattern's `path` from the payload `value` read before it. Each value along it is in its storage type,
		which a recursive generic enum erases to Dynamic, so it is cast back to the type the step reads from first.

	 **/
	static function switchStepsValue(gen:IrGenerator, builder:IrBuilder, value:IrValue,
			path:Array<TypedSwitchStep>):IrValue {
		for (step in path)
			value = switch step {
				case EnumField(enumType, constructorIndex, fieldIndex, storageType):
					enumPayload(gen, builder, gen.abiBoundaryCast(builder, value, gen.lowerType(enumType)),
						constructorIndex,
						fieldIndex,
						gen.lowerType(storageType));
				case ObjectField(objectType, name, storageType):
					var field = compiler.types.typing.StructureProperties.find(objectType, name);
					var loweredTarget = gen.lowerType(storageType);
					if (field != null && compiler.types.typing.StructureProperties.callsGetter(field)) {
						var receiver = gen.abiBoundaryCast(builder, value, gen.lowerType(objectType));
						builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [receiver], Void);
						var callee = builder.call(compiler.core.StdlibNames.DYNAMIC_ACCESS_FIELD,
							[builder.toDyn(receiver), builder.constString("get_" + name)], Dyn);
						var result = builder.callClosure(callee, [], Dyn);
						loweredTarget.match(Dyn) ? result : builder.safeCast(result, loweredTarget);
					} else
						builder.fieldGet(gen.abiBoundaryCast(builder, value, gen.lowerType(objectType)), name,
							loweredTarget);
				case ArrayElement(arrayType, index, storageType):
					IrValueAndArrayLowering.elementGet(gen, builder,
						gen.abiBoundaryCast(builder, value, gen.lowerType(arrayType)), builder.constInt(index),
						gen.lowerType(storageType), storageType);
			};
		return value;
	}

	/**
	 * Payload `field` of `constructor` of the enum value `subject`. A payload of type `Void` has no storage
	 * (`ProgramFacts.enumVoidPayloads`): it reads as the unit value, and the payloads after it are stored one place earlier.
	 */
	static function enumPayload(gen:IrGenerator, builder:IrBuilder, subject:IrValue, constructor:Int, field:Int,
			type:IrType):IrValue {
		var units = switch subject.type {
			case Enum(nameSym): var name = nameSym.name();
				gen.facts.enumVoidPayloadOf(name);
			default: null;
		};
		if (units == null)
			return builder.enumField(subject, constructor, field, type);
		var payloads = units[constructor];
		if (payloads[field])
			return builder.constVoid();
		var stored = 0;
		for (index in 0...field)
			if (!payloads[index])
				stored++;
		return builder.enumField(subject, constructor, stored, type);
	}

	/** Whether a constant pattern of `type` compares text: a String, an abstract over one, or a nullable of either. */
	static function isStringPatternType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TString: true;
			case TAbstract(_, _, representation), TNullable(representation): isStringPatternType(gen, representation);
			default: false;
		};

	static function isNullableStringType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(element): isStringPatternType(gen, element);
			default: false;
		};

	static function isNullableEnumType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isDirectEnumType(gen, inner);
			default: false;
		};

	/**
	 * The value type a nullable switch subject compares its constant cases as (`Null<Int>`, `Null<String>`, or a nullable enum
	 * abstract over one), or null for any other subject. A constant case first rules out null, then compares the value.
	 */
	static function nullableSwitchValueType(gen:IrGenerator, type:CompilerType):Null<CompilerType>
		return switch type {
			case TNullable(inner = TInt | TString | TBool | TAbstract(_, _, TInt | TString)): inner;
			default: null;
		};

	/**
	 * Whether a switch over `subject` reads a null subject as `false` rather than testing it apart. Haxe compiles a switch over
	 * `Null<Bool>` without `case null`, a default or an unguarded catch-all to `if (subject)`, where null is false; otherwise
	 * null skips the `true` and `false` arms and reaches `case null`, a catch-all or the default.
	 */
	static function readsNullAsFalse(gen:IrGenerator, body:TypedBody, subject:CompilerType,
			arms:Array<TypedBodySwitchArm>, hasDefault:Bool):Bool {
		switch subject {
			case TNullable(TBool):
			default:
				return false;
		}
		if (hasDefault)
			return false;
		for (arm in arms)
			if (IrBodyLowering.isNullExpr(body, arm.valueExpr) || (arm.isCatchAll && arm.guardExpr == TypedExprId.NONE))
				return false;
		return true;
	}

	/**
	 * Whether a null subject can fall out of the arms of a switch without a default: one over a nullable enum, or over
	 * `Null<Bool>` unless null reads as false. It fails with a null access there, as in Haxe.
	 */
	static function nullReachesFallback(gen:IrGenerator, subject:CompilerType, nullAsFalse:Bool):Bool
		return isNullableEnumType(gen, subject) || (!nullAsFalse && (switch subject {
			case TNullable(TBool): true;
			default: false;
		}));

	static function isBoolType(type:CompilerType):Bool
		return switch type {
			case TBool | TNullable(TBool): true;
			default: false;
		};

	/** The value of a `case true` or `case false` pattern, or null for any other. */
	static function boolLiteral(body:TypedBody, id:TypedExprId):Null<Bool>
		return switch body.exprKindAt(id) {
			case KBoolLiteral: body.exprArg0At(id) != 0;
			case KNullableWrap | KCast | KAbiCast: boolLiteral(body, body.exprArg0At(id));
			default: null;
		};

	static function isEnumType(gen:IrGenerator, type:CompilerType):Bool
		return isDirectEnumType(gen, type) || isNullableEnumType(gen, type);

	static function isDirectEnumType(gen:IrGenerator, type:CompilerType):Bool
		return switch type {
			case TInstance(Enum, _, _): true;
			case TAbstract(_, _, representation): isDirectEnumType(gen, representation);
			default: false;
		};
}

/** A switch on an enum or dense `Int` as a jump table (`IrBodyLowering.bodySwitchTablePlan`). Arms are by index; -1 is none (the default). */
typedef SwitchTablePlan = {
	/** Per arm, the arm to run when its argument patterns or guard fail. */
	final fallbacks:Array<Int>;

	/** Per constructor index, the first arm naming it. */
	final entries:Array<Int>;

	/** The arm a null subject goes to: the first `case null`, else the catch-all. */
	final nullArm:Int;

	final catchAll:Int;
	final nullable:Bool;

	/** Null for a switch on an enum's constructor index; for an `Int` switch, the smallest case, which is entry 0. */
	final offset:Null<Int>;
}
