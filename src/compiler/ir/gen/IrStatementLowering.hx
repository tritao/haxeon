package compiler.ir.gen;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.ControlFlow;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.ir.gen.IrSsaVariables.IrLocalTypes;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.Ir.IrType;
import compiler.core.StdlibNames;
import compiler.ir.gen.IrGenerator.CleanupRegion;

/** TypedStatement control-flow, assignment, loop, try/catch, and cleanup-region lowering. */
@:allow(compiler.ir.gen)
class IrStatementLowering {
	/** Protect the remaining statements from the registration point through block exit. */
	static function lowerCleanupBody(gen:IrGenerator, body:Null<Array<TypedStatement>>,
			span:compiler.core.Source.SourceSpan,
			scopedDisposal:Bool, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			?typedBody:compiler.types.TypedBody, stmtsStart:Int = 0, stmtsCount:Int = 0):Void {
		var previous = gen.scratch.loweringScopedDisposal;
		gen.scratch.loweringScopedDisposal = scopedDisposal;
		try {
			if (typedBody != null)
				IrBodyLowering.lowerStmts(gen, typedBody, stmtsStart, stmtsCount, builder, localTypes, span.end);
			else if (body != null)
				lowerStatements(gen, body, builder, localTypes, span.end);
		} catch (error:haxe.Exception) {
			gen.scratch.loweringScopedDisposal = previous;
			throw error;
		}
		gen.scratch.loweringScopedDisposal = previous;
	}

	static function lowerCleanupRegion(gen:IrGenerator, body:Array<TypedStatement>, remainder:Array<TypedStatement>,
			span:compiler.core.Source.SourceSpan, scopedDisposal:Bool,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var handler = builder.createBlock(), after = builder.createBlock();
		builder.beginTry(handler, after);
		var region:CleanupRegion = {
			body: body,
			span: span,
			trapDepth: builder.trapDepth(),
			loopDepth: builder.loopContexts.length,
			scopedDisposal: scopedDisposal
		};
		gen.scratch.cleanupRegions.push(region);
		lowerStatements(gen, remainder, builder, localTypes, scopeEnd);
		gen.scratch.cleanupRegions.pop();
		var continues = !builder.isTerminated();
		if (continues) {
			builder.endTry();
			lowerCleanupBody(gen, body, span, scopedDisposal, builder, localTypes);
			continues = !builder.isTerminated();
			if (continues)
				builder.jump(after);
		} else
			builder.discardTry();

		// Preserve the original exception even when cleanup itself throws. The nested handler deliberately discards
		// that later failure and rethrows the original after every outer cleanup has had its turn.
		builder.select(handler);
		var primary = new TypedLocal('$' + 'cleanup-exception:${handler.id}');
		localTypes.set(primary, Dyn);
		builder.store(primary, builder.catchValue());
		var suppressed = builder.createBlock(),
			rethrow = builder.createBlock();
		builder.beginTry(suppressed, rethrow, true);
		lowerCleanupBody(gen, body, span, scopedDisposal, builder, localTypes);
		if (builder.isTerminated())
			builder.discardTry();
		else {
			builder.endTry();
			builder.jump(rethrow);
		}
		builder.select(suppressed);
		builder.catchValue();
		builder.jump(rethrow);
		builder.select(rethrow);
		builder.rethrowValue(builder.load(primary, Dyn));
		builder.select(after);
		if (!continues)
			builder.markUnreachable();
	}

	/** Emit the applicable cleanups on a return or loop exit, closing only traps crossed by that exit. */
	static function emitExitCleanups(gen:IrGenerator, builder:IrLocalsBuilder, localTypes:IrLocalTypes, loopDepth:Int,
			destinationTrapDepth:Int):Void {
		var original = gen.scratch.cleanupRegions,
			depth = builder.trapDepth(),
			index = original.length;
		while (index > 0) {
			index--;
			var region = original[index];
			if (loopDepth > 0 && region.loopDepth < loopDepth)
				break;
			builder.closeTrapsBetween(depth, region.trapDepth - 1);
			depth = region.trapDepth - 1;
			gen.scratch.cleanupRegions = original.slice(0, index);
			lowerCleanupBody(gen, region.body, region.span, region.scopedDisposal, builder, localTypes,
				region.typedBody,
				region.stmtsStart ?? 0, region.stmtsCount ?? 0);
			if (builder.isTerminated())
				break;
		}
		gen.scratch.cleanupRegions = original;
		if (!builder.isTerminated())
			builder.closeTrapsBetween(depth, destinationTrapDepth);
	}

	/**
	 * Whether `catchClause` catches every exception (`Dynamic` or `haxe.Exception`) and only uses its bound local in a final
	 * `throw local` statement, so `Exception.caught` wrapping can be skipped in favor of direct `rethrowValue`.
	 */
	static function isRethrowOnlyCatch(catchClause:compiler.types.TypedAst.TypedCatch):Bool {
		var catchesAll = switch catchClause.type {
			case TDynamic: true;
			case TInstance(_, name, _): name.name == StdlibNames.EXCEPTION;
			default: false;
		};
		if (!catchesAll || catchClause.statements.length == 0)
			return false;
		var target = catchClause.local,
			last = catchClause.statements[catchClause.statements.length - 1];
		var rethrowsTarget = switch last {
			case TThrow(expr, _): isCatchLocalRef(expr, target);
			default: false;
		};
		if (!rethrowsTarget)
			return false;
		var used = false;
		var checkExpr:TypedExpression->Void = null, checkStmts:Array<TypedStatement>->Void = null;
		checkExpr = (expr:TypedExpression) -> {
			if (used)
				return;
			switch expr.expression {
				case TLocal(local) | TPostfixLocal(local, _) if (local == target):
					used = true;
					return;
				case TLambda(_, _, captures):
					for (capture in captures)
						switch capture.source {
							case CaptureLocal(local) | CaptureCellLocal(local, _) if (local == target):
								used = true;
								return;
							default:
						}
				default:
			}
			compiler.types.TypedChildren.ofExpression(expr.expression, checkExpr, checkStmts);
		};
		checkStmts = (list:Array<TypedStatement>) -> {
			for (stmt in list) {
				if (used)
					return;
				switch stmt {
					case TAssign(local, _, _) | TIncrement(local, _, _, _) if (local == target):
						used = true;
						return;
					default:
				}
				compiler.types.TypedChildren.ofStatement(stmt, checkExpr, checkStmts);
			}
		};
		for (index in 0...catchClause.statements.length - 1) {
			if (used)
				return false;
			checkStmts([catchClause.statements[index]]);
		}
		return !used;
	}

	static function isCatchLocalRef(expr:TypedExpression, target:TypedLocal):Bool
		return switch expr.expression {
			case TLocal(local): local == target;
			case TToDynamic(inner) | TCast(inner) | TAbiCast(inner): isCatchLocalRef(inner, target);
			default: false;
		};

	static function lowerStatements(gen:IrGenerator, statements:Array<TypedStatement>, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes,
			scopeEnd:Int):Void {
		var loops = builder.loopContexts;
		for (statementIndex in 0...statements.length) {
			var statement = statements[statementIndex];
			if (builder.isTerminated())
				break;
			builder.at(typedStatementSpan(gen, statement));
			switch statement {
				case TDefer(body, span, scopedDisposal):
					lowerCleanupRegion(gen, body, statements.slice(statementIndex + 1), span, scopedDisposal == true,
						builder, localTypes, scopeEnd);
					return;
				case TDeclare(local, type, span):
					localTypes.set(local, gen.lowerType(type));
					builder.debugLocal(local, span, scopeEnd);
					var cellClass = gen.scratch.cells.get(local);
					if (cellClass != null) {
						localTypes.set(gen.scratch.cellLocal(local), Obj(cellClass));
						builder.store(gen.scratch.cellLocal(local), builder.newObject(cellClass));
					}
				case TVar(local, initializer, span):
					builder.debugLocal(local, span, scopeEnd);
					var arrayPlace = switch initializer.expression {
						case TCall("$value.place", [inner]): IrValueAndArrayLowering.arrayValuePlace(gen, inner);
						default: null;
					};
					var place = switch initializer.expression {
						case TCall("$value.place", [inner]): IrValueAndArrayLowering.optionalFieldPlace(gen, inner);
						default: null;
					};
					if (arrayPlace != null && IrValueAndArrayLowering.simpleArrayValuePath(gen, arrayPlace)) {
						var inner = switch initializer.expression {
							case TCall(_, [value]): value;
							default: throw new InternalError("Invalid array place binding");
						};
						gen.initializeLocal(local, IrValueAndArrayLowering.lowerArrayValueReceiver(gen, inner,
							arrayPlace, builder, localTypes), builder,
							localTypes);
					} else if (place == null)
						gen.initializeLocal(local, IrExpressionLowering.lowerExpression(gen, initializer, builder,
							localTypes), builder, localTypes);
					else {
						var owner = IrValueAndArrayLowering.prepareOptionalFieldPlace(gen, place, builder, localTypes),
							declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, place.field),
							receiver = builder.load(owner.local, owner.type);
						if (!gen.sameIrType(owner.type, Obj(declaring)))
							receiver = builder.upcast(receiver, Obj(declaring));
						var getter = IrValueAndArrayLowering.optionalPlaceGetter(gen, place, declaring,
							gen.lowerType(initializer.type));
						gen.initializeLocal(local, builder.call(getter, [receiver], gen.lowerType(initializer.type)),
							builder,
							localTypes);
						gen.scratch.localOptionalPlaces.set(local, {
							owner: new TypedExpression(TLocal(owner.local), place.owner.type,
								place.owner.span),
							field: place.field,
							path: place.path,
							checkedDepth: place.path.length + 1
						});
						gen.scratch.hasOptionalPlaces = true;
					}
				case TAssign(local, value, _):
					var loweredValue = IrExpressionLowering.lowerExpression(gen, value, builder, localTypes),
						cellClass = gen.scratch.cells.get(local);
					if (!builder.isTerminated())
						if (cellClass == null)
							builder.store(local, loweredValue);
						else
							builder.fieldSet(builder.load(gen.scratch.cellLocal(local), Obj(cellClass)), "value",
								loweredValue);
				case TCapturedAssign(name, value, _):
					var owner = gen.environmentType(localTypes, "Captured assignment", name),
						cellClass = gen.captureCell(name);
					var loweredValue = IrExpressionLowering.lowerExpression(gen, value, builder, localTypes);
					if (!builder.isTerminated()) {
						var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(cellClass));
						builder.fieldSet(cell, "value", loweredValue);
					}
				case TFieldAssign(object, name, value, _):
					var observableBit = gen.observableFieldBit(object.type, name);
					if (gen.isErasedGenericOwner(object.type) && observableBit == null) {
						var operands = IrExpressionLowering.lowerOperands(gen, [object, value], builder, localTypes,
							true);
						if (!builder.isTerminated()) {
							if ((switch (operands[0].type) {
								case Dyn: true;
								default: false;
							}))
								builder.call(gen.erasedOwnerOperation(object.type, "set", name), operands, Void);
							else
								builder.fieldSet(operands[0], name, operands[1]);
						}
					} else if (observableBit != null) {
						var operands = IrExpressionLowering.lowerOperands(gen, [object, value], builder, localTypes);
						if (!builder.isTerminated()) {
							if (gen.scratch.observableConstructorInitialization
								&& IrValueAndArrayLowering.isCurrentObject(gen, object))
								builder.fieldSet(operands[0], name, operands[1]);
							else {
								var before = builder.fieldGet(operands[0], name, gen.lowerType(value.type));
								IrValueAndArrayLowering.lowerObservableFieldWrite(gen, operands[0], name, observableBit,
									value.type, before,
									operands[1], builder, localTypes);
							}
						}
					} else {
						var arrayPlace = IrValueAndArrayLowering.arrayValuePlace(gen, object),
							projection = IrValueAndArrayLowering.flatRawPointerProjection(gen, object),
							optionalPlace = IrValueAndArrayLowering.optionalFieldPlace(gen, object),
							copy = IrValueAndArrayLowering.optionalFieldCopy(gen, value),
							targetOwner = IrValueAndArrayLowering.optionalStoredFieldOwner(gen,
								gen.lowerType(object.type), name);
						if (arrayPlace != null && IrValueAndArrayLowering.simpleArrayValuePath(gen, arrayPlace)) {
							var operands = IrExpressionLowering.lowerOperands(gen, [arrayPlace.array, arrayPlace.index],
								builder, localTypes),
								arrayLocal =
									new TypedLocal('$'
									+ 'array-value-place-array:${gen.scratch.arrayValuePlaceSerial}'),
								indexLocal =
									new TypedLocal('$'
									+ 'array-value-place-index:${gen.scratch.arrayValuePlaceSerial}'),
								rootLocal =
									new TypedLocal('$'
									+ 'array-value-place-value:${gen.scratch.arrayValuePlaceSerial}'),
								rootObjectLocal =
									new TypedLocal('$'
									+ 'array-value-place-object:${gen.scratch.arrayValuePlaceSerial++}'),
								rootType = gen.lowerType(arrayPlace.elementType),
								valueType = switch arrayPlace.elementType {
									case TNullable(inner): inner;
									default: arrayPlace.elementType;
								},
									rootClass = switch valueType {
								case TInstance(NominalKind.Class, className, _): className;
								default: throw new InternalError("Array value place requires a struct element");
							},
								rootObjectType = Obj(rootClass.name),
								rootCompilerType = valueType;
							localTypes.set(arrayLocal, operands[0].type);
							localTypes.set(indexLocal, operands[1].type);
							localTypes.set(rootLocal, rootType);
							localTypes.set(rootObjectLocal, rootObjectType);
							builder.store(arrayLocal, operands[0]);
							builder.store(indexLocal, operands[1]);
							var placeOrigin = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
							var rawRoot = IrValueAndArrayLowering.elementGet(gen, builder,
								builder.load(arrayLocal, operands[0].type),
								builder.load(indexLocal, operands[1].type), rootType);
							builder.restoreSource(placeOrigin);
							builder.store(rootLocal, rawRoot);
							switch rootType {
								case Nullable(_):
									var missing = builder.createBlock(),
										present = builder.createBlock();
									builder.branch(builder.equal(builder.load(rootLocal, rootType),
										builder.constNull(rootType)), missing, present);
									builder.select(missing);
									builder.throwValue(builder.toDyn(builder.constString("Null access")));
									builder.select(present);
									builder.store(rootObjectLocal,
										builder.safeCast(builder.load(rootLocal, rootType), rootObjectType));
								default:
									builder.store(rootObjectLocal, builder.load(rootLocal, rootType));
							}
							var replacement = new TypedExpression(TLocal(rootObjectLocal),
								rootCompilerType,
								arrayPlace.root.span),
								target = IrValueAndArrayLowering.replaceArrayValueRoot(gen, object, arrayPlace,
									replacement),
								receiver = IrExpressionLowering.lowerExpression(gen, target, builder, localTypes),
								receiverLocal = new TypedLocal('$'
									+ 'array-value-place-receiver:${gen.scratch.arrayValuePlaceSerial - 1}');
							localTypes.set(receiverLocal, receiver.type);
							builder.store(receiverLocal, receiver);
							var assigned = IrExpressionLowering.lowerExpression(gen, value, builder, localTypes);
							if (!builder.isTerminated()) {
								builder.fieldSet(builder.load(receiverLocal, receiver.type), name, assigned);
								IrValueAndArrayLowering.elementSet(gen, builder,
									builder.load(arrayLocal, operands[0].type),
									builder.load(indexLocal, operands[1].type),
									gen.sameIrType(rootType,
									rootObjectType) ? builder.load(rootObjectLocal,
									rootObjectType) : builder.toDyn(builder.load(rootObjectLocal, rootObjectType),
									rootType));
							}
						} else if (projection == null
							&& optionalPlace == null
							&& copy != null
							&& targetOwner != null
							&& gen.sameIrType(gen.lowerType(value.type), gen.lowerType(copy.value.type))) {
							var sourceOwner = IrValueAndArrayLowering.optionalStoredFieldOwner(gen,
								gen.lowerType(copy.owner.type), copy.field);
							if (sourceOwner != null
								&& IrValueAndArrayLowering.optionalFieldPlace(gen, copy.owner) == null
								&& IrValueAndArrayLowering.flatRawPointerProjection(gen, copy.owner) == null) {
								var operands = IrExpressionLowering.lowerOperands(gen, [object, copy.owner], builder,
									localTypes);
								if (!builder.isTerminated())
									builder.call(IrOptionalFieldStorage.copyName(targetOwner, name, sourceOwner,
										copy.field), operands, Void);
							} else {
								var operands = IrExpressionLowering.lowerOperands(gen, [object, value], builder,
									localTypes);
								if (!builder.isTerminated())
									builder.fieldSet(operands[0], name, operands[1]);
							}
						} else if (optionalPlace != null) {
							var owner = IrValueAndArrayLowering.prepareOptionalFieldPlace(gen, optionalPlace, builder,
								localTypes),
								assigned = IrExpressionLowering.lowerExpression(gen, value, builder, localTypes);
							if (!builder.isTerminated()) {
								var path = optionalPlace.path.concat([name]),
									target = builder.load(owner.local, owner.type);
								if (IrValueAndArrayLowering.isInlineAtomic(gen, gen.lowerType(value.type)))
									builder.fieldSet(target,
										IrInlineValueLayout.slotName(optionalPlace.field, path, false),
										assigned);
								else {
									var declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type,
										optionalPlace.field);
									if (!gen.sameIrType(owner.type, Obj(declaring)))
										target = builder.upcast(target, Obj(declaring));
									builder.call(IrOptionalFieldStorage.placeSetterName(declaring, optionalPlace.field,
										path), [
											target,
											assigned
										], Void);
								}
							}
						} else if (projection != null) {
							var field = IrValueAndArrayLowering.flatFieldAtPath(gen, projection.recordName,
								projection.path.concat([name])),
								layout = field.field.nativeLayout;
							if (layout == null)
								throw new InternalError('Missing Flat field layout for "${field.field.name}"');
							var operands = IrExpressionLowering.lowerOperands(gen, [projection.pointer, value], builder,
								localTypes);
							if (!builder.isTerminated()) {
								var address = IrValueAndArrayLowering.flatFieldPointer(gen, operands[0], field.offset,
									builder);
								if (layout.inlineRecord) {
									var nested = IrValueAndArrayLowering.flatObjectName(gen, field.field.type);
									if (nested == null)
										throw new InternalError('Flat inline field "${field.field.name}" has no Flat value type');
									IrValueAndArrayLowering.lowerFlatValueStore(gen, nested, address, operands[1],
										builder, []);
								} else {
									if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
										throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "${projection.recordName}"');
									builder.memoryStore(address, operands[1], layout.size);
								}
							}
						} else {
							var operands = IrExpressionLowering.lowerOperands(gen, [object, value], builder,
								localTypes);
							if (!builder.isTerminated())
								builder.fieldSet(operands[0], name, operands[1]);
						}
					}
				case TStaticFieldAssign(name, field, value, _):
					var loweredValue = IrExpressionLowering.lowerExpression(gen, value, builder, localTypes);
					if (!builder.isTerminated())
						builder.globalSet(name + "." + field, loweredValue);
				case TIndexAssign(array, index, value, _):
					var operands = IrExpressionLowering.lowerOperands(gen, [array, index, value], builder, localTypes);
					if (!builder.isTerminated())
						IrValueAndArrayLowering.elementSet(gen, builder, operands[0], operands[1], operands[2]);
				case TMapAssign(map, key, value, _):
					var mapType = switch map.type {
						case TMap(keyType, valueType): {key: keyType, value: valueType};
						default: throw new InternalError("Map assignment requires a map value");
					};
					var operands = IrExpressionLowering.lowerOperands(gen, [map, key, value], builder, localTypes);
					if (!builder.isTerminated())
						IrMapLowering.lowerMapSet(gen, builder, localTypes, operands[0], operands[1], operands[2],
							mapType.key,
							mapType.value);
				case TReturn(expression, _):
					var returnValue = IrExpressionLowering.lowerExpression(gen, expression, builder, localTypes);
					if (!builder.isTerminated()) {
						// Cleanup can branch, so a CFG temporary from the return expression cannot be reused in its join block.
						var savedReturn:Null<TypedLocal> = null;
						if (gen.scratch.cleanupRegions.length > 0) {
							savedReturn = new TypedLocal('$' + 'cleanup-return:${builder.currentBlock().id}');
							localTypes.set(savedReturn, returnValue.type);
							builder.store(savedReturn, returnValue);
						}
						emitExitCleanups(gen, builder, localTypes, 0, 0);
						if (!builder.isTerminated())
							builder.returnValue(savedReturn == null ? returnValue : builder.load(savedReturn,
								returnValue.type));
					}
				case TReturnVoid(_):
					emitExitCleanups(gen, builder, localTypes, 0, 0);
					if (!builder.isTerminated()) {
						if (gen.scratch.valueConstructor == null)
							builder.returnVoid();
						else
							builder.returnValue(builder.load(TypedLocal.RECEIVER, Obj(gen.scratch.valueConstructor)));
					}
				case TThrow(expression, _):
					builder.throwValue(builder.toDyn(IrExpressionLowering.lowerExpression(gen, expression, builder,
						localTypes)));
				case TTry(tryBranch, catches, span):
					var catchBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.beginTry(catchBlock, afterBlock);
					lowerStatements(gen, tryBranch, builder, localTypes, statementsScopeEnd(gen, tryBranch, span.end));
					var tryActive = !builder.isTerminated();
					if (!tryActive)
						builder.discardTry();
					else {
						builder.endTry();
						builder.jump(afterBlock);
					}
					builder.select(catchBlock);
					var exception = builder.catchValue(),
						exceptionLocal = new TypedLocal('$' + 'exception:${catchBlock}'),
						catchActive = false,
						catchesEveryValue = false;
					var exceptionType:IrType = Dyn;
					localTypes.set(exceptionLocal, exceptionType);
					builder.store(exceptionLocal, exception);
					if (catches.length == 1 && isRethrowOnlyCatch(catches[0])) {
						// A single catch-all clause whose only use of the caught local is a final rethrow (`try { ... } catch (e) { cleanup(); throw e; }`,
						// e.g. `Locked.with`) does not need `Exception.caught` wrapping: run its cleanup and rethrow the original value directly.
						var catchClause = catches[0];
						if (catchClause.statements.length > 1)
							lowerStatements(gen, catchClause.statements.slice(0, catchClause.statements.length - 1),
								builder,
								localTypes, catchClause.span.end);
						if (!builder.isTerminated())
							builder.rethrowValue(builder.load(exceptionLocal, Dyn));
						builder.select(afterBlock);
						if (!tryActive)
							builder.markUnreachable();
					} else {
						// What the catches test, made once from the thrown value: Exception.caught(thrown) for catches of
						// exceptions, and the value it unwraps to for catches of other types (TypedCatchSubject).
						var caughtLocal = new TypedLocal('$' + 'exception-caught:${catchBlock}'),
							unwrappedLocal = new TypedLocal('$' + 'exception-unwrapped:${catchBlock}'),
							madeCaught = false,
							madeUnwrapped = false;
						for (catchClause in catches)
							switch catchClause.subject {
								case Caught if (!madeCaught):
									madeCaught = true;
									localTypes.set(caughtLocal, Dyn);
									builder.store(caughtLocal,
										builder.toDyn(builder.call(StdlibNames.EXCEPTION_CAUGHT,
										[builder.load(exceptionLocal, Dyn)],
										gen.lowerType(TInstance(NominalKind.Class,
										DeclarationId.of(StdlibNames.EXCEPTION),
										[])))));
								case Unwrapped if (!madeUnwrapped):
									madeUnwrapped = true;
									localTypes.set(unwrappedLocal, Dyn);
									builder.store(unwrappedLocal,
										builder.call(StdlibNames.EXCEPTION_CAUGHT_VALUE,
										[builder.load(exceptionLocal, Dyn)], Dyn));
								default:
							}
						for (i in 0...catches.length) {
							var catchClause = catches[i],
								catchIrType = gen.lowerType(catchClause.type),
								subjectLocal = switch catchClause.subject {
									case Thrown: exceptionLocal;
									case Caught: caughtLocal;
									case Unwrapped: unwrappedLocal;
								},
									nextDispatch:Null<IrBlockId> = null;
							// `catch (e:Dynamic)` and `catch (e:haxe.Exception)` catch every value.
							var catchesAll = switch catchClause.type {
								case TDynamic: true;
								case TInstance(_, name, _): name.name == StdlibNames.EXCEPTION;
								default: false;
							};
							if (!catchesAll) {
								var handlerBlock = builder.createBlock(),
									mismatchBlock = builder.createBlock();
								nextDispatch = mismatchBlock;
								builder.branch(builder.call("__exception_matches", [
									builder.load(subjectLocal, Dyn),
									builder.typeValue(catchIrType)
								], Bool),
									handlerBlock, mismatchBlock);
								builder.select(handlerBlock);
							} else
								catchesEveryValue = true;
							localTypes.set(catchClause.local, catchIrType);
							builder.debugLocal(catchClause.local, catchClause.span, catchClause.span.end);
							var caught = builder.load(subjectLocal, Dyn);
							gen.initializeLocal(catchClause.local, (switch (catchClause.type) {
								case TDynamic: true;
								default: false;
							}) ? caught : builder.safeCast(caught, catchIrType), builder, localTypes);
							lowerStatements(gen, catchClause.statements, builder, localTypes, catchClause.span.end);
							if (!builder.isTerminated()) {
								catchActive = true;
								builder.jump(afterBlock);
							}
							if (nextDispatch == null)
								break;
							builder.select(nextDispatch);
						}
						if (!catchesEveryValue && !builder.isTerminated())
							builder.rethrowValue(builder.load(exceptionLocal, Dyn));
						builder.select(afterBlock);
						if (!tryActive && !catchActive)
							builder.markUnreachable();
					}
				case TBreak(_):
					if (loops.length == 0)
						throw new InternalError("break outside loop");
					var loop = loops[loops.length - 1];
					emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					loop.breakUsed = true;
					builder.store(loop.breakFlag, builder.constBool(true));
					builder.jump(loop.continueBlock);
				case TContinue(_):
					if (loops.length == 0)
						throw new InternalError("continue outside loop");
					var loop = loops[loops.length - 1];
					emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					builder.jump(loop.continueBlock);
				case TIncrement(local, valueType, delta, _) if (gen.scratch.cells.exists(local)):
					var cell = builder.load(gen.scratch.cellLocal(local), Obj(gen.scratch.cells.get(local) ?? "")),
						value = builder.fieldGet(cell, "value", gen.lowerType(valueType)),
						one = (switch (valueType) {
							case TInt: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
				case TIncrement(local, _, delta, _):
					var type = gen.localType(localTypes, local, "Missing increment local");
					var one = (switch (type) {
						case I32: true;
						default: false;
					}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.store(local, delta > 0 ? builder.add(builder.load(local, type),
						one) : builder.sub(builder.load(local, type), one));
				case TCapturedIncrement(name, valueType, delta, _):
					var owner = gen.environmentType(localTypes, "Captured increment", name);
					var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						Obj(gen.captureCell(name))),
						value = builder.fieldGet(cell, "value", gen.lowerType(valueType)),
						one = (switch (valueType) {
							case TInt: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
				case TIf(condition, thenBranch, elseBranch, span) if (isBoolLiteral(gen, condition)):
					// A bare block `{ ... }` is an `if (true)` without an `else`: only the branch that runs is lowered, so the
					// code after a block that returns stays unreachable.
					var taken = switch condition.expression {
						case TBoolLiteral(true): thenBranch;
						default: elseBranch;
					};
					lowerStatements(gen, taken, builder, localTypes, statementsScopeEnd(gen, taken, span.end));
				case TIf(condition, thenBranch, elseBranch, span):
					var thenBlock = builder.createBlock(),
						elseBlock = builder.createBlock();
					IrExpressionLowering.lowerBranch(gen, condition, thenBlock, elseBlock, builder, localTypes);
					builder.select(thenBlock);
					lowerStatements(gen, thenBranch, builder, localTypes,
						statementsScopeEnd(gen, thenBranch, span.end));
					var thenActive = !builder.isTerminated(),
						thenExit = builder.currentBlock();
					builder.select(elseBlock);
					lowerStatements(gen, elseBranch, builder, localTypes,
						statementsScopeEnd(gen, elseBranch, span.end));
					var elseActive = !builder.isTerminated(),
						elseExit = builder.currentBlock(),
						joinBlock = builder.createBlock();
					if (thenActive)
						builder.jumpFrom(thenExit, joinBlock);
					if (elseActive)
						builder.jumpFrom(elseExit, joinBlock);
					if (thenActive || elseActive)
						builder.select(joinBlock);
				case TWhile(condition, body, span):
					var infinite = ControlFlow.isInfiniteLoop(condition, body);
					var breakFlag = builder.internalLocal('while-break');
					localTypes.set(breakFlag, Bool);
					builder.store(breakFlag, builder.constBool(false));
					var conditionBlock = builder.createBlock(),
						checkBlock = builder.createOpenBlock(),
						bodyBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(conditionBlock);
					builder.select(checkBlock);
					IrExpressionLowering.lowerBranch(gen, condition, bodyBlock, afterBlock, builder, localTypes);
					builder.select(bodyBlock);
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStatements(gen, body, builder, localTypes, statementsScopeEnd(gen, body, span.end));
					loops.pop();
					if (!builder.isTerminated())
						builder.jump(conditionBlock);
					IrExpressionLowering.lowerLoopHeader(gen, builder, span, conditionBlock, checkBlock, afterBlock,
						loop);
					builder.select(afterBlock);
					if (infinite)
						builder.markUnreachable();
				case TDoWhile(body, condition, span):
					// One copy of the body, entered first: body, then the condition block, which loops back or leaves. `break` and
					// `continue` jump to the condition block, as in the other loops, where the break flag is read first.
					var breakFlag = builder.internalLocal('do-while-break');
					localTypes.set(breakFlag, Bool);
					builder.store(breakFlag, builder.constBool(false));
					var bodyBlock = builder.createOpenBlock(),
						conditionBlock = builder.createBlock(),
						conditionCheck = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(bodyBlock);
					builder.select(bodyBlock);
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStatements(gen, body, builder, localTypes, statementsScopeEnd(gen, body, span.end));
					loops.pop();
					if (!builder.isTerminated())
						builder.jump(conditionBlock);
					IrExpressionLowering.lowerLoopHeader(gen, builder, span, conditionBlock, conditionCheck, afterBlock,
						loop);
					builder.select(conditionCheck);
					IrExpressionLowering.lowerBranch(gen, condition, bodyBlock, afterBlock, builder, localTypes);
					builder.select(afterBlock);
				case TForIn(keyLocal, valueLocal, map, body, span) if (IrMapLowering.mapWalk(gen, map) != null):
					IrMapLowering.lowerMapWalkLoop(gen, keyLocal, valueLocal, IrMapLowering.mapWalk(gen, map), body,
						span, builder,
						localTypes);
				case TForIn(itemLocal, _, sourceIterable, body, span):
					var item = itemLocal ?? throw new InternalError("A loop over items binds each item");
					var iterable = IrExpressionLowering.arrayIteratorSource(gen, sourceIterable);
					var arrayLocal = builder.internalLocal('for-array'),
						indexLocal = builder.internalLocal('for-index'),
						breakFlag = builder.internalLocal('for-break'),
						iterator = switch iterable.type {
							case TIterator(_): true;
							default: false;
						};
					var arrayType:IrType = gen.lowerType(iterable.type);
					var elementType = switch iterable.type {
						case TArray(element): gen.lowerType(element);
						case TIterator(element): gen.lowerType(element);
						case TRange: I32;
						default: throw new InternalError('For-in iterable is not an array');
					};
					// `a...b` counts directly instead of materializing an Array<Int>.
					var rangeEnd:Null<TypedExpression> = null,
						rangeEndLocal = builder.internalLocal('for-end');
					var rangeStart:Null<TypedExpression> = null;
					switch iterable.expression {
						case TRange(start, end):
							rangeStart = start;
							rangeEnd = end;
						default:
					}
					var counted = rangeEnd != null;
					if (!counted)
						localTypes.set(arrayLocal, arrayType);
					localTypes.set(indexLocal, I32);
					localTypes.set(breakFlag, Bool);
					localTypes.set(item, elementType);
					builder.debugLocal(item, span, statementsScopeEnd(gen, body, span.end));
					if (counted) {
						localTypes.set(rangeEndLocal, I32);
						builder.store(indexLocal,
							builder.sub(IrExpressionLowering.lowerExpression(gen, rangeStart, builder, localTypes),
							builder.constInt(1)));
						builder.store(rangeEndLocal,
							IrExpressionLowering.lowerExpression(gen, rangeEnd, builder, localTypes));
					} else
						builder.store(arrayLocal,
							IrExpressionLowering.lowerExpression(gen, iterable, builder, localTypes));
					if (!iterator && !counted)
						builder.store(indexLocal, builder.constInt(-1));
					builder.store(breakFlag, builder.constBool(false));
					var conditionBlock = builder.createBlock(),
						checkBlock = builder.createOpenBlock(),
						bodyBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(conditionBlock);
					builder.select(checkBlock);
					if (counted) {
						var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
						builder.store(indexLocal, indexValue);
						builder.branch(builder.less(indexValue, builder.load(rangeEndLocal, I32)), bodyBlock,
							afterBlock);
					} else if (iterator)
						builder.branch(builder.iteratorHasNext(builder.load(arrayLocal, arrayType)), bodyBlock,
							afterBlock);
					else {
						var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
						builder.store(indexLocal, indexValue);
						var arrayValue = builder.load(arrayLocal, arrayType);
						builder.branch(builder.less(indexValue, builder.arraySize(arrayValue)), bodyBlock, afterBlock);
					}
					builder.select(bodyBlock);
					if (counted)
						gen.initializeLocal(item, builder.load(indexLocal, I32), builder, localTypes);
					else if (iterator) {
						var next = builder.iteratorNext(builder.load(arrayLocal, arrayType), elementType);
						gen.initializeLocal(item, next, builder, localTypes);
					} else {
						var bodyArray = builder.load(arrayLocal, arrayType),
							bodyIndex = builder.load(indexLocal, I32);
						gen.initializeLocal(item, IrValueAndArrayLowering.elementGet(gen, builder, bodyArray, bodyIndex,
							elementType), builder,
							localTypes);
					}
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStatements(gen, body, builder, localTypes, statementsScopeEnd(gen, body, span.end));
					loops.pop();
					if (!builder.isTerminated()) {
						builder.jump(conditionBlock);
					}
					IrExpressionLowering.lowerLoopHeader(gen, builder, span, conditionBlock, checkBlock, afterBlock,
						loop);
					builder.select(afterBlock);
				case TSwitch(expression, cases, defaultBranch, hasDefault, span):
					var switchLocal = builder.internalLocal('switch'),
						switchType = gen.lowerType(expression.type),
						tuple = IrSwitchLowering.storeSwitchSubject(gen, switchLocal, expression, builder, localTypes),
						exits:Array<IrBlockId> = [];
					// The arms of every case in order, one per pattern, and the case each belongs to.
					var arms = [for (switchCase in cases) for (arm in switchCase.arms) arm],
						caseOf = [for (index in 0...cases.length) for (_ in cases[index].arms) index];
					// A case's body is lowered once: with several patterns, in a block of its own the other patterns' arms jump to.
					var bodies:Array<Null<IrBlockId>> = [for (_ in cases) null];
					function lowerCaseBody(caseIndex:Int):Void {
						var shared = bodies[caseIndex], switchCase = cases[caseIndex];
						if (shared != null) {
							builder.jump(shared);
							return;
						}
						if (switchCase.arms.length > 1) {
							var block = builder.createOpenBlock();
							builder.jump(block);
							builder.select(block);
							bodies[caseIndex] = block;
						}
						lowerStatements(gen, switchCase.statements, builder, localTypes, switchCase.arms[0].span.end);
						if (!builder.isTerminated())
							exits.push(builder.currentBlock());
					}
					var tablePlan = IrSwitchLowering.switchTablePlan(gen, expression.type, arms, true);
					if (tablePlan != null) {
						// Arms that name constructors or integer constants: one jump table (`lowerTableSwitch`).
						var defaultBlock = builder.createBlock();
						IrSwitchLowering.lowerTableSwitch(gen, tablePlan, arms, switchLocal, switchType,
							defaultBlock, true,
							builder, localTypes, armIndex -> lowerCaseBody(caseOf[armIndex]));
						builder.select(defaultBlock);
						if (!hasDefault && tablePlan.catchAll < 0
							&& IrSwitchLowering.isNullableEnumType(gen, expression.type))
							IrSwitchLowering.throwUnmatchedNull(gen, builder);
						else if (!hasDefault
							&& (IrSwitchLowering.isEnumType(gen, expression.type) || tablePlan.catchAll >= 0))
							builder.markUnreachable();
						else
							lowerStatements(gen, defaultBranch, builder, localTypes,
								statementsScopeEnd(gen, defaultBranch, span.end));
						if (!builder.isTerminated())
							exits.push(builder.currentBlock());
						if (exits.length > 0) {
							var joinBlock = builder.createBlock();
							for (exit in exits)
								builder.jumpFrom(exit, joinBlock);
							builder.select(joinBlock);
						}
					} else {
						var checkBlock = builder.currentBlock(), // An unguarded `case _:` or `case other:` matches every value, so nothing falls out of the arms.
							matchesEverything = false,
							nullAsFalse = IrSwitchLowering.readsNullAsFalse(gen, expression.type, arms, hasDefault);
						for (armIndex in 0...arms.length) {
							var caseIndex = caseOf[armIndex], arm = arms[armIndex];
							if (arm.guard == null && arm.isCatchAll)
								matchesEverything = true;
							var matchBlock = builder.createBlock(),
								bodyBlock = arm.guard == null ? matchBlock : builder.createBlock(),
								nextBlock = builder.createBlock();
							if (arm.arrayPattern != null)
								IrSwitchLowering.lowerSwitchArrayPattern(gen, arm.arrayPattern, switchLocal, switchType,
									tuple,
									armIndex,
									checkBlock, matchBlock, nextBlock, builder,
									localTypes);
							else if (tuple) {
								// `case _`, the one other tuple case.
								builder.select(checkBlock);
								builder.jump(matchBlock);
							} else {
								builder.select(checkBlock);
								var subjectValue = builder.load(switchLocal, switchType);
								if (IrSwitchLowering.isNullableEnumType(gen, expression.type)
									&& arm.constructorIndex >= 0) {
									var nonNullBlock = builder.createBlock();
									builder.branch(builder.equal(subjectValue, builder.constNull(switchType)),
										nextBlock,
										nonNullBlock);
									builder.select(nonNullBlock);
									subjectValue = builder.load(switchLocal, switchType);
								}
								var valueType = IrSwitchLowering.nullableSwitchValueType(gen, expression.type),
									predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock(),
									boolPattern = IrSwitchLowering.boolLiteral(arm.value);
								if (valueType != null && !IrSwitchLowering.isNullExpression(gen, arm.value)
									&& !arm.isCatchAll) {
									var nonNullBlock = builder.createBlock();
									// A null that reads as false matches `case false`; otherwise it matches no constant.
									builder.branch(builder.equal(subjectValue, builder.constNull(switchType)),
										nullAsFalse && boolPattern == false ? predicateBlock : nextBlock,
										nonNullBlock);
									builder.select(nonNullBlock);
									subjectValue = gen.abiBoundaryCast(builder, builder.load(switchLocal, switchType),
										gen.lowerType(valueType));
								}
								if (arm.isCatchAll)
									builder.jump(predicateBlock);
								else if (boolPattern != null)
									// `case true` and `case false` branch on the value itself.
									builder.branch(subjectValue, boolPattern ? predicateBlock : nextBlock,
										boolPattern ? nextBlock : predicateBlock);
								else {
									var switchValue = arm.constructorIndex >= 0
										&& IrSwitchLowering.isEnumType(gen, expression.type)
										? builder.enumIndex(subjectValue) : subjectValue;
									var caseValue = arm.constructorIndex >= 0
										? builder.constInt(arm.constructorIndex)
										: IrExpressionLowering.lowerExpression(gen, arm.value,
										builder, localTypes);
									var matches = if (IrSwitchLowering.isNullExpression(gen, arm.value))
										builder.equal(switchValue,
										builder.constNull(switchType));
									else if ((switch (switchValue.type) {
										case Bytes: true;
										default: false;
									})) builder.call("__string_equal", [switchValue, caseValue], Bool);
									else builder.equal(switchValue, caseValue);
									builder.branch(matches, predicateBlock, nextBlock);
								}
								if (arm.predicates.length > 0)
									IrSwitchLowering.lowerEnumPredicates(gen, switchLocal, switchType,
										arm.constructorIndex,
										arm.predicates, predicateBlock, matchBlock,
										nextBlock, builder, localTypes);
							}
							builder.select(matchBlock);
							var subjectBinding = arm.subjectBinding;
							if (subjectBinding != null) {
								localTypes.set(subjectBinding, switchType);
								gen.initializeLocal(subjectBinding, builder.load(switchLocal, switchType), builder,
									localTypes);
								builder.debugLocal(subjectBinding, arm.span, arm.span.end);
							}
							if (arm.arrayPattern != null)
								IrSwitchLowering.lowerSwitchArrayPatternBindings(gen, arm.arrayPattern, switchLocal,
									switchType, tuple,
									arm.span, builder, localTypes);
							else {
								if (arm.constructorIndex >= 0)
									for (binding in arm.bindings) {
										localTypes.set(binding.local, gen.lowerType(binding.type));
										builder.debugLocal(binding.local, arm.span, arm.span.end);
									}
								for (binding in arm.bindings)
									gen.initializeLocal(binding.local,
										IrSwitchLowering.lowerEnumBinding(gen, builder,
										builder.load(switchLocal, switchType),
										arm.constructorIndex, binding), builder, localTypes);
							}
							var guard = arm.guard;
							if (guard != null) {
								builder.branch(IrExpressionLowering.lowerExpression(gen, guard, builder, localTypes),
									bodyBlock, nextBlock);
								builder.select(bodyBlock);
							}
							lowerCaseBody(caseIndex);
							checkBlock = nextBlock;
						}
						builder.select(checkBlock);
						if (!hasDefault
							&& (tuple || IrSwitchLowering.nullReachesFallback(gen, expression.type, nullAsFalse)
							&& !matchesEverything))
							IrSwitchLowering.throwUnmatchedNull(gen, builder);
						else if (!hasDefault && (IrSwitchLowering.isEnumType(gen, expression.type)
							|| IrSwitchLowering.isBoolType(expression.type)
							|| matchesEverything))
							builder.markUnreachable();
						else
							lowerStatements(gen, defaultBranch, builder, localTypes,
								statementsScopeEnd(gen, defaultBranch, span.end));
						if (!builder.isTerminated())
							exits.push(builder.currentBlock());
						if (exits.length > 0) {
							var joinBlock = builder.createBlock();
							for (exit in exits)
								builder.jumpFrom(exit, joinBlock);
							builder.select(joinBlock);
						}
					}
				case TExpression(expression, _):
					IrExpressionLowering.lowerExpression(gen, expression, builder, localTypes);
					if ((switch (expression.type) {
						case TNever: true;
						default: false;
					}))
						builder.markUnreachable();
			}
		}
	}

	static function isBoolLiteral(gen:IrGenerator, expression:TypedExpression):Bool
		return switch expression.expression {
			case TBoolLiteral(_): true;
			default: false;
		};

	static function typedStatementSpan(gen:IrGenerator, statement:TypedStatement):compiler.core.Source.SourceSpan
		return switch statement {
			case TDeclare(_, _, span), TVar(_, _, span), TAssign(_, _, span), TCapturedAssign(_, _, span),
				TFieldAssign(_, _, _, span), TStaticFieldAssign(_, _, _, span), TIndexAssign(_, _, _, span),
				TMapAssign(_, _, _, span), TReturn(_, span),
				TReturnVoid(span), TThrow(_, span), TDefer(_, span, _), TTry(_, _, span), TIf(_, _, _, span),
				TWhile(_, _, span), TDoWhile(_, _, span),
				TForIn(_, _, _, _, span), TBreak(span), TContinue(span), TSwitch(_, _, _, _, span),
				TIncrement(_, _, _, span), TCapturedIncrement(_, _, _, span), TExpression(_, span):
				span;
		};

	static function statementsScopeEnd(gen:IrGenerator, statements:Array<TypedStatement>, fallback:Int):Int
		return statements.length == 0 ? fallback : typedStatementSpan(gen, statements[statements.length - 1]).end;
}
