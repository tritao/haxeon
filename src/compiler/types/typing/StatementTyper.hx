package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.semantic.LambdaName;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstLocalGenerics;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.AstExprRef;
import compiler.syntax.AsyncPlan;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.NominalInheritance;
import compiler.types.analysis.BindingWalker;

import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.runtime.PlatformAbi;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstReference;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.AstScan;
import compiler.types.analysis.ControlFlow;
import compiler.types.analysis.AsyncFacts;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.FlowPlace.FlowRegion;
import compiler.types.analysis.LocalInlineFunctions;
import compiler.types.TypeRelations;
import compiler.types.IterationProtocol;
import compiler.types.analysis.Scope;
import compiler.types.analysis.Scope.LocalFunction;
import compiler.types.TypedAst.TypedCatchSubject;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArmId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCoverageCaseId;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedBodyCatch;
import compiler.types.TypedBody.TypedBodySwitchCase;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.StdlibNames;
import compiler.types.typing.calls.BuiltinMethodCalls;
import compiler.types.typing.switches.SwitchCaseTyper;
import compiler.types.typing.keypaths.KeyPathTyping;
import compiler.types.typing.switches.SwitchNullCoverage;
import compiler.types.typing.switches.TupleSwitch;
import compiler.types.typing.calls.DefaultArguments;
import runtime.ValueText;

typedef StaticFieldInfo = {owner:String, type:CompilerType};

/** Types declarations, exits, and structured control flow within a body context. */
class StatementTyper {
	final session:TypingSession;
	final bodyTyper:BodyTyping;

	final closureTyper:ClosureTyper;

	/** `BodyTyping.exhaustiveSwitch`, for the walks that ask it, made once for all of them. */
	final exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool;

	public function new(session:TypingSession, bodyTyper:BodyTyping, closureTyper:ClosureTyper) {
		this.session = session;
		this.bodyTyper = bodyTyper;
		this.closureTyper = closureTyper;
		exhaustive = (type, cases) -> bodyTyper.exhaustiveSwitch(type, cases);
	}

	inline function b():TypedBodyBuilder
		return bodyTyper.activeBuilder;

	function alwaysExitsPool(start:Int, count:Int):Bool
		return ControlFlow.alwaysExitsBuilderPool(b(), start, count,
			exhaustive);

	/**
	 * A local initialized with a reference to a declared function and never reassigned is that function: calls
	 * through it may omit the optional arguments and take the defaults, as calls to the function itself do. The
	 * function type alone cannot say which arguments are optional.
	 */
	function aliasedFunction(declaration:Int, target:String, scope:Scope):Null<LocalFunction> {
		var dispatched = DefaultArguments.dispatchTarget(target);
		var referenced = dispatched == null ? target : dispatched;
		var signature = session.signatureOf(referenced);
		if (signature == null || (signature.typeParameters != null && signature.typeParameters.length > 0))
			return null;
		var hasOptional = false;
		for (argument in signature.arguments)
			if (argument.optional || argument.defaultValue != null)
				hasOptional = true;
		if (!hasOptional)
			return null;
		// A local can only be written in its scope, which the body's assigned declarations already cover.
		if (session.currentContext.assignsDeclaration(declaration))
			return null;
		return {
			arguments: signature.arguments,
			body: [],
			outerLocals: scope.visibleLocalNames(),
			declaredIn: scope
		};
	}

	/** Whether the local inline function with identity `declaration` is called through a closure (`BodyResolution`). */
	function callsThroughClosure(declaration:Int):Bool {
		var resolution = session.currentContext.resolution;
		return resolution != null && resolution.callsThroughClosure(declaration);
	}

	/**
	 * A local inline function (`LocalInlineFunctions`): a local with no value whose calls the typer replaces by its body
	 * (`FunctionValueCalls.typeInlineCall`); as in Haxe, it cannot be assigned (`typeAssignment`). Its body is also
	 * type-checked once at its declaration (and discarded) so errors in uncalled inline functions are still reported.
	 */
	function declareInlineFunction(name:String, declared:Null<AstType>,
			arguments:Array<AstArgument>, body:AstBody, start:Int, count:Int,
			statements:Array<AstStatement>, lambdaSpan:SourceSpan, declaration:Int, scope:Scope):Void {
		var resultType = switch declared {
			case FunctionType(_, result, _): result;
			default: null;
		};
		scope.defineAs(declaration, name, TDynamic, true, null, false, {
			arguments: arguments,
			body: statements,
			outerLocals: scope.visibleLocalNames(),
			declaredIn: scope,
			isInline: true,
			span: lambdaSpan,
			result: resultType,
			borrowed: session.currentContext.isBorrowedLocal(lambdaSpan.start)
		});
		if (count > 0 && !checkingInlineBody)
			checkInlineFunctionBody(arguments, body, start, count, resultType, lambdaSpan, scope);
	}

	/** Whether an inline function's body is being checked: one declared in it is checked by its calls, not again here. */
	var checkingInlineBody = false;

	function checkInlineFunctionBody(arguments:Array<AstArgument>, body:AstBody, start:Int, count:Int,
			declaredResult:Null<AstType>, lambdaSpan:SourceSpan, scope:Scope):Void {
		var context = session.currentContext,
			savedExpectedReturn = context.expectedReturnType,
			savedInferredResult = context.inferredResult,
			savedContextualVoid = context.contextualVoidLambda;
		var checkScope = scope.captureSnapshot();
		for (argument in arguments) {
			var argType:CompilerType = switch argument.type {
				case InferredType: TDynamic;
				default: session.declarations.resolve(argument.type, argument.span, context.typeSubstitutions);
			};
			checkScope.defineAs(argument.span.start, argument.name, argType, true, null, false, null);
		}
		var expectedReturn:Null<CompilerType> = declaredResult == null
			? null : session.declarations.resolve(declaredResult,
			lambdaSpan, context.typeSubstitutions);
		var checkUnit = session.beginDroppedUnit();
		checkingInlineBody = true;
		context.expectedReturnType = expectedReturn;
		context.inferredResult = null;
		context.contextualVoidLambda = false;
		bodyTyper.pushBuilder();
		try {
			bodyTyper.typeColumnarBlock(body, start, count, checkScope, expectedReturn);
		} catch (error:Exception) {
			bodyTyper.abortBuilder();
			context.expectedReturnType = savedExpectedReturn;
			context.inferredResult = savedInferredResult;
			context.contextualVoidLambda = savedContextualVoid;
			checkingInlineBody = false;
			session.endUnit(checkUnit);
			throw error;
		}
		bodyTyper.abortBuilder();
		context.expectedReturnType = savedExpectedReturn;
		context.inferredResult = savedInferredResult;
		context.contextualVoidLambda = savedContextualVoid;
		checkingInlineBody = false;
		session.endUnit(checkUnit);
	}

	/**
	 * The type of `var name;`: the one its block is expected to have, for a block expression's result local; otherwise a type
	 * variable its first assignment fills (`Monomorphs`).
	 */
	function uninitializedType(name:String, span:SourceSpan):CompilerType {
		var context = session.currentContext,
			resultLocals = context.resultLocalTypes,
			result = resultLocals == null ? null : resultLocals.get(name);
		if (result != null)
			return result;
		var variable = session.monomorphs.create('the type of local "$name"', span);
		if (variable != null) {
			compiler.types.Monomorphs.nameLocal(variable, name, span);
			return variable;
		}
		throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
			'Cannot infer type of local "$name"; add a type annotation',
			span));
	}

	/**
	 * Whether the local function with identity `declaration` refers to itself in its own body. Its storage then asks for a
	 * cell (`StorageRequirements`); a local function never assigned has no other reason to.
	 */
	function refersToItself(declaration:Int):Bool {
		var context = session.currentContext;
		return context.storage.candidateKind(declaration) == MutableCapture
			&& !context.assignsDeclaration(declaration);
	}

	/**
	 * The type a local function that refers to itself has in its own body, when it declares no result: its parameters'
	 * types, as a declared result would give them, and a type variable for the result, which typing the body fills, as
	 * Haxe binds the name before typing the body. Null where no body is being typed.
	 */
	function selfReferenceType(name:String, arguments:Array<AstArgument>,
			span:SourceSpan):Null<CompilerType> {
		var context = session.currentContext, parameters:Array<CompilerType> = [];
		for (argument in arguments) {
			var parameter = switch argument.type {
				case InferredType: session.monomorphs.create('the type of parameter "${argument.name}"', argument.span);
				default: session.declarations.resolve(compiler.syntax.Parser.localParameterType(argument),
					argument.span, context.typeSubstitutions);
			};
			if (parameter == null)
				return null;
			parameters.push(parameter);
		}
		var result = session.monomorphs.create('the result of local function "$name"', span);
		if (result == null)
			return null;
		return CompilerTypes.fn(parameters, result, compiler.syntax.ArgumentFlags.ofArguments(arguments));
	}

	/**
	 * A local generic function: its statements are `statements`, the block of `body` at `[start, start + count)`, which each
	 * of its specializations is typed from.
	 */
	function declareGenericFunction(name:String, declared:Null<AstType>, arguments:Array<AstArgument>,
			statements:Array<AstStatement>, body:AstBody, start:Int, count:Int, identity:String,
			generic:AstLocalGenerics,
			lambdaSpan:SourceSpan, span:SourceSpan, declaration:Int, scope:Scope, isInline:Bool):Void {
		var context = session.currentContext,
			resultSyntax = switch declared {
				case FunctionType(_, result, _): result;
				default: InferredType;
			},
				signature:AstFunction = {
					name: name, visibility: AstVisibility.Unwritten, isStatic: false, isInline: isInline,
					nameSpan: null,
					arguments: arguments,
					result: resultSyntax,
					// Only its signature is read: the body is typed as the lambda's, below.
					body: AstBody.empty(),
					typeParameters: generic.parameters, typeConstraints: generic.constraints, span: span
				},
				local = new LocalGenericFunction(session, signature,
				LambdaName.of(context.name, identity));
		var binding = scope.defineAs(declaration, name, CompilerTypes.ARRAY_DYNAMIC, true, null, false, {
			arguments: arguments, body: statements, outerLocals: scope.visibleLocalNames(), declaredIn: scope,
			borrowed: context.isBorrowedLocal(span.start), generic: local
		});
		var closure = closureTyper.typeLambdaParts(arguments, body, start, count, identity, lambdaSpan, scope,
			local.semantic, false, context, local);
		var declarationScope = scope.captureSnapshot();
		local.initializeId(session, b(), binding.local, closure,
			(substitutions, type, key) -> session.withLexicalContext(context,
			() -> closureTyper.typeLambdaParts(arguments, body, start, count, LambdaName.specialization(identity, key),
			lambdaSpan, declarationScope, type, false, context, null, substitutions)));
	}

	/**
	 * A `var` declaration, or that of a temporary the typer introduced under `name`, initialized with the expression `initId`
	 * of `body`; `declaration` is its identity (`BindingWalker`): its name's position, or the temporary's own.
	 */
	public function typeLocalDeclaration(name:String, declared:Null<AstType>, body:AstBody, initId:AstExprId,
			span:SourceSpan, declaration:Int, scope:Scope):Void {
		var context = session.currentContext;
		var localFunction:Null<LocalFunction> = null;
		// Only a lambda makes the local a function, also through the typed local that binds a lambda with a declared result
		// type (`LambdaSyntax`): its syntax is read for that.
		var initializerKind = body.exprKindAt(initId), lambdaId = AstExprId.NONE;
		if (initializerKind == KLambda)
			lambdaId = initId;
		else if (initializerKind == KBlockExpression && body.exprArg1At(initId) == 1
			&& body.exprKindAt(body.exprAuxAt(initId)) == KVariable) {
			var wrapper:AstStmtId = body.poolAt(body.exprArg0At(initId));
			if (body.stmtKindAt(wrapper) == SVarDeclaration && body.exprKindAt(body.stmtArg1At(wrapper)) == KLambda)
				lambdaId = body.stmtArg1At(wrapper);
		}
		var lambda = lambdaId == AstExprId.NONE ? null : body.decodeExpression(lambdaId),
			initializer = initializerKind == KLambda ? lambda : null;
		if (initializer != null)
			switch initializer {
				case Lambda(arguments, statements, identity, lambdaSpan, isInline, _, generic) if (generic != null):
					declareGenericFunction(name, declared, arguments, statements, body, body.exprArg1At(initId),
						body.exprAuxAt(initId), identity, generic, lambdaSpan, span, declaration, scope,
						isInline == true);
					return;
				case Lambda(arguments, statements, _, lambdaSpan, true) if (LocalInlineFunctions.expands(initializer)
					&& !callsThroughClosure(declaration)):
					declareInlineFunction(name, declared, arguments, body, body.exprArg1At(initId),
						body.exprAuxAt(initId), statements, lambdaSpan, declaration, scope);
					return;
				default:
			}
		if (lambda != null)
			switch lambda {
				case Lambda(arguments, statements, _, _):
					// Its writes, in its own body or after it, are in the body's assigned declarations.
					if (!context.assignsDeclaration(declaration))
						localFunction = {
							arguments: arguments,
							body: statements,
							outerLocals: scope.visibleLocalNames(),
							declaredIn: scope,
							borrowed: context.isBorrowedLocal(span.start)
						};
				default:
			}
		var declaredType:Null<CompilerType> = declared == null ? null : session.declarations.resolve(declared,
			span,
			context.typeSubstitutions);
		if (declaredType == null && initializer != null)
			switch initializer {
				case Lambda(arguments, _, _, _, _, true) if (refersToItself(declaration)):
					declaredType = selfReferenceType(name, arguments, span);
				default:
			}
		if (declaredType != null && TypeRelations.equals(declaredType, TVoid))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Local "$name" cannot be of type Void', span);
		if (declaredType != null)
			registerDeclaredType(declaredType);
		var predeclared:Null<LocalBinding> = null, recursiveCell:Null<String> = null;
		if (declaredType != null && initializer != null)
			switch initializer {
				case Lambda(_, _, _, _, _, true):
					var binding = scope.defineAs(declaration, name, declaredType, true, null, false, localFunction);
					predeclared = binding;
					// A recursive local function reads itself through a cell bound before its closure exists.
					bodyTyper.bindCell(binding, declaredType);
					recursiveCell = context.storage.cell(binding.local);
				default:
			}
		var builder = b();
		var valueId = bodyTyper.typeColumnarExpressionId(body, initId, scope, declaredType);
		var valueType = builder.exprTypeAt(valueId),
			// A local without a written type is all its initializer is: `final named = value`, `case named is Named:`.
			views = declaredType == null ? builder.exprViewsAt(valueId) : null;
		if (TypeRelations.equals(valueType, TVoid))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Local "$name" cannot hold a Void value', span);
		// `var x = null` is a `Null<?>` whose `?` the first assignment of a value fills (`Monomorphs`).
		if (declaredType == null && TypeRelations.equals(valueType, TNull)) {
			var variable = session.monomorphs.create('the type of local "$name"', span);
			if (variable != null)
				declaredType = TNullable(variable);
		}
		if (declaredType != null) {
			valueId = bodyTyper.coerceId(valueId, declaredType, 'local "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING,
				Assignment(span));
			valueType = builder.exprTypeAt(valueId);
		} else {
			valueId = ValueCopy.bindId(session, builder, valueId, valueType);
			valueType = builder.exprTypeAt(valueId);
		}
		// Its type's empty variables (`var list = []`, `var x = null`) are this local's: one nothing fills is reported by it.
		if (declared == null)
			compiler.types.Monomorphs.nameLocal(declaredType != null ? declaredType : valueType, name, span);
		if (recursiveCell != null && predeclared != null) {
			builder.pushStmt(builder.emitDeclare(predeclared.local, declaredType != null ? declaredType : valueType,
				span));
			builder.pushStmt(builder.emitAssignId(predeclared.local, valueId, span));
			return;
		}
		if (TypeRelations.equals(valueType, TNull))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Null requires an explicit nullable type for local "$name"',
				span);
		if (localFunction == null && declared == null && builder.exprKindAt(valueId) == KFunctionRef)
			localFunction = aliasedFunction(declaration, builder.stringAt(builder.exprArg0At(valueId)), scope);
		var binding = predeclared != null ? predeclared : scope.defineAs(declaration, name, valueType, true, null,
			false,
			localFunction);
		if (valueType.match(TKeyPath(_, _, _)) && !context.assignsDeclaration(binding.declaration)) {
			var pathConstant = KeyPathTyping.knownId(session, builder, valueId);
			if (pathConstant != null) {
				binding.keyPathConstant = pathConstant.name;
				return;
			}
		}
		if (views != null)
			scope.refineBinding(binding, valueType, views);
		scope.setMapKeySourceOf(binding, builder.exprMapKeySourceAt(valueId));
		// A local never reassigned holds its initializer: a constructor without arguments is then known by value.
		var constructor = switch builder.exprKindAt(valueId) {
			case KEnumLiteral: builder.exprArg1At(valueId);
			case KEnumConstruct if (builder.exprAuxAt(valueId) < 0): builder.exprArg1At(valueId);
			default: -1;
		};
		if (constructor >= 0 && !context.assignsDeclaration(binding.declaration))
			binding.knownConstructor = constructor;
		bodyTyper.bindCell(binding, valueType);
		builder.pushStmt(builder.emitVarId(binding.local, valueId, span));
	}

	/**
	 * A local's written type is a type of the program even when no value of it is ever made (`var o:{x:Int} = null`): the local,
	 * an environment capturing it and a field read through it all name the structure.
	 */
	function registerDeclaredType(type:CompilerType):Void
		new AnonymousTypeRegistry(session).register(type);

	/**
	 * Types the statements that hold no block and write no place: declarations, returns, throws, jumps and expression
	 * statements. Returns `false` for any other (`BodyTyper.typeColumnarStatement`).
	 */
	public function typeColumnarSimpleStatement(body:AstBody, id:AstStmtId, scope:Scope,
			result:Null<CompilerType>):Bool {
		var context = session.currentContext;
		var span = body.stmtSpanAt(id);
		return switch body.stmtKindAt(id) {
			case SErrorStatement:
				true;
			case SUninitializedDeclaration:
				var name = body.strings[body.stmtArg0At(id)];
				var declared = body.typeAt(body.stmtArg1At(id));
				var nameSpan = body.extraSpanAt(body.stmtArg2At(id));
				var declaredType = (switch (declared) {
					case InferredType: true;
					default: false;
				}) ? uninitializedType(name, span) : session.declarations.resolve(declared, span,
					context.typeSubstitutions);
				registerDeclaredType(declaredType);
				var binding = scope.define(name, declaredType, nameSpan, false);
				binding.declaredVar = true;
				bodyTyper.bindCell(binding, declaredType);
				var builder = b();
				builder.pushStmt(builder.emitDeclare(binding.local, declaredType, span));
				true;
			case SVarDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var name = body.strings[body.stmtArg0At(id)];
				var arg2 = body.stmtArg2At(id);
				var declared:Null<AstType> = null;
				var nameSpan:SourceSpan;
				if (arg2 >= 0) {
					nameSpan = body.extraSpanAt(arg2);
				} else {
					var meta = ~arg2;
					declared = body.typeAt(body.poolAt(meta));
					nameSpan = body.extraSpanAt(body.poolAt(meta + 1));
				}
				typeLocalDeclaration(name, declared, body, initId, span, nameSpan.start, scope);
				if (!body.isFinalDeclaration(id)) {
					var declaredBinding = scope.bindingOf(nameSpan.start);
					if (declaredBinding != null)
						declaredBinding.declaredVar = true;
				}
				true;
			case STemporaryDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var local = body.decodeTemporaryAt(body.stmtArg0At(id));
				var typeId = body.stmtArg2At(id);
				var declared:Null<AstType> = typeId < 0 ? null : body.typeAt(typeId);
				typeLocalDeclaration(local.name, declared, body, initId, span, local.declaration, scope);
				var slot = local.asyncSlot;
				if (slot != null) {
					var binding = scope.bindingOfTemporary(local);
					if (binding != null)
						binding.local.asyncSlot = slot;
				}
				true;
			case SReturn:
				var builder = b();
				var expected = result == null ? context.inferredResult : result;
				var valueId = bodyTyper.typeColumnarExpressionId(body, body.stmtArg0At(id), scope,
					expected == null ? null : compiler.types.Monomorphs.expectation(expected));
				var valueType = builder.exprTypeAt(valueId);
				if (expected != null && compiler.types.Monomorphs.isUnbound(expected)
					&& TypeRelations.equals(valueType, TNull)) {
					var element = session.monomorphs.create("the type of the null it returns", span);
					if (element != null)
						compiler.types.Monomorphs.close(expected, TNullable(element));
				} else if (expected == null && TypeRelations.equals(valueType, TNull)) {
					// A lambda's first value fixes its result: a null makes it a nullable of what a later return fills, as an
					// unannotated function's does, and Dynamic when nothing does, as in Haxe.
					var element = session.monomorphs.create("the type of the null it returns", span);
					if (element != null) {
						expected = TNullable(element);
						context.inferredResult = expected;
					}
				}
				if (builder.exprKindAt(valueId) == KThrowExpression) {
					builder.pushStmt(builder.emitThrowId(builder.exprArg0At(valueId), span));
				} else if (expected == null && (switch (valueType) {
					case TNever: true;
					default: false;
				})) {
					builder.pushStmt(builder.emitExpressionStmtId(valueId, span));
				} else if (expected != null && (switch (expected) {
					case TVoid: true;
					default: false;
				}) && context.contextualVoidLambda) {
					recordDiscardedResult(session, valueType, span);
					rejectDroppedMustUseType(valueType, span);
					builder.pushStmt(builder.emitExpressionStmtId(valueId, span));
					builder.pushStmt(builder.emitReturnVoid(span));
				} else {
					if (expected == null)
						context.inferredResult = valueType;
					else
						valueId = bodyTyper.coerceId(valueId, expected, "return", DiagnosticCode.TYPE_CONSTRAINT,
							Return(span));
					builder.pushStmt(builder.emitReturnId(valueId, span));
				}
				true;
			case SReturnVoid:
				var expected = result == null ? context.inferredResult : result;
				if (expected != null && compiler.types.Monomorphs.isUnbound(expected))
					compiler.types.Monomorphs.close(expected, TVoid);
				if (expected == null)
					context.inferredResult = TVoid;
				else if ((switch (compiler.types.Monomorphs.follow(expected)) {
					case TVoid: false;
					default: true;
				}))
					fail(DiagnosticCode.TYPE_CONSTRAINT, "Return type mismatch", span);
				var builder = b();
				builder.pushStmt(builder.emitReturnVoid(span));
				true;
			case SThrow:
				var builder = b();
				var valueId = bodyTyper.typeColumnarExpressionId(body, body.stmtArg0At(id), scope);
				if (TypeRelations.equals(builder.exprTypeAt(valueId), TVoid))
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, "Cannot throw a Void value", span);
				builder.pushStmt(builder.emitThrowId(ThrownValue.ofId(session, bodyTyper, builder, valueId, span),
					span));
				true;
			case SBreak:
				if (context.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "break is only valid inside a loop", span);
				var builder = b();
				builder.pushStmt(builder.emitBreak(span));
				true;
			case SContinue:
				if (context.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "continue is only valid inside a loop", span);
				var builder = b();
				builder.pushStmt(builder.emitContinue(span));
				true;
			case SExpression:
				var builder = b();
				var valueId = bodyTyper.typeColumnarExpressionId(body, body.stmtArg0At(id), scope, ((switch (result) {
					case TVoid: true;
					default: false;
				})
					|| context.contextualVoidLambda) ? TVoid : null);
				var valueType = builder.exprTypeAt(valueId);
				recordDiscardedResult(session, valueType, span);
				rejectDroppedMustUseType(valueType, span);
				builder.pushStmt(builder.emitExpressionStmtId(valueId, span));
				true;
			default:
				false;
		};
	}

	/** The target of `_ = value;`, which drops the value. */
	static inline final DISCARD = "_";

	/**
	 * Rejects dropping `value` when its type is must-use (`MustUse`): by an expression statement, or as the expression body of a
	 * lambda that returns Void. `_ = value;` drops one on purpose.
	 */
	function rejectDroppedMustUseType(rawType:CompilerType, span:SourceSpan):Void {
		// Only a nominal type declares it: Never and Dynamic meet every bound, and no value of theirs is must-use.
		var type = compiler.types.Monomorphs.follow(rawType),
			nominal = switch type {
				case TInstance(_, _, _): true;
				default: false;
			};
		if (nominal && DeclaredConformance.has(session, type, StdlibNames.MUST_USE))
			fail(DiagnosticCode.DROPPED_MUST_USE,
				'A value of type ${MissingMember.haxeType(type)} must be used: handle it, or drop it with "_ = value;"',
				span);
	}

	public function typeIncrement(name:String, delta:Int, span:SourceSpan, reference:Null<AstReference>,
			scope:Scope, ?nameSpan:SourceSpan):TypedStmtId {
		var written = name;
		name = sourceTarget(name, span, reference, scope);
		var dotted = name.contains("."),
			binding = !dotted ? bodyTyper.referenceBinding(written, span, name, scope) : null,
			rootBinding = !dotted ? null : bodyTyper.referenceBinding(BindingWalker.rootOf(written), span,
				compiler.core.QualifiedName.first(name), scope);
		if (binding != null && binding.scoped)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cannot reassign scoped binding "$name"', span);
		var current = binding == null ? null : scope.typeOf(binding);
		// A Dynamic local, or a field of one, is incremented as `target = target + 1` with the Dynamic operators, and a nullable
		// number the same way, reading null as 0 as Haxe does.
		var root = rootBinding == null ? null : scope.typeOf(rootBinding);
		// The stored type decides, not a narrowed one: a `Null<Int>` incremented once reads as an Int but still holds a Null<Int>.
		var isDynamicOrNullableNumber = if (binding != null && current != null)
			sameType(current, TDynamic) || ExpressionTyper.storesOtherThanNumber(scope.declaredTypeOf(binding))
			else current == null && root != null && sameType(root, TDynamic);
		if (isDynamicOrNullableNumber) {
			// Adding keeps an Int an Int; subtracting would give a Float, as `target -= 1` does.
			var step = delta > 0 ? IntegerLiteral(1, span) : Negate(IntegerLiteral(1, span), span);
			return incrementStore(name, step, span, reference, scope, nameSpan);
		}
		if (binding != null && !scope.isAssignedBinding(binding))
			fail(DiagnosticCode.DEFINITE_ASSIGNMENT, 'Local "$name" may be used before assignment', span);
		if (binding == null || current == null) {
			var split = name.splitOnce("."),
				owner = split == null ? session.currentContext.lexicalOwner : split.before,
				fieldName = split == null ? name : split.after,
				staticField:Null<StaticFieldInfo> = null;
			if (owner != null)
				staticField = bodyTyper.findStaticFieldNullable(owner, fieldName);
			// A nullable number reads null as 0, and a property calls its accessors: both are `target = target + 1`.
			if (staticField != null && (ExpressionTyper.isNullableNumber(staticField.type)
				|| ClassProperties.staticAccessor(session, staticField.owner, fieldName, true) != null
				|| ClassProperties.staticAccessor(session, staticField.owner, fieldName, false) != null)) {
				var step = delta > 0 ? IntegerLiteral(1, span) : Negate(IntegerLiteral(1, span), span);
				return incrementStore(name, step, span, reference, scope, nameSpan);
			}
			if (staticField == null)
				throw new CompileError(new Diagnostic(DiagnosticCode.INCREMENT_TARGET,
					'Increment requires a numeric local or static field "$name"', span));
			if (!sameType(staticField.type, TInt) && !sameType(staticField.type, TFloat))
				fail(DiagnosticCode.INCREMENT_TARGET, 'Increment requires a numeric local or static field "$name"',
					span);
			bodyTyper.rejectInlineFieldMutation(staticField.owner, fieldName, span);
			FinalFieldRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
			var builder = b(),
				oldValueId = builder.emitStaticField(staticField.owner, fieldName, staticField.type, span),
				oneId = sameType(staticField.type, TInt)
					? builder.emitIntLiteral(1, TInt, span) : builder.emitFloatLiteral(1.0, TFloat, span),
				updatedId = builder.emitBinary(delta > 0 ? KAdd : KSub, oldValueId, oneId, staticField.type, span);
			var staticPlace = scope.places.staticField(staticField.owner, fieldName, true);
			if (staticPlace != null)
				scope.invalidateExpression(staticPlace);
			var stmtId = builder.emitStaticFieldAssignId(staticField.owner, fieldName, updatedId, span);
			if (session.keepsCheckedBodies) {
				var identSpan = nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, fieldName);
				if (identSpan != null) {
					builder.recordExprNameSpan(oldValueId, identSpan);
					builder.recordStmtNameSpan(stmtId, identSpan);
				}
			}
			return stmtId;
		}
		if (!sameType(current, TInt) && !sameType(current, TFloat))
			fail(DiagnosticCode.INCREMENT_TARGET, 'Increment requires a numeric local "$name"', span);
		scope.invalidateExpressionsForBinding(binding);
		var builder = b();
		if (scope.isCaptured(binding)) {
			if (!scope.isCellCaptured(binding))
				fail(DiagnosticCode.MUTABLE_CAPTURE, 'Captured variable "$name" requires mutable capture cells', span);
			var stmtId = builder.emitCapturedIncrement(name, current, delta, span);
			if (session.keepsCheckedBodies)
				SemanticSpans.recordStmtIdent(builder, stmtId,
					nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, name));
			return stmtId;
		}
		var stmtId = builder.emitIncrement(binding.local, current, delta, span);
		if (session.keepsCheckedBodies)
			SemanticSpans.recordStmtIdent(builder, stmtId,
				nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, name));
		return stmtId;
	}

	/**
	 * A bare assignment target that names a module-level variable arrives qualified, with its source name on the span (see
	 * ModuleCanonicalizer.targetSpan). As for a read, the source name wins when it names a local, a member of `this` or a static
	 * of the enclosing class.
	 */
	function sourceTarget(name:String, span:SourceSpan, reference:Null<AstReference>, scope:Scope):String {
		var source = AstReference.bareName(reference);
		if (source == null || source == name || source.contains("."))
			return name;
		if (bodyTyper.referenceBinding(source, span, source, scope) != null)
			return source;
		var thisType = scope.receiverType(), owner = session.currentContext.lexicalOwner;
		if (thisType != null && bodyTyper.findFieldType(thisType, source) != null)
			return source;
		if (owner != null && bodyTyper.findStaticFieldNullable(owner, source) != null)
			return source;
		return name;
	}

	/** `name = name + step`: an increment that reads and writes through the general store. */
	function incrementStore(name:String, step:AstExpression, span:SourceSpan, reference:Null<AstReference>,
			scope:Scope, ?nameSpan:SourceSpan):TypedStmtId {
		var body = AstBody.encode([
			Assignment(name, Add(Variable(name, span, reference, nameSpan), step, span), span, null, reference,
				nameSpan)
		]);
		return typeColumnarAssignment(body, body.rootStmtId(0), scope);
	}

	/**
	 * An assignment used as a value (`AssignmentValue`), the store `id` of `body`: the store, then its value, the setter's
	 * result where a setter stores it, else the value stored (`AssignedValue`).
	 */
	public function typeAssignmentValueId(body:AstBody, id:AstStmtId, span:SourceSpan, scope:Scope):TypedExprId {
		var kind = body.stmtKindAt(id);
		if (kind == SAssignment && body.strings[body.stmtArg0At(id)] == DISCARD)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'"_ = value" drops a value, so it is a statement, not a value',
				span);
		var assigned = new AssignedValue(session, span);
		var stmtId = switch kind {
			case SAssignment: typeColumnarAssignment(body, id, scope, assigned);
			case SFieldAssignment: typeColumnarFieldAssignment(body, id, scope, assigned);
			case SIndexAssignment: typeColumnarIndexAssignment(body, id, scope, assigned);
			case STemporaryAssignment | SDeclaredAssignment: typeGeneratedAssignment(body, id, scope, assigned);
			default: throw new InternalError("An assignment value holds an assignment");
		};
		return assigned.valueId(b(), stmtId);
	}

	/**
	 * A write from syntax the typer built (`id` of `body`), to a temporary or to a source local it names by declaration, typed
	 * with that binding.
	 */
	public function typeGeneratedAssignment(body:AstBody, id:AstStmtId, scope:Scope,
			?assigned:AssignedValue):TypedStmtId {
		var span = body.stmtSpanAt(id);
		if (body.stmtKindAt(id) == STemporaryAssignment) {
			var local = body.decodeTemporaryAt(body.stmtArg0At(id)),
				valueId:AstExprId = body.stmtArg1At(id);
			return typeAssignment(local.name, new AstExprRef(body, valueId), span, null, scope, assigned,
				scope.bindingOfTemporary(local));
		}
		return typeAssignment(body.strings[body.stmtArg0At(id)], new AstExprRef(body, body.stmtArg2At(id)), span, null,
			scope, assigned, scope.bindingOf(body.stmtArg1At(id)));
	}

	inline function storedId(assigned:Null<AssignedValue>, valueId:TypedExprId,
			sourceType:CompilerType):TypedExprId
		return assigned == null ? valueId : assigned.bindId(b(), valueId, sourceType);

	inline function setterStoreId(assigned:Null<AssignedValue>, callId:TypedExprId):TypedExprId
		return assigned == null ? callId : assigned.setterId(b(), callId);

	public function typeColumnarAssignment(body:AstBody, id:AstStmtId, scope:Scope,
			?assigned:AssignedValue):TypedStmtId
		return typeAssignment(body.strings[body.stmtArg0At(id)], new AstExprRef(body, body.stmtArg1At(id)),
			body.stmtSpanAt(id), body.decodeReference(body.stmtArg2At(id) >>> 2), scope, assigned, null,
			session.keepsCheckedBodies ? body.stmtNameSpanAt(id) : null,
			session.keepsCheckedBodies ? body.stmtSegmentSpanAt(id, 0) : null);

	/** `name = value` to the local `binding`. */
	function localAssignment(name:String, valueExpr:AstExprRef, span:SourceSpan, scope:Scope,
			binding:LocalBinding, ?assigned:AssignedValue, ?nameSpan:SourceSpan):TypedStmtId {
		var expected = scope.declaredTypeOf(binding);
		var builder = b();
		var assignedId = bodyTyper.typeWrittenId(valueExpr, scope, expected);
		var assignedType = builder.exprTypeAt(assignedId);
		var valueId = storedId(assigned,
			bodyTyper.coerceId(assignedId, expected, 'local "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING,
			Assignment(span)),
			assignedType);
		var valueType = builder.exprTypeAt(valueId);
		var statement:TypedStmtId;
		if (scope.isCaptured(binding)) {
			if (!scope.isCellCaptured(binding))
				fail(DiagnosticCode.MUTABLE_CAPTURE, 'Captured variable "$name" requires mutable capture cells', span);
			statement = builder.emitCapturedAssignId(name, valueId, span);
		} else
			statement = builder.emitAssignId(binding.local, valueId, span);
		if (session.keepsCheckedBodies)
			SemanticSpans.recordStmtIdent(builder, statement,
				nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, name));
		scope.markAssignedBinding(binding);
		scope.setMapKeySourceOf(binding, builder.exprMapKeySourceAt(valueId));
		scope.invalidateExpressionsForBinding(binding);
		var flowType = assignmentFlowType(assignedType, valueType);
		scope.recordAssignmentOf(binding, flowType);
		scope.refineBinding(binding, flowType);
		return statement;
	}

	public function typeAssignment(name:String, valueExpr:AstExprRef, span:SourceSpan, reference:Null<AstReference>,
			scope:Scope, ?assigned:AssignedValue, ?bound:LocalBinding, ?nameSpan:SourceSpan,
			?objectSpan:SourceSpan):TypedStmtId {
		var builder = b();
		// `_ = value;` evaluates the value and drops it on purpose: `_` names no variable there.
		if (name == DISCARD && bound == null)
			return builder.emitExpressionStmtId(bodyTyper.typeWrittenId(valueExpr, scope), span);
		var written = name;
		name = sourceTarget(name, span, reference, scope);
		var dot = name.utf8Bytes().lastIndexOf(".");
		var qualifier = dot < 0 ? null : name.utf8Bytes().slice(0, dot);
		if (qualifier == null) {
			var binding = bound != null ? bound : bodyTyper.referenceBinding(written, span, name, scope);
			if (binding != null && binding.scoped)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cannot reassign scoped binding "$name"', span);
			if (binding != null && binding.localFunction != null && binding.localFunction.isInline == true)
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Cannot set inline closure", span);
			if (binding != null && binding.localFunction != null && binding.localFunction.generic != null)
				fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot access function $name for writing', span);
			if (binding == null) {
				var thisType = scope.receiverType(),
					owner = session.currentContext.lexicalOwner;
				var instanceOwner = thisType == null ? null : NominalInheritance.name(thisType);
				if (instanceOwner != null && DynamicMethods.declaration(session, instanceOwner, name, false) != null)
					return methodAssignmentId(bodyTyper.implicitReceiverId(span, scope), name, valueExpr, span, scope,
						assigned, nameSpan);
				if (owner != null && DynamicMethods.declaration(session, owner, name, true) != null)
					return methodAssignmentId(builder.emitClassRef(owner,
						CompilerTypes.classValue(DeclarationId.of(owner)), span),
						name, valueExpr, span, scope, assigned, nameSpan);
				var instanceField = thisType == null ? null : bodyTyper.findFieldType(thisType, name);
				if (instanceField != null) {
					if (thisType == null)
						throw new InternalError('Missing "this" type for field "$name"');
					var propertyWriteId = bodyTyper.accessorPropertyWriteId(bodyTyper.implicitReceiverId(span, scope),
						name, valueExpr, span, scope, assigned);
					if (propertyWriteId != TypedExprId.NONE)
						return builder.emitExpressionStmtId(propertyWriteId, span);
					PropertyWriteRules.rejectInstanceMutation(session, thisType, name, span);
					var assignedId = bodyTyper.typeWrittenId(valueExpr, scope, instanceField),
						assignedType = builder.exprTypeAt(assignedId),
						valId = storedId(assigned,
							bodyTyper.coerceId(assignedId, instanceField, 'field "$name"',
							DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)),
							assignedType);
					var receiverId = bodyTyper.typeVariableExpressionId("this", span, null, scope, null, null, false,
						false),
						propertySetter = ClassProperties.instanceAccessorId(session, thisType, name, false, builder,
							receiverId, span);
					// `name = value` writes `this.name`, under the same rule as writing it through `this`.
					FinalFieldRules.rejectInstanceMutationId(session, builder, receiverId, name, span);
					if (propertySetter != null) {
						session.invalidateSetterEffects(propertySetter, name, scope);
						return builder.emitExpressionStmtId(setterStoreId(assigned,
							bodyTyper.propertySetterCallId(receiverId, propertySetter, valId, span)), span);
					}
					var receiverPlace = FlowAnalysis.accessPlaceId(builder, receiverId, scope, true);
					scope.invalidateField(name);
					if (receiverPlace != null) {
						var fieldPlace = receiverPlace.field(name, true);
						if (fieldPlace != null) {
							scope.invalidateExpression(fieldPlace);
							scope.refineExpression(fieldPlace, assignmentFlowType(assignedType, instanceField));
						}
					}
					valId = session.nullSafety.guardLegacyToStrictFieldReceiverId(builder, valId, instanceField,
						thisType);
					valId = observableStoredId(thisType, valId, instanceField, span);
					var stmtId = builder.emitFieldAssignId(receiverId, name,
						session.representation.storedFieldId(builder, thisType, name, valId, span), span);
					if (session.keepsCheckedBodies)
						SemanticSpans.recordStmtIdent(builder, stmtId,
							nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, name));
					return stmtId;
				}
				var staticField:Null<StaticFieldInfo> = null;
				if (owner != null)
					staticField = bodyTyper.findStaticFieldNullable(owner, name);
				if (staticField == null)
					throw new CompileError(Diagnostic.unresolved(DiagnosticCode.NAME_OR_MEMBER,
						UnresolvedNameKind.WantedVariable, name,
						span));
				PropertyWriteRules.rejectStaticMutation(session, staticField.owner, name, span);
				bodyTyper.rejectInlineFieldMutation(staticField.owner, name, span);
				var assignedId = bodyTyper.typeWrittenId(valueExpr, scope, staticField.type),
					assignedType = builder.exprTypeAt(assignedId),
					valId = storedId(assigned,
						bodyTyper.coerceId(assignedId, staticField.type, 'field "$name"',
						DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)),
						assignedType);
				return staticStoreId(staticField.owner, name, valId, assignedType, staticField.type, span, scope,
					assigned, nameSpan);
			}
			return localAssignment(name, valueExpr, span, scope, binding, assigned, nameSpan);
		}

		var objectName = qualifier,
			fieldName = name.utf8Bytes().slice(dot + 1, name.byteLength()),
			objRecvSpan = objectSpan != null && !objectName.contains(".") ? objectSpan : span,
			declaredObjectId = bodyTyper.typeVariableExpressionId(objectName, objRecvSpan, null, scope, null, null,
				false, true);
		return typeFieldAssignmentOnReceiverId(declaredObjectId, fieldName, valueExpr, span, scope, assigned,
			BodyTyper.referencePrefixSpan(name, span), name, nameSpan);
	}

	public function typeColumnarIndexAssignment(body:AstBody, id:AstStmtId, scope:Scope,
			?assigned:AssignedValue):TypedStmtId {
		var builder = b();
		var arrExprId:AstExprId = body.stmtArg0At(id);
		var offsetExprId:AstExprId = body.stmtArg1At(id);
		var valExprId:AstExprId = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		var arrId = bodyTyper.typeColumnarExpressionId(body, arrExprId, scope);
		// A store whose value is used goes through the general path, which binds the value.
		if (assigned == null)
			switch builder.exprTypeAt(arrId) {
				case TArray(element):
					var idxId = bodyTyper.typeColumnarExpressionId(body, offsetExprId, scope);
					if (builder.exprTypeAt(idxId).match(TInt)) {
						var assignedId = bodyTyper.typeColumnarExpressionId(body, valExprId, scope, element),
							valId = bodyTyper.coerceId(assignedId, element, "array element",
								DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
						FlowAnalysis.elementsStoredId(scope, builder, arrId, builder.exprTypeAt(assignedId));
						return builder.emitIndexAssignId(arrId, idxId, valId, span);
					}
				case TMap(key, mapValue):
					DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
					var keyId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, offsetExprId, scope), key,
						"map key", DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("set", "k"));
					var valId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, valExprId, scope, mapValue),
						mapValue, "map value", DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("set", "v"));
					FlowAnalysis.entryStoredId(scope, builder, arrId, keyId, mapValue);
					return builder.emitMapAssignId(arrId, keyId, valId, span);
				default:
			}
		return typeIndexAssignmentOnArrayId(arrId, new AstExprRef(body, arrExprId),
			new AstExprRef(body, offsetExprId), new AstExprRef(body, valExprId), span, scope, assigned);
	}

	function typeIndexAssignmentOnArrayId(declaredArrayId:TypedExprId, array:AstExprRef, offset:AstExprRef,
			valueExpr:AstExprRef, span:SourceSpan, scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var builder = b();
		var typedArrayId = BodyTyper.unwrapNullableId(builder, declaredArrayId, session.relations),
			accessSpan = new SourceSpan(span.file, array.span().start, offset.span().end + 1);
		session.nullSafety.checkArrayAccessId(builder, declaredArrayId, accessSpan);
		var setterId = bodyTyper.abstractIndexCallId(typedArrayId, offset, valueExpr, span, scope);
		if (setterId != TypedExprId.NONE)
			return builder.emitExpressionStmtId(setterStoreId(assigned, setterId), span);
		var typedIndexId = bodyTyper.typeWrittenId(offset, scope);
		var typedArrayType = builder.exprTypeAt(typedArrayId);
		return switch typedArrayType {
			case TDynamic:
				// `dynamicValue[i] = v`: stored when the program runs, as Haxe/HL stores into the array the value holds.
				var indexId = bodyTyper.dynamicIndexId(typedIndexId),
					assignedId = bodyTyper.typeWrittenId(valueExpr, scope),
					assignedType = builder.exprTypeAt(assignedId),
					valueId = storedId(assigned,
						bodyTyper.coerceId(assignedId, TDynamic, "array element",
						DiagnosticCode.ASSIGNMENT_OR_BINDING),
						assignedType);
				scope.invalidateRegion(FlowRegion.ArrayEntries);
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
				var mark = builder.markExprs();
				builder.pushExpr(typedArrayId);
				builder.pushExpr(indexId);
				builder.pushExpr(valueId);
				var start = builder.commitExprs(mark);
				builder.emitExpressionStmtId(builder.emitCallIds(StdlibNames.DYNAMIC_OPS_SET_INDEX, start, 3, TVoid,
					span), span);
			case TMap(key, mapValue):
				DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
				typedIndexId = bodyTyper.coerceId(typedIndexId, key, "map key", DiagnosticCode.ASSIGNMENT_OR_BINDING,
					ParameterOf("set", "k"));
				var assignedId = bodyTyper.typeWrittenId(valueExpr, scope, mapValue),
					assignedType = builder.exprTypeAt(assignedId),
					valueId = storedId(assigned,
						bodyTyper.coerceId(assignedId, mapValue, "map value", DiagnosticCode.ASSIGNMENT_OR_BINDING,
						ParameterOf("set", "v")),
						assignedType);
				FlowAnalysis.entryStoredId(scope, builder, typedArrayId, typedIndexId, mapValue);
				builder.emitMapAssignId(typedArrayId, typedIndexId, valueId, span);
			default:
				typedIndexId = ConversionResolver.plainValueId(typedIndexId, bodyTyper, Index(accessSpan));
				var idxType = builder.exprTypeAt(typedIndexId);
				if ((switch idxType {
					// A Dynamic index (an untyped `cast`) unifies with Int, as in Haxe.
					case TNever | TDynamic: true;
					case TAbstract(_, _, _): session.relations.isAssignable(idxType, TInt);
					default: false;
				})) {
					typedIndexId = bodyTyper.coerceId(typedIndexId, TInt, "array index",
						DiagnosticCode.INDEX_OR_ITERATION);
					idxType = builder.exprTypeAt(typedIndexId);
				}
				if ((switch idxType {
					case TInt: false;
					default: true;
				}))
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Array index must be Int",
					builder.exprSpanAt(typedIndexId));
				var element = bodyTyper.arrayElementType(typedArrayType, span),
					assignedId = bodyTyper.typeWrittenId(valueExpr, scope, element),
					assignedType = builder.exprTypeAt(assignedId),
					valueId = storedId(assigned,
						bodyTyper.coerceId(assignedId, element, "array element", DiagnosticCode.ASSIGNMENT_OR_BINDING,
						Assignment(span)), assignedType);
				// A stored value can replace any literal-index element reached through an alias.
				// Drop these transient refinements globally rather than retaining an unsound path fact.
				FlowAnalysis.elementsStoredId(scope, builder, typedArrayId, assignedType);
				builder.emitIndexAssignId(typedArrayId, typedIndexId, valueId, span);
		};
	}

	/** `dynamicValue.field = value` (columnar): the field is set when the program runs, and the value is boxed. */
	function dynamicFieldAssignmentId(objectId:TypedExprId, fieldName:String, valueExpr:AstExprRef, span:SourceSpan,
			scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var builder = b();
		var assignedId = bodyTyper.typeWrittenId(valueExpr, scope),
			assignedType = builder.exprTypeAt(assignedId),
			boxedId = storedId(assigned,
				bodyTyper.coerceId(assignedId, TDynamic, 'field "$fieldName"', DiagnosticCode.ASSIGNMENT_OR_BINDING),
				assignedType);
		scope.invalidateField(fieldName);
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		var fieldStrId = builder.emitStringLiteral(fieldName, TString, span);
		var mark = builder.markExprs();
		builder.pushExpr(objectId);
		builder.pushExpr(fieldStrId);
		builder.pushExpr(boxedId);
		var start = builder.commitExprs(mark);
		return builder.emitExpressionStmtId(builder.emitCallIds(StdlibNames.DYNAMIC_ACCESS_SET_FIELD, start, 3, TVoid,
			span), span);
	}

	/** A per-case constant is the same for every value of its case, so it is never assigned. */
	function rejectEnumConstantMutation(type:CompilerType, fieldName:String, span:SourceSpan):Void
		switch type {
			case TInstance(NominalKind.Enum, owner, _):
				var enumDecl = session.enumDecls.headerById(owner.symbol);
				if (enumDecl != null && compiler.semantic.EnumConstants.declared(enumDecl, fieldName) != null)
					fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
						'Per-case constant "$owner.$fieldName" cannot be assigned',
						span);
			default:
		}

	public function typeColumnarFieldAssignment(body:AstBody, id:AstStmtId, scope:Scope,
			?assigned:AssignedValue):TypedStmtId {
		var builder = b();
		var objExprId:AstExprId = body.stmtArg0At(id);
		var fieldName = body.strings[body.stmtArg1At(id)];
		var valExprId:AstExprId = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		var states = scope.places.asyncFacts;
		if (states != null && fieldName == AsyncPlan.STATE && body.exprKindAt(valExprId) == KIntegerLiteral
			&& taskPlan(body, objExprId) == states.plan)
			states.jump(body.exprArg0At(valExprId), scope);
		var nameSpan = session.keepsCheckedBodies ? body.stmtNameSpanAt(id) : null;
		var objId = bodyTyper.typeColumnarReceiverId(body, objExprId, scope);
		var objType = builder.exprTypeAt(objId);
		switch objType {
			case TInstance(NominalKind.Class, className, args)
				if (assigned == null && args.length == 0 && builder.exprKindAt(objId) != KClassRef
				&& PlatformAbi.field(objType, fieldName) == null
				&& DynamicMethods.declarationById(session, className, fieldName, false) == null
				&& ClassProperties.instanceField(session, objType, fieldName) == null
				&& !session.relations.isStruct(objType)):
				var expected = bodyTyper.fieldType(objType, fieldName, span);
				if (expected != null && !session.relations.isStruct(expected)
					&& !TypeRepresentation.mentionsTypeParameter(expected)) {
					var ownerDecl = session.classForField(className, fieldName);
					var isFinal = false;
					if (ownerDecl != null)
						for (f in ownerDecl.fields)
							if (!f.isStatic && f.name == fieldName) {
								isFinal = f.isFinal;
								break;
							}
					if (!isFinal && ownerDecl != null && ownerDecl.base == null) {
						PropertyWriteRules.rejectInstanceMutation(session, objType, fieldName, span);
						var assignedId = bodyTyper.typeColumnarExpressionId(body, valExprId, scope, expected);
						var assignedType = builder.exprTypeAt(assignedId);
						var valId = bodyTyper.coerceId(assignedId, expected, 'field "$fieldName"',
							DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
						scope.invalidateField(fieldName);
						var objPlace = FlowAnalysis.accessPlaceId(builder, objId, scope, true);
						if (objPlace != null) {
							var fieldPlace = objPlace.field(fieldName, true);
							if (fieldPlace != null) {
								scope.invalidateExpression(fieldPlace);
								scope.refineExpression(fieldPlace, assignmentFlowType(assignedType, expected));
							}
						}
						valId = session.nullSafety.guardLegacyToStrictFieldId(builder, valId, expected, className.name);
						valId = observableStoredId(objType, valId, expected, span);
						var stmtId = builder.emitFieldAssignId(objId, fieldName, valId, span);
						if (session.keepsCheckedBodies)
							SemanticSpans.recordStmtIdent(builder, stmtId,
								nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, fieldName));
						return stmtId;
					}
				}
			default:
		}
		return typeFieldAssignmentOnReceiverId(objId, fieldName, new AstExprRef(body, valExprId), span, scope,
			assigned, null, null, nameSpan);
	}

	function typeFieldAssignmentOnReceiverId(declaredObjectId:TypedExprId, fieldName:String, valueExpr:AstExprRef,
			span:SourceSpan, scope:Scope, assigned:Null<AssignedValue>, ?receiverSpan:SourceSpan,
			?displayName:String, ?nameSpan:SourceSpan):TypedStmtId {
		var builder = b();
		var label = displayName != null ? displayName : fieldName;
		var objectId = TypeParameterMembers.receiverId(session, bodyTyper, builder,
			bodyTyper.writeReceiverId(declaredObjectId, fieldName,
			receiverSpan != null ? receiverSpan : NullSafety.memberSpan(builder.exprSpanAt(declaredObjectId),
			fieldName, span), scope),
			fieldName, span);
		var objectType = builder.exprTypeAt(objectId);
		if (sameType(objectType, TDynamic))
			return dynamicFieldAssignmentId(objectId, fieldName, valueExpr, span, scope, assigned);
		var methodStore = methodAssignmentId(objectId, fieldName, valueExpr, span, scope, assigned, nameSpan);
		if (methodStore != TypedStmtId.NONE)
			return methodStore;
		var propertyWriteId = bodyTyper.accessorPropertyWriteId(objectId, fieldName, valueExpr, span, scope, assigned);
		if (propertyWriteId != TypedExprId.NONE)
			return builder.emitExpressionStmtId(propertyWriteId, span);
		PropertyWriteRules.rejectInstanceMutation(session, objectType, fieldName, span);
		rejectFinalAnonymousFieldMutation(objectType, fieldName, span);
		rejectEnumConstantMutation(objectType, fieldName, span);
		FinalFieldRules.rejectInstanceMutationId(session, builder, objectId, fieldName, span);
		ValuePlaceRules.requireWritableId(session, builder, objectId, span);
		if (builder.exprKindAt(objectId) == KClassRef) {
			var className = builder.stringAt(builder.exprArg0At(objectId));
			var staticField = bodyTyper.findStaticField(className, fieldName, span);
			PropertyWriteRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
			bodyTyper.rejectInlineFieldMutation(staticField.owner, fieldName, span);
			FinalFieldRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
			var assignedId = bodyTyper.typeWrittenId(valueExpr, scope, staticField.type),
				assignedType = builder.exprTypeAt(assignedId),
				valId = storedId(assigned, bodyTyper.coerceId(assignedId, staticField.type, 'field "$label"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)), assignedType);
			return staticStoreId(staticField.owner, fieldName, valId, assignedType, staticField.type, span, scope,
				assigned, nameSpan);
		}
		var platformField = PlatformAbi.field(objectType, fieldName),
			expected = bodyTyper.fieldType(objectType, fieldName, span),
			assignedId = bodyTyper.typeWrittenId(valueExpr, scope, expected),
			assignedType = builder.exprTypeAt(assignedId),
			valId = storedId(assigned, bodyTyper.coerceId(assignedId, expected, 'field "$label"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)), assignedType);
		var setter:Null<String> = platformField == null ? null : platformField.set,
			propertySetter = setter == null ? ClassProperties.instanceAccessorId(session, objectType, fieldName, false,
				builder, objectId, span) : null;
		var statement = if (setter != null) {
			var mark = builder.markExprs();
			builder.pushExpr(objectId);
			builder.pushExpr(valId);
			var start = builder.commitExprs(mark);
			builder.emitExpressionStmtId(builder.emitCallIds(setter, start, 2, TVoid, span), span);
		} else if (propertySetter != null) {
			builder.emitExpressionStmtId(setterStoreId(assigned,
				bodyTyper.propertySetterCallId(objectId, propertySetter, valId, span)), span);
		} else {
			valId = session.nullSafety.guardLegacyToStrictFieldReceiverId(builder, valId, expected, objectType);
			if (expected != null)
				valId = observableStoredId(objectType, valId, expected, span);
			valId = session.representation.storedFieldId(builder, objectType, fieldName, valId, span);
			recordTypedefMutation(session, objectType, fieldName, span);
			var stmtId = builder.emitFieldAssignId(objectId, fieldName, valId, span);
			if (session.keepsCheckedBodies)
				SemanticSpans.recordStmtIdent(builder, stmtId,
					nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, fieldName));
			stmtId;
		};
		if (setter != null) session.invalidateUnknownCall(scope);
		else if (propertySetter != null) session.invalidateSetterEffects(propertySetter, fieldName, scope);
		scope.invalidateField(fieldName);
		var objectPlace = (setter == null
			&& propertySetter == null) ? FlowAnalysis.accessPlaceId(builder, objectId, scope, true) : null;
		if (objectPlace != null) {
			var fieldPlace = objectPlace.field(fieldName, true);
			if (fieldPlace != null) {
				scope.invalidateExpression(fieldPlace);
				scope.refineExpression(fieldPlace, assignmentFlowType(assignedType, expected));
			}
		}
		return statement;
	}

	/**
	 * `valId` as the new value of an `owner` field of type `fieldType`. A write to an Observable's field compares the old value
	 * with the new one by the new value's type, which must then be the field's: a `T` stored in a `Null<T>` field, which the
	 * coercion leaves unwrapped as the two share a representation, is wrapped, so the old value may be null. The writing code
	 * asks for the comparison (`DeclaredConformance.requestObservableChange`), so the program holding the write holds it.
	 */
	function observableStoredId(owner:Null<CompilerType>, valId:TypedExprId, fieldType:CompilerType,
			span:SourceSpan):TypedExprId {
		if (owner == null || !DeclaredConformance.has(session, owner, StdlibNames.OBSERVABLE))
			return valId;
		var builder = b();
		if (fieldType.match(TNullable(_)) && !builder.exprTypeAt(valId).match(TNullable(_) | TNull))
			valId = builder.emitNullableWrapId(valId, fieldType, span);
		DeclaredConformance.requestObservableChange(session, builder.exprTypeAt(valId), span);
		return valId;
	}

	function methodAssignmentId(objectId:TypedExprId, name:String, valueExpr:AstExprRef, span:SourceSpan, scope:Scope,
			assigned:Null<AssignedValue>, ?nameSpan:SourceSpan):TypedStmtId {
		var builder = b();
		var owner = TypeValues.memberOwnerId(builder, objectId),
			isStatic = builder.exprKindAt(objectId) == KClassRef;
		if (owner == null || DynamicMethods.declaration(session, owner, name, isStatic) == null)
			return TypedStmtId.NONE;
		var field = DynamicMethods.resolveForWriteId(session, builder, objectId, name, span);
		if (field == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				"Cannot rebind this method : please use 'dynamic' before method declaration",
				AbstractProperties.nameSpan(span, name, false)));
		var sourceId = bodyTyper.typeWrittenId(valueExpr, scope, field.type),
			sourceType = builder.exprTypeAt(sourceId),
			valId = storedId(assigned, bodyTyper.coerceId(sourceId, field.type, 'field "$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)), sourceType);
		scope.invalidateField(name);
		var setter = field.setter;
		if (setter != null) {
			session.invalidateUnknownCall(scope);
			var callId = bodyTyper.propertySetterCallId(objectId, setter, valId, span);
			return builder.emitExpressionStmtId(assigned == null ? callId : assigned.setterId(builder, callId), span);
		}
		if (isStatic)
			return staticStoreId(DynamicMethods.staticOwner(session, owner), name, valId, sourceType, field.type, span,
				scope, assigned, nameSpan);
		var stmtId = builder.emitFieldAssignId(objectId, name,
			session.representation.boundaryCastId(builder, valId, field.storageType, builder.exprTypeAt(objectId)),
			span);
		if (session.keepsCheckedBodies)
			SemanticSpans.recordStmtIdent(builder, stmtId,
				nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, name));
		return stmtId;
	}

	function staticStoreId(owner:String, name:String, valueId:TypedExprId, assignedType:CompilerType,
			storedType:CompilerType, span:SourceSpan, scope:Scope, assigned:Null<AssignedValue>,
			?nameSpan:SourceSpan):TypedStmtId {
		var builder = b();
		var setterCallId = ClassProperties.writeStaticId(session, bodyTyper, builder, owner, name, valueId, span,
			scope);
		if (setterCallId != TypedExprId.NONE)
			return builder.emitExpressionStmtId(setterStoreId(assigned, setterCallId), span);
		refineStaticStore(scope, owner, name, assignedType, storedType);
		valueId = session.nullSafety.guardLegacyToStrictFieldId(builder, valueId, storedType, owner);
		var stmtId = builder.emitStaticFieldAssignId(owner, name, valueId, span);
		if (session.keepsCheckedBodies)
			SemanticSpans.recordStmtIdent(builder, stmtId,
				nameSpan != null ? nameSpan : SemanticSpans.fallbackIdentSpan(span, name));
		return stmtId;
	}

	/** A store to a static field replaces what earlier null checks said about it, and about anything reached through it. */
	static function refineStaticStore(scope:Scope, owner:String, name:String, assigned:CompilerType,
			stored:CompilerType):Void {
		var place = scope.places.staticField(owner, name, true);
		if (place != null) {
			scope.invalidateExpression(place);
			scope.refineExpression(place, assignmentFlowType(assigned, stored));
		}
	}

	static function assignmentFlowType(source:CompilerType, stored:CompilerType):CompilerType
		return switch source {
			case TNull, TNullable(_), TDynamic: stored;
			default: switch stored {
					case TNullable(element): element;
					default: stored;
				}
		};

	static function sameType(left:CompilerType, right:CompilerType):Bool
		return TypeRelations.equals(left, right);

	public function typeColumnarTry(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var builder = b(),
			typedCatches:Array<TypedBodyCatch> = [],
			catchScopes:Array<Scope> = [],
			tryScope = Scope.open(scope),
			exceptionalInvalidations = tryScope.trackInvalidations(),
			span = body.stmtSpanAt(id);
		var tryMark = builder.markStmts();
		bodyTyper.typeColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), tryScope, result);
		var tryCount = builder.stmtStack.length - tryMark;
		var tryStart = builder.commitStmts(tryMark);
		var meta = body.stmtArg2At(id);
		if (meta >= 0) {
			var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
			var coldData = body.cold;
			var catchTable = coldData == null ? null : coldData.catches;
			if (catchTable != null)
				for (i in 0...cCount) {
					var c = catchTable[cStart + i];
					var cSpan = body.extraSpanAt(c.span);
					var loweredCatchType = bodyTyper.lowerType(body.typeAt(c.type), cSpan);
					switch loweredCatchType {
						case _ if (TypeRelations.catchesEveryValue(loweredCatchType)):
							if (i != cCount - 1)
								fail(DiagnosticCode.NATIVE_OR_CATCH,
									'${loweredCatchType.match(TDynamic) ? "Dynamic" : "Any"} catch must be the final catch clause',
									cSpan);
							// Strict code only, as W1009: code that is not strict keeps to Haxe's `catch (e:Dynamic)`.
							if (loweredCatchType.match(TDynamic) && session.nullSafety.isStrictContext())
								session.warn(new Diagnostic(DiagnosticCode.CATCH_DYNAMIC,
									"Catching Dynamic; catch Exception instead (Exception catches every thrown value, wrapping non-exceptions in ValueException)",
									cSpan, Warning));
						case TInt, TFloat, TBool, TString:
						case TInstance(kind, _, arguments):
							if (ValueText.of(kind) != "class" && ValueText.of(kind) != "interface"
								&& ValueText.of(kind) != "enum")
								fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported catch binding type", cSpan);
							if (arguments.length != 0)
								fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported generic catch binding type", cSpan);
						default:
							fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported catch binding type", cSpan);
					}
					var catchScope = Scope.open(scope);
					catchScope.applyInvalidations(exceptionalInvalidations);
					catchScopes.push(catchScope);
					var caught = catchScope.define(body.strings[c.name], loweredCatchType,
						body.extraSpanAt(c.nameSpan));
					bodyTyper.bindCell(caught, loweredCatchType);
					var subject = catchSubject(loweredCatchType);
					var cMark = builder.markStmts();
					bodyTyper.typeColumnarBlock(body, c.stmtsStart, c.stmtsCount, catchScope, result);
					var cCountTyped = builder.stmtStack.length - cMark;
					var cStartTyped = builder.commitStmts(cMark);
					typedCatches.push(builder.makeCatch(caught.local, loweredCatchType, subject, cStartTyped,
						cCountTyped, cSpan));
				}
		}
		var continuing:Array<Scope> = [];
		if (!alwaysExitsPool(tryStart, tryCount))
			continuing.push(tryScope);
		for (i in 0...typedCatches.length)
			if (!alwaysExitsPool(typedCatches[i].stmtsStart, typedCatches[i].stmtsCount))
				continuing.push(catchScopes[i]);
		scope.join(continuing);
		return builder.emitTry(tryStart, tryCount, typedCatches, span);
	}

	/**
		What a catch of `type` tests: the thrown value for Dynamic or Any, else what haxe.Exception's catch helpers make of it. A module
		with a typed catch depends on haxe.Exception whenever the standard library has it (DependencyScanner); without one no
		thrown value is an exception, so a catch of another type tests the thrown value itself.
	 **/
	function catchSubject(type:CompilerType):TypedCatchSubject {
		if (TypeRelations.catchesEveryValue(type))
			return Thrown;
		if (session.declarations.inheritance.project(type, StdlibNames.EXCEPTION) != null)
			return Caught;
		return session.declarations.classes.exists(StdlibNames.EXCEPTION) ? Unwrapped : Thrown;
	}

	public function typeColumnarIf(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var span = body.stmtSpanAt(id);
		var builder = b(),
			condId = ConversionResolver.boolValueId(bodyTyper.typeColumnarExpressionId(body, body.stmtArg0At(id),
				scope),
				bodyTyper, Condition("if"));
		if (!TypeRelations.equals(builder.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "If condition must be Bool", span);
		var thenStart:Int, thenCount:Int, elseStartSrc:Int, elseCountSrc:Int;
		var arg2 = body.stmtArg2At(id);
		if (arg2 >= 0) {
			thenStart = body.stmtArg1At(id);
			thenCount = arg2;
			elseStartSrc = 0;
			elseCountSrc = 0;
		} else {
			var meta = body.stmtArg1At(id);
			thenStart = body.poolAt(meta);
			thenCount = body.poolAt(meta + 1);
			elseStartSrc = body.poolAt(meta + 2);
			elseCountSrc = body.poolAt(meta + 3);
		}
		var thenScope = FlowAnalysis.narrowedScopeId(scope, builder, condId, true, session),
			elseScope = FlowAnalysis.narrowedScopeId(scope, builder, condId, false, session),
			mark = session.checkpoint(),
			thenMark = builder.markStmts(),
			thenFailure:Null<CompileError> = null;
		try
			bodyTyper.typeColumnarBlock(body, thenStart, thenCount, thenScope, result)
		catch (error:CompileError) {
			if (error is DeclarationTypeTable.DeclarationCycle)
				throw error;
			session.rewind(mark);
			builder.truncateStmts(thenMark);
			thenFailure = error;
		}
		var thenTypedCount = builder.stmtStack.length - thenMark;
		var thenTypedStart = builder.commitStmts(thenMark);
		var elseMark = builder.markStmts();
		try
			bodyTyper.typeColumnarBlock(body, elseStartSrc, elseCountSrc, elseScope, result)
		catch (error:CompileError) {
			builder.truncateStmts(elseMark);
			if (thenFailure == null || (error is DeclarationTypeTable.DeclarationCycle))
				throw error;
			throw new CompileError(thenFailure.diagnostic, thenFailure.diagnostics.slice(1).concat(error.diagnostics));
		}
		var elseTypedCount = builder.stmtStack.length - elseMark;
		var elseTypedStart = builder.commitStmts(elseMark);
		if (thenFailure != null)
			throw thenFailure;
		var elseCanRun = !(builder.exprKindAt(condId) == KBoolLiteral && builder.exprArg0At(condId) != 0);
		var continuing:Array<Scope> = [];
		if (!alwaysExitsPool(thenTypedStart, thenTypedCount))
			continuing.push(thenScope);
		if (elseCanRun && (elseCountSrc == 0 || !alwaysExitsPool(elseTypedStart, elseTypedCount)))
			continuing.push(elseScope);
		scope.join(continuing);
		if (elseCountSrc == 0 && elseCanRun && alwaysExitsPool(thenTypedStart, thenTypedCount))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session);
		return builder.emitIfId(condId, thenTypedStart, thenTypedCount, elseTypedStart, elseTypedCount, span);
	}

	public function typeColumnarWhile(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var predId:AstExprId = body.stmtArg0At(id);
		var bodyStartSrc = body.stmtArg1At(id), bodyCountSrc = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, predId, null, span);
		var builder = b(),
			condId = ConversionResolver.boolValueId(bodyTyper.typeColumnarExpressionId(body, predId, scope), bodyTyper,
				Condition("while"));
		if (!TypeRelations.equals(builder.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "While condition must be Bool", span);
		var context = session.currentContext;
		context.loopDepth++;
		var bodyMark = builder.markStmts();
		bodyTyper.typeColumnarBlock(body, bodyStartSrc, bodyCountSrc,
			FlowAnalysis.narrowedScopeId(scope, builder, condId, true, session), result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		if (!AstScan.breaksOutColumnar(body, bodyStartSrc, bodyCountSrc))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session);
		return builder.emitWhileId(condId, bodyStart, bodyCount, span);
	}

	public function typeColumnarDoWhile(body:AstBody, id:AstStmtId, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		var predId:AstExprId = body.stmtArg0At(id);
		var bodyStartSrc = body.stmtArg1At(id), bodyCountSrc = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, predId, null, span);
		var builder = b(), bodyScope = Scope.open(scope), context = session.currentContext;
		context.loopDepth++;
		var bodyMark = builder.markStmts();
		bodyTyper.typeColumnarBlock(body, bodyStartSrc, bodyCountSrc, bodyScope, result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		var condId = ConversionResolver.boolValueId(bodyTyper.typeColumnarExpressionId(body, predId, bodyScope),
			bodyTyper, Condition("while"));
		if (!TypeRelations.equals(builder.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "Do-while condition must be Bool", span);
		if (!AstScan.breaksOutColumnar(body, bodyStartSrc, bodyCountSrc)
			&& !AstScan.continuesOutColumnar(body, bodyStartSrc, bodyCountSrc))
			scope.join([bodyScope]);
		if (!AstScan.breaksOutColumnar(body, bodyStartSrc, bodyCountSrc))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session);
		return builder.emitDoWhileId(bodyStart, bodyCount, condId, span);
	}

	public function typeColumnarForIn(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var builder = b();
		var iterExprId:AstExprId = body.stmtArg0At(id);
		var meta = body.stmtArg1At(id);
		var name = body.strings[body.poolAt(meta)];
		var valNameId = body.poolAt(meta + 1);
		var valueName:Null<String> = valNameId < 0 ? null : body.strings[valNameId];
		var keySpan = body.extraSpanAt(body.poolAt(meta + 2));
		var valSpanId = body.poolAt(meta + 3);
		var valueSpan:Null<SourceSpan> = valSpanId < 0 ? null : body.extraSpanAt(valSpanId);
		var bodyStartSrc = body.poolAt(meta + 4), bodyCountSrc = body.poolAt(meta + 5);
		var span = body.stmtSpanAt(id);
		if (valueName == null) {
			var fused = compiler.types.typing.calls.IteratorChainFusion.tryForInId(cast(bodyTyper, BodyTyper), body,
				iterExprId, name, keySpan, bodyStartSrc, bodyCountSrc, span, scope, result,
				typedIterable -> typeForInOnTypedId(typedIterable, name, valueName, iterExprId, body, bodyStartSrc,
				bodyCountSrc, span, keySpan, valueSpan, scope, result));
			if (fused != TypedStmtId.NONE)
				return fused;
			var iterId = bodyTyper.typeColumnarExpressionId(body, iterExprId, scope);
			var iterType = builder.exprTypeAt(iterId);
			var hasMapKey = builder.exprMapKeySourceAt(iterId) != compiler.types.TypedBody.TypedExprId.NONE;
			if (!hasMapKey) {
				var binding = scope.typedBindingId(builder, iterId);
				if (binding != null && scope.mapKeySourceOf(binding) != TypedExprId.NONE)
					hasMapKey = true;
			}
			switch iterType {
				case TArray(elem) if (!hasMapKey):
					session.nullSafety.checkIterableId(builder, iterId);
					LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, AstExprId.NONE, [name],
						span);
					var loopScope = Scope.open(scope),
						keyBinding = loopScope.define(name, elem, keySpan);
					bodyTyper.bindCell(keyBinding, elem);
					var context = session.currentContext;
					context.loopDepth++;
					var bodyMark = builder.markStmts();
					bodyTyper.typeColumnarBlock(body, bodyStartSrc, bodyCountSrc, loopScope, result);
					var bodyCount = builder.stmtStack.length - bodyMark;
					var bodyStart = builder.commitStmts(bodyMark);
					context.loopDepth--;
					return builder.emitForInId(keyBinding.local, null, iterId, bodyStart, bodyCount, span);
				case TIterator(elem) if (builder.exprKindAt(iterId) == KRange):
					session.nullSafety.checkIterableId(builder, iterId);
					LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, AstExprId.NONE, [name],
						span);
					var loopScope = Scope.open(scope),
						keyBinding = loopScope.define(name, elem, keySpan);
					bodyTyper.bindCell(keyBinding, elem);
					var context = session.currentContext;
					context.loopDepth++;
					var bodyMark = builder.markStmts();
					bodyTyper.typeColumnarBlock(body, bodyStartSrc, bodyCountSrc, loopScope, result);
					var bodyCount = builder.stmtStack.length - bodyMark;
					var bodyStart = builder.commitStmts(bodyMark);
					context.loopDepth--;
					return builder.emitForInId(keyBinding.local, null, iterId, bodyStart, bodyCount, span);
				default:
			}
			return typeForInOnTypedId(iterId, name, valueName, iterExprId, body, bodyStartSrc, bodyCountSrc, span,
				keySpan, valueSpan, scope, result);
		}
		return typeForInOnTypedId(bodyTyper.typeColumnarExpressionId(body, iterExprId, scope), name, valueName,
			iterExprId, body, bodyStartSrc, bodyCountSrc, span, keySpan, valueSpan, scope, result);
	}

	/**
	 * A for-in loop over `declaredIterableId`, the typed `iterExprId` of `body`, whose statements are the block of
	 * `body` at `[start, start + count)`.
	 */
	function typeForInOnTypedId(declaredIterableId:TypedExprId, name:String, valueName:Null<String>,
			iterExprId:AstExprId, body:AstBody, start:Int, count:Int, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var builder = b();
		var typedIterableId = BodyTyper.unwrapNullableId(builder, TypeParameterMembers.iterableViewId(session,
			bodyTyper, builder, declaredIterableId, valueName != null), session.relations);
		session.nullSafety.checkIterableId(builder, declaredIterableId);
		var typedIterableType = builder.exprTypeAt(typedIterableId);
		if (valueName == null && IterationProtocol.indexed(typedIterableType)) {
			var held = session.numberedTemporary("__haxeon_span"),
				index = session.temporaryName("__haxeon_index"),
				loopBody:Array<AstStatement> = [
					VarDeclaration(name, null, Index(TemporaryVariable(held, span),
						DeclaredVariable(index, span.start, span), span), span, keySpan, true)
				];
			for (statement in body.decodeBlock(start, count))
				loopBody.push(statement);
			return bodyTyper.typeBuiltStatement(If(BoolLiteral(true, span), [
				TemporaryDeclaration(held, null, body.decodeExpression(iterExprId), span),
				ForIn(index, null, ExpressionTyper.indexRange(held, span), loopBody, span, span, null)
			], [], span), scope, result);
		}
		// Haxe iterates an abstract through the `iterator()` or `keyValueIterator()` it declares: the loop runs over that call.
		var declared = IterationProtocol.declaredBy(session.declarations, typedIterableType, valueName != null);
		if (declared != null)
			return bodyTyper.typeBuiltStatement(ForIn(name, valueName,
				MethodCall(body.decodeExpression(iterExprId), declared, [], span),
				body.decodeBlock(start, count), span, keySpan, valueSpan), scope, result);
		if (IterationProtocol.structuralIterator(typedIterableType))
			IterationProtocol.invalidateEffects(session, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, typedIterableType, "iterator");
		if (forwardedArray != null) {
			typedIterableId = session.representation.boundaryCastId(builder, typedIterableId, forwardedArray);
			typedIterableType = builder.exprTypeAt(typedIterableId);
		}
		var forwardedMap = AbstractForwarding.mapStorage(session, typedIterableType,
			valueName == null ? "iterator" : "keyValueIterator");
		if (forwardedMap != null) {
			typedIterableId = session.representation.boundaryCastId(builder, typedIterableId, forwardedMap);
			typedIterableType = builder.exprTypeAt(typedIterableId);
		}
		// Haxe iterates any class instance or structure through its `iterator()` method.
		if (valueName == null
			&& IterationProtocol.structuralIterator(typedIterableType)
			&& IterationProtocol.method(session.declarations, typedIterableType, "iterator") != null) {
			typedIterableId = BodyTyper.unwrapNullableId(builder,
				IterationProtocol.callId(session, builder, typedIterableId, "iterator"), session.relations);
			typedIterableType = builder.exprTypeAt(typedIterableId);
		}
		// `for (index => element in array)` is a loop over the indices that binds each element.
		if (valueName != null)
			switch typedIterableType {
				case TArray(_):
					var array = session.numberedTemporary("__haxeon_array"),
						loopBody:Array<AstStatement> = [
							VarDeclaration(valueName, null, Index(TemporaryVariable(array, span),
								DeclaredVariable(name, keySpan.start, span), span), span,
								BindingWalker.valuePosition(valueSpan, span), true)
						];
					for (statement in body.decodeBlock(start, count))
						loopBody.push(statement);
					return bodyTyper.typeBuiltStatement(If(BoolLiteral(true, span), [
						TemporaryDeclaration(array, null, body.decodeExpression(iterExprId), span),
						ForIn(name, null,
							Range(IntegerLiteral(0, span), Member(TemporaryVariable(array, span), "length",
							span), span), loopBody, span, keySpan, null)
					], [], span), scope, result);
				case TMap(_, _):
				case type if (IterationProtocol.structuralIterator(type) || type.match(TIterator(_))):
					return typeKeyValueForInOf(name, keySpan, valueName, BindingWalker.valuePosition(valueSpan, span),
						body.decodeExpression(iterExprId), typedIterableType, builder.exprSpanAt(typedIterableId),
						body.decodeBlock(start, count), span, scope, result);
				default:
			}
		typedIterableId = BuiltinMethodCalls.iterationParameterSourceId(builder, typedIterableId, scope);
		typedIterableType = builder.exprTypeAt(typedIterableId);
		var originalIterableId = typedIterableId,
			walk = BuiltinMethodCalls.mapLoopSourceId(builder, typedIterableId, valueName);
		LoopFlow.enterColumnar(session, scope, body, start, count, AstExprId.NONE,
			valueName == null ? [name] : [name, valueName], span);
		var element:CompilerType = if (walk != null) switch builder.exprTypeAt(walk.mapId) {
			case TMap(key, value):
				DeclaredConformance.requireMapRuntime(session, key, value, span);
				walk.bindsKey ? key : value;
			default: throw new InternalError("A map loop walks a map");
		} else switch typedIterableType {
			case TArray(element): element;
			case TIterator(element): element;
			case TRange: TInt;
			default:
				var item = valueName == null ? IterationProtocol.element(session.declarations, typedIterableType,
					false) : null;
				if (item == null)
					fail(DiagnosticCode.INDEX_OR_ITERATION,
						"For-in requires an iterable or an iterator with hasNext():Bool and next()", span);
				item;
		};
		var loopScope = Scope.open(scope);
		var keyBinding = loopScope.define(name, element, keySpan),
			valueBinding:Null<LocalBinding> = null;
		bodyTyper.bindCell(keyBinding, element);
		// The body may remove an entry and read it again, so what is known of the entries holds only when it removes none.
		if (valueName == null && !AstScan.mayRemoveMapEntriesColumnar(body, start, count, AstExprId.NONE, name)) {
			var mapId = BuiltinMethodCalls.mapKeyIteratorSourceId(builder, originalIterableId);
			if (mapId == TypedExprId.NONE)
				mapId = FlowAnalysis.mapKeySourceId(builder, originalIterableId, scope);
			if (mapId != TypedExprId.NONE) {
				var keyId = builder.emitLocal(keyBinding.local, element, span),
					entry = FlowAnalysis.mapEntryPlaceId(builder, mapId, keyId, scope, true);
				if (entry != null)
					switch builder.exprTypeAt(mapId) {
						case TMap(_, value):
							loopScope.refineExpression(entry, value,
								FlowAnalysis.entryFactsSurviveCallsId(scope, builder, mapId, keyId));
						default:
					}
			}
		}
		if (valueName != null)
			switch builder.exprTypeAt(originalIterableId) {
				case TMap(_, value):
					valueBinding = loopScope.define(valueName, value, BindingWalker.valuePosition(valueSpan, span));
					bodyTyper.bindCell(valueBinding, value);
				default:
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Key/value for-in requires a Map", span);
			}
		var context = session.currentContext;
		context.loopDepth++;
		var bodyMark = builder.markStmts();
		bodyTyper.typeColumnarBlock(body, start, count, loopScope, result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		var valueLocal:Null<TypedLocal> = valueBinding == null ? null : valueBinding.local;
		if (IterationProtocol.structuralIterator(typedIterableType)) {
			var held = new TypedLocal(session.temporaryName("$for-iterator:"));
			var receiverId = builder.emitLocal(held, typedIterableType, span);
			var hasNextId = IterationProtocol.callId(session, builder, receiverId, "hasNext");
			var nextId = IterationProtocol.callId(session, builder, receiverId, "next");
			var loopMark = builder.markStmts();
			builder.pushStmt(builder.emitVarId(keyBinding.local, nextId, span));
			for (i in 0...bodyCount)
				builder.pushStmt(builder.poolAt(bodyStart + i));
			var loopCount = builder.stmtStack.length - loopMark;
			var loopStart = builder.commitStmts(loopMark);
			var ifMark = builder.markStmts();
			builder.pushStmt(builder.emitVarId(held, typedIterableId, span));
			builder.pushStmt(builder.emitWhileId(hasNextId, loopStart, loopCount, span));
			var ifCount = builder.stmtStack.length - ifMark;
			var ifStart = builder.commitStmts(ifMark);
			return builder.emitIfId(builder.emitBoolLiteral(true, TBool, span), ifStart, ifCount, 0, 0, span);
		}
		if (walk != null)
			return builder.emitForInId(walk.bindsKey ? keyBinding.local : null,
				walk.bindsKey ? valueLocal : keyBinding.local, walk.mapId, bodyStart, bodyCount, span);
		return builder.emitForInId(keyBinding.local, null, typedIterableId, bodyStart, bodyCount, span);
	}

	/**
	 * `for (key => value in iterable)` over anything but an array or a map, as Haxe types it: a loop over the entries of
	 * `keyValueSource`, each `next()` giving the `key` and `value` fields the loop binds afresh for every step.
	 */
	function typeKeyValueForInOf(name:String, keySpan:SourceSpan, valueName:String, valueSpan:SourceSpan,
			iterable:AstExpression, iterableType:CompilerType, iterableSpan:SourceSpan,
			body:Array<AstStatement>, span:SourceSpan, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var iterator = session.numberedTemporary("__haxeon_key_value_iterator"),
			entry = session.numberedTemporary("__haxeon_key_value_entry"),
			step:Array<AstStatement> = [
				TemporaryDeclaration(entry, null, MethodCall(TemporaryVariable(iterator, span), "next", [], span),
					span),
				VarDeclaration(name, null, Member(TemporaryVariable(entry, span), "key", span), span, keySpan, true),
				VarDeclaration(valueName, null, Member(TemporaryVariable(entry, span), "value", span), span, valueSpan,
					true)
			];
		for (statement in body)
			step.push(statement);
		return bodyTyper.typeBuiltStatement(If(BoolLiteral(true, span), [
			TemporaryDeclaration(iterator, null,
				keyValueSourceOf(session, iterable, iterableType, iterableSpan, span), span),
			While(MethodCall(TemporaryVariable(iterator, span), "hasNext", [], span), step, span)
		], [], span), scope, result);
	}

	/**
	 * The iterator a key-value loop over `iterable` (typed as `typedIterable`, neither an array nor a map) reads its entries from,
	 * as Haxe finds it: the value's `keyValueIterator()`, else the value itself when it is an iterator. Its entries must have
	 * `key` and `value` fields; Haxe reports a missing one at the iterated expression (`Int has no field key`).
	 */
	public static function keyValueSourceOf(session:TypingSession, iterable:AstExpression, type:CompilerType,
			iterableSpan:SourceSpan, span:SourceSpan):AstExpression {
		var declarations = session.declarations;
		var iteratorType = IterationProtocol.result(declarations, type, "keyValueIterator");
		var entryType = IterationProtocol.element(declarations, iteratorType ?? type, false);
		if (entryType == null)
			throw MissingMember.field(MissingMember.haxeType(type), "keyValueIterator", iterableSpan);
		for (field in ["key", "value"])
			if (!entryType.match(TDynamic) && IterationProtocol.method(declarations, entryType, field) == null)
				throw MissingMember.field(MissingMember.haxeType(entryType), field, iterableSpan);
		return iteratorType == null ? iterable : MethodCall(iterable, "keyValueIterator", [], span);
	}

	/**
	 * Whether the pattern `id` has a part that `ExtractorPatterns` or `StructurePatterns` rewrites: an extractor, a structure,
	 * or an array pattern that is an array's element (`inArray`), such as a tuple column a structure switch reads.
	 */
	static function hasSpecialPatternColumnar(body:AstBody, id:AstExprId, inArray:Bool):Bool {
		return switch body.exprKindAt(id) {
			case KExtractor | KObjectLiteral | KIsType: true;
			case KCapture: hasSpecialPatternColumnar(body, body.exprArg1At(id), inArray);
			case KOr: hasSpecialPatternColumnar(body, body.exprArg0At(id), inArray)
				|| hasSpecialPatternColumnar(body, body.exprArg1At(id), inArray);
			case KCall:
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					if (hasSpecialPatternColumnar(body, body.poolAt(start + i), false))
						return true;
				false;
			case KMethodCall:
				var meta = body.exprAuxAt(id);
				if (meta >= 0)
					for (i in 0...body.poolAt(meta + 1))
						if (hasSpecialPatternColumnar(body, body.poolAt(body.poolAt(meta) + i), false))
							return true;
				false;
			case KArrayLiteral:
				if (inArray)
					return true;
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (hasSpecialPatternColumnar(body, body.poolAt(start + i), true))
						return true;
				false;
			default: false;
		};
	}

	/**
	 * Whether a case of the switch statement `id` has an extractor or a structure pattern, which match as the switches they
	 * are rewritten to (`ExtractorPatterns`, `StructurePatterns`).
	 */
	public static function hasSpecialPatterns(body:AstBody, id:AstStmtId):Bool {
		var meta = body.stmtArg1At(id);
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var coldData = body.cold;
		var caseTable = coldData == null ? null : coldData.switchCases;
		if (caseTable != null)
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				for (j in 0...sc.patternsCount)
					if (hasSpecialPatternColumnar(body, body.poolAt(sc.patternsStart + j), false))
						return true;
			}
		return false;
	}

	/** The plan of the `async` body whose task `id` reads, or null when it reads none. */
	static function taskPlan(body:AstBody, id:AstExprId):Null<AsyncPlan>
		return body.exprKindAt(id) == KTemporaryVariable ? body.decodeTemporaryAt(body.exprArg0At(id)).asyncPlan : null;

	/** What flow analysis carries between the cases of the `switch` over `subject`, when they are the states of an `async` body. */
	static function asyncStates(body:AstBody, subject:AstExprId, scope:Scope):Null<AsyncFacts> {
		var plan = body.exprKindAt(subject) == KMember
			&& body.strings[body.exprArg1At(subject)] == AsyncPlan.STATE
			? taskPlan(body, body.exprArg0At(subject)) : null;
		if (plan == null)
			return null;
		var known = scope.places.asyncFacts;
		if (known == null)
			scope.places.asyncFacts = known = new AsyncFacts(plan);
		return known;
	}

	public function typeColumnarSwitch(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var meta = body.stmtArg1At(id);
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var coldData = body.cold;
		var caseTable = coldData == null ? null : coldData.switchCases;
		var subjectId:AstExprId = body.stmtArg0At(id);
		var span = body.stmtSpanAt(id);
		var hasDefault = body.stmtArg2At(id) != 0;
		var builder = b();
		var typedSubjectId:TypedExprId;
		if (body.exprKindAt(subjectId) == KArrayLiteral) {
			var decodedSubject = body.decodeExpression(subjectId);
			var tupleElements = TupleSwitch.subjectElements(decodedSubject);
			typedSubjectId = tupleElements == null ? bodyTyper.typeColumnarExpressionId(body, subjectId,
				scope) : TupleSwitch.typeSubjectId(bodyTyper, tupleElements, span, scope);
		} else {
			typedSubjectId = bodyTyper.typeColumnarExpressionId(body, subjectId, scope);
		}
		var typedSubjectType = builder.exprTypeAt(typedSubjectId),
			tupleTypes = TupleSwitch.elementTypesId(builder, typedSubjectId),
			constantType = bodyTyper.switchConstantType(typedSubjectType);
		var wholeValue = false;
		var decodedPatterns:Array<Array<AstExpression>> = [];
		if (caseTable != null)
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				decodedPatterns.push(body.decodeExpressions(sc.patternsStart, sc.patternsCount));
			}
		if (tupleTypes == null && constantType == null && !isArraySwitchable(typedSubjectType)
			&& !BodyTyper.isEnum(typedSubjectType)) {
			var allPatterns:Array<AstExpression> = [];
			for (ps in decodedPatterns)
				for (p in ps)
					allPatterns.push(p);
			if (!TupleSwitch.wholeValueCases(allPatterns))
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Switch requires an Int, String, Bool, array, or enum value",
					builder.exprSpanAt(typedSubjectId));
			typedSubjectId = TupleSwitch.wholeValueId(builder, typedSubjectId);
			typedSubjectType = builder.exprTypeAt(typedSubjectId);
			wholeValue = true;
			tupleTypes = TupleSwitch.elementTypesId(builder, typedSubjectId);
			for (i in 0...decodedPatterns.length)
				decodedPatterns[i] = [for (p in decodedPatterns[i]) TupleSwitch.wholeValuePattern(p)];
		}
		var states = asyncStates(body, subjectId, scope);
		var typedCases:Array<{arms:Array<SwitchArmId>}> = [],
			builtCases:Array<TypedBodySwitchCase> = [],
			caseScopes:Array<Scope> = [],
			seenCases:Map<String, Bool> = [],
			caseTyper = new SwitchCaseTyper(bodyTyper);
		if (caseTable != null)
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				var caseScope = Scope.open(scope),
					matches = caseTyper.typePatterns(decodedPatterns[i], body.extraSpanAt(sc.span), typedSubjectId,
						tupleTypes, constantType, scope, caseScope, sc.guardExpr != AstExprId.NONE, seenCases);
				var typedGuardId:TypedExprId = TypedExprId.NONE;
				if (sc.guardExpr != AstExprId.NONE) {
					typedGuardId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, sc.guardExpr, caseScope),
						TBool, "switch guard", DiagnosticCode.TYPE_CONSTRAINT, Condition("if"));
					caseScope = FlowAnalysis.narrowedScopeId(caseScope, builder, typedGuardId, true,
						session);
				}
				if (states != null)
					switch decodedPatterns[i][0] {
						case IntegerLiteral(state, _): states.enter(state, caseScope);
						default:
					}
				var cMark = builder.markStmts();
				bodyTyper.typeColumnarBlock(body, sc.stmtsStart, sc.stmtsCount, caseScope, result);
				var cCountTyped = builder.stmtStack.length - cMark;
				var cStartTyped = builder.commitStmts(cMark);
				caseScopes.push(caseScope);
				var arms = [for (match in matches) SwitchCaseTyper.arm(match, typedGuardId)];
				typedCases.push({arms: arms});
				builtCases.push(builder.makeSwitchCaseIds(arms, cStartTyped, cCountTyped));
			}
		if (tupleTypes != null && !hasDefault) {
			var arms = [for (typedCase in typedCases) for (arm in typedCase.arms) arm],
				unmatched = TupleSwitch.unmatched(session, bodyTyper, tupleTypes, arms, true);
			if (unmatched == null)
				unmatched = SwitchNullCoverage.tupleWitness(session, bodyTyper, tupleTypes, arms);
			if (unmatched != null)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					TupleSwitch.missingCases(unmatched, bodyTyper.structureSwitchColumns(span), wholeValue), span);
			if (TupleSwitch.unmatched(session, bodyTyper, tupleTypes, arms) != null)
				hasDefault = true;
		}
		if (BodyTyper.isEnum(typedSubjectType) && !hasDefault && !seenCases.exists("$catchall")) {
			var enumId = BodyTyper.enumId(typedSubjectType);
			var missing:Array<String> = [],
				coverageCases:Array<SwitchCoverageCaseId> =
					[for (switchCase in typedCases) for (arm in switchCase.arms)
					{
						constructorIndex: arm.constructorIndex,
						subjectBinding: arm.subjectBinding,
						isCatchAll: arm.isCatchAll,
						guarded: arm.guardId != TypedExprId.NONE,
						predicates: arm.predicates
					}];
			if (enumId != null && session.enumDecls.existsById(enumId.symbol)) {
				var enumName = enumId.name,
					enumDecl = session.enumDecls.getById(enumId.symbol);
				for (index in 0...enumDecl.cases.length)
					if (!seenCases.exists('enum:$enumName:$index')
						&& !bodyTyper.enumCaseCoveredId(builder, typedSubjectType, index, coverageCases))
						missing.push(enumDecl.cases[index].name);
			}
			if (missing.length == 0) {
				var nullWitness = SwitchNullCoverage.witness(session, bodyTyper, typedSubjectType,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
				if (nullWitness != null)
					missing.push(nullWitness);
			}
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Enum switch is missing cases: ${missing.join(", ")}',
					span);
		}
		if (isBoolSwitch(typedSubjectType) && !hasDefault && !seenCases.exists("$catchall")) {
			var missing = [for (value in ["true", "false"]) if (!seenCases.exists('bool:$value')) value];
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Bool switch is missing cases: ${missing.join(", ")}',
					span);
		}
		var unmatchedEnumAbstractId:TypedExprId = TypedExprId.NONE;
		if (!hasDefault && !seenCases.exists("$catchall")) {
			var values = bodyTyper.closedEnumAbstractValues(typedSubjectType);
			if (values != null) {
				var missing =
					[for (value in values) if (value.key != "null" && !seenCases.exists(value.key)) value.name];
				if (missing.length > 0)
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						bodyTyper.missingEnumAbstractValues(typedSubjectType, missing), span);
				unmatchedEnumAbstractId = bodyTyper.unmatchedValueId(typedSubjectType, span);
				var nullArm = SwitchNullCoverage.nullAccessArmId(builder, typedSubjectType, seenCases, span);
				if (nullArm != null) {
					var nullMark = builder.markStmts();
					builder.pushStmt(builder.emitThrowId(SwitchNullCoverage.nullAccessId(builder, span), span));
					var nullStart = builder.commitStmts(nullMark);
					typedCases.push({arms: [nullArm]});
					builtCases.push(builder.makeSwitchCaseIds([nullArm], nullStart, 1));
					caseScopes.push(Scope.open(scope));
				}
			}
		}
		var defaultScope = Scope.open(scope),
			defMark = builder.markStmts(),
			continuing:Array<Scope> = [];
		bodyTyper.typeColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), defaultScope, result);
		var defCount = builder.stmtStack.length - defMark;
		var defStart = builder.commitStmts(defMark);
		if (unmatchedEnumAbstractId != TypedExprId.NONE) {
			var unmMark = builder.markStmts();
			builder.pushStmt(builder.emitThrowId(unmatchedEnumAbstractId, span));
			defStart = builder.commitStmts(unmMark);
			defCount = 1;
			hasDefault = true;
		}
		for (i in 0...builtCases.length)
			if (!alwaysExitsPool(builtCases[i].stmtsStart, builtCases[i].stmtsCount))
				continuing.push(caseScopes[i]);
		if (hasDefault) {
			if (!alwaysExitsPool(defStart, defCount))
				continuing.push(defaultScope);
		} else if (tupleTypes == null && !bodyTyper.exhaustiveSwitchArmsId(builder, typedSubjectType, typedCases))
			continuing.push(scope);
		scope.join(continuing);
		return builder.emitSwitchId(typedSubjectId, builtCases, defStart, defCount, hasDefault, span);
	}

	static function isArraySwitchable(type:CompilerType):Bool
		return switch type {
			case TArray(_): true;
			default: false;
		};

	static function isBoolSwitch(type:CompilerType):Bool
		return switch type {
			case TBool | TNullable(TBool): true;
			default: false;
		};

	/**
	 * Records a `std.Result` (or `Null<std.Result>`) discarded in statement or contextual-void position as a
	 * `discarded-result` lint fact.
	 */
	public static function recordDiscardedResult(session:TypingSession, rawType:CompilerType, span:SourceSpan):Void {
		if (session.currentContext == null || session.currentContext.generatedDepth != 0
			|| span.generatedReason != null)
			return;
		var type = compiler.types.Monomorphs.follow(rawType);
		var inner = switch type {
			case TNullable(element): compiler.types.Monomorphs.follow(element);
			default: type;
		};
		switch inner {
			case TInstance(NominalKind.Enum, id, _)
				if (id.name == StdlibNames.RESULT || id.name == "std.result.Result"):
				session.output.records.lintFacts().discardedResults.push({
					span: span,
					typeName: MissingMember.haxeType(type),
					unit: session.currentContext.name
				});
			default:
		}
	}

	/**
	 * Records an in-place field mutation on an anonymous structural type (`TAnonymous`) as a `no-typedef-mutation` lint fact.
	 */
	public static function recordTypedefMutation(session:TypingSession, objectType:CompilerType, fieldName:String,
			span:SourceSpan):Void {
		if (session.currentContext == null || session.currentContext.generatedDepth != 0)
			return;
		switch TypeRelations.abstractRepresentation(Monomorphs.follow(objectType)) {
			case TAnonymous(name, _):
				session.output.records.lintFacts().typedefMutations.push({
					span: span,
					typeName: name,
					field: fieldName,
					unit: session.currentContext.name
				});
			default:
		}
	}

	static function rejectFinalAnonymousFieldMutation(type:CompilerType, name:String, span:SourceSpan):Void {
		var field = StructureProperties.find(type, name);
		if (field != null)
			StructureProperties.requireWrite(field, span);
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
