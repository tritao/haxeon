package compiler.ir.gen;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.model.IrFunction;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedSwitchArm;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchPredicate;
import compiler.types.TypedAst.TypedSwitchStep;
import compiler.types.TypedAst.TypedSwitchArrayPattern;
import compiler.ir.gen.IrSsaVariables.IrLocalTypes;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrType;
import compiler.ir.gen.IrGenerator.SwitchTablePlan;

/** Switch jump-table planning, table switch lowering, array/tuple patterns, and enum predicates. */
@:allow(compiler.ir.gen)
class IrSwitchLowering {
	static function lowerSwitchArrayPattern(gen:IrGenerator, pattern:TypedSwitchArrayPattern, subjectLocal:TypedLocal,
			subjectType:IrType,
			tuple:Bool, caseIndex:Int, checkBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		builder.select(checkBlock);
		var firstElement = pattern.elements.length == 0 ? matchBlock : builder.createBlock();
		// A tuple pattern has the subject's length by typing, so only an array's length is tested.
		if (tuple)
			builder.jump(firstElement);
		else
			builder.branch(builder.equal(builder.arraySize(builder.load(subjectLocal, subjectType)),
				builder.constInt(pattern.elements.length)), firstElement,
				nextBlock);
		var elementCheck = firstElement;
		for (index in 0...pattern.elements.length) {
			var elementPattern = pattern.elements[index],
				successBlock = index + 1 == pattern.elements.length ? matchBlock : builder.createBlock();
			builder.select(elementCheck);
			if (elementPattern.isCatchAll)
				builder.jump(successBlock);
			else {
				var elementType = gen.lowerType(elementPattern.type),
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
					if (isNullableEnumType(gen, elementPattern.type)) {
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
						lowerEnumPredicates(gen, elementLocal, elementType, elementPattern.constructorIndex,
							elementPattern.predicates, predicateBlock,
							successBlock, nextBlock, builder, localTypes);
					}
				} else {
					var value = elementPattern.value;
					if (value == null)
						throw new InternalError("Array switch pattern has neither a binding nor a value");
					var expected = IrExpressionLowering.lowerExpression(gen, value, builder, localTypes),
						matches = if (isNullExpression(gen, value)) builder.equal(elementValue,
							builder.constNull(elementType));
					else if (isStringPatternType(gen, value.type)) builder.call("__string_equal",
						[elementValue, expected],
						Bool);
					else builder.equal(elementValue, expected);
					builder.branch(matches, successBlock, nextBlock);
				}
			}
			elementCheck = successBlock;
		}
	}

	/**
	 * Stores a switch subject in `name` and says whether it is a tuple. A tuple subject (`switch [a, b]`) is never built:
	 * its elements are evaluated in order, each into its own local (`tupleElementLocal`).
	 */
	static function storeSwitchSubject(gen:IrGenerator, name:TypedLocal, subject:TypedExpression,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Bool {
		switch subject.expression {
			case TTuple(values):
				for (index in 0...values.length) {
					var elementLocal = tupleElementLocal(gen, name, index);
					localTypes.set(elementLocal, gen.lowerType(values[index].type));
					builder.store(elementLocal,
						IrExpressionLowering.lowerExpression(gen, values[index], builder, localTypes));
				}
				return true;
			default:
				localTypes.set(name, gen.lowerType(subject.type));
				builder.store(name, IrExpressionLowering.lowerExpression(gen, subject, builder, localTypes));
				return false;
		}
	}

	/**
	 * Where a switch without a default over a nullable enum, or over a tuple, runs out of arms. Typing checked that the arms
	 * cover every non-null value and every null below the subject (SwitchNullCoverage), so only a null subject, or a null
	 * tuple element the decision starts from, gets here. Haxe's matcher reads its enum index, which fails with a null access,
	 * so this throws the same.
	 */
	static function throwUnmatchedNull(gen:IrGenerator, builder:IrLocalsBuilder):Void
		builder.throwValue(builder.toDyn(builder.constString("Null access")));

	/** The local a tuple subject's element `index` is evaluated into. */
	static function tupleElementLocal(gen:IrGenerator, subject:TypedLocal, index:Int):TypedLocal
		return gen.scratch.derivedLocal(subject, '${subject.text}:$index');

	/** Element `index` of an array pattern's subject: read from the array, or from its local for a tuple. */
	static function switchElement(gen:IrGenerator, builder:IrLocalsBuilder, subjectLocal:TypedLocal, subjectType:IrType,
			tuple:Bool, index:Int,
			type:IrType):IrValue
		return tuple ? builder.load(tupleElementLocal(gen, subjectLocal, index),
			type) : IrValueAndArrayLowering.elementGet(gen, builder,
			builder.load(subjectLocal, subjectType), builder.constInt(index), type);

	static function lowerSwitchArrayPatternBindings(gen:IrGenerator, pattern:TypedSwitchArrayPattern,
			subjectLocal:TypedLocal,
			subjectType:IrType,
			tuple:Bool, caseSpan:compiler.core.Source.SourceSpan,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		for (index in 0...pattern.elements.length) {
			var elementPattern = pattern.elements[index],
				elementValue = switchElement(gen, builder, subjectLocal, subjectType, tuple, index,
					gen.lowerType(elementPattern.type));
			var elementSubject = elementPattern.subjectBinding;
			if (elementSubject != null) {
				localTypes.set(elementSubject, elementValue.type);
				builder.debugLocal(elementSubject, caseSpan, caseSpan.end);
				gen.initializeLocal(elementSubject, elementValue, builder, localTypes);
			}
			for (binding in elementPattern.bindings) {
				localTypes.set(binding.local, gen.lowerType(binding.type));
				builder.debugLocal(binding.local, caseSpan, caseSpan.end);
				gen.initializeLocal(binding.local,
					lowerEnumBinding(gen, builder, elementValue, elementPattern.constructorIndex,
					binding), builder, localTypes);
			}
		}
	}

	/**
	 * How a switch on an enum is a jump table on the constructor index, or null when it is not one: every arm names one
	 * constructor (with any argument patterns, bindings and guard) or `null`, and a catch-all, if any, is the last arm and
	 * unguarded. Arms run in source order: an arm whose patterns or guard fail hands over to the next arm that can match the same
	 * value, since no arm naming another constructor can.
	 */
	static function switchTablePlan(gen:IrGenerator, subject:CompilerType, arms:Array<TypedSwitchArm>,
			hasFallback:Bool):Null<SwitchTablePlan> {
		if (!isEnumType(gen, subject))
			return intSwitchTablePlan(gen, subject, arms, hasFallback);
		if (arms.length < 2)
			return null;
		var nullable = isNullableEnumType(gen, subject), catchAll = -1;
		for (index in 0...arms.length) {
			var arm = arms[index];
			if (arm.arrayPattern != null)
				return null;
			if (arm.isCatchAll) {
				if (arm.guard != null || index != arms.length - 1)
					return null;
				catchAll = index;
			} else if (isNullExpression(gen, arm.value)) {
				if (!nullable)
					return null;
			} else if (arm.constructorIndex < 0)
				return null;
		}
		var fallbacks:Array<Int> = [], entries:Array<Int> = [], nullArm = -1;
		for (index in 0...arms.length) {
			var arm = arms[index], isNull = !arm.isCatchAll && isNullExpression(gen, arm.value), next = -1;
			if (!arm.isCatchAll)
				for (later in index + 1...arms.length) {
					var other = arms[later];
					if (other.isCatchAll
						|| (isNull ? !other.isCatchAll
						&& isNullExpression(gen, other.value) : !isNullExpression(gen, other.value)
						&& other.constructorIndex == arm.constructorIndex)) {
						next = later;
						break;
					}
				}
			fallbacks.push(next);
			if (isNull) {
				if (nullArm < 0)
					nullArm = index;
			} else if (!arm.isCatchAll) {
				while (entries.length <= arm.constructorIndex)
					entries.push(-1);
				if (entries[arm.constructorIndex] < 0)
					entries[arm.constructorIndex] = index;
			}
		}
		return {
			fallbacks: fallbacks,
			entries: entries,
			nullArm: nullArm >= 0 ? nullArm : catchAll,
			catchAll: catchAll,
			nullable: nullable,
			offset: null
		};
	}

	/**
	 * How a switch on an `Int` is a jump table on the value less the smallest case, or null when it is not one: every arm is an
	 * integer constant, with any guard, or a last unguarded catch-all, and the constants are dense enough that the table stays
	 * small. Without a default or a catch-all, a switch expression's arms are not known to cover every value, so it keeps the
	 * chain of comparisons.
	 */
	static function intSwitchTablePlan(gen:IrGenerator, subject:CompilerType, arms:Array<TypedSwitchArm>,
			hasFallback:Bool):Null<SwitchTablePlan> {
		switch subject {
			case TInt:
			default:
				return null;
		}
		var catchAll = -1, keys:Array<Int> = [], low = 0, high = 0, constants = 0;
		for (index in 0...arms.length) {
			var arm = arms[index];
			if (arm.arrayPattern != null || arm.predicates.length > 0 || arm.bindings.length > 0
				|| arm.constructorIndex >= 0)
				return null;
			if (arm.isCatchAll) {
				if (arm.guard != null || index != arms.length - 1)
					return null;
				catchAll = index;
				keys.push(0);
				continue;
			}
			var value = intLiteral(arm.value);
			if (value == null)
				return null;
			if (constants == 0 || value < low)
				low = value;
			if (constants == 0 || value > high)
				high = value;
			constants++;
			keys.push(value);
		}
		if (constants < MIN_INT_TABLE_CASES || catchAll < 0 && !hasFallback)
			return null;
		var size = high - low + 1;
		if (size <= 0 || size > MAX_INT_TABLE_SIZE || size > constants * INT_TABLE_SPREAD)
			return null;
		var fallbacks:Array<Int> = [], entries = [for (_ in 0...size) -1];
		for (index in 0...arms.length) {
			var next = -1;
			if (index != catchAll)
				for (later in index + 1...arms.length)
					if (later == catchAll || keys[later] == keys[index]) {
						next = later;
						break;
					}
			fallbacks.push(next);
			if (index != catchAll && entries[keys[index] - low] < 0)
				entries[keys[index] - low] = index;
		}
		return {
			fallbacks: fallbacks,
			entries: entries,
			nullArm: catchAll,
			catchAll: catchAll,
			nullable: false,
			offset: low
		};
	}

	// An integer switch becomes a table from this many constants, spanning at most this many values per constant and in all.
	static inline final MIN_INT_TABLE_CASES = 3;

	static inline final INT_TABLE_SPREAD = 4;

	static inline final MAX_INT_TABLE_SIZE = 4096;

	/** The value of an integer constant pattern, or null for any other. */
	static function intLiteral(expression:TypedExpression):Null<Int>
		return switch expression.expression {
			case TIntLiteral(value): value;
			case TCast(value), TAbiCast(value): intLiteral(value);
			default: null;
		};

	/**
	 * Lowers the arms of a switch planned by `switchTablePlan`: a null subject goes to the null arm, any other to the arm the
	 * table names for its constructor; each arm tests its argument patterns, binds, tests its guard and runs `lowerArm`, and on a
	 * failed pattern or guard goes to its fallback arm. A value no arm takes goes to `defaultBlock`.
	 */
	static function lowerTableSwitch(gen:IrGenerator, plan:SwitchTablePlan, arms:Array<TypedSwitchArm>,
			subjectLocal:TypedLocal,
			subjectType:IrType,
			defaultBlock:IrBlockId, debugBindings:Bool, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			lowerArm:Int->Void):Void {
		var entryBlocks = [for (_ in arms) builder.createBlock()],
			matchBlocks = [for (index in 0...arms.length) arms[index].predicates.length == 0
				? entryBlocks[index] : builder.createBlock()];
		function blockOf(arm:Int):IrBlockId
			return arm >= 0 ? entryBlocks[arm] : defaultBlock;
		var otherwise = blockOf(plan.catchAll);
		if (plan.nullable) {
			var tableBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(subjectLocal, subjectType), builder.constNull(subjectType)),
				blockOf(plan.nullArm), tableBlock);
			builder.select(tableBlock);
		}
		// A switch whose only arms are `null` and a catch-all has no case to dispatch on: it goes to the catch-all.
		if (plan.entries.filter(arm -> arm >= 0).length == 0)
			builder.jump(otherwise);
		else {
			var subject = builder.load(subjectLocal, subjectType), offset = plan.offset;
			builder.switchOn(offset == null ? builder.enumIndex(subject) : offset == 0 ? subject : builder.sub(subject,
				builder.constInt(offset)), [for (arm in plan.entries) arm >= 0 ? entryBlocks[arm] : otherwise],
				otherwise);
		}
		for (index in 0...arms.length) {
			var arm = arms[index], failure = blockOf(plan.fallbacks[index]);
			if (arm.predicates.length > 0)
				lowerEnumPredicates(gen, subjectLocal, subjectType, arm.constructorIndex, arm.predicates,
					entryBlocks[index],
					matchBlocks[index], failure, builder, localTypes);
			builder.select(matchBlocks[index]);
			var subjectBinding = arm.subjectBinding;
			if (subjectBinding != null) {
				localTypes.set(subjectBinding, subjectType);
				gen.initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder, localTypes);
				if (debugBindings)
					builder.debugLocal(subjectBinding, arm.span, arm.span.end);
			}
			if (arm.constructorIndex >= 0) {
				for (binding in arm.bindings) {
					localTypes.set(binding.local, gen.lowerType(binding.type));
					if (debugBindings)
						builder.debugLocal(binding.local, arm.span, arm.span.end);
				}
				for (binding in arm.bindings)
					gen.initializeLocal(binding.local,
						lowerEnumBinding(gen, builder, builder.load(subjectLocal, subjectType), arm.constructorIndex,
						binding),
						builder, localTypes);
			}
			var guard = arm.guard;
			if (guard != null) {
				var bodyBlock = builder.createBlock();
				builder.branch(IrExpressionLowering.lowerExpression(gen, guard, builder, localTypes), bodyBlock,
					failure);
				builder.select(bodyBlock);
			}
			lowerArm(index);
		}
	}

	static function lowerEnumPredicates(gen:IrGenerator, subjectLocal:TypedLocal, subjectType:IrType,
			constructorIndex:Int,
			predicates:Array<TypedSwitchPredicate>, firstBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		var checkBlock = firstBlock;
		for (index in 0...predicates.length) {
			var predicate = predicates[index];
			builder.select(checkBlock);
			var field = gen.abiBoundaryCast(builder, switchStepsValue(gen, builder,
				enumPayload(gen, builder, builder.load(subjectLocal, subjectType), constructorIndex, predicate.index,
				gen.lowerType(predicate.fieldStorageType)), predicate.path), gen.lowerType(predicate.type));
			var nestedConstructorIndex = predicate.nestedConstructorIndex,
				patternValue = predicate.value;
			// Nested payload constructors, enum constants and string constants need the same null rejection.
			if ((isNullableEnumType(gen, predicate.type) || isNullableStringType(gen, predicate.type))
				&& (nestedConstructorIndex != null || (patternValue != null && !isNullExpression(gen, patternValue)))) {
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
				var predicateValue = predicate.value;
				if (predicateValue == null)
					throw new InternalError("Equality payload predicate has no value");
				var expected = IrExpressionLowering.lowerExpression(gen, predicateValue, builder, localTypes);
				if (isStringPatternType(gen, predicate.type) && !isNullExpression(gen, predicateValue))
					builder.call("__string_equal", [field, expected], Bool);
				else if (isEnumType(gen, predicate.type) && !isNullExpression(gen, predicateValue))
					builder.equal(builder.enumIndex(field), builder.enumIndex(expected));
				else
					builder.equal(field, expected);
			}
			checkBlock = index + 1 == predicates.length ? matchBlock : builder.createBlock();
			builder.branch(matches, checkBlock, nextBlock);
		}
	}

	static function lowerEnumBinding(gen:IrGenerator, builder:IrLocalsBuilder, subject:IrValue, constructorIndex:Int,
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
	static function switchStepsValue(gen:IrGenerator, builder:IrLocalsBuilder, value:IrValue,
			path:Array<TypedSwitchStep>):IrValue {
		for (step in path)
			value = switch step {
				case EnumField(enumType, constructorIndex, fieldIndex, storageType):
					enumPayload(gen, builder, gen.abiBoundaryCast(builder, value, gen.lowerType(enumType)),
						constructorIndex,
						fieldIndex,
						gen.lowerType(storageType));
				case ObjectField(objectType, name, storageType):
					builder.fieldGet(gen.abiBoundaryCast(builder, value, gen.lowerType(objectType)), name,
						gen.lowerType(storageType));
				case ArrayElement(arrayType, index, storageType):
					IrValueAndArrayLowering.elementGet(gen, builder,
						gen.abiBoundaryCast(builder, value, gen.lowerType(arrayType)), builder.constInt(index),
						gen.lowerType(storageType));
			};
		return value;
	}

	/**
	 * Payload `field` of `constructor` of the enum value `subject`. A payload of type `Void` has no storage
	 * (`ProgramFacts.enumVoidPayloads`): it reads as the unit value, and the payloads after it are stored one place earlier.
	 */
	static function enumPayload(gen:IrGenerator, builder:IrLocalsBuilder, subject:IrValue, constructor:Int, field:Int,
			type:IrType):IrValue {
		var units = switch subject.type {
			case Enum(name): gen.facts.enumVoidPayloads.get(name);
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
	static function readsNullAsFalse(gen:IrGenerator, subject:CompilerType, arms:Array<TypedSwitchArm>,
			hasDefault:Bool):Bool {
		switch subject {
			case TNullable(TBool):
			default:
				return false;
		}
		if (hasDefault)
			return false;
		for (arm in arms)
			if (isNullExpression(gen, arm.value) || arm.isCatchAll && arm.guard == null)
				return false;
		return true;
	}

	/**
	 * Whether a null subject can fall out of the arms of a switch without a default: one over a nullable enum, or over
	 * `Null<Bool>` unless null reads as false. It fails with a null access there, as in Haxe.
	 */
	static function nullReachesFallback(gen:IrGenerator, subject:CompilerType, nullAsFalse:Bool):Bool
		return isNullableEnumType(gen, subject) || !nullAsFalse && (switch subject {
			case TNullable(TBool): true;
			default: false;
		});

	static function isBoolType(type:CompilerType):Bool
		return switch type {
			case TBool | TNullable(TBool): true;
			default: false;
		};

	/** The value of a `case true` or `case false` pattern, or null for any other. */
	static function boolLiteral(expression:TypedExpression):Null<Bool>
		return switch expression.expression {
			case TBoolLiteral(value): value;
			case TNullableWrap(value), TCast(value), TAbiCast(value): boolLiteral(value);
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

	static function isNullExpression(gen:IrGenerator, expression:TypedExpression):Bool
		return switch expression.expression {
			case TNullLiteral: true;
			case TNullableWrap(value), TCast(value), TAbiCast(value): isNullExpression(gen, value);
			default: false;
		};

	static function isNullableEnumExpression(gen:IrGenerator, expression:TypedExpression):Bool
		return if (isNullableEnumType(gen, expression.type)) true;
	else switch expression.expression {
		case TCast(value), TAbiCast(value): isNullableEnumExpression(gen, value);
		default: false;
	};
}
