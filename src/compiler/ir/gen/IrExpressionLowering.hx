package compiler.ir.gen;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.ir.gen.IrMapLowering.MapTypes;
import compiler.ir.gen.IrSsaVariables.IrLocalTypes;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrInstructionBuilder.IrInstructions;
import compiler.ir.model.IrTypeTools;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.runtime.RuntimeType;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.analysis.ControlFlow;

/** TypedExpression lowering: calls, operators, arithmetic chains, string concat, branches, and comprehensions. */
@:allow(compiler.ir.gen)
class IrExpressionLowering {
	/** Operands of a chain of string `+`, in evaluation order, with adjacent literals folded into one. */
	static function collectStringConcatOperands(gen:IrGenerator, expression:TypedExpression,
			into:Array<TypedExpression>):Void {
		switch expression.expression {
			case TAdd(left, right) if ((switch (gen.lowerType(expression.type)) {
				case Bytes: true;
				default: false;
			})): collectStringConcatOperands(gen, left, into);
			collectStringConcatOperands(gen, right, into);
			case TStringLiteral(text):
				var folded = false;
				if (into.length > 0) {
					var last = into[into.length - 1];
					switch last.expression {
						case TStringLiteral(previous):
							into[into.length - 1] = new TypedExpression(TStringLiteral(previous + text), last.type,
								last.span);
							folded = true;
						default:
					}
				}
				if (!folded)
					into.push(expression);
			default:
				into.push(expression);
		}
	}

	static function lowerStringConcat(gen:IrGenerator, expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var leaves:Array<TypedExpression> = [];
		collectStringConcatOperands(gen, expression, leaves);
		if (leaves.length == 1)
			return lowerExpression(gen, leaves[0], builder, localTypes);
		var values = lowerOperands(gen, leaves, builder, localTypes);
		var accumulated:IrValue = values[0], index = 1;
		while (index < values.length) {
			// A concat native takes at most 8 operands, one of which is the running result.
			var take = gen.profile.nativeStringFastPaths ? Std.int(Math.min(values.length - index, 7)) : 1;
			var group:Array<IrValue> = [accumulated];
			for (offset in 0...take)
				group.push(values[index + offset]);
			index += take;
			accumulated = group.length == 2 ? builder.call("__string_concat", group,
				Bytes) : builder.call('__string_concat${group.length}', group, Bytes);
		}
		return accumulated;
	}

	/** `array.iterator()`, `map.keys()`, `map.values()` and `map.iterator()` iterate an array through the boxing runtime
	 * iterator; iterating the array directly with an index loop is equivalent and allocates nothing per element.
	 */
	static function arrayIteratorSource(gen:IrGenerator, iterable:TypedExpression):TypedExpression {
		switch iterable.expression {
			case TCall("__iterator_new", [source]):
				var array = switch source.expression {
					case TToDynamic(inner): inner;
					default: source;
				};
				switch array.type {
					case TArray(_): return array;
					default:
				}
			default:
		}
		return iterable;
	}

	/** The Int or Float inside `Std.string(value)`'s boxing conversion, so it can be formatted without the box. */
	static function stringifiedPrimitive(gen:IrGenerator, argument:TypedExpression):Null<TypedExpression> {
		return switch argument.expression {
			case TToDynamic(inner):
				switch inner.type {
					case TInt | TFloat: inner;
					default: null;
				}
			default: null;
		};
	}

	static function lowerOperands(gen:IrGenerator, expressions:Array<TypedExpression>, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes,
			firstOwner:Bool = false):Array<IrValue> {
		if (expressions.length == 0)
			return IrGenerator.EMPTY_VALUES;
		// An SSA value stays usable in every block its own block dominates, so each operand is kept as it is while the
		// next ones are lowered, whatever blocks they make.
		var values:Array<IrValue> = [];
		for (index in 0...expressions.length) {
			var expression = expressions[index],
				value = firstOwner
					&& index == 0 ? gen.lowerOwnerReceiver(expression, builder, localTypes) : lowerExpression(gen,
					expression,
					builder, localTypes);
			if (builder.isTerminated())
				return IrGenerator.EMPTY_VALUES;
			values.push(value);
		}
		return values;
	}

	static function lowerExpression(gen:IrGenerator, expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var previous = builder.enterSource(expression.span);
		try {
			var result = lowerExpressionAt(gen, expression, builder, localTypes);
			builder.restoreSource(previous);
			return result;
		} catch (error:haxe.Exception) {
			builder.restoreSource(previous);
			throw error;
		}
	}

	/**
	 * An arithmetic operator and the ones nested in its left operand (`a * b + c - d`), lowered left to right in a loop. Each
	 * operator is lowered as `lowerOperands` would lower its two operands, under its own source span; recursing into each left
	 * operand instead took a few large frames per operator, and a generated sum of a thousand terms overflowed the stack.
	 */
	static function lowerArithmeticChain(gen:IrGenerator, expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var chain:Array<TypedExpression> = [], leftmost = expression;
		while (true) {
			var operands = arithmeticOperands(gen, leftmost);
			if (operands == null)
				break;
			chain.push(leftmost);
			leftmost = operands[0];
		}
		var value = lowerExpression(gen, leftmost, builder, localTypes);
		var index = chain.length;
		while (--index >= 0) {
			var node = chain[index], previous = builder.enterSource(node.span);
			try {
				value = lowerArithmeticStep(gen, node, value, arithmeticOperands(gen, node)[1], builder, localTypes);
			} catch (error:haxe.Exception) {
				builder.restoreSource(previous);
				throw error;
			}
			builder.restoreSource(previous);
		}
		return value;
	}

	/** The operands of an arithmetic operator `lowerArithmeticChain` lowers, or null for any other expression. */
	static function arithmeticOperands(gen:IrGenerator, expression:TypedExpression):Null<Array<TypedExpression>>
		return switch expression.expression {
			case TAdd(a, b): switch gen.lowerType(expression.type) {
					case Bytes: null; // string concatenation
					default: [a, b];
				}
			case TSub(a, b): [a, b];
			case TMul(a, b): [a, b];
			case TDiv(a, b): [a, b];
			case TMod(a, b): [a, b];
			case TBitAnd(a, b): [a, b];
			case TBitXor(a, b): [a, b];
			case TBitOr(a, b): [a, b];
			case TShiftLeft(a, b): [a, b];
			case TShiftRight(a, b): [a, b];
			case TUnsignedShiftRight(a, b): [a, b];
			default: null;
		};

	/** `node`, an arithmetic operator, applied to its lowered left operand and `right`, as `lowerOperands` keeps operands. */
	static function lowerArithmeticStep(gen:IrGenerator, node:TypedExpression, left:IrValue, right:TypedExpression,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var values:Array<IrValue> = [];
		if (!builder.isTerminated()) {
			var rightValue = lowerExpression(gen, right, builder, localTypes);
			if (!builder.isTerminated())
				values = [left, rightValue];
		}
		// UInt32 and UInt64 divide, take the remainder and shift right as unsigned (ADR 0024).
		var unsigned = TypeRelations.isUnsignedInteger(node.type);
		return gen.wrapNarrow(switch node.expression {
			case TDiv(_, _) if (unsigned): builder.unsignedDiv(values[0], values[1]);
			case TMod(_, _) if (unsigned): builder.unsignedMod(values[0], values[1]);
			case TShiftRight(_, _) if (unsigned): builder.unsignedShiftRight(values[0], values[1]);
			case TAdd(_, _): builder.add(values[0], values[1]);
			case TSub(_, _): builder.sub(values[0], values[1]);
			case TMul(_, _): builder.mul(values[0], values[1]);
			case TDiv(_, _): builder.div(values[0], values[1]);
			case TMod(_, _): builder.mod(values[0], values[1]);
			case TBitAnd(_, _): builder.bitAnd(values[0], values[1]);
			case TBitXor(_, _): builder.bitXor(values[0], values[1]);
			case TBitOr(_, _): builder.bitOr(values[0], values[1]);
			case TShiftLeft(_, _): builder.shiftLeft(values[0], values[1]);
			case TShiftRight(_, _): builder.shiftRight(values[0], values[1]);
			case TUnsignedShiftRight(_, _): builder.unsignedShiftRight(values[0], values[1]);
			default: throw new InternalError('Not an arithmetic operator: ${node.expression}');
		}, node.type, builder);
	}

	static function lowerExpressionAt(gen:IrGenerator, expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue
		return switch expression.expression {
			case TParameterConversion(_, _), TParameterOperation(_, _):
				throw new InternalError("A type parameter's conversion or operation reached IR generation without being elaborated");
			case TCopy(value, layout):
				switch expression.type {
					case TNullable(_):
						builder.call(IrOptionalValueFlow.copyName(layout.name),
							[lowerExpression(gen, value, builder, localTypes)], gen.lowerType(expression.type));
					default: IrValueAndArrayLowering.copyValue(gen, builder,
						lowerExpression(gen, value, builder, localTypes), layout, localTypes);
				}
			case TIntLiteral(value): builder.constInt(value, gen.lowerType(expression.type));
			case TInt64Literal(high, low): builder.constInt64(high, low);
			case TFloatLiteral(value): builder.constFloat(value, gen.lowerType(expression.type));
			case TStringLiteral(value): builder.constString(value);
			case TRuntimeDataAddress(bytes): builder.staticDataAddress(bytes);
			case TBoolLiteral(value): builder.constBool(value);
			case TEnumLiteral(_,
				index): builder.makeEnum(compiler.types.typing.EnumRuntimeType.name(expression.type), index, []);
			case TEnumConstruct(_, index,
				arguments): builder.makeEnum(compiler.types.typing.EnumRuntimeType.name(expression.type), index, [
					for (operand in lowerOperands(gen, arguments, builder, localTypes))
						if (!operand.type.match(Void)) operand
				]);
			case TEnumIndex(value): builder.enumIndex(lowerExpression(gen, value, builder, localTypes));
			case TEnumField(value, constructor,
				field): IrSwitchLowering.enumPayload(gen, builder, lowerExpression(gen, value, builder, localTypes),
				constructor, field,
				gen.lowerType(expression.type));
			case TNullLiteral: throw new InternalError('Uncoerced null literal typed as ${expression.type} at ${expression.span.file.path}:${expression.span.start}');
			case TVoidLiteral: builder.constVoid();
			case TUnreachable:
				var placeholder = gen.unreachableValue(gen.lowerType(expression.type), builder);
				builder.markUnreachable();
				placeholder;
			case TNoReturn(value):
				var result = lowerExpression(gen, value, builder, localTypes);
				switch expression.type {
					// Nothing takes the value: statement context seals the CFG after the call.
					case TNever: result;
					// A value of the type the call was given where one is expected (`ConversionResolver.neverAs`), not of its
					// declared result: as after a throw, the block ends and the expression around the call is lowered on in a
					// block nothing reaches, with a placeholder of that type.
					default:
						builder.markUnreachable();
						builder.select(builder.createBlock());
						gen.unreachableValue(gen.lowerType(expression.type), builder);
				}
			// A class reference left after typing is a value: its static members' receivers were typed away.
			case TClassRef(name): builder.typeDescriptor(name);
			case TStaticField(name, field): builder.globalGet(name + "." + field, gen.lowerType(expression.type));
			case TNullableWrap(value):
				switch value.expression {
					case TNullLiteral: builder.constNull(gen.lowerType(expression.type));
					// A narrowed read (`if (x != null) y = x`) is a cast of the nullable down to its value, and the
					// assignment wraps it back up: reuse the existing box instead of unboxing and allocating a new one.
					case TCast(inner) if (TypeRelations.equals(inner.type, expression.type)
						&& IrTypeTools.isDynamic(gen.lowerType(expression.type))):
						lowerExpression(gen, inner, builder, localTypes);
					default:
						var lowered = lowerExpression(gen, value, builder, localTypes),
							target = gen.lowerType(expression.type);
						gen.sameIrType(lowered.type, target) ? lowered : gen.abiBoundaryCast(builder, lowered, target);
				}
			case TIntToFloat(value):
				switch value.expression {
					// An Int literal used as a Float is a Float constant, not a conversion at every execution.
					case TIntLiteral(literal): builder.constFloat(literal);
					default: builder.intToFloat(lowerExpression(gen, value, builder, localTypes));
				}
			case TIntToInt64(value): builder.intToInt64(lowerExpression(gen, value, builder, localTypes));
			case TFloatToInt(value): builder.floatToInt(lowerExpression(gen, value, builder, localTypes));
			case TToDynamic(value): switch value.expression {
					case TNullLiteral: builder.constNull(Dyn);
					default:
						gen.boxTyped(value.type, lowerExpression(gen, value, builder, localTypes), builder, localTypes);
				}
			case TEnumDynamicBox(value, enumType):
				builder.intrinsic(compiler.ir.model.Ir.IrIntrinsic.EnumDynamicBox(gen.lowerType(enumType)),
					[lowerExpression(gen, value, builder, localTypes)], Dyn);
			case TEnumDynamicView(array, enumType):
				builder.intrinsic(compiler.ir.model.Ir.IrIntrinsic.EnumDynamicView(gen.lowerType(enumType)),
					[lowerExpression(gen, array, builder, localTypes)],
					gen.lowerType(expression.type));
			case TLocal(local) if (!gen.scratch.cells.exists(local)):
				var type = gen.localType(localTypes, local, "Missing typed local");
				gen.abiBoundaryCast(builder, builder.load(local, type), gen.lowerType(expression.type));
			case TLocal(local):
				var cell = builder.load(gen.scratch.cellLocal(local), Obj(gen.scratch.cells.get(local) ?? ""));
				gen.abiBoundaryCast(builder,
					builder.fieldGet(cell, "value",
					gen.lowerType(expression.storageType == null ? expression.type : expression.storageType)),
					gen.lowerType(expression.type));
			case TCaptured(name) if (!gen.scratch.cellCaptures.exists(name)):
				var owner = gen.environmentType(localTypes, "Captured value", name);
				gen.abiBoundaryCast(builder,
					builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
					gen.lowerType(expression.storageType == null ? expression.type : expression.storageType)),
					gen.lowerType(expression.type));
			case TCaptured(name):
				var owner = gen.environmentType(localTypes, "Captured value", name);
				var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(gen.captureCell(name)));
				gen.abiBoundaryCast(builder,
					builder.fieldGet(cell, "value",
					gen.lowerType(expression.storageType == null ? expression.type : expression.storageType)),
					gen.lowerType(expression.type));
			case TFunctionRef(name): builder.staticClosure(name, gen.lowerType(expression.type));
			case TMethodRef(object, name, dynamicImplementation):
				// A method with a dispatch entry is referenced through it; its owner and member are the method's.
				var dispatched = compiler.types.typing.DefaultArguments.dispatchTarget(name),
					method = dispatched == null ? name : dispatched,
					separator = IrGenerator.lastSeparator(method),
					owner = method.substring(0, separator),
					member = method.substring(separator + 1),
					closureType = gen.lowerType(expression.type);
				var typedDispatch:Null<String> = null;
				switch closureType {
					case Function(arguments, result):
						var interfaceName = gen.typedInterfaceForCall(object.type, member, result, arguments);
						if (interfaceName != null) typedDispatch = IrTypedDispatch.callName(interfaceName,
							member, arguments, result);
					default:
				}
				// A method value binds the method of the receiver's class, as in Haxe (IrMethodReferences); a value type has no
				// subclasses, so its method is bound directly.
				var target = typedDispatch != null ? typedDispatch : gen.dispatchesVirtually(object.type)
					? IrMethodReferences.name(owner,
					dynamicImplementation == true ? IrMethodReferences.dynamicSlot(member) : member,
					compiler.semantic.SemanticSignature.type(object.type),
					compiler.semantic.SemanticSignature.type(expression.type)) : name;
				builder.instanceClosure(target, lowerExpression(gen, object, builder, localTypes),
					gen.lowerType(expression.type));
			case TLambda(name, environment, captures):
				if (environment == null) builder.staticClosure(name, gen.lowerType(expression.type));
				else {
					var object = builder.newObject(environment);
					for (capture in captures) {
						var storageType = gen.lowerType(capture.storageType),
							fieldType = switch capture.source {
								case CaptureCellLocal(_, cellClass),
									CaptureCellEnvironmentField(_, cellClass): Obj(cellClass);
								default: storageType;
							};
						var value = switch capture.source {
							case CaptureExpression(expression): gen.abiBoundaryCast(builder,
								lowerExpression(gen, expression, builder, localTypes), storageType);
							case CaptureLocal(local):
								gen.abiBoundaryCast(builder,
									builder.load(local, gen.localType(localTypes, local, "Missing captured binding")),
									storageType);
							case CaptureReceiver:
								gen.abiBoundaryCast(builder, builder.load(TypedLocal.RECEIVER,
									gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
									"Captured receiver has no ABI local")),
									storageType);
							case CaptureCellLocal(local, cellClass):
								builder.load(gen.scratch.cellLocal(local), Obj(cellClass));
							case CaptureEnvironmentField(field):
								gen.abiBoundaryCast(builder,
									builder.fieldGet(builder.load(TypedLocal.RECEIVER,
									gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
									"Capture has no environment")),
									field,
									storageType),
									gen.lowerType(capture.type));
							case CaptureCellEnvironmentField(field, cellClass):
								builder.fieldGet(builder.load(TypedLocal.RECEIVER,
									gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
									"Capture has no environment")),
									field,
									Obj(cellClass));
						};
						builder.fieldSet(object, capture.field,
							gen.sameIrType(fieldType, value.type) ? value : gen.abiBoundaryCast(builder, value,
							fieldType));
					}
					builder.instanceClosure(name, object, gen.lowerType(expression.type));
				}
			case TAdd(_, _) if ((switch (gen.lowerType(expression.type)) {
				case Bytes: true;
				default: false;
			})): lowerStringConcat(gen, expression, builder, localTypes);
			case TAdd(_, _) | TSub(_, _) | TMul(_, _) | TDiv(_, _) | TMod(_, _) | TBitAnd(_, _) | TBitXor(_,
				_) | TBitOr(_, _) | TShiftLeft(_, _) | TShiftRight(_, _) | TUnsignedShiftRight(_, _):
				lowerArithmeticChain(gen, expression, builder, localTypes);
			case TNegate(value):
				var typed = lowerExpression(gen, value, builder, localTypes);
				switch value.type {
					case TInt, TInt64, TNativeScalar("u32" | "u64"): builder.sub(builder.constInt(0,
						gen.lowerType(value.type)), typed);
					// `0.0 - x` is +0.0 for x = 0.0, where negation is -0.0: multiplying by -1 flips the sign of every value.
					case TFloat: builder.mul(typed, builder.constFloat(-1.0));
					case TNativeScalar("f32"): builder.mul(typed, builder.constFloat(-1.0, F32));
					case TNativeScalar("i8" | "u8" | "i16" | "u16"): gen.wrapNarrow(builder.sub(builder.constInt(0),
						typed),
						value.type,
						builder);
					default: throw new InternalError('Cannot lower numeric negation for ${value.type}');
				}
			case TLess(a, b):
				var left = lowerExpression(gen, a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(gen, b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(a.type) ? builder.unsignedLess(left, right) : builder.less(left, right);
			case TLessEqual(a, b):
				var left = lowerExpression(gen, a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(gen, b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(a.type) ? builder.unsignedLessEqual(left,
					right) : builder.lessEqual(left, right);
			case TNot(value): builder.equal(lowerExpression(gen, value, builder, localTypes), builder.constBool(false));
			case TAnd(left, right): lowerLogical(gen, left, right, true, builder, localTypes);
			case TOr(left, right): lowerLogical(gen, left, right, false, builder, localTypes);
			case TEqual(a, b) if (IrValueAndArrayLowering.nullableFieldComparedWithNull(gen, a, b) != null):
				var field = IrValueAndArrayLowering.nullableFieldComparedWithNull(gen, a, b);
				if (field == null)
					throw new InternalError("Missing nullable field comparison");
				var place = IrValueAndArrayLowering.optionalFieldPlace(gen, field.owner), present:IrValue;
				if (place == null) {
					var owner = lowerExpression(gen, field.owner, builder, localTypes);
					present = builder.fieldGet(owner, IrInlineValueLayout.slotName(field.field, [], true), Bool);
				} else {
					var owner = IrValueAndArrayLowering.prepareOptionalFieldPlace(gen, place, builder, localTypes);
					present = builder.fieldGet(builder.load(owner.local, owner.type),
						IrInlineValueLayout.slotName(place.field, place.path.concat([field.field]), true),
						Bool);
				}
				builder.equal(present, builder.constBool(false));
			case TEqual(a, b) if (IrValueAndArrayLowering.nullableScalarEquality(gen, a, b)):
				var left = lowerExpression(gen, a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(gen, b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				IrValueAndArrayLowering.lowerNullableScalarEquality(gen, left, right, builder, localTypes);
			case TEqual(a, b):
				var left = lowerExpression(gen, a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(gen, b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				if (IrSwitchLowering.isNullableEnumExpression(gen, a) || IrSwitchLowering.isNullableEnumExpression(gen,
					b)) return IrValueAndArrayLowering.lowerNullableEnumEquality(gen, a, b,
					left, right,
					builder, localTypes);
				var isEnum = IrSwitchLowering.isDirectEnumType(gen, a.type)
					&& !IrSwitchLowering.isNullExpression(gen, a) && !IrSwitchLowering.isNullExpression(gen, b);
				if (isEnum) {
					left = builder.enumIndex(left);
					right = builder.enumIndex(right);
				} // A test against a literal null is a pointer test, not a call into the runtime's equality: it lowers to one
				// OJNull whatever the other side's reference type (a boxed Null<Int>, a Dynamic, a String).
				if (!IrSwitchLowering.isNullExpression(gen, a) && !IrSwitchLowering.isNullExpression(gen, b)
					&& gen.isIdentityReference(a.type)
					&& gen.isIdentityReference(b.type)) return builder.call(IrReferenceIdentity.NAME,
					[
						left,
						right
					],
					Bool);
				IrSwitchLowering.isNullExpression(gen, a) || IrSwitchLowering.isNullExpression(gen, b)
					? builder.equal(left, right) : (switch (gen.lowerType(a.type)) {
						case Bytes: true;
						default: false;
					}) ? builder.call("__string_equal", [left, right],
						Bool) : IrTypeTools.isDynamic(gen.lowerType(a.type))
						|| IrTypeTools.isDynamic(gen.lowerType(b.type)) ? builder.call("__dynamic_equal", [
							left,
							right
						], Bool) : builder.equal(left, right);
			case TCall("$reactive.changeEquals", [left, right]):
				var operands = lowerOperands(gen, [left, right], builder, localTypes);
				if (IrTypeTools.isDynamic(operands[0].type)) IrValueAndArrayLowering.lowerDynamicChangeEquality(gen,
					operands[0], operands[1],
					builder,
					localTypes);
				else builder.equal(IrValueAndArrayLowering.observableFieldChanged(gen, left.type, operands[0],
					operands[1], builder, localTypes),
					builder.constBool(false));
			case TCall("$receiver.checked", [value]):
				// The value, checked as a receiver is before a field read (`BodyTyper.typedMember` on a Dynamic value).
				var checked = lowerExpression(gen, value, builder, localTypes);
				if (!builder.isTerminated())
					builder.call(compiler.ir.names.IrReceiverCheck.NAME, [checked], Void);
				checked;
			case TCall("$rawptr.isNull", [pointer]):
				var value = lowerExpression(gen, pointer, builder, localTypes);
				builder.equal(value, builder.constNull(RawPtr));
			case TCall("$rawptr.load", [pointer, size, signed]):
				var width = switch size.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("RawPtr.load width must be constant");
				}, isSigned = switch signed.expression {
					case TBoolLiteral(value): value;
					default: throw new InternalError("RawPtr.load signedness must be constant");
				};
				builder.memoryLoad(lowerExpression(gen, pointer, builder, localTypes), gen.lowerType(expression.type),
					width,
					isSigned);
			case TCall("$span.element", [span, index, size, signed]):
				var width = switch size.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("Span element width must be constant");
				}, isSigned = switch signed.expression {
					case TBoolLiteral(value): value;
					default: throw new InternalError("Span element signedness must be constant");
				}, operands = lowerOperands(gen, [span, index], builder, localTypes);
				builder.spanGet(operands[0], operands[1], gen.lowerType(expression.type), width, isSigned);
			case TCall("$optional-cell-local", [marker]):
				var local = switch marker.expression {
					case TLocal(value): value;
					default: throw new InternalError("Invalid local cell place");
				}, type = gen.lowerType(expression.type);
				builder.load(gen.scratch.cellLocal(local), type);
			case TCall("$optional-cell-captured", [marker]):
				var name = switch marker.expression {
					case TLocal(value): value.text;
					default: throw new InternalError("Invalid captured cell place");
				}, owner = gen.environmentType(localTypes, "Captured cell", name);
				builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, gen.lowerType(expression.type));
			case TCall("$value.place", [value]):
				lowerExpression(gen, value, builder, localTypes);
			case TCall("$rawptr.load.flat", [pointer]), TCall("$rawptr.ref.flat", [pointer]):
				var name = IrValueAndArrayLowering.flatValueObjectName(gen, expression.type);
				if (name == null)
					throw new InternalError('RawPtr flat load lost its concrete value record type: ${expression.type}');
				IrValueAndArrayLowering.lowerFlatValueLoad(gen, name,
					lowerExpression(gen, pointer, builder, localTypes), builder, []);
			case TCall("$rawptr.store", [pointer, value, size]):
				var width = switch size.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("RawPtr.store width must be constant");
				};
				{
					var operands = lowerOperands(gen, [pointer, value], builder, localTypes);
					builder.memoryStore(operands[0], operands[1], width);
					builder.constVoid();
				}
			case TCall("$rawptr.store.flat", [pointer, value]):
				var name = IrValueAndArrayLowering.flatValueObjectName(gen, value.type);
				if (name == null)
					throw new InternalError('RawPtr flat store lost its concrete value record type: ${value.type}');
				var operands = lowerOperands(gen, [pointer, value], builder, localTypes);
				IrValueAndArrayLowering.lowerFlatValueStore(gen, name, operands[0], operands[1], builder, []);
				builder.constVoid();
			case TCall("$rawptr.offset", [pointer, count, stride]):
				var elementSize = switch stride.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("RawPtr.offset stride must be constant");
				}, operands = lowerOperands(gen, [pointer, count], builder, localTypes);
				builder.pointerOffset(operands[0], builder.mul(operands[1], builder.constInt(elementSize)));
			case TCall("$rawptr.frameBytes", [size]):
				builder.call(compiler.ir.passes.scalars.IrHlFrameStorage.FRAME_BYTES,
					[lowerExpression(gen, size, builder, localTypes)], RawPtr);
			case TCall("$rawptr.byteOffset", [pointer, count]):
				var operands = lowerOperands(gen, [pointer, count], builder, localTypes);
				builder.pointerOffset(operands[0], operands[1]);
			// The conversions are the target's own instructions, not runtime calls.
			case TCall(StdlibNames.INT64_TO_INT,
				[value]): builder.int64ToInt(lowerExpression(gen, value, builder, localTypes));
			case TCall(StdlibNames.INT64_TO_FLOAT, [value]):
				builder.int64ToFloat(lowerExpression(gen, value, builder, localTypes));
			case TCall("__iterator_new",
				[source]): builder.iteratorNew(lowerExpression(gen, iteratorArraySource(gen, source), builder,
				localTypes));
			case TCall("__iterator_has_next",
				[iterator]): builder.iteratorHasNext(lowerExpression(gen, iterator, builder, localTypes));
			case TCall("__iterator_next", [iterator]): builder.iteratorNext(lowerExpression(gen, iterator, builder,
				localTypes), gen.lowerType(expression.type));
			case TCall("__std_string" | StdlibNames.VALUE_TEXT_OF,
				[argument]) if (gen.profile.nativeStringFastPaths && stringifiedPrimitive(gen, argument) != null):
				var primitive = stringifiedPrimitive(gen, argument);
				if (primitive == null)
					throw new InternalError("The text conversion fast path lost its primitive operand");
				builder.call((switch (primitive.type) {
					case TInt: true;
					default: false;
				}) ? "__string_from_int" : "__string_from_f64", [lowerExpression(gen, primitive, builder, localTypes)],
					Bytes);
			case TCall("$map.floatKeyEquals", [left, right]):
				var operands = lowerOperands(gen, [left, right], builder, localTypes);
				IrValueAndArrayLowering.lowerFloatMapKeyEquality(gen, operands[0], operands[1], builder, localTypes);
			case TCall("__array_clear_slot", [array, index]):
				var operands = lowerOperands(gen, [array, index], builder, localTypes),
					element = IrValueAndArrayLowering.arrayElementType(gen, operands[0]);
				if (element == null)
					throw new InternalError("An array slot clear lost its array operand");
				// A struct has no zero value to store: its value array (`arrayValueElement`) clears the element instead.
				if (IrValueAndArrayLowering.arrayValueElement(gen, element))
					builder.call("__value_array_clear", operands, Void);
				else
					IrValueAndArrayLowering.elementSet(gen, builder, operands[0], operands[1],
						IrInstructions.zero(builder, element));
				builder.constVoid();
			case TCall("__reference_equal", [left, right]):
				var operands = lowerOperands(gen, [left, right], builder, localTypes);
				builder.call(IrReferenceIdentity.NAME, operands, Bool);
			case TTypeTest(value, target, kind): gen.typeTest(builder, lowerExpression(gen, value, builder, localTypes),
				target,
				kind);
			case TCall(name, args) if (compiler.semantic.GeneratedNames.isSpecialization(name)
				&& args.length > 0
				&& IrValueAndArrayLowering.optionalFieldPlace(gen, args[0]) != null):
				var place = IrValueAndArrayLowering.optionalFieldPlace(gen, args[0]);
				if (place == null)
					throw new InternalError("Missing optional generic receiver");
				var owner = IrValueAndArrayLowering.prepareOptionalFieldPlace(gen, place, builder, localTypes),
					arguments = lowerOperands(gen, args.slice(1), builder, localTypes),
					declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, place.field),
					receiver = builder.load(owner.local, owner.type);
				if (!gen.sameIrType(owner.type, Obj(declaring)))
					receiver = builder.upcast(receiver, Obj(declaring));
				builder.call(IrOptionalFieldStorage.placeMethodName(declaring, place.field, place.path, name),
					[receiver].concat(arguments),
					gen.lowerType(expression.type));
			case TCall(name, args):
				var directBase = args.length > 0 && IrValueAndArrayLowering.isCurrentObject(gen, args[0])
					&& gen.directBaseMethod(name, localTypes);
				builder.call(name, lowerOperands(gen, args, builder, localTypes, directBase),
					gen.lowerType(expression.type));
			case TCNativeCall(name, args): builder.cNativeCall(name, lowerOperands(gen, args, builder, localTypes),
				gen.lowerType(expression.type));
			case TCollectionCall(receiver, written, args):
				// A map's `keyArray()` and `valueArray()` are the copies its `keys()` and `values()` give outside a loop.
				var operation = switch written {
					case "keyArray": "keys";
					case "valueArray": "values";
					default: written;
				};
				var customMap = switch receiver.type {
					case TMap(key, value): IrMapLowering.isSpecializedMap(gen, key, value);
					default: false;
				}, nativeName = switch receiver.type {
					case TArray(element): RuntimeType.arrayNative(element, operation);
					case TMap(key, value) if (!customMap): RuntimeType.mapNative(key, value, operation);
					case TMap(_, _): "";
					default: throw new InternalError("Collection operation requires an Array or Map receiver");
				};
				var operands:Array<TypedExpression> = [receiver];
				for (argument in args)
					operands.push(argument);
				var lowered = lowerOperands(gen, operands, builder, localTypes);
				switch receiver.type {
					case TArray(element) if ((operation == "value_index_of" || operation == "index_of")
						&& IrValueAndArrayLowering.usesArraySearchEquality(gen, element)):
						IrValueAndArrayLowering.lowerValueArrayIndexOf(gen, builder, localTypes, element, lowered);
					case TArray(element) if (operation == "remove"
						&& IrValueAndArrayLowering.usesArraySearchEquality(gen, element)):
						IrValueAndArrayLowering.lowerValueArrayRemove(gen, builder, localTypes, element, lowered);
					case TArray(element): IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, operation,
						lowered,
						gen.lowerType(expression.type));
					case TMap(key, value) if (operation == "set"): IrMapLowering.lowerMapSet(gen, builder, localTypes,
						lowered[0],
						lowered[1], lowered[2], key, value);
					case TMap(key, value) if (operation == "keys"):
						IrMapLowering.lowerMapKeys(gen, builder, localTypes, lowered[0], key, value);
					case TMap(key, value)
						if (operation == "values"
						&& !customMap
						&& StringTools.endsWith(RuntimeType.requireMapName(key, value), "_ref")
						&& gen.requiresDynamicBox(gen.lowerType(value))):
						// Reference maps box headerless native values. Retype their Dynamic snapshot before
						// indexed iteration reads those values as native references.
						var element = gen.lowerType(value),
							raw = builder.call(nativeName, lowered, Array(Dyn));
						var checked = builder.call("__array_check_cast", [raw, builder.typeValue(element)], Array(Dyn));
						builder.safeCast(builder.toDyn(checked), Array(element));
					case TMap(key, value) if (customMap):
						var arguments = lowered.slice(1);
						if ((operation == "exists" || operation == "remove") && arguments.length > 0)
							arguments[0] = IrMapLowering.lowerMapKey(gen, builder, arguments[0], key);
						IrMapLowering.lowerSpecializedMapCall(gen, builder, lowered[0], operation, arguments, key,
							value,
							gen.lowerType(expression.type));
					case TMap(key, _) if (operation == "exists" || operation == "remove"):
						lowered[1] = IrMapLowering.lowerMapKey(gen, builder, lowered[1], key);
						builder.call(nativeName, lowered, gen.lowerType(expression.type));
					default:
						var resultType = gen.lowerType(expression.type);
						builder.call(nativeName, lowered, resultType);
				}
			case TConditional(condition, whenTrue, whenFalse):
				var yesBlock = builder.createBlock(),
					noBlock = builder.createBlock(),
					afterBlock = builder.createBlock(),
					conditionalLocal = builder.internalLocal('conditional'),
					resultType = gen.lowerType(expression.type);
				localTypes.set(conditionalLocal, resultType);
				lowerBranch(gen, condition, yesBlock, noBlock, builder, localTypes);
				builder.select(yesBlock);
				var yesValue = lowerExpression(gen, whenTrue, builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, yesValue);
					builder.jump(afterBlock);
				}
				builder.select(noBlock);
				var noValue = lowerExpression(gen, whenFalse, builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, noValue);
					builder.jump(afterBlock);
				}
				builder.select(afterBlock);
				builder.load(conditionalLocal, resultType);
			case TBlockExpression(statements, result):
				var placeholder = gen.unreachableValue(gen.lowerType(expression.type), builder);
				IrStatementLowering.lowerStatements(gen, statements, builder, localTypes, expression.span.end);
				if (builder.isTerminated()) placeholder;
				else lowerExpression(gen, result, builder, localTypes);
			case TThrowExpression(value):
				builder.throwValue(builder.toDyn(lowerExpression(gen, value, builder, localTypes)));
				// The expression around the throw (a call it is an argument of, an array it is an element of) is lowered on, in a
				// block nothing reaches, with a value of the throw's type standing for the one it never gives.
				builder.select(builder.createBlock());
				gen.unreachableValue(gen.lowerType(expression.type), builder);
			case TBreakExpression:
				lowerJumpExpression(gen, TBreak(expression.span), expression, builder, localTypes);
			case TContinueExpression:
				lowerJumpExpression(gen, TContinue(expression.span), expression, builder, localTypes);
			// A cast into a narrow integer type converts to an Int and wraps it at the type's width (ADR 0024).
			case TCast(value) if (TypeRelations.narrowIntegerRange(expression.type) != null
				&& !TypeRelations.equals(switch value.type {
					case TNullable(element): element;
					default: value.type;
				}, expression.type)): gen.wrapNarrow(lowerExpression(gen, new TypedExpression(TCast(value), TInt,
					expression.span), builder, localTypes),
					expression.type, builder);
			// A cast into a C long narrower than its I64 converts to an Int64 and wraps it at the ABI's width.
			case TCast(value) if ((switch expression.type {
				case TNativeScalar(name): gen.cLongBits(name) == 32;
				default: false;
			}) && !TypeRelations.equals(value.type, expression.type))
				: gen.wrapNarrow(lowerExpression(gen, new TypedExpression(TCast(value), TInt64, expression.span),
				builder,
				localTypes),
				expression.type, builder);
			// A non-null value cast into a `Null` C long goes through the C long, so it wraps there.
			case TCast(value) if ((switch expression.type {
				case TNullable(TNativeScalar(name)): gen.cLongBits(name) == 32;
				default: false;
			}) && !value.type.match(TNullable(_))): var element = switch expression.type {
				case TNullable(inner): inner;
				default: expression.type;
			};
			gen.abiBoundaryCast(builder,
				lowerExpression(gen, new TypedExpression(TCast(value), element, expression.span), builder, localTypes),
				gen.lowerType(expression.type));
			// A sized value cast to Dynamic boxes from its width, as an implicit conversion does.
			case TCast(value) if (gen.lowerType(expression.type).match(Dyn) && gen.boxesByWidth(value.type)):
				gen.boxTyped(value.type, lowerExpression(gen, value, builder, localTypes), builder, localTypes);
			// An empty `[]` literal coerced to `haxe.ds.ReadOnlyArray<T>` lowers to a lazy-initialized singleton per element type
			// (`IrArrayFactory`), avoiding heap allocation on every evaluation while preserving exact runtime element types.
			case TCast(value), TAbiCast(value) if (IrValueAndArrayLowering.emptyReadOnlyArrayElement(gen, value,
				expression.type) != null):
				var element = IrValueAndArrayLowering.emptyReadOnlyArrayElement(gen, value, expression.type);
				if (element == null)
					throw new InternalError("Empty ReadOnlyArray element was unexpectedly null");
				IrValueAndArrayLowering.lowerEmptyReadOnlyArray(gen, builder, element);
			case TCast(value), TAbiCast(value):
				var source = lowerExpression(gen, value, builder, localTypes),
					target = gen.lowerType(expression.type);
				// A nullable value class is currently represented as a nullable payload pointer. A cast to the
				// non-null value must raise a language exception before reading it: linear memory address zero
				// can be readable and a Wasm GC null dereference is an uncatchable engine trap.
				var unwrapValue = switch value.type {
					case TNullable(element): var name = IrValueAndArrayLowering.valueRepresentationName(gen, element);
						name != null && gen.sameIrType(target, Obj(name));
					default: false;
				};
				if (unwrapValue) {
					var sourceLocal = new TypedLocal('$' + 'nullable-unwrapped:${source.id}'),
						sourceType = source.type,
						missing = builder.createBlock(),
						present = builder.createBlock();
					localTypes.set(sourceLocal, sourceType);
					builder.store(sourceLocal, source);
					builder.branch(builder.equal(source, builder.constNull(source.type)), missing, present);
					builder.select(missing);
					builder.throwValue(builder.toDyn(builder.constString("Null access")));
					builder.select(present);
					source = builder.load(sourceLocal, sourceType);
				}
				if (gen.sameIrType(source.type,
					target)) source;
				else if (IrTypeTools.nullableElement(source.type) != null
					|| IrTypeTools.nullableElement(target) != null) gen.abiBoundaryCast(builder, source, target);
				else if ((switch (source.type) {
					case Dyn: true;
					default: false;
				})) gen.checkedCast(builder, source, target);
				else if ((switch (target) {
					case Dyn: true;
					default: false;
				})) builder.toDyn(source);
				else if (gen.isUpcast(source.type,
					target)) builder.upcast(source,
					target);
				else if (gen.referenceCastType(source.type) && gen.referenceCastType(target)) gen.checkedCast(builder,
					builder.toDyn(source),
					target);
				else if ((switch (source.type) {
					case I64: true;
					default: false;
				}) && (switch (target) {
					case I32: true;
					default: false;
				})) builder.int64ToInt(source);
				else if ((switch (source.type) {
					case I32: true;
					default: false;
				}) && (switch (target) {
					case I64: true;
					default: false;
				})) {
					var extended = builder.intToInt64(source);
					if (gen.isUnsigned32(value.type))
						builder.bitAnd(extended,
							builder.unsignedShiftRight(builder.constInt(-1, I64), builder.constInt(32)));
					else
						extended;
				} else if ((switch (source.type) {
					case F64: true;
					default: false;
				}) && (switch (target) {
					case I32: true;
					default: false;
				})) builder.floatToInt(source);
				else if (source.type.match(F32) && target.match(I32))
					builder.floatToInt(builder.floatToFloat(source, F64));
				else if ((switch (source.type) {
					case I32: true;
					default: false;
				}) && (switch (target) {
					case F64: true;
					default: false;
				})) gen.isUnsigned32(value.type) ? builder.unsignedToFloat(source) : builder.intToFloat(source);
				else if (source.type.match(I32) && target.match(F32))
					builder.floatToFloat(gen.isUnsigned32(value.type)
						? builder.unsignedToFloat(source) : builder.intToFloat(source),
						F32);
				else if (source.type.match(I64) && (target.match(F64) || target.match(F32))) {
					var wide = TypeRelations.isUnsignedInteger(value.type)
						? builder.unsignedToFloat(source) : builder.int64ToFloat(source);
					target.match(F32) ? builder.floatToFloat(wide, F32) : wide;
				}
					else if (((switch (source.type) {
						case F64: true;
						default: false;
					}) && (switch (target) {
					case F32: true;
					default: false;
				})) || ((switch (source.type) {
					case F32: true;
					default: false;
				}) && (switch (target) {
					case F64: true;
					default: false;
				}))) builder.floatToFloat(source,
					target);
				else {
					var span = expression.span, position = span.file.lineColumnAt(span.start);
					throw new InternalError('Unsupported cast from ${source.type} to $target at ${span.file.path}:${position.line}:${position.column}',
						span);
				}
			case TSwitchExpression(subject, cases, defaultExpression):
				var subjectLocal = builder.internalLocal('switch-expression-subject'),
					resultLocal = builder.internalLocal('switch-expression-result'),
					subjectType = gen.lowerType(subject.type),
					resultType = gen.lowerType(expression.type);
				localTypes.set(resultLocal, resultType);
				var tuple = IrSwitchLowering.storeSwitchSubject(gen, subjectLocal, subject, builder, localTypes);
				// The arms of every case in order, one per pattern, and the case each belongs to.
				var arms = [for (switchCase in cases) for (arm in switchCase.arms) arm],
					caseOf = [for (index in 0...cases.length) for (_ in cases[index].arms) index];
				// A case's result is lowered once: with several patterns, in a block of its own the other patterns' arms jump to.
				var results:Array<Null<IrBlockId>> = [for (_ in cases) null];
				function lowerCaseResult(caseIndex:Int, afterBlock:IrBlockId):Void {
					var shared = results[caseIndex], switchCase = cases[caseIndex];
					if (shared != null) {
						builder.jump(shared);
						return;
					}
					if (switchCase.arms.length > 1) {
						var block = builder.createOpenBlock();
						builder.jump(block);
						builder.select(block);
						results[caseIndex] = block;
					}
					var caseResult = gen.abiBoundaryCast(builder,
						lowerExpression(gen, switchCase.result, builder, localTypes),
						resultType);
					if (!builder.isTerminated()) {
						builder.store(resultLocal, caseResult);
						builder.jump(afterBlock);
					}
				}
				var tablePlan = IrSwitchLowering.switchTablePlan(gen, subject.type, arms, defaultExpression != null);
				if (tablePlan != null) {
					// Arms that name constructors or integer constants: one jump table (`lowerTableSwitch`). Without a default an enum
					// switch's arms are exhaustive, and an integer one has a catch-all, so no value reaches the fallback.
					var afterBlock = builder.createBlock(), fallbackBlock = builder.createBlock();
					IrSwitchLowering.lowerTableSwitch(gen, tablePlan, arms, subjectLocal, subjectType,
						fallbackBlock, false,
						builder, localTypes, armIndex -> lowerCaseResult(caseOf[armIndex], afterBlock));
					var fallback = defaultExpression;
					builder.select(fallbackBlock);
					if (fallback == null && tablePlan.catchAll < 0
						&& IrSwitchLowering.isNullableEnumType(gen, subject.type))
						IrSwitchLowering.throwUnmatchedNull(gen, builder);
					else if (fallback == null)
						builder.markUnreachable();
					else {
						var fallbackResult = gen.abiBoundaryCast(builder,
							lowerExpression(gen, fallback, builder, localTypes),
							resultType);
						if (!builder.isTerminated()) {
							builder.store(resultLocal, fallbackResult);
							builder.jump(afterBlock);
						}
					}
					builder.select(afterBlock);
					builder.load(resultLocal, resultType);
				} else {
					var entryBlock = builder.currentBlock(),
						nullAsFalse = IrSwitchLowering.readsNullAsFalse(gen, subject.type, arms,
							defaultExpression != null),
						throwsAtFallback = defaultExpression == null
							&& (tuple || IrSwitchLowering.nullReachesFallback(gen, subject.type, nullAsFalse));
					var bodyBlocks:Array<IrBlockId> = [];
					var matchBlocks:Array<IrBlockId> = [];
					var checkBlocks:Array<IrBlockId> = [entryBlock];
					for (armIndex in 0...arms.length) {
						var matchBlock = builder.createBlock();
						matchBlocks.push(matchBlock);
						bodyBlocks.push(arms[armIndex].guard == null ? matchBlock : builder.createBlock());
						if (armIndex + 1 < arms.length)
							checkBlocks.push(builder.createBlock());
					}
					// Keep all case and fallback blocks before their shared join. HashLink
					// treats a backward branch as a loop edge and requires its target to
					// dominate the branch.
					var fallbackBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					if (arms.length == 0)
						builder.jumpFrom(entryBlock, fallbackBlock);
					for (armIndex in 0...arms.length) {
						var arm = arms[armIndex],
							isExhaustiveFinalCase = defaultExpression == null && armIndex == arms.length - 1
								&& arm.guard == null,
							bodyBlock = bodyBlocks[armIndex],
							nextBlock = armIndex + 1 < arms.length
								? checkBlocks[armIndex + 1]
								: (defaultExpression == null && !throwsAtFallback ? afterBlock : fallbackBlock);
						var matchBlock = matchBlocks[armIndex];
						if (arm.arrayPattern != null)
							IrSwitchLowering.lowerSwitchArrayPattern(gen, arm.arrayPattern, subjectLocal, subjectType,
								tuple, armIndex,
								checkBlocks[armIndex], matchBlocks[armIndex],
								nextBlock, builder, localTypes);
						else if (tuple) {
							// `case _`, the one other tuple case.
							builder.select(checkBlocks[armIndex]);
							builder.jump(matchBlock);
						} else {
							builder.select(checkBlocks[armIndex]);
							var subjectValue = builder.load(subjectLocal, subjectType);
							if (IrSwitchLowering.isNullableEnumType(gen, subject.type) && arm.constructorIndex >= 0
								&& !isExhaustiveFinalCase) {
								var nonNullBlock = builder.createBlock();
								builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)), nextBlock,
									nonNullBlock);
								builder.select(nonNullBlock);
								subjectValue = builder.load(subjectLocal, subjectType);
							}
							var valueType = IrSwitchLowering.nullableSwitchValueType(gen, subject.type),
								boolPattern = IrSwitchLowering.boolLiteral(arm.value);
							if (valueType != null && !IrSwitchLowering.isNullExpression(gen, arm.value)
								&& !arm.isCatchAll
								&& !isExhaustiveFinalCase) {
								var nonNullBlock = builder.createBlock();
								// A null that reads as false matches `case false`; otherwise it matches no constant.
								builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)),
									nullAsFalse && boolPattern == false ? matchBlock : nextBlock,
									nonNullBlock);
								builder.select(nonNullBlock);
								subjectValue = gen.abiBoundaryCast(builder, builder.load(subjectLocal, subjectType),
									gen.lowerType(valueType));
							}
							// A catch-all binds and tests its guard in its match block, as every arm does.
							if (arm.isCatchAll)
								builder.jump(matchBlock);
							else if (isExhaustiveFinalCase) {
								// The last arm of an exhaustive switch takes what reaches it, but an enum subject is still read, so
								// a null one fails with a null access as Haxe's does.
								if (arm.constructorIndex >= 0 && IrSwitchLowering.isEnumType(gen, subject.type)) {
									builder.enumIndex(subjectValue);
								}
								builder.jump(matchBlock);
							} else if (boolPattern != null)
								// `case true` and `case false` branch on the value itself.
								builder.branch(subjectValue, boolPattern ? matchBlock : nextBlock,
									boolPattern ? nextBlock : matchBlock);
							else {
								var comparisonValue = arm.constructorIndex >= 0
									&& IrSwitchLowering.isEnumType(gen, subject.type)
									? builder.enumIndex(subjectValue) : subjectValue;
								var caseValue = arm.constructorIndex >= 0
									? builder.constInt(arm.constructorIndex) : lowerExpression(gen, arm.value,
									builder, localTypes);
								var matches = if (IrSwitchLowering.isNullExpression(gen, arm.value))
									builder.equal(comparisonValue,
									builder.constNull(subjectType));
								else if ((switch (comparisonValue.type) {
									case Bytes: true;
									default: false;
								})) builder.call("__string_equal", [comparisonValue, caseValue], Bool);
								else builder.equal(comparisonValue, caseValue);
								var predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock();
								builder.branch(matches, predicateBlock, nextBlock);
								if (arm.predicates.length > 0)
									IrSwitchLowering.lowerEnumPredicates(gen, subjectLocal, subjectType,
										arm.constructorIndex,
										arm.predicates, predicateBlock, matchBlock,
										nextBlock, builder, localTypes);
							}
						}
						builder.select(matchBlock);
						var subjectBinding = arm.subjectBinding;
						if (subjectBinding != null) {
							localTypes.set(subjectBinding, subjectType);
							gen.initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder,
								localTypes);
						}
						if (arm.arrayPattern != null)
							IrSwitchLowering.lowerSwitchArrayPatternBindings(gen, arm.arrayPattern, subjectLocal,
								subjectType, tuple,
								arm.span, builder, localTypes);
						else {
							for (binding in arm.bindings) {
								localTypes.set(binding.local, gen.lowerType(binding.type));
								gen.initializeLocal(binding.local,
									IrSwitchLowering.lowerEnumBinding(gen, builder,
									builder.load(subjectLocal, subjectType),
									arm.constructorIndex, binding), builder, localTypes);
							}
						}
						var guard = arm.guard;
						if (guard != null) {
							builder.branch(lowerExpression(gen, guard, builder, localTypes), bodyBlock, nextBlock);
							builder.select(bodyBlock);
						}
						lowerCaseResult(caseOf[armIndex], afterBlock);
					}
					var fallback = defaultExpression;
					if (throwsAtFallback) {
						builder.select(fallbackBlock);
						IrSwitchLowering.throwUnmatchedNull(gen, builder);
					} else if (fallback != null) {
						builder.select(fallbackBlock);
						var fallbackResult = gen.abiBoundaryCast(builder,
							lowerExpression(gen, fallback, builder, localTypes),
							resultType);
						if (!builder.isTerminated()) {
							builder.store(resultLocal, fallbackResult);
							builder.jump(afterBlock);
						}
					}
					builder.select(afterBlock);
					builder.load(resultLocal, resultType);
				}
			case TClosureCall(callee, args):
				var operands:Array<TypedExpression> = [callee];
				for (argument in args)
					operands.push(argument);
				var loweredOperands = lowerOperands(gen, operands, builder, localTypes),
					loweredArguments:Array<IrValue> = [];
				for (index in 1...loweredOperands.length)
					loweredArguments.push(loweredOperands[index]);
				builder.callClosure(loweredOperands[0], loweredArguments, gen.lowerType(expression.type));
			case TToInterface(value, name):
				builder.toVirtual(lowerExpression(gen, value, builder, localTypes), Virtual(name));
			case TNew(typeName, args, hasConstructor):
				var resultType = gen.lowerType(expression.type),
					physicalName = switch resultType {
						case Obj(name): name;
						default: typeName;
					};
				if (gen.facts.valueClasses.exists(physicalName)) {
					var constructed = hasConstructor ? builder.call('$physicalName.new',
						lowerOperands(gen, args, builder, localTypes),
						Obj(physicalName)) : builder.valueInit(physicalName);
					switch resultType {
						case Dyn: builder.toDyn(constructed);
						default: constructed;
					}
				} else {
					var object = builder.newObject(physicalName),
						objectType:IrType = Obj(physicalName),
						objectLocal = builder.internalLocal('new-object');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					if (gen.facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					if (hasConstructor) {
						var loweredArguments = lowerOperands(gen, args, builder, localTypes),
							constructorArgs:Array<IrValue> = [builder.load(objectLocal, objectType)];
						for (argument in loweredArguments)
							constructorArgs.push(argument);
						builder.call('$physicalName.new', constructorArgs, Void);
					}
					var constructed = builder.load(objectLocal, objectType);
					(switch (resultType) {
						case Dyn: true;
						default: false;
					}) ? builder.toDyn(constructed) : constructed;
				}
			case TObjectLiteral(typeName, fields, isDynamic):
				if (isDynamic && gen.profile.dynamicObjectLiterals) {
					var object = builder.call("__reflect_dynamic_object", [], IrType.Dyn),
						objectLocal = builder.internalLocal('dynamic-object-literal');
					localTypes.set(objectLocal, IrType.Dyn);
					builder.store(objectLocal, object);
					for (field in fields) {
						var fieldValue = lowerExpression(gen, field.value, builder, localTypes);
						builder.call("__reflect_set_field", [
							builder.load(objectLocal, IrType.Dyn),
							builder.constString(field.name),
							gen.boxTyped(field.value.type, fieldValue, builder, localTypes)
						], Void);
					}
					builder.load(objectLocal, IrType.Dyn);
				} else if (isDynamic) {
					// Targets without native dynamic objects (Wasm) use the stdlib's runtime.DynamicObject.
					var objectType:IrType = Obj(StdlibNames.DYNAMIC_OBJECT),
						object = builder.call(StdlibNames.DYNAMIC_OBJECT_CREATE, [], objectType),
						objectLocal = builder.internalLocal('dynamic-object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (field in fields) {
						var fieldValue = lowerExpression(gen, field.value, builder, localTypes);
						builder.call(StdlibNames.DYNAMIC_OBJECT_INITIALIZE, [
							builder.load(objectLocal, objectType),
							builder.constString(field.name),
							gen.boxTyped(field.value.type, fieldValue, builder, localTypes)
						], Void);
					}
					builder.toDyn(builder.load(objectLocal, objectType));
				} else {
					var physicalName = switch expression.type {
						case TAnonymous(name, _): name;
						default: typeName;
					}, object = gen.facts.valueClasses.exists(physicalName) ? builder.valueInit(physicalName)
						: builder.newObject(physicalName), objectType:IrType = Obj(physicalName),
						objectLocal = builder.internalLocal('object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (field in fields) {
						var fieldValue = lowerExpression(gen, field.value, builder, localTypes);
						builder.fieldSet(builder.load(objectLocal, objectType), field.name, fieldValue);
					}
					if (gen.facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					builder.load(objectLocal, objectType);
				}
			case TTuple(_):
				throw new InternalError('A tuple is only a switch subject, at ${expression.span.file.path}:${expression.span.start}');
			case TArrayLiteral(values):
				var element = switch expression.type {
					case TArray(element): element;
					default: throw new InternalError("Array literal requires an array type");
				};
				if (values.length == 0)
					IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, element, builder.constInt(0));
				else {
					var arrayType:IrType = Array(gen.lowerArrayElement(element)),
						array = IrValueAndArrayLowering.lowerArrayAllocation(gen, builder,
							element, builder.constInt(values.length)),
						arrayLocal = builder.internalLocal('array-literal');
					localTypes.set(arrayLocal, arrayType);
					builder.store(arrayLocal, array);
					for (index in 0...values.length) {
						var elementValue = lowerExpression(gen, values[index], builder, localTypes);
						builder.arraySet(builder.load(arrayLocal, arrayType), builder.constInt(index), elementValue);
					}
					builder.load(arrayLocal, arrayType);
				}
			case TMapLiteral(entries):
				var types = switch expression.type {
					case TMap(key, value): {key: key, value: value};
					default: throw new InternalError("Map literal requires a map type");
				}, resultType = gen.lowerType(expression.type),
					map = IrMapLowering.lowerMapAllocation(gen, builder, types.key, types.value,
					resultType), mapLocal = builder.internalLocal('map-literal');
				localTypes.set(mapLocal, resultType);
				builder.store(mapLocal, map);
				for (entry in entries) {
					var entryValues = lowerOperands(gen, [entry.key, entry.value], builder, localTypes),
						callArguments:Array<IrValue> = [builder.load(mapLocal, resultType)];
					for (entryValue in entryValues)
						callArguments.push(entryValue);
					IrMapLowering.lowerMapSet(gen, builder, localTypes, callArguments[0], callArguments[1],
						callArguments[2], types.key,
						types.value);
				}
				builder.load(mapLocal, resultType);
			case TArrayComprehension(keyLocal, valueLocal, sourceIterable, condition, value, _):
				var iterable = arrayIteratorSource(gen, sourceIterable);
				var walk = IrMapLowering.mapWalk(gen, iterable),
					walkNames = IrMapLowering.mapWalkNames(gen, builder),
					// The item of a comprehension over anything but a map, which always binds it.
					itemLocal = keyLocal ?? new TypedLocal('$' + 'comprehension-item:${expression.span.start}');
				var inputLocal = builder.internalLocal('comprehension-input'),
					resultLocal = builder.internalLocal('comprehension-result'),
					indexLocal = builder.internalLocal('comprehension-index'),
					iterator = switch iterable.type {
						case TIterator(_): true;
						default: false;
					},
						keyType = walk != null ? walk.key : switch iterable.type {
					case TArray(element): element;
					case TIterator(element): element;
					case TRange: TInt;
					default: throw new InternalError("Array comprehension requires an array or iterator iterable");
				},
					inputType:IrType = iterator ? gen.lowerType(iterable.type) : Array(gen.lowerArrayElement(keyType)),
					resultElement = switch expression.type {
					case TArray(element): element;
					default: throw new InternalError("Array comprehension requires an array result");
				},
					resultType:IrType = Array(gen.lowerArrayElement(resultElement));
				localTypes.set(inputLocal, inputType);
				localTypes.set(resultLocal, resultType);
				localTypes.set(indexLocal, I32);
				if (walk == null)
					localTypes.set(itemLocal, gen.lowerType(keyType));
				// `a...b` counts from the start value instead of materializing an Array<Int>.
				var rangeBounds:Null<{start:TypedExpression, end:TypedExpression}> = null;
				if (walk == null)
					switch iterable.expression {
						case TRange(start, end): rangeBounds = {start: start, end: end};
						default:
					}
				var rangeStartLocal = builder.internalLocal('comprehension-range-start'),
					rangeLengthLocal = builder.internalLocal('comprehension-range-length');
				if (rangeBounds != null) {
					var endLocal = builder.internalLocal('comprehension-range-end');
					for (name in [rangeStartLocal, rangeLengthLocal, endLocal])
						localTypes.set(name, I32);
					builder.store(rangeStartLocal, lowerExpression(gen, rangeBounds.start, builder, localTypes));
					builder.store(endLocal, lowerExpression(gen, rangeBounds.end, builder, localTypes));
					var positiveLength = builder.createBlock(),
						emptyLength = builder.createBlock(),
						lengthKnown = builder.createBlock();
					var difference = builder.sub(builder.load(endLocal, I32), builder.load(rangeStartLocal, I32));
					builder.branch(builder.less(difference, builder.constInt(0)), emptyLength, positiveLength);
					builder.select(emptyLength);
					builder.store(rangeLengthLocal, builder.constInt(0));
					builder.jump(lengthKnown);
					builder.select(positiveLength);
					builder.store(rangeLengthLocal,
						builder.sub(builder.load(endLocal, I32), builder.load(rangeStartLocal, I32)));
					builder.jump(lengthKnown);
					builder.select(lengthKnown);
				} else if (walk != null)
					IrMapLowering.startMapWalk(gen, walk, walkNames, builder, localTypes);
				else
					builder.store(inputLocal, lowerExpression(gen, iterable, builder, localTypes));
				var flattened = switch value.expression {
					case TArrayComprehension(_, _, _, _, _, true): true;
					case _: false;
				};
				// A body that can `break` or `continue` gives fewer values than the input has: they are appended.
				var jumps = ControlFlow.containsLoopJump(value)
					|| (condition != null && ControlFlow.containsLoopJump(condition));
				var capacity = !iterator
					&& condition == null
					&& !flattened
					&& !jumps ? (rangeBounds != null ? builder.load(rangeLengthLocal,
					I32) : walk != null ? IrMapLowering.lowerMapWalkCall(gen, builder, walk, "size",
					[builder.load(walkNames.map, gen.lowerType(walk.map.type))],
					I32) : builder.arraySize(builder.load(inputLocal, inputType))) : builder.constInt(0);
				builder.store(resultLocal,
					IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, resultElement, capacity));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				var loop = jumps
					? comprehensionLoop(gen, new TypedLocal('$' + 'comprehension-break:${expression.span.start}'),
					afterBlock,
					builder, localTypes) : null;
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				var index = builder.load(indexLocal, I32);
				if (rangeBounds != null)
					builder.branch(builder.less(index, builder.load(rangeLengthLocal, I32)), bodyBlock, afterBlock);
				else if (walk != null)
					IrMapLowering.stepMapWalk(gen, walk, walkNames, bodyBlock, afterBlock, builder);
				else if (iterator)
					builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
				else
					builder.branch(builder.less(index, builder.arraySize(builder.load(inputLocal, inputType))),
						bodyBlock, afterBlock);
				builder.select(bodyBlock);
				if (rangeBounds != null)
					builder.store(itemLocal,
						builder.add(builder.load(rangeStartLocal, I32), builder.load(indexLocal, I32)));
				else if (walk != null)
					IrMapLowering.bindMapWalkEntry(gen, walk, walkNames, keyLocal, valueLocal, builder, localTypes);
				else if (iterator) {
					var next = builder.iteratorNext(builder.load(inputLocal, inputType), gen.lowerType(keyType));
					builder.store(itemLocal, next);
				} else
					builder.store(itemLocal,
						IrValueAndArrayLowering.elementGet(gen, builder, builder.load(inputLocal, inputType),
						builder.load(indexLocal, I32), gen.lowerType(keyType)));
				if (loop != null)
					builder.loopContexts.push(loop);
				var conditionValue = condition;
				if (conditionValue == null) {
					if (flattened)
						appendFlattenedComprehension(gen, value, resultLocal, resultType, resultElement, builder,
							localTypes);
					else if (jumps) {
						var loweredValue = lowerExpression(gen, value, builder, localTypes);
						IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push", [
							builder.load(resultLocal, resultType),
							loweredValue
						], I32);
					} else {
						var loweredValue = lowerExpression(gen, value, builder, localTypes);
						builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32),
							loweredValue);
					}
				} else {
					var includeBlock = builder.createBlock(),
						excludeBlock = builder.createBlock(),
						nextBlock = builder.createBlock();
					builder.branch(lowerExpression(gen, conditionValue, builder, localTypes), includeBlock,
						excludeBlock);
					builder.select(excludeBlock);
					builder.jump(nextBlock);
					builder.select(includeBlock);
					if (flattened)
						appendFlattenedComprehension(gen, value, resultLocal, resultType, resultElement, builder,
							localTypes);
					else {
						var loweredValue = lowerExpression(gen, value, builder, localTypes);
						IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push", [
							builder.load(resultLocal, resultType),
							loweredValue
						], I32);
					}
					builder.jump(nextBlock);
					builder.select(nextBlock);
				}
				if (loop != null)
					endComprehensionLoop(gen, loop, expression.span, builder);
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				builder.load(resultLocal, resultType);
			case TMapComprehension(keyLocal, valueLocal, sourceIterable, condition, key, value):
				var iterable = arrayIteratorSource(gen, sourceIterable);
				var walk = IrMapLowering.mapWalk(gen, iterable),
					walkNames = IrMapLowering.mapWalkNames(gen, builder),
					// The item of a comprehension over anything but a map, which always binds it.
					itemLocal = keyLocal ?? new TypedLocal('$' + 'map-comprehension-item:${expression.span.start}');
				var inputLocal = builder.internalLocal('map-comprehension-input'),
					resultLocal = builder.internalLocal('map-comprehension-result'),
					indexLocal = builder.internalLocal('map-comprehension-index'),
					iterator = switch iterable.type {
						case TIterator(_): true;
						default: false;
					},
						itemType = walk != null ? walk.key : switch iterable.type {
					case TArray(element): element;
					case TIterator(element): element;
					case TRange: TInt;
					default: throw new InternalError("Map comprehension requires an array or iterator iterable");
				},
					inputType:IrType = iterator ? gen.lowerType(iterable.type) : Array(gen.lowerArrayElement(itemType)),
					resultTypes:MapTypes = switch expression.type {
					case TMap(mapKey, mapValue): {key: mapKey, value: mapValue};
					default: throw new InternalError("Map comprehension requires a map result");
				},
					resultType = gen.lowerType(expression.type);
				localTypes.set(inputLocal, inputType);
				localTypes.set(resultLocal, resultType);
				localTypes.set(indexLocal, I32);
				if (walk == null)
					localTypes.set(itemLocal, gen.lowerType(itemType));
				if (walk != null)
					IrMapLowering.startMapWalk(gen, walk, walkNames, builder, localTypes);
				else
					builder.store(inputLocal, lowerExpression(gen, iterable, builder, localTypes));
				builder.store(resultLocal,
					IrMapLowering.lowerMapAllocation(gen, builder, resultTypes.key, resultTypes.value, resultType));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				var loop = ControlFlow.containsLoopJump(key) || ControlFlow.containsLoopJump(value)
					|| (condition != null && ControlFlow.containsLoopJump(condition))
					? comprehensionLoop(gen, new TypedLocal('$' + 'map-comprehension-break:${expression.span.start}'),
					afterBlock, builder,
					localTypes) : null;
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				if (walk != null)
					IrMapLowering.stepMapWalk(gen, walk, walkNames, bodyBlock, afterBlock, builder);
				else if (iterator)
					builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
				else
					builder.branch(builder.less(builder.load(indexLocal, I32),
						builder.arraySize(builder.load(inputLocal, inputType))), bodyBlock, afterBlock);
				builder.select(bodyBlock);
				if (walk != null)
					IrMapLowering.bindMapWalkEntry(gen, walk, walkNames, keyLocal, valueLocal, builder, localTypes);
				else if (iterator) {
					var next = builder.iteratorNext(builder.load(inputLocal, inputType), gen.lowerType(itemType));
					builder.store(itemLocal, next);
				} else
					builder.store(itemLocal,
						IrValueAndArrayLowering.elementGet(gen, builder, builder.load(inputLocal, inputType),
						builder.load(indexLocal, I32), gen.lowerType(itemType)));
				if (loop != null)
					builder.loopContexts.push(loop);
				var conditionValue = condition;
				if (conditionValue == null) {
					setComprehensionMapEntry(gen, builder, localTypes, resultTypes, resultLocal, resultType, key,
						value);
				} else {
					var includeBlock = builder.createBlock(),
						excludeBlock = builder.createBlock(),
						nextBlock = builder.createBlock();
					builder.branch(lowerExpression(gen, conditionValue, builder, localTypes), includeBlock,
						excludeBlock);
					builder.select(excludeBlock);
					builder.jump(nextBlock);
					builder.select(includeBlock);
					setComprehensionMapEntry(gen, builder, localTypes, resultTypes, resultLocal, resultType, key,
						value);
					builder.jump(nextBlock);
					builder.select(nextBlock);
				}
				if (loop != null)
					endComprehensionLoop(gen, loop, expression.span, builder);
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				builder.load(resultLocal, resultType);
			case TRange(start, end):
				var startLocal = builder.internalLocal('range-start'),
					endLocal = builder.internalLocal('range-end'),
					differenceLocal = builder.internalLocal('range-difference'),
					lengthLocal = builder.internalLocal('range-length'),
					resultLocal = builder.internalLocal('range-result'),
					indexLocal = builder.internalLocal('range-index'),
					resultType:IrType = Array(I32);
				for (name in [startLocal, endLocal, differenceLocal, lengthLocal, indexLocal])
					localTypes.set(name, I32);
				localTypes.set(resultLocal, resultType);
				builder.store(startLocal, lowerExpression(gen, start, builder, localTypes));
				builder.store(endLocal, lowerExpression(gen, end, builder, localTypes));
				builder.store(differenceLocal, builder.sub(builder.load(endLocal, I32), builder.load(startLocal, I32)));
				var positiveLength = builder.createBlock(),
					emptyLength = builder.createBlock(),
					allocateBlock = builder.createBlock();
				builder.branch(builder.less(builder.load(differenceLocal, I32), builder.constInt(0)), emptyLength,
					positiveLength);
				builder.select(emptyLength);
				builder.store(lengthLocal, builder.constInt(0));
				builder.jump(allocateBlock);
				builder.select(positiveLength);
				builder.store(lengthLocal, builder.load(differenceLocal, I32));
				builder.jump(allocateBlock);
				builder.select(allocateBlock);
				builder.store(resultLocal,
					IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, TInt, builder.load(lengthLocal, I32)));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				builder.branch(builder.less(builder.load(indexLocal, I32), builder.load(lengthLocal, I32)), bodyBlock,
					afterBlock);
				builder.select(bodyBlock);
				builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32),
					builder.add(builder.load(startLocal, I32), builder.load(indexLocal, I32)));
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				builder.load(resultLocal, resultType);
			case TNewArray(element, length):
				IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, element,
					lowerExpression(gen, length, builder, localTypes));
			case TNewMap(key, value):
				IrMapLowering.lowerMapAllocation(gen, builder, key, value, gen.lowerType(expression.type));
			case TField(object, name):
				var observableBit = gen.observableFieldBit(object.type, name);
				if (observableBit != null) IrValueAndArrayLowering.lowerObservableFieldRead(gen, object, name,
					observableBit,
					gen.lowerType(expression.type), builder, localTypes);
				else {
					var receiver = gen.lowerOwnerReceiver(object, builder, localTypes);
					if ((switch (receiver.type) {
						case Dyn: true;
						default: false;
					}) && gen.isErasedGenericOwner(object.type))
						builder.call(gen.erasedOwnerOperation(object.type, "get", name), [receiver],
						gen.lowerType(expression.type));
					else
						builder.fieldGet(receiver, name, gen.lowerType(expression.type));
				}
			case TMethodCall(object, name, args):
				var place = IrValueAndArrayLowering.optionalFieldPlace(gen, object),
					arrayPlace = IrValueAndArrayLowering.arrayValuePlace(gen, object);
				if (place != null) {
					var owner = IrValueAndArrayLowering.prepareOptionalFieldPlace(gen, place, builder, localTypes),
						arguments = lowerOperands(gen, args, builder, localTypes),
						declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, place.field),
						receiver = builder.load(owner.local, owner.type);
					if (!gen.sameIrType(owner.type, Obj(declaring)))
						receiver = builder.upcast(receiver, Obj(declaring));
					builder.call(IrOptionalFieldStorage.placeMethodName(declaring, place.field, place.path, name),
						[receiver].concat(arguments),
						gen.lowerType(expression.type));
				} else if (arrayPlace != null && IrValueAndArrayLowering.simpleArrayValuePath(gen, arrayPlace)) {
					// Preserve the evaluated array and index as the receiver's place, before evaluating method arguments.
					var operands = lowerOperands(gen, [arrayPlace.array, arrayPlace.index], builder, localTypes),
						rootType = gen.lowerType(arrayPlace.root.type),
						rootLocal =
							new TypedLocal('$' + 'array-method-place-root:${gen.scratch.arrayValuePlaceSerial++}'),
						receiverLocal =
							new TypedLocal('$'
							+ 'array-method-place-receiver:${gen.scratch.arrayValuePlaceSerial - 1}');
					var previous = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
					var root = IrValueAndArrayLowering.elementGet(gen, builder, operands[0], operands[1], rootType);
					builder.restoreSource(previous);
					localTypes.set(rootLocal, rootType);
					builder.store(rootLocal, root);
					var replacement = new TypedExpression(TLocal(rootLocal), arrayPlace.root.type,
						arrayPlace.root.span),
						receiver = lowerExpression(gen, IrValueAndArrayLowering.replaceArrayValueRoot(gen, object,
							arrayPlace, replacement), builder,
							localTypes);
					localTypes.set(receiverLocal, receiver.type);
					builder.store(receiverLocal, receiver);
					var arguments = lowerOperands(gen, args, builder, localTypes),
						separator = IrGenerator.lastSeparator(name);
					builder.methodCall(builder.load(receiverLocal, receiver.type),
						name.substring(separator + 1, name.length), arguments,
						gen.lowerType(expression.type));
				} else {
					var receiver = gen.lowerOwnerReceiver(object, builder, localTypes);
					if (builder.isTerminated())
						return receiver;
					var callArgs = lowerOperands(gen, args, builder, localTypes);
					if (builder.isTerminated())
						return receiver;
					var separator = IrGenerator.lastSeparator(name);
					var method = name.substring(separator + 1, name.length);
					if ((switch (receiver.type) {
						case Dyn: true;
						default: false;
					}) && gen.isErasedGenericOwner(object.type))
						builder.call(gen.erasedOwnerOperation(object.type, "call", method), [receiver].concat(callArgs),
						gen.lowerType(expression.type));
					else {
						var typedInterface = gen.typedInterfaceForCall(object.type, method,
							gen.lowerType(expression.type),
							[for (argument in callArgs) argument.type]);
						if (typedInterface == null)
							builder.methodCall(receiver, method, callArgs,
								gen.lowerType(expression.type),
								gen.scratch.loweringScopedDisposal
								|| IrValueAndArrayLowering.temporaryValueCopy(gen, object));
						else
							builder.call(IrTypedDispatch.callName(typedInterface, method,
								[for (argument in callArgs) argument.type],
								gen.lowerType(expression.type)),
								[receiver].concat(callArgs), gen.lowerType(expression.type));
					}
				}
			case TSuperCall(owner, args):
				// Arguments may branch; load `this` in the block that performs the call.
				var loweredArguments = lowerOperands(gen, args, builder, localTypes);
				var receiverType = localTypes.get(TypedLocal.RECEIVER),
					physicalBase = switch receiverType {
						case Obj(name) if (gen.facts.classBases.exists(name)): gen.facts.classBases.get(name);
						default: owner;
					};
				builder.call(physicalBase + ".new",
					[builder.load(TypedLocal.RECEIVER, receiverType)].concat(loweredArguments),
					Void);
			case TIndex(array, index):
				var operands = lowerOperands(gen, [array, index], builder, localTypes);
				IrValueAndArrayLowering.elementGet(gen, builder, operands[0], operands[1],
					gen.lowerType(expression.type));
			case TPostfixLocal(local, delta) if (!gen.scratch.cells.exists(local)):
				var type = gen.lowerType(expression.type),
					oldValue = builder.load(local, type),
					one = gen.incrementOne(expression.type, builder);
				builder.store(local, gen.stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixLocal(local, delta):
				var cell = builder.load(gen.scratch.cellLocal(local), Obj(gen.scratch.cells.get(local) ?? "")),
					oldValue = builder.fieldGet(cell, "value", gen.lowerType(expression.type)),
					one = gen.incrementOne(expression.type, builder);
				builder.fieldSet(cell, "value", gen.stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixCaptured(name, delta):
				var owner = gen.environmentType(localTypes, "Captured increment", name);
				var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(gen.captureCell(name))),
					oldValue = builder.fieldGet(cell, "value", gen.lowerType(expression.type)),
					one = gen.incrementOne(expression.type, builder);
				builder.fieldSet(cell, "value", gen.stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixStaticField(owner, name, delta):
				var oldValue = builder.globalGet(owner + "." + name, gen.lowerType(expression.type)),
					one = gen.incrementOne(expression.type, builder);
				builder.globalSet(owner + "." + name,
					gen.stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixField(object, name, delta):
				var observableBit = gen.observableFieldBit(object.type, name),
					projection = IrValueAndArrayLowering.flatRawPointerProjection(gen, object),
					optionalPlace = IrValueAndArrayLowering.optionalFieldPlace(gen, object),
					arrayPlace = IrValueAndArrayLowering.arrayValuePlace(gen, object);
				if (gen.isErasedGenericOwner(object.type) && observableBit == null) {
					var receiver = gen.lowerOwnerReceiver(object, builder, localTypes),
						type = gen.lowerType(expression.type),
						oldValue = (switch (receiver.type) {
							case Dyn: true;
							default: false;
						}) ? builder.call(gen.erasedOwnerOperation(object.type, "get", name), [receiver],
							type) : builder.fieldGet(receiver, name, type),
							one = gen.incrementOne(expression.type, builder),
							after = gen.stepped(expression.type, oldValue, one, delta, builder);
					if ((switch (receiver.type) {
						case Dyn: true;
						default: false;
					}))
						builder.call(gen.erasedOwnerOperation(object.type, "set", name), [receiver, after], Void);
					else
						builder.fieldSet(receiver, name, after);
					oldValue;
				} else if (observableBit != null) {
					var receiver = lowerExpression(gen, object, builder, localTypes),
						before = builder.fieldGet(receiver, name, gen.lowerType(expression.type)),
						one = gen.incrementOne(expression.type, builder),
						after = gen.stepped(expression.type, before, one, delta, builder);
					IrValueAndArrayLowering.lowerObservableFieldWrite(gen, receiver, name, observableBit,
						expression.type, before, after, builder,
						localTypes);
				} else if (optionalPlace != null) {
					var owner = IrValueAndArrayLowering.prepareOptionalFieldPlace(gen, optionalPlace, builder,
						localTypes),
						field = IrInlineValueLayout.slotName(optionalPlace.field, optionalPlace.path.concat([name]),
							false),
						oldValue = builder.fieldGet(builder.load(owner.local, owner.type), field,
							gen.lowerType(expression.type)),
						one = gen.incrementOne(expression.type, builder);
					builder.fieldSet(builder.load(owner.local, owner.type), field,
						gen.stepped(expression.type, oldValue, one, delta, builder));
					oldValue;
				} else if (projection != null) {
					var field = IrValueAndArrayLowering.flatFieldAtPath(gen, projection.recordName,
						projection.path.concat([name])),
						layout = field.field.nativeLayout;
					if (layout == null
						|| layout.inlineRecord
						|| (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8))
						throw new InternalError('Unsupported Flat increment field "${projection.recordName}.${name}"');
					var pointer = lowerExpression(gen, projection.pointer, builder, localTypes),
						address = IrValueAndArrayLowering.flatFieldPointer(gen, pointer, field.offset, builder),
						oldValue = builder.memoryLoad(address, IrTypeTools.valueType(field.field.type), layout.size,
							layout.signed),
						one = gen.incrementOne(expression.type, builder);
					builder.memoryStore(address, gen.stepped(expression.type, oldValue, one, delta, builder),
						layout.size);
					oldValue;
				} else {
					var receiver = arrayPlace != null
						&& IrValueAndArrayLowering.simpleArrayValuePath(gen, arrayPlace)
						? IrValueAndArrayLowering.lowerArrayValueReceiver(gen, object, arrayPlace, builder,
						localTypes) : lowerExpression(gen, object, builder, localTypes),
						oldValue = builder.fieldGet(receiver, name, gen.lowerType(expression.type)),
						one = gen.incrementOne(expression.type, builder);
					builder.fieldSet(receiver, name,
						gen.stepped(expression.type, oldValue, one, delta, builder));
					oldValue;
				}
			case TPostfixIndex(array, index, delta):
				var operands = lowerOperands(gen, [array, index], builder, localTypes),
					receiver = operands[0],
					offset = operands[1],
					oldValue = IrValueAndArrayLowering.elementGet(gen, builder, receiver, offset,
						gen.lowerType(expression.type)),
					one = gen.incrementOne(expression.type, builder);
				IrValueAndArrayLowering.elementSet(gen, builder, receiver, offset,
					gen.stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TMapGet(map, key):
				var mapType = switch map.type {
					case TMap(keyType, valueType): {key: keyType, value: valueType};
					default: throw new InternalError("Map read requires a map value");
				};
				var operands = lowerOperands(gen, [map, key], builder, localTypes);
				IrMapLowering.lowerMapGet(gen, builder, localTypes, operands[0], operands[1], mapType.key,
					mapType.value, expression.type);
			case TArrayLength(array):
				builder.arraySize(lowerExpression(gen, array, builder, localTypes));
			case TStringLength(value):
				builder.call("__string_length", [lowerExpression(gen, value, builder, localTypes)], I32);
			case TStringIndexOf(value, needle):
				builder.call("__string_index_of", lowerOperands(gen, [value, needle], builder, localTypes), I32);
			case TStringCharCodeAt(value, index):
				builder.call("__string_char_code_at", lowerOperands(gen, [value, index], builder, localTypes), I32);
			case TStringCharAt(value, index):
				builder.call("__string_char_at", lowerOperands(gen, [value, index], builder, localTypes), Bytes);
			case TStringFromCharCode(code):
				builder.call("__string_from_char_code", [lowerExpression(gen, code, builder, localTypes)], Bytes);
			case TStringSubstring(value, start, end):
				var operands = lowerOperands(gen, end == null ? [value, start] : [value, start, end], builder,
					localTypes);
				if (end == null)
					operands.push(builder.call("__string_length", [operands[0]], I32));
				builder.call("__string_substring", operands, Bytes);
			case TArrayPush(array, value):
				var element = switch array.type {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.push requires an array value");
				}, operands = lowerOperands(gen, [array, value], builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "push", operands, I32);
			case TArrayUnshift(array, value):
				var element = switch array.type {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.unshift requires an array value");
				}, operands = lowerOperands(gen, [array, value], builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "unshift", operands, I32);
			case TArrayPop(array):
				var element = switch array.type {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.pop requires an array value");
				}, resultType = gen.lowerType(element), loweredArray = lowerExpression(gen, array, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "pop", [loweredArray], resultType);
			case TArraySort(array, comparator): IrValueAndArrayLowering.lowerArraySort(gen, array, comparator,
				expression.span, builder, localTypes);
		}

	static function setComprehensionMapEntry(gen:IrGenerator, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			types:MapTypes,
			resultLocal:TypedLocal, resultType:IrType,
			key:TypedExpression, value:TypedExpression):Void {
		var operands = lowerOperands(gen, [key, value], builder, localTypes);
		IrMapLowering.lowerMapSet(gen, builder, localTypes, builder.load(resultLocal, resultType), operands[0],
			operands[1], types.key,
			types.value);
	}

	static function appendFlattenedComprehension(gen:IrGenerator, value:TypedExpression, resultLocal:TypedLocal,
			resultType:IrType,
			resultElement:CompilerType, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Void {
		var sourceType = gen.lowerType(value.type),
			sourceLocal = builder.internalLocal('flattened-comprehension'),
			indexLocal = new TypedLocal(sourceLocal.text + ":index");
		localTypes.set(sourceLocal, sourceType);
		localTypes.set(indexLocal, I32);
		builder.store(sourceLocal, lowerExpression(gen, value, builder, localTypes));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(sourceLocal, sourceType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		var element = IrValueAndArrayLowering.elementGet(gen, builder, builder.load(sourceLocal, sourceType),
			builder.load(indexLocal, I32),
			gen.lowerType(resultElement));
		IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push", [
			builder.load(resultLocal, resultType),
			element
		], I32);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
	}

	static function iteratorArraySource(gen:IrGenerator, source:TypedExpression):TypedExpression {
		var array = innermostArray(gen, source);
		if (array == null)
			throw new InternalError('Iterator source must be an Array, got ${source.type}');
		return array;
	}

	/**
	 * The innermost Array under `source`'s conversions, whose element type is the most precise (an enum array, not its
	 * erased view), or null when there is none. A conversion stops the search when nothing under it is an Array: inside an
	 * abstract over an Array, the cast of `this` to its representation is the Array, and `this` itself is the abstract.
	 */
	static function innermostArray(gen:IrGenerator, source:TypedExpression):Null<TypedExpression> {
		var inner = switch source.expression {
			case TToDynamic(value), TCast(value), TAbiCast(value), TNullableWrap(value): innermostArray(gen, value);
			default: null;
		};
		return inner != null ? inner : switch source.type {
			case TArray(_): source;
			default: null;
		};
	}

	/**
	 * Branches on a condition, lowering `&&`, `||` and `!` as control flow instead of building a Bool: each operand
	 * jumps straight to the right target, and a comparison that ends its block becomes the branch itself. Returns
	 * false when an operand diverged before the branch, so nothing after it is reachable.
	 */
	static function lowerBranch(gen:IrGenerator, condition:TypedExpression, whenTrue:IrBlockId, whenFalse:IrBlockId,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Bool {
		switch condition.expression {
			case TNot(value):
				return lowerBranch(gen, value, whenFalse, whenTrue, builder, localTypes);
			case TAnd(left, right):
				var middle = builder.createBlock();
				if (!lowerBranch(gen, left, middle, whenFalse, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(gen, right, whenTrue, whenFalse, builder, localTypes);
			case TOr(left, right):
				var middle = builder.createBlock();
				if (!lowerBranch(gen, left, whenTrue, middle, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(gen, right, whenTrue, whenFalse, builder, localTypes);
			default:
				var value = lowerExpression(gen, condition, builder, localTypes);
				if (builder.isTerminated())
					return false;
				builder.branch(value, whenTrue, whenFalse);
				return true;
		}
	}

	static function lowerLogical(gen:IrGenerator, left:TypedExpression, right:TypedExpression, and:Bool,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var resultLocal = builder.internalLocal('logical');
		localTypes.set(resultLocal, Bool);
		var operands:Array<TypedExpression> = [],
			pending:Array<TypedExpression> = [right, left];
		while (pending.length > 0) {
			var current:TypedExpression = cast pending.pop();
			switch current.expression {
				case TAnd(nestedLeft, nestedRight) if (and):
					pending.push(nestedRight);
					pending.push(nestedLeft);
				case TOr(nestedLeft, nestedRight) if (!and):
					pending.push(nestedRight);
					pending.push(nestedLeft);
				default:
					operands.push(current);
			}
		}
		var shortBlock = builder.createBlock(),
			joinBlock = builder.createBlock(),
			valueActive = true,
			valueExit:IrBlockId = builder.currentBlock();
		for (index in 0...operands.length) {
			var value = lowerExpression(gen, operands[index], builder, localTypes);
			valueActive = !builder.isTerminated();
			valueExit = builder.currentBlock();
			if (!valueActive)
				break;
			if (index == operands.length - 1)
				builder.store(resultLocal, value);
			else {
				var nextBlock = builder.createBlock();
				if (and)
					builder.branch(value, nextBlock, shortBlock);
				else
					builder.branch(value, shortBlock, nextBlock);
				builder.select(nextBlock);
			}
		}
		if (valueActive)
			builder.jumpFrom(valueExit, joinBlock);
		builder.select(shortBlock);
		builder.store(resultLocal, builder.constBool(and ? false : true));
		var shortActive = !builder.isTerminated(),
			shortExit = builder.currentBlock();
		if (shortActive)
			builder.jumpFrom(shortExit, joinBlock);
		builder.select(joinBlock);
		return builder.load(resultLocal, Bool);
	}

	/**
	 * `break` or `continue` as an expression: the jump its statement makes, then, as after a throw, the rest of the expression
	 * around it lowered on in a block nothing reaches, with a value of its type standing for the one it never gives.
	 */
	static function lowerJumpExpression(gen:IrGenerator, jump:TypedStatement, expression:TypedExpression,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		IrStatementLowering.lowerStatements(gen, [jump], builder, localTypes, expression.span.end);
		builder.select(builder.createBlock());
		return gen.unreachableValue(gen.lowerType(expression.type), builder);
	}

	/**
	 * The loop a comprehension whose body can `break` or `continue` is to them: a round's end is a block of its own,
	 * `continueBlock`, which `endComprehensionLoop` closes; the comprehension goes on with its step from there.
	 */
	static function comprehensionLoop(gen:IrGenerator, breakFlag:TypedLocal, afterBlock:IrBlockId,
			builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrLoopContext {
		localTypes.set(breakFlag, Bool);
		builder.store(breakFlag, builder.constBool(false));
		return {
			breakBlock: afterBlock,
			continueBlock: builder.createBlock(),
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
	}

	/**
	 * Ends a round of `loop`'s body (the comprehension at `span`): on to its end block, which leaves after a `break` and
	 * otherwise takes the step.
	 */
	static function endComprehensionLoop(gen:IrGenerator, loop:IrLoopContext, span:compiler.core.Source.SourceSpan,
			builder:IrLocalsBuilder):Void {
		builder.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(loop.continueBlock);
		var step = builder.createBlock();
		lowerLoopHeader(gen, builder, span, loop.continueBlock, step, loop.breakBlock, loop);
		builder.select(step);
	}

	/**
	 * Closes a loop's header once its body has been lowered, so a loop that never breaks tests nothing: its
	 * `break` flag is only read when some `break` stored to it.
	 */
	/**
	 * Fills `header`, where a round of `loop` (the loop at `span`) ends: it is lowered after the body, but belongs to the loop
	 * itself, so a breakpoint on the body's last line does not bind to it.
	 */
	static function lowerLoopHeader(gen:IrGenerator, builder:IrLocalsBuilder, span:compiler.core.Source.SourceSpan,
			header:IrBlockId,
			check:IrBlockId, after:IrBlockId,
			loop:IrLoopContext):Void {
		var previous = builder.enterSource(span);
		builder.select(header);
		if (loop.breakUsed)
			builder.branch(builder.load(loop.breakFlag, Bool), after, check);
		else
			builder.jump(check);
		builder.restoreSource(previous);
	}
}
