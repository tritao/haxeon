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
import compiler.syntax.Ast.AstCatch;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstSwitchCase;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.analysis.AstScan;
import compiler.types.analysis.ControlFlow;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.FlowPlace.FlowRegion;
import compiler.types.analysis.LocalInlineFunctions;
import compiler.types.TypeRelations;
import compiler.types.IterationProtocol;
import compiler.types.analysis.Scope;
import compiler.types.analysis.Scope.LocalFunction;
import compiler.types.TypedAst.TypedCatchSubject;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedAst.TypedSwitchCoverageCase;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedBodyCatch;
import compiler.types.TypedBody.TypedBodySwitchCase;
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

typedef StaticFieldInfo = {owner:String, type:CompilerType};

/** Types declarations, exits, and structured control flow within a body context. */
class StatementTyper {
	final session:TypingSession;
	final bodyTyper:BodyTyping;

	final closureTyper:ClosureTyper;

	public function new(session:TypingSession, bodyTyper:BodyTyping, closureTyper:ClosureTyper) {
		this.session = session;
		this.bodyTyper = bodyTyper;
		this.closureTyper = closureTyper;
	}

	inline function b():TypedBodyBuilder
		return bodyTyper.activeBuilder;

	function alwaysExitsPool(start:Int, count:Int):Bool
		return ControlFlow.alwaysExitsBuilderPool(b(), start, count,
			(type, cases) -> bodyTyper.exhaustiveSwitch(type, cases));

	/**
	 * A local initialized with a reference to a declared function and never reassigned is that function: calls
	 * through it may omit the optional arguments and take the defaults, as calls to the function itself do. The
	 * function type alone cannot say which arguments are optional.
	 */
	function aliasedFunction(declaration:Int, value:TypedExpression, statements:Array<AstStatement>,
			statementIndex:Int,
			scope:Scope):Null<LocalFunction> {
		var referenced = switch value.expression {
			case TFunctionRef(target):
				var dispatched = DefaultArguments.dispatchTarget(target);
				dispatched == null ? target : dispatched;
			default: return null;
		};
		var signature = session.signatures.get(referenced);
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
	 * (`FunctionValueCalls.typeInlineCall`); as in Haxe, it cannot be assigned (`typeAssignment`).
	 */
	function declareInlineFunction(name:String, declared:Null<AstType>,
			arguments:Array<AstArgument>,
			body:Array<AstStatement>, lambdaSpan:SourceSpan, declaration:Int, scope:Scope):Void {
		scope.defineAs(declaration, name, TDynamic, true, null, false, {arguments: arguments,
			body: body,
			outerLocals: scope.visibleLocalNames(),
			declaredIn: scope,
			isInline: true,
			span: lambdaSpan,
			result: switch declared {
				case FunctionType(_, result, _): result;
				default: null;
			}
		});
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
		return CompilerTypes.fn(parameters, result, compiler.types.FunctionTypes.ofArguments(arguments));
	}

	function declareGenericFunction(name:String, declared:Null<AstType>,
			arguments:Array<AstArgument>,
			body:Array<AstStatement>, identity:String, generic:AstLocalGenerics,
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
			arguments: arguments, body: body, outerLocals: scope.visibleLocalNames(), declaredIn: scope, generic: local
		});
		var statements = AstBody.encode(body);
		var closure = closureTyper.typeLambda(arguments, statements, statements.rootStart, statements.rootCount,
			identity, lambdaSpan, scope, local.semantic, false, context, local);
		var declarationScope = scope.captureSnapshot();
		var initStmts = local.initialize(session, binding.local, closure,
			(substitutions, type, key) -> session.withLexicalContext(context,
			() -> closureTyper.typeLambda(arguments, statements, statements.rootStart, statements.rootCount,
			LambdaName.specialization(identity, key), lambdaSpan, declarationScope, type, false, context, null,
			substitutions)));
		var builder = b();
		for (s in initStmts)
			builder.pushStmt(builder.encodeStmt(s));
	}

	/**
	 * A `var` declaration, or that of a temporary the typer introduced under `name`; `declaration` is its identity
	 * (`BindingWalker`): its name's position, or the temporary's own.
	 */
	function typeLocalDeclaration(name:String, declared:Null<AstType>, initializer:AstExpression, span:SourceSpan,
			declaration:Int, scope:Scope, statements:Array<AstStatement>, statementIndex:Int):Void {
		var context = session.currentContext;
		var localFunction:Null<LocalFunction> = null;
		// A lambda with a declared result type is bound through a typed local; look through that wrapper.
		var lambda = initializer;
		switch initializer {
			case Lambda(arguments, body, identity, lambdaSpan, isInline, _, generic) if (generic != null):
				declareGenericFunction(name, declared, arguments, body, identity, generic, lambdaSpan, span,
					declaration, scope, isInline == true);
				return;
			case BlockExpression(wrapper, Variable(_, _), _) if (wrapper.length == 1):
				switch wrapper[0] {
					case VarDeclaration(_, _, wrapped, _, _): lambda = wrapped;
					default:
				}
			case Lambda(arguments, body, _, lambdaSpan, true) if (LocalInlineFunctions.expands(initializer)
				&& !callsThroughClosure(declaration)):
				declareInlineFunction(name, declared, arguments, body, lambdaSpan, declaration, scope);
				return;
			default:
		}
		switch lambda {
			case Lambda(arguments, body, _, _):
				// Its writes, in its own body or after it, are in the body's assigned declarations.
				if (!context.assignsDeclaration(declaration))
					localFunction = {
						arguments: arguments,
						body: body,
						outerLocals: scope.visibleLocalNames(),
						declaredIn: scope
					};
			default:
		}
		var declaredType:Null<CompilerType> = declared == null ? null : session.declarations.resolve(declared,
			span,
			context.typeSubstitutions);
		if (declaredType == null)
			switch initializer {
				case Lambda(arguments, _, _, _, _, true) if (refersToItself(declaration)):
					declaredType = selfReferenceType(name, arguments, span);
				default:
			}
		if (declaredType != null)
			registerDeclaredType(declaredType);
		var predeclared:Null<LocalBinding> = null, recursiveCell:Null<String> = null;
		if (declaredType != null)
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
		var valueId = bodyTyper.typeExpressionId(initializer, scope, declaredType);
		var valueType = builder.exprTypeAt(valueId);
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
			builder.pushStmt(builder.emitDeclare(predeclared.local, declaredType, span));
			builder.pushStmt(builder.emitAssignId(predeclared.local, valueId, span));
			return;
		} else if (TypeRelations.equals(valueType, TNull))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Null requires an explicit nullable type for local "$name"',
				span);
		if (localFunction == null && declared == null && builder.exprKindAt(valueId) == KFunctionRef)
			localFunction = aliasedFunction(declaration, builder.decodeExpr(valueId), statements, statementIndex,
				scope);
		var binding = predeclared != null ? predeclared : scope.defineAs(declaration, name, valueType, true, null,
			false,
			localFunction);
		if (valueType.match(TKeyPath(_, _, _)) && !context.assignsDeclaration(binding.declaration)) {
			var pathConstant = KeyPathTyping.known(session, builder.decodeExpr(valueId));
			if (pathConstant != null) {
				binding.keyPathConstant = pathConstant.name;
				return;
			}
		}
		var mapKeyId = builder.exprMapKeySourceAt(valueId);
		if (mapKeyId != compiler.types.TypedBody.TypedExprId.NONE)
			scope.setMapKeySourceOf(binding, builder.decodeExpr(mapKeyId));
		else
			scope.setMapKeySourceOf(binding, null);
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

	function typeColumnarLocalDeclaration(name:String, declared:Null<AstType>, body:AstBody, initId:AstExprId,
			span:SourceSpan, declaration:Int, scope:Scope):Void {
		var context = session.currentContext;
		var declaredType:Null<CompilerType> = declared == null ? null : session.declarations.resolve(declared, span,
			context.typeSubstitutions);
		if (declaredType != null)
			registerDeclaredType(declaredType);
		var builder = b();
		var valueId = bodyTyper.typeColumnarExpressionId(body, initId, scope, declaredType);
		var valueType = builder.exprTypeAt(valueId);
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
		if (declared == null)
			compiler.types.Monomorphs.nameLocal(declaredType != null ? declaredType : valueType, name, span);
		if (TypeRelations.equals(valueType, TNull))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Null requires an explicit nullable type for local "$name"',
				span);
		var localFunction:Null<LocalFunction> = null;
		if (declared == null && builder.exprKindAt(valueId) == KFunctionRef)
			localFunction = aliasedFunction(declaration, builder.decodeExpr(valueId), [], 0, scope);
		var binding = scope.defineAs(declaration, name, valueType, true, null, false, localFunction);
		if (valueType.match(TKeyPath(_, _, _)) && !context.assignsDeclaration(binding.declaration)) {
			var pathConstant = KeyPathTyping.known(session, builder.decodeExpr(valueId));
			if (pathConstant != null) {
				binding.keyPathConstant = pathConstant.name;
				return;
			}
		}
		var mapKeyId = builder.exprMapKeySourceAt(valueId);
		if (mapKeyId != compiler.types.TypedBody.TypedExprId.NONE)
			scope.setMapKeySourceOf(binding, builder.decodeExpr(mapKeyId));
		else
			scope.setMapKeySourceOf(binding, null);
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
	 * Types hot simple statements directly from columnar `AstBody` without decoding `AstStatement`.
	 * Returns `false` for statements that need the full tree dispatcher or control-flow helpers.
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
				bodyTyper.bindCell(binding, declaredType);
				var builder = b();
				builder.pushStmt(builder.emitDeclare(binding.local, declaredType, span));
				true;
			case SVarDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var initKind = body.exprKindAt(initId);
				if (initKind == KLambda || initKind == KBlockExpression)
					return false;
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
				typeColumnarLocalDeclaration(name, declared, body, initId, span, nameSpan.start, scope);
				true;
			case STemporaryDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var initKind = body.exprKindAt(initId);
				if (initKind == KLambda || initKind == KBlockExpression)
					return false;
				var local = body.decodeTemporaryAt(body.stmtArg0At(id));
				var typeId = body.stmtArg2At(id);
				var declared:Null<AstType> = typeId < 0 ? null : body.typeAt(typeId);
				typeColumnarLocalDeclaration(local.name, declared, body, initId, span, local.declaration, scope);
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
				var valueId = bodyTyper.typeColumnarExpressionId(body, body.stmtArg0At(id), scope, (switch (result) {
					case TVoid: true;
					default: false;
				})
					|| context.contextualVoidLambda ? TVoid : null);
				rejectDroppedMustUseType(builder.exprTypeAt(valueId), span);
				builder.pushStmt(builder.emitExpressionStmtId(valueId, span));
				true;
			default:
				false;
		};
	}

	public function typeSimpleStatement(statement:AstStatement, scope:Scope, result:Null<CompilerType>,
			statements:Array<AstStatement>,
			statementIndex:Int):Bool {
		var context = session.currentContext;
		switch statement {
			case ErrorStatement(_):
				return true;
			case UninitializedDeclaration(name, declared, span, nameSpan):
				var declaredType = (switch (declared) {
					case InferredType: true;
					default: false;
				}) ? uninitializedType(name, span) : session.declarations.resolve(declared, span,
					context.typeSubstitutions);
				registerDeclaredType(declaredType);
				var binding = scope.define(name, declaredType, nameSpan, false);
				bodyTyper.bindCell(binding, declaredType);
				var builder = b();
				builder.pushStmt(builder.emitDeclare(binding.local, declaredType, span));
				return true;
			case VarDeclaration(name, declared, initializer, span, nameSpan):
				typeLocalDeclaration(name, declared, initializer, span, nameSpan.start, scope, statements,
					statementIndex);
				return true;
			case TemporaryDeclaration(local, declared, initializer, span):
				typeLocalDeclaration(local.name, declared, initializer, span, local.declaration, scope, statements,
					statementIndex);
				return true;
			case Return(expression, span):
				var builder = b();
				var expected = result == null ? context.inferredResult : result;
				var valueId = bodyTyper.typeExpressionId(expression, scope,
					expected == null ? null : compiler.types.Monomorphs.expectation(expected));
				var valueType = builder.exprTypeAt(valueId);
				// An unannotated function's result that a `return null` meets first is a `Null<?>`, which a later return fills.
				if (expected != null && compiler.types.Monomorphs.isUnbound(expected)
					&& TypeRelations.equals(valueType, TNull)) {
					var element = session.monomorphs.create("the type of the null it returns", span);
					if (element != null)
						compiler.types.Monomorphs.close(expected, TNullable(element));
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
				return true;
			case ReturnVoid(span):
				var expected = result == null ? context.inferredResult : result;
				// An unannotated function's result that a `return;` meets first is Void.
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
				return true;
			case Throw(expression, span):
				var value = bodyTyper.typeExpression(expression, scope);
				if (TypeRelations.equals(value.type, TVoid))
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, "Cannot throw a Void value", span);
				var builder = b();
				builder.pushStmt(builder.emitThrow(ThrownValue.of(session, bodyTyper, value, span), span));
				return true;
			case Break(span):
				if (context.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "break is only valid inside a loop", span);
				var builder = b();
				builder.pushStmt(builder.emitBreak(span));
				return true;
			case Continue(span):
				if (context.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "continue is only valid inside a loop", span);
				var builder = b();
				builder.pushStmt(builder.emitContinue(span));
				return true;
			case Expression(expression, span):
				var builder = b();
				var valueId = bodyTyper.typeExpressionId(expression, scope, (switch (result) {
					case TVoid: true;
					default: false;
				})
					|| context.contextualVoidLambda ? TVoid : null);
				rejectDroppedMustUseType(builder.exprTypeAt(valueId), span);
				builder.pushStmt(builder.emitExpressionStmtId(valueId, span));
				return true;
			default:
				return false;
		}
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
			scope:Scope):TypedStmtId {
		var written = name;
		name = sourceTarget(name, span, reference, scope);
		var dot = name.indexOf("."),
			binding = dot < 0 ? bodyTyper.referenceBinding(written, span, name, scope) : null,
			rootBinding = dot < 0 ? null : bodyTyper.referenceBinding(BindingWalker.rootOf(written), span,
				name.substring(0, dot), scope);
		if (binding != null && binding.scoped)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cannot reassign scoped binding "$name"', span);
		var current = binding == null ? null : scope.typeOf(binding);
		// A Dynamic local, or a field of one, is incremented as `target = target + 1` with the Dynamic operators, and a nullable
		// number the same way, reading null as 0 as Haxe does.
		var root = rootBinding == null ? null : scope.typeOf(rootBinding);
		// The stored type decides, not a narrowed one: a `Null<Int>` incremented once reads as an Int but still holds a Null<Int>.
		if ((binding != null && current != null
			&& (sameType(current, TDynamic) || ExpressionTyper.isNullableNumber(scope.declaredTypeOf(binding))))
			|| (current == null && root != null && sameType(root, TDynamic))) {
			// Adding keeps an Int an Int; subtracting would give a Float, as `target -= 1` does.
			var step = delta > 0 ? IntegerLiteral(1, span) : Negate(IntegerLiteral(1, span), span);
			return typeAssignment(name, Add(Variable(name, span, reference), step, span), span, reference, scope);
		}
		if (binding != null && !scope.isAssignedBinding(binding))
			fail(DiagnosticCode.DEFINITE_ASSIGNMENT, 'Local "$name" may be used before assignment', span);
		if (binding == null || current == null) {
			var dot = name.indexOf("."),
				owner = dot < 0 ? session.currentContext.lexicalOwner : name.substring(0, dot),
				fieldName = dot < 0 ? name : name.substring(dot + 1, name.length),
				staticField:Null<StaticFieldInfo> = null;
			if (owner != null)
				staticField = bodyTyper.findStaticFieldNullable(owner, fieldName);
			// A nullable number reads null as 0, and a property calls its accessors: both are `target = target + 1`.
			if (staticField != null && (ExpressionTyper.isNullableNumber(staticField.type)
				|| ClassProperties.staticAccessor(session, staticField.owner, fieldName, true) != null
				|| ClassProperties.staticAccessor(session, staticField.owner, fieldName, false) != null)) {
				var step = delta > 0 ? IntegerLiteral(1, span) : Negate(IntegerLiteral(1, span), span);
				return typeAssignment(name, Add(Variable(name, span, reference), step, span), span, reference, scope);
			}
			if (staticField == null || (!sameType(staticField.type, TInt) && !sameType(staticField.type, TFloat)))
				fail(DiagnosticCode.INCREMENT_TARGET, 'Increment requires a numeric local or static field "$name"',
					span);
			bodyTyper.rejectInlineFieldMutation(staticField.owner, fieldName, span);
			FinalFieldRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
			var oldValue = new TypedExpression(TStaticField(staticField.owner, fieldName), staticField.type, span),
				one:TypedExpression = sameType(staticField.type,
					TInt) ? new TypedExpression(TIntLiteral(1), TInt, span) : new TypedExpression(TFloatLiteral(1.0),
					TFloat, span),
				updated = delta > 0 ? new TypedExpression(TAdd(oldValue, one), staticField.type,
					span) : new TypedExpression(TSub(oldValue, one), staticField.type, span);
			scope.invalidateExpression(scope.places.staticField(staticField.owner, fieldName, true));
			return b().emitStaticFieldAssign(staticField.owner, fieldName, updated, span);
		}
		if (!sameType(current, TInt) && !sameType(current, TFloat))
			fail(DiagnosticCode.INCREMENT_TARGET, 'Increment requires a numeric local "$name"', span);
		scope.invalidateExpressionsForBinding(binding);
		if (scope.isCaptured(binding)) {
			if (!scope.isCellCaptured(binding))
				fail(DiagnosticCode.MUTABLE_CAPTURE, 'Captured variable "$name" requires mutable capture cells', span);
			return b().emitCapturedIncrement(name, current, delta, span);
		}
		return b().emitIncrement(binding.local, current, delta, span);
	}

	/**
	 * A bare assignment target that names a module-level variable arrives qualified, with its source name on the span (see
	 * ModuleCanonicalizer.targetSpan). As for a read, the source name wins when it names a local, a member of `this` or a static
	 * of the enclosing class.
	 */
	function sourceTarget(name:String, span:SourceSpan, reference:Null<AstReference>, scope:Scope):String {
		var source = AstReference.bareName(reference);
		if (source == null || source == name || source.indexOf(".") >= 0)
			return name;
		if (bodyTyper.referenceBinding(source, span, source, scope) != null)
			return source;
		var thisType = scope.receiverType(), owner = session.currentContext.lexicalOwner;
		if (thisType != null && bodyTyper.findFieldType(thisType, source) != null
			|| owner != null && bodyTyper.findStaticFieldNullable(owner, source) != null)
			return source;
		return name;
	}

	/**
	 * An assignment used as a value (`AssignmentValue`): the store `assignment`, then its value, the setter's result where a
	 * setter stores it, else the value stored (`AssignedValue`).
	 */
	/**
	 * A write from syntax the typer built, to a temporary or to a source local it names by declaration, typed with that
	 * binding; null for any other statement.
	 */
	public function typeGeneratedAssignment(statement:AstStatement, scope:Scope,
			?assigned:AssignedValue):TypedStmtId
		return switch statement {
			case TemporaryAssignment(local, value, span):
				typeAssignment(local.name, value, span, null, scope, assigned,
					requiredBinding(scope.bindingOfTemporary(local),
					local.name, span));
			case DeclaredAssignment(name, declaration, value, span):
				typeAssignment(name, value, span, null, scope, assigned,
					requiredBinding(scope.bindingOf(declaration), name, span));
			default: TypedStmtId.NONE;
		};

	static function requiredBinding(binding:Null<LocalBinding>, name:String, span:SourceSpan):LocalBinding {
		if (binding == null)
			throw new InternalError('Generated syntax writes "$name" before its declaration', span);
		return binding;
	}

	public function typeAssignmentValue(assignment:AstStatement, span:SourceSpan, scope:Scope):TypedExpression {
		switch assignment {
			case Assignment(name, _, _) if (name == DISCARD):
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'"_ = value" drops a value, so it is a statement, not a value',
					span);
			default:
		}
		var assigned = new AssignedValue(session, span);
		var builder = bodyTyper.pushBuilder();
		var statement:TypedStatement;
		try {
			var generated = typeGeneratedAssignment(assignment, scope, assigned);
			var stmtId = if (generated != TypedStmtId.NONE) generated else switch assignment {
				case Assignment(name, expression, storeSpan, _,
					reference): typeAssignment(name, expression, storeSpan, reference, scope, assigned);
				case FieldAssignment(receiver, fieldName, expression, storeSpan):
					typeFieldAssignment(receiver, fieldName, expression, storeSpan, scope, assigned);
				case IndexAssignment(array, offset, expression, storeSpan):
					typeIndexAssignment(array, offset, expression, storeSpan, scope, assigned);
				default: throw new InternalError("An assignment value holds an assignment");
			};
			statement = builder.decodeBuilderStmt(stmtId);
			bodyTyper.abortBuilder();
		} catch (e:haxe.Exception) {
			bodyTyper.abortBuilder();
			throw e;
		}
		return assigned.value(statement);
	}

	/**
	 * The value a store writes, `value` (`source` converted to the target's type): bound to the assignment's value where the
	 * assignment is used as one.
	 */
	static inline function stored(assigned:Null<AssignedValue>, value:TypedExpression,
			source:TypedExpression):TypedExpression
		return assigned == null ? value : assigned.bind(value, source.type);

	/** The call of the setter that stores an assignment's value, which is its value where the assignment is used as one. */
	static inline function setterStore(assigned:Null<AssignedValue>, call:TypedExpression):TypedExpression
		return assigned == null ? call : assigned.setter(call);

	public function typeColumnarAssignment(body:AstBody, id:AstStmtId, scope:Scope):TypedStmtId {
		var name = body.strings[body.stmtArg0At(id)];
		var exprId:AstExprId = body.stmtArg1At(id);
		var arg2 = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		if (name == DISCARD)
			return b().emitExpressionStmtId(bodyTyper.typeColumnarExpressionId(body, exprId, scope), span);
		var reference = body.decodeReference(arg2 >>> 2);
		var written = name;
		var resolvedName = sourceTarget(name, span, reference, scope);
		var dot = resolvedName.lastIndexOf(".");
		if (dot < 0) {
			var binding = bodyTyper.referenceBinding(written, span, resolvedName, scope);
			if (binding != null)
				return typeColumnarLocalBindingAssignment(resolvedName, body, exprId, span, scope, binding);
		}
		return typeAssignment(name, body.decodeExpression(exprId), span, reference, scope);
	}

	public function typeColumnarLocalBindingAssignment(name:String, body:AstBody, exprId:AstExprId, span:SourceSpan,
			scope:Scope, binding:Null<LocalBinding>):TypedStmtId {
		if (binding == null)
			return typeAssignment(name, body.decodeExpression(exprId), span, null, scope, null, binding);
		if (binding.scoped)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cannot reassign scoped binding "$name"', span);
		if (binding.localFunction != null && binding.localFunction.isInline == true)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Cannot set inline closure", span);
		if (binding.localFunction != null && binding.localFunction.generic != null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER, 'Cannot access function $name for writing', span);
		var expected = scope.declaredTypeOf(binding);
		var builder = b();
		var assignedId = bodyTyper.typeColumnarExpressionId(body, exprId, scope, expected);
		var assignedType = builder.exprTypeAt(assignedId);
		var valueId = bodyTyper.coerceId(assignedId, expected, 'local "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING,
			Assignment(span));
		var valueType = builder.exprTypeAt(valueId);
		var statement:TypedStmtId;
		if (scope.isCaptured(binding)) {
			if (!scope.isCellCaptured(binding))
				fail(DiagnosticCode.MUTABLE_CAPTURE, 'Captured variable "$name" requires mutable capture cells', span);
			statement = builder.emitCapturedAssignId(name, valueId, span);
		} else
			statement = builder.emitAssignId(binding.local, valueId, span);
		scope.markAssignedBinding(binding);
		var mapKeyId = builder.exprMapKeySourceAt(valueId);
		if (mapKeyId != compiler.types.TypedBody.TypedExprId.NONE)
			scope.setMapKeySourceOf(binding, builder.decodeExpr(mapKeyId));
		else
			scope.setMapKeySourceOf(binding, null);
		scope.invalidateExpressionsForBinding(binding);
		var flowType = assignmentFlowType(assignedType, valueType);
		scope.recordAssignmentOf(binding, flowType);
		scope.refineBinding(binding, flowType);
		return statement;
	}

	public function typeAssignment(name:String, expression:AstExpression, span:SourceSpan,
			reference:Null<AstReference>, scope:Scope, ?assigned:AssignedValue, ?bound:LocalBinding):TypedStmtId {
		// `_ = value;` evaluates the value and drops it on purpose: `_` names no variable there.
		if (name == DISCARD && bound == null)
			return b().emitExpressionStmtId(bodyTyper.typeExpressionId(expression, scope), span);
		var written = name;
		name = sourceTarget(name, span, reference, scope);
		var dot = name.lastIndexOf(".");
		if (dot < 0) {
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
					return methodAssignment(bodyTyper.implicitReceiver(span, scope), name, expression, span, scope,
						assigned);
				if (owner != null && DynamicMethods.declaration(session, owner, name, true) != null)
					return methodAssignment(TypeValues.classReference(owner, span),
						name, expression, span, scope, assigned);
				var instanceField = thisType == null ? null : bodyTyper.findFieldType(thisType, name);
				if (instanceField != null) {
					if (thisType == null)
						throw new InternalError('Missing "this" type for field "$name"');
					var propertyWrite = bodyTyper.accessorPropertyWrite(bodyTyper.implicitReceiver(span, scope), name,
						expression, span, scope, assigned);
					if (propertyWrite != null)
						return b().emitExpressionStmt(propertyWrite, span);
					PropertyWriteRules.rejectInstanceMutation(session, thisType, name, span);
					var assignedValue = bodyTyper.typeExpression(expression, scope, instanceField),
						value = stored(assigned,
							bodyTyper.coerce(assignedValue, instanceField, 'field "$name"',
							DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)),
							assignedValue);
					var receiver = bodyTyper.typeExpression(Variable("this", span), scope),
						propertySetter = ClassProperties.instanceAccessor(session, thisType, name, false, receiver,
							span);
					// `name = value` writes `this.name`, under the same rule as writing it through `this`.
					FinalFieldRules.rejectInstanceMutation(session, receiver, name, span);
					if (propertySetter != null) {
						session.invalidateSetterEffects(propertySetter, name, scope);
						return b().emitExpressionStmt(setterStore(assigned, bodyTyper.propertySetterCall(receiver,
							propertySetter, value, span)), span);
					}
					var receiverPlace = FlowAnalysis.accessPlace(receiver, scope.places, true);
					scope.invalidateField(name);
					if (receiverPlace != null) {
						var fieldPlace = receiverPlace.field(name, true);
						scope.invalidateExpression(fieldPlace);
						scope.refineExpression(fieldPlace, assignmentFlowType(assignedValue.type, instanceField));
					}
					return b().emitFieldAssign(receiver, name, session.representation.boundaryCast(value,
						session.representation.resolveField(thisType, name, span).physical),
						span);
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
				var assignedValue = bodyTyper.typeExpression(expression, scope, staticField.type),
					value = stored(assigned,
						bodyTyper.coerce(assignedValue, staticField.type, 'field "$name"',
						DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)),
						assignedValue);
				return staticStore(staticField.owner, name, value, assignedValue.type, staticField.type, span, scope,
					assigned);
			}
			var expected = scope.declaredTypeOf(binding);
			if (assigned == null) {
				var builder = b();
				var assignedId = bodyTyper.typeExpressionId(expression, scope, expected);
				var assignedType = builder.exprTypeAt(assignedId);
				var valueId = bodyTyper.coerceId(assignedId, expected, 'local "$name"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
				var valueType = builder.exprTypeAt(valueId);
				var statement:TypedStmtId;
				if (scope.isCaptured(binding)) {
					if (!scope.isCellCaptured(binding))
						fail(DiagnosticCode.MUTABLE_CAPTURE,
							'Captured variable "$name" requires mutable capture cells', span);
					statement = builder.emitCapturedAssignId(name, valueId, span);
				} else
					statement = builder.emitAssignId(binding.local, valueId, span);
				scope.markAssignedBinding(binding);
				var mapKeyId = builder.exprMapKeySourceAt(valueId);
				if (mapKeyId != compiler.types.TypedBody.TypedExprId.NONE)
					scope.setMapKeySourceOf(binding, builder.decodeExpr(mapKeyId));
				else
					scope.setMapKeySourceOf(binding, null);
				scope.invalidateExpressionsForBinding(binding);
				var flowType = assignmentFlowType(assignedType, valueType);
				scope.recordAssignmentOf(binding, flowType);
				scope.refineBinding(binding, flowType);
				return statement;
			}
			var assignedValue = bodyTyper.typeExpression(expression, scope, expected),
				value = stored(assigned,
					bodyTyper.coerce(assignedValue, expected, 'local "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING,
					Assignment(span)),
					assignedValue),
				statement:TypedStmtId;
			if (scope.isCaptured(binding)) {
				if (!scope.isCellCaptured(binding))
					fail(DiagnosticCode.MUTABLE_CAPTURE, 'Captured variable "$name" requires mutable capture cells',
						span);
				statement = b().emitCapturedAssign(name, value, span);
			} else
				statement = b().emitAssign(binding.local, value, span);
			scope.markAssignedBinding(binding);
			scope.setMapKeySourceOf(binding, value.mapKeySource);
			scope.invalidateExpressionsForBinding(binding);
			var flowType = assignmentFlowType(assignedValue.type, value.type);
			scope.recordAssignmentOf(binding, flowType);
			scope.refineBinding(binding, flowType);
			return statement;
		}

		var objectName = name.substring(0, dot),
			fieldName = name.substring(dot + 1, name.length),
			declaredObject = bodyTyper.typeReceiver(Variable(objectName, span), scope),
			object = TypeParameterMembers.receiver(session, bodyTyper,
				bodyTyper.writeReceiver(declaredObject, fieldName, BodyTyper.referencePrefixSpan(name, span), scope),
				fieldName,
				span);
		if (sameType(object.type, TDynamic))
			return dynamicFieldAssignment(object, fieldName, expression, span, scope, assigned);
		var methodStore = methodAssignment(object, fieldName, expression, span, scope, assigned);
		if (methodStore != TypedStmtId.NONE)
			return methodStore;
		var propertyWrite = bodyTyper.accessorPropertyWrite(object, fieldName, expression, span, scope, assigned);
		if (propertyWrite != null)
			return b().emitExpressionStmt(propertyWrite, span);
		PropertyWriteRules.rejectInstanceMutation(session, object.type, fieldName, span);
		rejectFinalAnonymousFieldMutation(object.type, fieldName, span);
		rejectEnumConstantMutation(object.type, fieldName, span);
		FinalFieldRules.rejectInstanceMutation(session, object, fieldName, span);
		ValuePlaceRules.requireWritable(session, object, span);
		return switch object.expression {
			case TClassRef(className):
				var staticField = bodyTyper.findStaticField(className, fieldName, span);
				PropertyWriteRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
				bodyTyper.rejectInlineFieldMutation(staticField.owner, fieldName, span);
				FinalFieldRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
				var assignedValue = bodyTyper.typeExpression(expression, scope, staticField.type),
					value = stored(assigned,
						bodyTyper.coerce(assignedValue, staticField.type, 'field "$name"',
						DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)),
						assignedValue);
				staticStore(staticField.owner, fieldName, value, assignedValue.type, staticField.type, span, scope,
					assigned);
			default:
				var platformField = PlatformAbi.field(object.type, fieldName),
					expected = bodyTyper.fieldType(object.type, fieldName, span),
					assignedValue = bodyTyper.typeExpression(expression, scope, expected),
					value = stored(assigned,
						bodyTyper.coerce(assignedValue, expected, 'field "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING,
						Assignment(span)),
						assignedValue),
					setter:Null<String> = platformField == null ? null : platformField.set,
					propertySetter = setter == null ? ClassProperties.instanceAccessor(session, object.type, fieldName,
						false, object, span) : null,
					statement = if (setter != null) b().emitExpressionStmt(new TypedExpression(TCall(setter,
						[object, value]), TVoid, span), span) else {
							propertySetter != null
								? b().emitExpressionStmt(setterStore(assigned, bodyTyper.propertySetterCall(object,
								propertySetter, value, span)),
								span) : {value = session.representation.boundaryCast(value,
								session.representation.resolveField(object.type, fieldName, span).physical);
							b().emitFieldAssign(object, fieldName, value, span);
							};
						};
				if (setter != null) session.invalidateUnknownCall(scope);
				else if (propertySetter != null) session.invalidateSetterEffects(propertySetter, fieldName, scope);
				scope.invalidateField(fieldName);
				var objectPlace = setter == null
					&& propertySetter == null ? FlowAnalysis.accessPlace(object, scope.places, true) : null;
				if (objectPlace != null) {
					var fieldPlace = objectPlace.field(fieldName, true);
					scope.invalidateExpression(fieldPlace);
					scope.refineExpression(fieldPlace, assignmentFlowType(assignedValue.type, expected));
				}
				statement;
		};
	}

	public function typeColumnarIndexAssignment(body:AstBody, id:AstStmtId, scope:Scope):TypedStmtId {
		var builder = b();
		var arrExprId:AstExprId = body.stmtArg0At(id);
		var offsetExprId:AstExprId = body.stmtArg1At(id);
		var valExprId:AstExprId = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		var arrId = bodyTyper.typeColumnarExpressionId(body, arrExprId, scope);
		var arrType = builder.exprTypeAt(arrId);
		switch arrType {
			case TArray(element):
				var idxId = bodyTyper.typeColumnarExpressionId(body, offsetExprId, scope);
				if (builder.exprTypeAt(idxId).match(TInt)) {
					var valId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, valExprId, scope, element),
						element, "array element", DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
					scope.invalidateRegion(FlowRegion.ArrayEntries);
					return builder.emitIndexAssignId(arrId, idxId, valId, span);
				}
			case TMap(key, mapValue):
				DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
				var keyId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, offsetExprId, scope), key,
					"map key", DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("set", "k"));
				var valId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, valExprId, scope, mapValue),
					mapValue, "map value", DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("set", "v"));
				var entry = FlowAnalysis.mapEntryPlaceId(builder, arrId, keyId, scope.places, true);
				if (entry != null)
					scope.refineExpression(entry, mapValue,
						FlowAnalysis.entryFactsSurviveCallsId(scope, builder, arrId));
				return builder.emitMapAssignId(arrId, keyId, valId, span);
			default:
		}
		var declaredArray = builder.decodeExpr(arrId);
		return typeIndexAssignmentOnArray(declaredArray, body.decodeExpression(arrExprId),
			body.decodeExpression(offsetExprId), body.decodeExpression(valExprId), span, scope, null);
	}

	public function typeIndexAssignment(array:AstExpression, offset:AstExpression, expression:AstExpression,
			span:SourceSpan, scope:Scope, ?assigned:AssignedValue):TypedStmtId {
		var builder = b();
		if (assigned == null) {
			var arrId = bodyTyper.typeExpressionId(array, scope);
			var arrType = builder.exprTypeAt(arrId);
			switch arrType {
				case TArray(element):
					var idxId = bodyTyper.typeExpressionId(offset, scope);
					if (builder.exprTypeAt(idxId).match(TInt)) {
						var valId = bodyTyper.coerceId(bodyTyper.typeExpressionId(expression, scope, element), element,
							"array element", DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
						scope.invalidateRegion(FlowRegion.ArrayEntries);
						return builder.emitIndexAssignId(arrId, idxId, valId, span);
					}
				case TMap(key, mapValue):
					DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
					var keyId = bodyTyper.coerceId(bodyTyper.typeExpressionId(offset, scope), key, "map key",
						DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("set", "k"));
					var valId = bodyTyper.coerceId(bodyTyper.typeExpressionId(expression, scope, mapValue), mapValue,
						"map value", DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("set", "v"));
					var entry = FlowAnalysis.mapEntryPlaceId(builder, arrId, keyId, scope.places, true);
					if (entry != null)
						scope.refineExpression(entry, mapValue,
							FlowAnalysis.entryFactsSurviveCallsId(scope, builder, arrId));
					return builder.emitMapAssignId(arrId, keyId, valId, span);
				default:
			}
			// Fallback using already-typed array expression to avoid double-typing.
			var declaredArray = builder.decodeExpr(arrId);
			return typeIndexAssignmentOnArray(declaredArray, array, offset, expression, span, scope, assigned);
		}
		var declaredArray = bodyTyper.typeExpression(array, scope);
		return typeIndexAssignmentOnArray(declaredArray, array, offset, expression, span, scope, assigned);
	}

	function typeIndexAssignmentOnArray(declaredArray:TypedExpression, array:AstExpression, offset:AstExpression,
			expression:AstExpression, span:SourceSpan, scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var typedArray = BodyTyper.unwrapNullable(declaredArray),
			accessSpan = new SourceSpan(span.file, compiler.syntax.Parser.expressionSpan(array).start,
				compiler.syntax.Parser.expressionSpan(offset).end + 1);
		session.nullSafety.checkArrayAccess(declaredArray, accessSpan);
		var setter = bodyTyper.abstractIndexCall(typedArray, true, [offset, expression], span, scope);
		if (setter != null)
			return b().emitExpressionStmt(setterStore(assigned, setter), span);
		var typedIndex = bodyTyper.typeExpression(offset, scope);
		return switch typedArray.type {
			case TDynamic:
				// `dynamicValue[i] = v`: stored when the program runs, as Haxe/HL stores into the array the value holds.
				var index = bodyTyper.dynamicIndex(typedIndex),
					assignedValue = bodyTyper.typeExpression(expression, scope),
					value = bodyTyper.coerce(stored(assigned, assignedValue, assignedValue), TDynamic, "array element",
						DiagnosticCode.ASSIGNMENT_OR_BINDING);
				scope.invalidateRegion(FlowRegion.ArrayEntries);
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
				b().emitExpressionStmt(new TypedExpression(TCall(StdlibNames.DYNAMIC_OPS_SET_INDEX,
					[typedArray, index, value]), TVoid, span), span);
			case TMap(key, mapValue):
				DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
				typedIndex = bodyTyper.coerce(typedIndex, key, "map key", DiagnosticCode.ASSIGNMENT_OR_BINDING,
					ParameterOf("set", "k"));
				var assignedValue = bodyTyper.typeExpression(expression, scope, mapValue),
					value = stored(assigned,
						bodyTyper.coerce(assignedValue, mapValue, "map value", DiagnosticCode.ASSIGNMENT_OR_BINDING,
						ParameterOf("set", "v")),
						assignedValue),
					entry = FlowAnalysis.mapEntryPlace(typedArray, typedIndex, scope.places, true);
				if (entry != null)
					scope.refineExpression(entry, mapValue, FlowAnalysis.entryFactsSurviveCalls(scope, typedArray));
				b().emitMapAssign(typedArray, typedIndex, value, span);
			default:
				typedIndex = ConversionResolver.plainValue(typedIndex, bodyTyper, Index(accessSpan));
				if ((switch typedIndex.type {
					// A Dynamic index (an untyped `cast`) unifies with Int, as in Haxe.
					case TNever | TDynamic: true;
					case TAbstract(_, _, _): session.relations.isAssignable(typedIndex.type, TInt);
					default: false;
				}))
					typedIndex = bodyTyper.coerce(typedIndex, TInt, "array index", DiagnosticCode.INDEX_OR_ITERATION);
				if ((switch (typedIndex.type) {
					case TInt: false;
					default: true;
				}))
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Array index must be Int", typedIndex.span);
				var element = bodyTyper.arrayElementType(typedArray.type, span),
					assignedValue = bodyTyper.typeExpression(expression, scope, element),
					value = stored(assigned,
						bodyTyper.coerce(assignedValue, element, "array element", DiagnosticCode.ASSIGNMENT_OR_BINDING,
						Assignment(span)), assignedValue);
				// A stored value can replace any literal-index element reached through an alias.
				// Drop these transient refinements globally rather than retaining an unsound path fact.
				scope.invalidateRegion(FlowRegion.ArrayEntries);
				b().emitIndexAssign(typedArray, typedIndex, value, span);
		};
	}

	/** `dynamicValue.field = value`: the field is set when the program runs, and the value is boxed. */
	function dynamicFieldAssignment(object:TypedExpression, fieldName:String, expression:AstExpression, span:SourceSpan,
			scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var assignedValue = bodyTyper.typeExpression(expression, scope),
			value = stored(assigned, assignedValue, assignedValue);
		scope.invalidateField(fieldName);
		return dynamicFieldStore(object, fieldName, value, span);
	}

	function dynamicFieldStore(object:TypedExpression, fieldName:String, value:TypedExpression,
			span:SourceSpan):TypedStmtId {
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_ACCESS);
		var boxed = bodyTyper.coerce(value, TDynamic, 'field "$fieldName"', DiagnosticCode.ASSIGNMENT_OR_BINDING),
			call = new TypedExpression(TCall(StdlibNames.DYNAMIC_ACCESS_SET_FIELD, [
				object,
				new TypedExpression(TStringLiteral(fieldName), TString, span),
				boxed
			]), TVoid, span);
		return b().emitExpressionStmt(call, span);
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

	public function typeColumnarFieldAssignment(body:AstBody, id:AstStmtId, scope:Scope):TypedStmtId {
		var builder = b();
		var objExprId:AstExprId = body.stmtArg0At(id);
		var fieldName = body.strings[body.stmtArg1At(id)];
		var valExprId:AstExprId = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		var objId = bodyTyper.typeColumnarReceiverId(body, objExprId, scope);
		var objType = builder.exprTypeAt(objId);
		switch objType {
			case TInstance(NominalKind.Class, className, args)
				if (args.length == 0 && builder.exprKindAt(objId) != KClassRef
				&& PlatformAbi.field(objType, fieldName) == null
				&& DynamicMethods.declarationById(session, className, fieldName, false) == null
				&& ClassProperties.instanceField(session, objType, fieldName) == null
				&& !session.relations.isStruct(objType)):
				var expected = bodyTyper.fieldType(objType, fieldName, span);
				if (expected != null && !session.relations.isStruct(expected)
					&& !TypeRepresentation.mentionsTypeParameter(expected)) {
					var ownerDecl = session.classDecls.getById(className.symbol);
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
						var objPlace = FlowAnalysis.accessPlaceId(builder, objId, scope.places, true);
						if (objPlace != null) {
							var fieldPlace = objPlace.field(fieldName, true);
							scope.invalidateExpression(fieldPlace);
							scope.refineExpression(fieldPlace, assignmentFlowType(assignedType, expected));
						}
						return builder.emitFieldAssignId(objId, fieldName, valId, span);
					}
				}
			default:
		}
		var declaredObject = builder.decodeExpr(objId);
		return typeFieldAssignmentOnReceiver(declaredObject, fieldName, body.decodeExpression(valExprId), span, scope,
			null);
	}

	public function typeFieldAssignment(receiverExpression:AstExpression, fieldName:String, expression:AstExpression,
			span:SourceSpan,
			scope:Scope, ?assigned:AssignedValue):TypedStmtId {
		var builder = b();
		if (assigned == null) {
			var objId = bodyTyper.typeReceiverId(receiverExpression, scope);
			var objType = builder.exprTypeAt(objId);
			switch objType {
				case TInstance(NominalKind.Class, className, args)
					if (args.length == 0 && builder.exprKindAt(objId) != KClassRef
					&& PlatformAbi.field(objType, fieldName) == null
					&& DynamicMethods.declarationById(session, className, fieldName, false) == null
					&& ClassProperties.instanceField(session, objType, fieldName) == null
					&& !session.relations.isStruct(objType)):
					var expected = bodyTyper.fieldType(objType, fieldName, span);
					if (expected != null && !session.relations.isStruct(expected)
						&& !TypeRepresentation.mentionsTypeParameter(expected)) {
						var ownerDecl = session.classDecls.getById(className.symbol);
						var isFinal = false;
						if (ownerDecl != null)
							for (f in ownerDecl.fields)
								if (!f.isStatic && f.name == fieldName) {
									isFinal = f.isFinal;
									break;
								}
						if (!isFinal && ownerDecl != null && ownerDecl.base == null) {
							PropertyWriteRules.rejectInstanceMutation(session, objType, fieldName, span);
							var assignedId = bodyTyper.typeExpressionId(expression, scope, expected);
							var assignedType = builder.exprTypeAt(assignedId);
							var valId = bodyTyper.coerceId(assignedId, expected, 'field "$fieldName"',
								DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span));
							scope.invalidateField(fieldName);
							var objPlace = FlowAnalysis.accessPlaceId(builder, objId, scope.places, true);
							if (objPlace != null) {
								var fieldPlace = objPlace.field(fieldName, true);
								scope.invalidateExpression(fieldPlace);
								scope.refineExpression(fieldPlace, assignmentFlowType(assignedType, expected));
							}
							return builder.emitFieldAssignId(objId, fieldName, valId, span);
						}
					}
				default:
			}
			var declaredObject = builder.decodeExpr(objId);
			return typeFieldAssignmentOnReceiver(declaredObject, fieldName, expression, span, scope, assigned);
		}
		var declaredObject = bodyTyper.typeReceiver(receiverExpression, scope);
		return typeFieldAssignmentOnReceiver(declaredObject, fieldName, expression, span, scope, assigned);
	}

	function typeFieldAssignmentOnReceiver(declaredObject:TypedExpression, fieldName:String, expression:AstExpression,
			span:SourceSpan, scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var object = TypeParameterMembers.receiver(session, bodyTyper,
			bodyTyper.writeReceiver(declaredObject, fieldName,
			NullSafety.memberSpan(declaredObject.span, fieldName,
			span), scope),
			fieldName,
			span);
		if (sameType(object.type, TDynamic))
			return dynamicFieldAssignment(object, fieldName, expression, span, scope, assigned);
		var methodStore = methodAssignment(object, fieldName, expression, span, scope, assigned);
		if (methodStore != TypedStmtId.NONE)
			return methodStore;
		var propertyWrite = bodyTyper.accessorPropertyWrite(object, fieldName, expression, span, scope, assigned);
		if (propertyWrite != null)
			return b().emitExpressionStmt(propertyWrite, span);
		PropertyWriteRules.rejectInstanceMutation(session, object.type, fieldName, span);
		rejectFinalAnonymousFieldMutation(object.type, fieldName, span);
		rejectEnumConstantMutation(object.type, fieldName, span);
		FinalFieldRules.rejectInstanceMutation(session, object, fieldName, span);
		ValuePlaceRules.requireWritable(session, object, span);
		return switch object.expression {
			case TClassRef(className):
				var staticField = bodyTyper.findStaticField(className, fieldName, span);
				PropertyWriteRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
				bodyTyper.rejectInlineFieldMutation(staticField.owner, fieldName, span);
				FinalFieldRules.rejectStaticMutation(session, staticField.owner, fieldName, span);
				var assignedValue = bodyTyper.typeExpression(expression, scope, staticField.type),
					value = stored(assigned, bodyTyper.coerce(assignedValue, staticField.type, 'field "$fieldName"',
						DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)), assignedValue);
				staticStore(staticField.owner, fieldName, value, assignedValue.type, staticField.type, span, scope,
					assigned);
			default:
				var platformField = PlatformAbi.field(object.type, fieldName),
					expected = bodyTyper.fieldType(object.type, fieldName, span),
					assignedValue = bodyTyper.typeExpression(expression, scope, expected),
					value = stored(assigned, bodyTyper.coerce(assignedValue, expected, 'field "$fieldName"',
						DiagnosticCode.ASSIGNMENT_OR_BINDING,
						Assignment(span)), assignedValue);
				var setter:Null<String> = platformField == null ? null : platformField.set,
					propertySetter = setter == null ? ClassProperties.instanceAccessor(session, object.type, fieldName,
						false, object, span) : null;
				var statement = if (setter != null) b().emitExpressionStmt(new TypedExpression(TCall(setter,
					[object, value]), TVoid, span), span) else {
						if (propertySetter != null)
							b().emitExpressionStmt(setterStore(assigned,
								bodyTyper.propertySetterCall(object, propertySetter, value,
								span)), span)
								else {
								value = session.representation.boundaryCast(value,
									session.representation.resolveField(object.type, fieldName, span).physical);
								b().emitFieldAssign(object, fieldName, value, span);
							}
					};
				if (setter != null) session.invalidateUnknownCall(scope);
				else if (propertySetter != null) session.invalidateSetterEffects(propertySetter, fieldName, scope);
				scope.invalidateField(fieldName);
				var objectPlace = setter == null
					&& propertySetter == null ? FlowAnalysis.accessPlace(object, scope.places, true) : null;
				if (objectPlace != null) {
					var fieldPlace = objectPlace.field(fieldName, true);
					scope.invalidateExpression(fieldPlace);
					scope.refineExpression(fieldPlace, assignmentFlowType(assignedValue.type, expected));
				}
				statement;
		};
	}

	function methodAssignment(object:TypedExpression, name:String, expression:AstExpression, span:SourceSpan,
			scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var owner = TypeValues.memberOwner(object),
			isStatic = object.expression.match(TClassRef(_));
		if (owner == null || DynamicMethods.declaration(session, owner, name, isStatic) == null)
			return TypedStmtId.NONE;
		var field = DynamicMethods.resolve(session, object, name, span);
		if (field == null)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				"Cannot rebind this method : please use 'dynamic' before method declaration",
				AbstractProperties.nameSpan(span, name, false));
		var source = bodyTyper.typeExpression(expression, scope, field.type),
			value = stored(assigned, bodyTyper.coerce(source, field.type, 'field "$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(span)),
				source);
		scope.invalidateField(name);
		if (field.setter != null) {
			session.invalidateUnknownCall(scope);
			var call = bodyTyper.propertySetterCall(object, field.setter, value, span);
			return b().emitExpressionStmt(assigned == null ? call : assigned.setter(call), span);
		}
		return isStatic ? staticStore(DynamicMethods.staticOwner(session, owner), name, value, source.type, field.type,
			span, scope, assigned)
			: b().emitFieldAssign(object, name,
			session.representation.boundaryCast(value, field.storage.type, object.type), span);
	}

	/** A store of `value` to the static `name` of `owner`: a call of its setter where it is a property (`ClassProperties`). */
	function staticStore(owner:String, name:String, value:TypedExpression, assignedType:CompilerType,
			storedType:CompilerType, span:SourceSpan, scope:Scope, assigned:Null<AssignedValue>):TypedStmtId {
		var setterCall = ClassProperties.writeStatic(session, bodyTyper, owner, name, value, span, scope);
		if (setterCall != null)
			return b().emitExpressionStmt(setterStore(assigned, setterCall), span);
		refineStaticStore(scope, owner, name, assignedType, storedType);
		return b().emitStaticFieldAssign(owner, name, value, span);
	}

	/** A store to a static field replaces what earlier null checks said about it, and about anything reached through it. */
	static function refineStaticStore(scope:Scope, owner:String, name:String, assigned:CompilerType,
			stored:CompilerType):Void {
		var place = scope.places.staticField(owner, name, true);
		scope.invalidateExpression(place);
		scope.refineExpression(place, assignmentFlowType(assigned, stored));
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
			tryScope = new Scope(scope),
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
						case TDynamic:
							if (i != cCount - 1)
								fail(DiagnosticCode.NATIVE_OR_CATCH, "Dynamic catch must be the final catch clause",
									cSpan);
						case TInt, TFloat, TBool, TString:
						case TInstance(kind, _, arguments):
							if (Std.string(kind) != "class" && Std.string(kind) != "interface"
								&& Std.string(kind) != "enum")
								fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported catch binding type", cSpan);
							if (arguments.length != 0)
								fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported generic catch binding type", cSpan);
						default:
							fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported catch binding type", cSpan);
					}
					var catchScope = new Scope(scope);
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

	public function typeTry(tryBranch:Array<AstStatement>, catches:Array<AstCatch>, span:SourceSpan, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		var builder = b(),
			typedCatches:Array<TypedBodyCatch> = [],
			catchScopes:Array<Scope> = [],
			tryScope = new Scope(scope),
			exceptionalInvalidations = tryScope.trackInvalidations();
		var tryMark = builder.markStmts();
		bodyTyper.typeStatementsDirect(tryBranch, tryScope, result);
		var tryCount = builder.stmtStack.length - tryMark;
		var tryStart = builder.commitStmts(tryMark);
		for (i in 0...catches.length) {
			var catchClause = catches[i],
				loweredCatchType = bodyTyper.lowerType(catchClause.type, catchClause.span);
			switch loweredCatchType {
				case TDynamic:
					if (i != catches.length - 1)
						fail(DiagnosticCode.NATIVE_OR_CATCH, "Dynamic catch must be the final catch clause",
							catchClause.span);
				case TInt, TFloat, TBool, TString:
				case TInstance(kind, _, arguments):
					if (Std.string(kind) != "class" && Std.string(kind) != "interface" && Std.string(kind) != "enum")
						fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported catch binding type", catchClause.span);
					if (arguments.length != 0)
						fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported generic catch binding type",
							catchClause.span);
				default:
					fail(DiagnosticCode.NATIVE_OR_CATCH, "Unsupported catch binding type", catchClause.span);
			}
			var catchScope = new Scope(scope);
			// A handler can run after any prefix of the try body, not just after its final state.
			catchScope.applyInvalidations(exceptionalInvalidations);
			catchScopes.push(catchScope);
			var caught = catchScope.define(catchClause.name, loweredCatchType, catchClause.nameSpan);
			bodyTyper.bindCell(caught, loweredCatchType);
			var subject = catchSubject(loweredCatchType);
			var cMark = builder.markStmts();
			bodyTyper.typeStatementsDirect(catchClause.statements, catchScope, result);
			var cCount = builder.stmtStack.length - cMark;
			var cStart = builder.commitStmts(cMark);
			typedCatches.push(builder.makeCatch(caught.local, loweredCatchType, subject, cStart, cCount,
				catchClause.span));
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
		What a catch of `type` tests: the thrown value for Dynamic, else what haxe.Exception's catch helpers make of it. A module
		with a typed catch depends on haxe.Exception whenever the standard library has it (DependencyScanner); without one no
		thrown value is an exception, so a catch of another type tests the thrown value itself.
	**/
	function catchSubject(type:CompilerType):TypedCatchSubject {
		if (type.match(TDynamic))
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
		var thenScope = FlowAnalysis.narrowedScopeId(scope, builder, condId, true, session.isPureCall),
			elseScope = FlowAnalysis.narrowedScopeId(scope, builder, condId, false, session.isPureCall),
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
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session.isPureCall);
		return builder.emitIfId(condId, thenTypedStart, thenTypedCount, elseTypedStart, elseTypedCount, span);
	}

	public function typeIf(predicate:AstExpression, thenBranch:Array<AstStatement>, elseBranch:Array<AstStatement>,
			span:SourceSpan, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		var builder = b(),
			condId = ConversionResolver.boolValueId(bodyTyper.typeExpressionId(predicate, scope), bodyTyper,
				Condition("if"));
		if (!TypeRelations.equals(builder.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "If condition must be Bool", span);
		var thenScope = FlowAnalysis.narrowedScopeId(scope, builder, condId, true, session.isPureCall),
			elseScope = FlowAnalysis.narrowedScopeId(scope, builder, condId, false, session.isPureCall),
			mark = session.checkpoint(),
			thenMark = builder.markStmts(),
			thenFailure:Null<CompileError> = null;
		// The else branch is typed though the then branch failed, as Haxe reports the errors of both.
		try
			bodyTyper.typeStatementsDirect(thenBranch, thenScope, result)
		catch (error:CompileError) {
			if (error is DeclarationTypeTable.DeclarationCycle)
				throw error;
			session.rewind(mark);
			builder.truncateStmts(thenMark);
			thenFailure = error;
		}
		var thenCount = builder.stmtStack.length - thenMark;
		var thenStart = builder.commitStmts(thenMark);
		var elseMark = builder.markStmts();
		try
			bodyTyper.typeStatementsDirect(elseBranch, elseScope, result)
		catch (error:CompileError) {
			builder.truncateStmts(elseMark);
			if (thenFailure == null || (error is DeclarationTypeTable.DeclarationCycle))
				throw error;
			throw new CompileError(thenFailure.diagnostic, thenFailure.diagnostics.slice(1).concat(error.diagnostics));
		}
		var elseCount = builder.stmtStack.length - elseMark;
		var elseStart = builder.commitStmts(elseMark);
		if (thenFailure != null)
			throw thenFailure;
		var elseCanRun = !(builder.exprKindAt(condId) == KBoolLiteral && builder.exprArg0At(condId) != 0);
		var continuing:Array<Scope> = [];
		if (!alwaysExitsPool(thenStart, thenCount))
			continuing.push(thenScope);
		if (elseCanRun && (elseBranch.length == 0 || !alwaysExitsPool(elseStart, elseCount)))
			continuing.push(elseScope);
		scope.join(continuing);
		if (elseBranch.length == 0 && elseCanRun && alwaysExitsPool(thenStart, thenCount))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session.isPureCall);
		return builder.emitIfId(condId, thenStart, thenCount, elseStart, elseCount, span);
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
			FlowAnalysis.narrowedScopeId(scope, builder, condId, true, session.isPureCall), result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		if (!AstScan.breaksOutColumnar(body, bodyStartSrc, bodyCountSrc))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session.isPureCall);
		return builder.emitWhileId(condId, bodyStart, bodyCount, span);
	}

	public function typeColumnarDoWhile(body:AstBody, id:AstStmtId, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		var predId:AstExprId = body.stmtArg0At(id);
		var bodyStartSrc = body.stmtArg1At(id), bodyCountSrc = body.stmtArg2At(id);
		var span = body.stmtSpanAt(id);
		LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, predId, null, span);
		var builder = b(), bodyScope = new Scope(scope), context = session.currentContext;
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
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session.isPureCall);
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
			var iterId = bodyTyper.typeColumnarExpressionId(body, iterExprId, scope);
			var iterType = builder.exprTypeAt(iterId);
			var hasMapKey = builder.exprMapKeySourceAt(iterId) != compiler.types.TypedBody.TypedExprId.NONE;
			if (!hasMapKey) {
				var binding = scope.typedBindingId(builder, iterId);
				if (binding != null && scope.mapKeySourceOf(binding) != null)
					hasMapKey = true;
			}
			switch iterType {
				case TArray(elem) if (!hasMapKey):
					session.nullSafety.checkIterableId(builder, iterId);
					LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, AstExprId.NONE, null,
						span);
					var loopScope = new Scope(scope),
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
					LoopFlow.enterColumnar(session, scope, body, bodyStartSrc, bodyCountSrc, AstExprId.NONE, null,
						span);
					var loopScope = new Scope(scope),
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
			return typeForInOnTyped(builder.decodeExpr(iterId), name, valueName, body.decodeExpression(iterExprId),
				body.decodeBlock(bodyStartSrc, bodyCountSrc), span, keySpan, valueSpan, scope, result);
		}
		return typeForInOnTyped(builder.decodeExpr(bodyTyper.typeColumnarExpressionId(body, iterExprId, scope)), name,
			valueName, body.decodeExpression(iterExprId), body.decodeBlock(bodyStartSrc, bodyCountSrc), span, keySpan,
			valueSpan, scope, result);
	}

	public function typeWhile(predicate:AstExpression, body:Array<AstStatement>, span:SourceSpan, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		LoopFlow.enter(session, scope, body.concat([Expression(predicate, span)]), null, span);
		var builder = b(),
			condId = ConversionResolver.boolValueId(bodyTyper.typeExpressionId(predicate, scope), bodyTyper,
				Condition("while"));
		if (!TypeRelations.equals(builder.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "While condition must be Bool", span);
		var context = session.currentContext;
		context.loopDepth++;
		// The condition is evaluated right before every iteration, so what it proves holds where the body starts.
		var bodyMark = builder.markStmts();
		bodyTyper.typeStatementsDirect(body,
			FlowAnalysis.narrowedScopeId(scope, builder, condId, true, session.isPureCall), result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		// The loop ends when the condition is false, unless a break leaves it first.
		if (!AstScan.breaksOut(body))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session.isPureCall);
		return builder.emitWhileId(condId, bodyStart, bodyCount, span);
	}

	public function typeDoWhile(body:Array<AstStatement>, predicate:AstExpression, span:SourceSpan, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		LoopFlow.enter(session, scope, body.concat([Expression(predicate, span)]), null, span);
		var builder = b(), bodyScope = new Scope(scope), context = session.currentContext;
		context.loopDepth++;
		var bodyMark = builder.markStmts();
		bodyTyper.typeStatementsDirect(body, bodyScope, result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		var condId = ConversionResolver.boolValueId(bodyTyper.typeExpressionId(predicate, bodyScope), bodyTyper,
			Condition("while"));
		if (!TypeRelations.equals(builder.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "Do-while condition must be Bool", span);
		// The body runs at least once, so what it assigns and narrows holds afterwards, unless a break or continue can skip the
		// rest of it.
		if (!AstScan.breaksOut(body) && !AstScan.continuesOut(body))
			scope.join([bodyScope]);
		if (!AstScan.breaksOut(body))
			FlowAnalysis.refineAfterGuardId(scope, builder, condId, session.isPureCall);
		return builder.emitDoWhileId(bodyStart, bodyCount, condId, span);
	}

	public function typeForIn(name:String, valueName:Null<String>, iterable:AstExpression, body:Array<AstStatement>,
			span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>, scope:Scope,
			result:Null<CompilerType>):TypedStmtId {
		var builder = b();
		if (valueName == null) {
			var iterId = bodyTyper.typeExpressionId(iterable, scope);
			var iterType = builder.exprTypeAt(iterId);
			var hasMapKey = builder.exprMapKeySourceAt(iterId) != compiler.types.TypedBody.TypedExprId.NONE;
			if (!hasMapKey) {
				var binding = scope.typedBindingId(builder, iterId);
				if (binding != null && scope.mapKeySourceOf(binding) != null)
					hasMapKey = true;
			}
			switch iterType {
				case TArray(elem) if (!hasMapKey):
					session.nullSafety.checkIterableId(builder, iterId);
					LoopFlow.enter(session, scope, body, null, span);
					var loopScope = new Scope(scope),
						keyBinding = loopScope.define(name, elem, keySpan);
					bodyTyper.bindCell(keyBinding, elem);
					var context = session.currentContext;
					context.loopDepth++;
					var bodyMark = builder.markStmts();
					bodyTyper.typeStatementsDirect(body, loopScope, result);
					var bodyCount = builder.stmtStack.length - bodyMark;
					var bodyStart = builder.commitStmts(bodyMark);
					context.loopDepth--;
					return builder.emitForInId(keyBinding.local, null, iterId, bodyStart, bodyCount, span);
				case TIterator(elem) if (builder.exprKindAt(iterId) == KRange):
					session.nullSafety.checkIterableId(builder, iterId);
					LoopFlow.enter(session, scope, body, null, span);
					var loopScope = new Scope(scope),
						keyBinding = loopScope.define(name, elem, keySpan);
					bodyTyper.bindCell(keyBinding, elem);
					var context = session.currentContext;
					context.loopDepth++;
					var bodyMark = builder.markStmts();
					bodyTyper.typeStatementsDirect(body, loopScope, result);
					var bodyCount = builder.stmtStack.length - bodyMark;
					var bodyStart = builder.commitStmts(bodyMark);
					context.loopDepth--;
					return builder.emitForInId(keyBinding.local, null, iterId, bodyStart, bodyCount, span);
				default:
			}
			return typeForInOnTyped(builder.decodeExpr(iterId), name, valueName, iterable, body, span, keySpan,
				valueSpan, scope, result);
		}
		return typeForInOnTyped(bodyTyper.typeExpression(iterable, scope), name, valueName, iterable, body, span,
			keySpan, valueSpan, scope, result);
	}

	function typeForInOnTyped(declaredIterable:TypedExpression, name:String, valueName:Null<String>,
			iterable:AstExpression, body:Array<AstStatement>, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var typedIterable = BodyTyper.unwrapNullable(declaredIterable);
		session.nullSafety.checkIterable(declaredIterable);
		// Haxe iterates an abstract through the `iterator()` or `keyValueIterator()` it declares: the loop runs over that call.
		var declared = IterationProtocol.declaredBy(session.declarations, typedIterable.type, valueName != null);
		if (declared != null)
			return typeForIn(name, valueName, MethodCall(iterable, declared, [], span), body, span, keySpan, valueSpan,
				scope,
				result);
		if (IterationProtocol.structuralIterator(typedIterable.type))
			IterationProtocol.invalidateEffects(session, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, typedIterable.type, "iterator");
		if (forwardedArray != null)
			typedIterable = session.representation.boundaryCast(typedIterable, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, typedIterable.type,
			valueName == null ? "iterator" : "keyValueIterator");
		if (forwardedMap != null)
			typedIterable = session.representation.boundaryCast(typedIterable, forwardedMap);
		// Haxe iterates any class instance or structure through its `iterator()` method.
		if (valueName == null
			&& IterationProtocol.structuralIterator(typedIterable.type)
			&& IterationProtocol.method(session.declarations, typedIterable.type, "iterator") != null)
			typedIterable = BodyTyper.unwrapNullable(IterationProtocol.call(session, typedIterable, "iterator"));
		// `for (index => element in array)` is a loop over the indices that binds each element.
		if (valueName != null)
			switch typedIterable.type {
				case TArray(_):
					var array = session.temporary("__haxeon_array" + span.start),
						loopBody:Array<AstStatement> = [
							VarDeclaration(valueName, null, Index(TemporaryVariable(array, span),
								DeclaredVariable(name, keySpan.start, span), span), span,
								BindingWalker.valuePosition(valueSpan, span))
						];
					for (statement in body)
						loopBody.push(statement);
					return typeIf(BoolLiteral(true, span), [
						TemporaryDeclaration(array, null, iterable, span),
						ForIn(name, null,
							Range(IntegerLiteral(0, span), Member(TemporaryVariable(array, span), "length",
							span), span), loopBody, span, keySpan, null)
					], [], span, scope, result);
				case TMap(_, _):
				case type if (IterationProtocol.structuralIterator(type) || type.match(TIterator(_))):
					return typeKeyValueForIn(name, keySpan, valueName, BindingWalker.valuePosition(valueSpan, span),
						iterable,
						typedIterable, body, span, scope, result);
				default:
			}
		typedIterable = BuiltinMethodCalls.iterationParameterSource(typedIterable, scope);
		var originalIterable = typedIterable,
			walk = BuiltinMethodCalls.mapLoopSource(typedIterable, valueName);
		LoopFlow.enter(session, scope, body, [name, valueName], span);
		var element:CompilerType = if (walk != null) switch walk.map.type {
			case TMap(key, value):
				DeclaredConformance.requireMapRuntime(session, key, value, span);
				walk.bindsKey ? key : value;
			default: throw new InternalError("A map loop walks a map");
		} else switch typedIterable.type {
			case TArray(element): element;
			case TIterator(element): element;
			case TRange: TInt;
			default:
				var item = valueName == null ? IterationProtocol.element(session.declarations, typedIterable.type,
					false) : null;
				if (item == null)
					fail(DiagnosticCode.INDEX_OR_ITERATION,
						"For-in requires an iterable or an iterator with hasNext():Bool and next()", span);
				item;
		};
		var loopScope = new Scope(scope);
		var keyBinding = loopScope.define(name, element, keySpan),
			valueBinding:Null<LocalBinding> = null;
		bodyTyper.bindCell(keyBinding, element);
		// The body may remove an entry and read it again, so what is known of the entries holds only when it removes none.
		if (valueName == null && !AstScan.mayRemoveMapEntries(body, name)) {
			var map = BuiltinMethodCalls.mapKeyIteratorSource(originalIterable);
			if (map == null)
				map = FlowAnalysis.mapKeySource(originalIterable, scope);
			if (map != null) {
				var key = new TypedExpression(TLocal(keyBinding.local), element, span),
					entry = FlowAnalysis.mapEntryPlace(map, key, scope.places, true);
				if (entry != null)
					switch map.type {
						case TMap(_, value):
							loopScope.refineExpression(entry, value,
								FlowAnalysis.entryFactsSurviveCalls(scope, map));
						default:
					}
			}
		}
		if (valueName != null)
			switch originalIterable.type {
				case TMap(_, value):
					valueBinding = loopScope.define(valueName, value, BindingWalker.valuePosition(valueSpan, span));
					bodyTyper.bindCell(valueBinding, value);
				default:
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Key/value for-in requires a Map", span);
			}
		var builder = b(), context = session.currentContext;
		context.loopDepth++;
		var bodyMark = builder.markStmts();
		bodyTyper.typeStatementsDirect(body, loopScope, result);
		var bodyCount = builder.stmtStack.length - bodyMark;
		var bodyStart = builder.commitStmts(bodyMark);
		context.loopDepth--;
		var valueLocal:Null<TypedLocal> = valueBinding == null ? null : valueBinding.local;
		if (IterationProtocol.structuralIterator(typedIterable.type)) {
			var held = new TypedLocal("$for-iterator:" + span.start);
			var receiver = new TypedExpression(TLocal(held), typedIterable.type, span);
			var hasNext = IterationProtocol.call(session, receiver, "hasNext");
			var next = IterationProtocol.call(session, receiver, "next");
			var loopMark = builder.markStmts();
			builder.pushStmt(builder.emitVar(keyBinding.local, next, span));
			for (i in 0...bodyCount)
				builder.pushStmt(builder.poolAt(bodyStart + i));
			var loopCount = builder.stmtStack.length - loopMark;
			var loopStart = builder.commitStmts(loopMark);
			var ifMark = builder.markStmts();
			builder.pushStmt(builder.emitVar(held, typedIterable, span));
			builder.pushStmt(builder.emitWhile(hasNext, loopStart, loopCount, span));
			var ifCount = builder.stmtStack.length - ifMark;
			var ifStart = builder.commitStmts(ifMark);
			return builder.emitIfId(builder.emitBoolLiteral(true, TBool, span), ifStart, ifCount, 0, 0, span);
		}
		if (walk != null)
			return builder.emitForIn(walk.bindsKey ? keyBinding.local : null,
				walk.bindsKey ? valueLocal : keyBinding.local, walk.map, bodyStart, bodyCount, span);
		return builder.emitForIn(keyBinding.local, null, typedIterable, bodyStart, bodyCount, span);
	}

	/**
	 * `for (key => value in iterable)` over anything but an array or a map, as Haxe types it: a loop over the entries of
	 * `keyValueSource`, each `next()` giving the `key` and `value` fields the loop binds afresh for every step.
	 */
	function typeKeyValueForIn(name:String, keySpan:SourceSpan, valueName:String, valueSpan:SourceSpan,
			iterable:AstExpression, typedIterable:TypedExpression,
			body:Array<AstStatement>, span:SourceSpan, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var iterator = session.temporary("__haxeon_key_value_iterator" + span.start),
			entry = session.temporary("__haxeon_key_value_entry" + span.start),
			step:Array<AstStatement> = [
				TemporaryDeclaration(entry, null, MethodCall(TemporaryVariable(iterator, span), "next", [], span),
					span),
				VarDeclaration(name, null, Member(TemporaryVariable(entry, span), "key", span), span, keySpan),
				VarDeclaration(valueName, null, Member(TemporaryVariable(entry, span), "value", span), span, valueSpan)
			];
		for (statement in body)
			step.push(statement);
		return typeIf(BoolLiteral(true, span), [
			TemporaryDeclaration(iterator, null, keyValueSource(session, iterable, typedIterable, span), span),
			While(MethodCall(TemporaryVariable(iterator, span), "hasNext", [], span), step, span)
		], [], span, scope, result);
	}

	/**
	 * The iterator a key-value loop over `iterable` (typed as `typedIterable`, neither an array nor a map) reads its entries from,
	 * as Haxe finds it: the value's `keyValueIterator()`, else the value itself when it is an iterator. Its entries must have
	 * `key` and `value` fields; Haxe reports a missing one at the iterated expression (`Int has no field key`).
	 */
	public static function keyValueSource(session:TypingSession, iterable:AstExpression, typedIterable:TypedExpression,
			span:SourceSpan):AstExpression {
		var type = typedIterable.type, declarations = session.declarations;
		var iteratorType = IterationProtocol.result(declarations, type, "keyValueIterator");
		var entryType = IterationProtocol.element(declarations, iteratorType ?? type, false);
		if (entryType == null)
			throw MissingMember.field(MissingMember.haxeType(type), "keyValueIterator", typedIterable.span);
		for (field in ["key", "value"])
			if (!entryType.match(TDynamic) && IterationProtocol.method(declarations, entryType, field) == null)
				throw MissingMember.field(MissingMember.haxeType(entryType), field, typedIterable.span);
		return iteratorType == null ? iterable : MethodCall(iterable, "keyValueIterator", [], span);
	}

	static function hasSpecialPatternColumnar(body:AstBody, id:AstExprId):Bool {
		return switch body.exprKindAt(id) {
			case KExtractor | KObjectLiteral: true;
			case KCapture: hasSpecialPatternColumnar(body, body.exprArg1At(id));
			case KOr: hasSpecialPatternColumnar(body, body.exprArg0At(id))
				|| hasSpecialPatternColumnar(body, body.exprArg1At(id));
			case KCall:
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					if (hasSpecialPatternColumnar(body, body.poolAt(start + i)))
						return true;
				false;
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (hasSpecialPatternColumnar(body, body.poolAt(start + i)))
						return true;
				false;
			default: false;
		};
	}

	public function typeColumnarSwitch(body:AstBody, id:AstStmtId, scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var meta = body.stmtArg1At(id);
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var coldData = body.cold;
		var caseTable = coldData == null ? null : coldData.switchCases;
		if (caseTable != null)
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				for (j in 0...sc.patternsCount)
					if (hasSpecialPatternColumnar(body, body.poolAt(sc.patternsStart + j)))
						return TypedStmtId.NONE;
			}
		var subjectId:AstExprId = body.stmtArg0At(id);
		var span = body.stmtSpanAt(id);
		var hasDefault = body.stmtArg2At(id) != 0;
		var builder = b();
		var typedExpression:TypedExpression;
		if (body.exprKindAt(subjectId) == KArrayLiteral) {
			var decodedSubject = body.decodeExpression(subjectId);
			var tupleElements = TupleSwitch.subjectElements(decodedSubject);
			typedExpression = tupleElements == null ? builder.decodeExpr(bodyTyper.typeColumnarExpressionId(body,
				subjectId, scope)) : TupleSwitch.typeSubject(bodyTyper, tupleElements, span, scope);
		} else {
			typedExpression = builder.decodeExpr(bodyTyper.typeColumnarExpressionId(body, subjectId, scope));
		}
		var tupleTypes = TupleSwitch.elementTypes(typedExpression),
			constantType = bodyTyper.switchConstantType(typedExpression.type);
		var wholeValue = false;
		var decodedPatterns:Array<Array<AstExpression>> = [];
		if (caseTable != null)
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				decodedPatterns.push(body.decodeExpressions(sc.patternsStart, sc.patternsCount));
			}
		if (tupleTypes == null && constantType == null && !isArraySwitchable(typedExpression.type)
			&& !BodyTyper.isEnum(typedExpression.type)) {
			var allPatterns:Array<AstExpression> = [];
			for (ps in decodedPatterns)
				for (p in ps)
					allPatterns.push(p);
			if (!TupleSwitch.wholeValueCases(allPatterns))
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Switch requires an Int, String, Bool, array, or enum value",
					typedExpression.span);
			typedExpression = TupleSwitch.wholeValue(typedExpression);
			wholeValue = true;
			tupleTypes = TupleSwitch.elementTypes(typedExpression);
			for (i in 0...decodedPatterns.length)
				decodedPatterns[i] = [for (p in decodedPatterns[i]) TupleSwitch.wholeValuePattern(p)];
		}
		var typedCases:Array<TypedSwitchCase> = [],
			builtCases:Array<TypedBodySwitchCase> = [],
			caseScopes:Array<Scope> = [],
			seenCases:Map<String, Bool> = [],
			caseTyper = new SwitchCaseTyper(bodyTyper);
		if (caseTable != null)
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				var caseScope = new Scope(scope),
					matches = caseTyper.typePatterns(decodedPatterns[i], body.extraSpanAt(sc.span), typedExpression,
						tupleTypes, constantType, scope, caseScope, sc.guardExpr != AstExprId.NONE, seenCases);
				var typedGuard:Null<TypedExpression> = null;
				if (sc.guardExpr != AstExprId.NONE) {
					var gId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, sc.guardExpr, caseScope),
						TBool, "switch guard", DiagnosticCode.TYPE_CONSTRAINT, Condition("if"));
					caseScope = FlowAnalysis.narrowedScopeId(caseScope, builder, gId, true, session.isPureCall);
					typedGuard = builder.decodeExpr(gId);
				}
				var cMark = builder.markStmts();
				bodyTyper.typeColumnarBlock(body, sc.stmtsStart, sc.stmtsCount, caseScope, result);
				var cCountTyped = builder.stmtStack.length - cMark;
				var cStartTyped = builder.commitStmts(cMark);
				caseScopes.push(caseScope);
				var arms = [for (match in matches) SwitchCaseTyper.arm(match, typedGuard)];
				typedCases.push({arms: arms, statements: []});
				builtCases.push(builder.makeSwitchCase(arms, cStartTyped, cCountTyped));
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
		if (BodyTyper.isEnum(typedExpression.type) && !hasDefault && !seenCases.exists("$catchall")) {
			var enumName = Std.string(BodyTyper.enumName(typedExpression.type));
			var missing:Array<String> = [],
				coverageCases:Array<TypedSwitchCoverageCase> =
					[for (switchCase in typedCases) for (arm in switchCase.arms)
					{
						constructorIndex: arm.constructorIndex,
						subjectBinding: arm.subjectBinding,
						isCatchAll: arm.isCatchAll,
						guard: arm.guard,
						predicates: arm.predicates
					}];
			if (session.enumDecls.exists(enumName)) {
				var enumDecl = session.enumDecls.get(enumName);
				for (index in 0...enumDecl.cases.length)
					if (!seenCases.exists('enum:$enumName:$index')
						&& !bodyTyper.enumCaseCovered(typedExpression.type, index, coverageCases))
						missing.push(enumDecl.cases[index].name);
			}
			if (missing.length == 0) {
				var nullWitness = SwitchNullCoverage.witness(session, bodyTyper, typedExpression.type,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
				if (nullWitness != null)
					missing.push(nullWitness);
			}
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Enum switch is missing cases: ${missing.join(", ")}',
					span);
		}
		if (isBoolSwitch(typedExpression.type) && !hasDefault && !seenCases.exists("$catchall")) {
			var missing = [for (value in ["true", "false"]) if (!seenCases.exists('bool:$value')) value];
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Bool switch is missing cases: ${missing.join(", ")}',
					span);
		}
		var unmatchedEnumAbstract:Null<TypedExpression> = null;
		if (!hasDefault && !seenCases.exists("$catchall")) {
			var values = bodyTyper.closedEnumAbstractValues(typedExpression.type);
			if (values != null) {
				var missing =
					[for (value in values) if (value.key != "null" && !seenCases.exists(value.key)) value.name];
				if (missing.length > 0)
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						bodyTyper.missingEnumAbstractValues(typedExpression.type, missing), span);
				unmatchedEnumAbstract = bodyTyper.unmatchedValue(typedExpression.type, span);
				var nullArm = SwitchNullCoverage.nullAccessArm(typedExpression, seenCases, span);
				if (nullArm != null) {
					var nullMark = builder.markStmts();
					builder.pushStmt(builder.emitThrow(SwitchNullCoverage.nullAccess(span), span));
					var nullStart = builder.commitStmts(nullMark);
					typedCases.push({arms: [nullArm], statements: []});
					builtCases.push(builder.makeSwitchCase([nullArm], nullStart, 1));
					caseScopes.push(new Scope(scope));
				}
			}
		}
		var defaultScope = new Scope(scope),
			defMark = builder.markStmts(),
			continuing:Array<Scope> = [];
		bodyTyper.typeColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), defaultScope, result);
		var defCount = builder.stmtStack.length - defMark;
		var defStart = builder.commitStmts(defMark);
		if (unmatchedEnumAbstract != null) {
			var unmMark = builder.markStmts();
			builder.pushStmt(builder.emitThrow(unmatchedEnumAbstract, span));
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
		} else if (tupleTypes == null && !bodyTyper.exhaustiveSwitch(typedExpression.type, typedCases))
			continuing.push(scope);
		scope.join(continuing);
		return builder.emitSwitch(typedExpression, builtCases, defStart, defCount, hasDefault, span);
	}

	public function typeSwitch(expression:AstExpression, cases:Array<AstSwitchCase>, defaultBranch:Array<AstStatement>,
			hasDefault:Bool, span:SourceSpan,
			scope:Scope, result:Null<CompilerType>):TypedStmtId {
		var tupleElements = TupleSwitch.subjectElements(expression),
			typedExpression = tupleElements == null ? bodyTyper.typeExpression(expression,
				scope) : TupleSwitch.typeSubject(bodyTyper, tupleElements, span, scope),
			tupleTypes = TupleSwitch.elementTypes(typedExpression),
			constantType = bodyTyper.switchConstantType(typedExpression.type);
		var wholeValue = false;
		if (tupleTypes == null && constantType == null && !isArraySwitchable(typedExpression.type)
			&& !BodyTyper.isEnum(typedExpression.type)) {
			if (!TupleSwitch.wholeValueCases(compiler.syntax.SwitchCases.patterns(cases)))
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Switch requires an Int, String, Bool, array, or enum value",
					typedExpression.span);
			// `_`, names and `null` match any value: as the tuple of that one value (`TupleSwitch.wholeValueCases`).
			typedExpression = TupleSwitch.wholeValue(typedExpression);
			wholeValue = true;
			tupleTypes = TupleSwitch.elementTypes(typedExpression);
			cases = [for (switchCase in cases)
				{
					patterns: [for (pattern in switchCase.patterns) TupleSwitch.wholeValuePattern(pattern)],
					guard: switchCase.guard,
					statements: switchCase.statements,
					span: switchCase.span
				}];
		}
		var builder = b(),
			typedCases:Array<TypedSwitchCase> = [],
			builtCases:Array<TypedBodySwitchCase> = [],
			caseScopes:Array<Scope> = [],
			seenCases:Map<String, Bool> = [],
			caseTyper = new SwitchCaseTyper(bodyTyper);
		for (switchCase in cases) {
			var caseScope = new Scope(scope),
				matches = caseTyper.typePatterns(switchCase.patterns, switchCase.span, typedExpression, tupleTypes,
					constantType, scope, caseScope, switchCase.guard != null, seenCases);
			var parsedGuard = switchCase.guard,
				typedGuard = parsedGuard == null
					? null : bodyTyper.coerce(bodyTyper.typeExpression(parsedGuard, caseScope),
					TBool, "switch guard", DiagnosticCode.TYPE_CONSTRAINT, Condition("if"));
			if (typedGuard != null)
				caseScope = FlowAnalysis.narrowedScope(caseScope, typedGuard, true, session.isPureCall);
			var cMark = builder.markStmts();
			bodyTyper.typeStatementsDirect(switchCase.statements, caseScope, result);
			var cCount = builder.stmtStack.length - cMark;
			var cStart = builder.commitStmts(cMark);
			caseScopes.push(caseScope);
			var arms = [for (match in matches) SwitchCaseTyper.arm(match, typedGuard)];
			typedCases.push({arms: arms, statements: []});
			builtCases.push(builder.makeSwitchCase(arms, cStart, cCount));
		}
		if (tupleTypes != null && !hasDefault) {
			var arms = [for (typedCase in typedCases) for (arm in typedCase.arms) arm],
				unmatched = TupleSwitch.unmatched(session, bodyTyper, tupleTypes, arms, true);
			if (unmatched == null)
				unmatched = SwitchNullCoverage.tupleWitness(session, bodyTyper, tupleTypes, arms);
			if (unmatched != null)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					TupleSwitch.missingCases(unmatched, bodyTyper.structureSwitchColumns(span), wholeValue),
					span);
			// A statement may leave values of an Int or String element unmatched, as in Haxe: such a tuple runs no case.
			if (TupleSwitch.unmatched(session, bodyTyper, tupleTypes, arms) != null)
				hasDefault = true;
		}
		if (BodyTyper.isEnum(typedExpression.type) && !hasDefault && !seenCases.exists("$catchall")) {
			var enumName = Std.string(BodyTyper.enumName(typedExpression.type));
			var missing:Array<String> = [],
				coverageCases:Array<TypedSwitchCoverageCase> =
					[for (switchCase in typedCases) for (arm in switchCase.arms)
					{
						constructorIndex: arm.constructorIndex,
						subjectBinding: arm.subjectBinding,
						isCatchAll: arm.isCatchAll,
						guard: arm.guard,
						predicates: arm.predicates
					}];
			if (session.enumDecls.exists(enumName)) {
				var enumDecl = session.enumDecls.get(enumName);
				for (index in 0...enumDecl.cases.length)
					if (!seenCases.exists('enum:$enumName:$index')
						&& !bodyTyper.enumCaseCovered(typedExpression.type, index, coverageCases))
						missing.push(enumDecl.cases[index].name);
			}
			// As in Haxe, the subject itself need not match null (it fails with a null access); a nullable payload below it
			// must (SwitchNullCoverage).
			if (missing.length == 0) {
				var nullWitness = SwitchNullCoverage.witness(session, bodyTyper, typedExpression.type,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
				if (nullWitness != null)
					missing.push(nullWitness);
			}
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Enum switch is missing cases: ${missing.join(", ")}',
					span);
		}
		// A switch over Bool covers `true` and `false`, as Haxe requires of a statement too; one over Null<Bool> need not match
		// null (it reads as false).
		if (isBoolSwitch(typedExpression.type) && !hasDefault && !seenCases.exists("$catchall")) {
			var missing = [for (value in ["true", "false"]) if (!seenCases.exists('bool:$value')) value];
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Bool switch is missing cases: ${missing.join(", ")}',
					span);
		}
		// A switch over a closed enum abstract covers every declared value, as one over an enum covers every constructor.
		// Its implicit default throws, so a value outside the declared set fails at the switch rather than skipping it. As
		// over an enum, a nullable subject need not match null: a null its arms leave throws "Null access".
		var unmatchedEnumAbstract:Null<TypedExpression> = null;
		if (!hasDefault && !seenCases.exists("$catchall")) {
			var values = bodyTyper.closedEnumAbstractValues(typedExpression.type);
			if (values != null) {
				var missing =
					[for (value in values) if (value.key != "null" && !seenCases.exists(value.key)) value.name];
				if (missing.length > 0)
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						bodyTyper.missingEnumAbstractValues(typedExpression.type, missing), span);
				unmatchedEnumAbstract = bodyTyper.unmatchedValue(typedExpression.type, span);
				var nullArm = SwitchNullCoverage.nullAccessArm(typedExpression, seenCases, span);
				if (nullArm != null) {
					var nullMark = builder.markStmts();
					builder.pushStmt(builder.emitThrow(SwitchNullCoverage.nullAccess(span), span));
					var nullStart = builder.commitStmts(nullMark);
					typedCases.push({arms: [nullArm], statements: []});
					builtCases.push(builder.makeSwitchCase([nullArm], nullStart, 1));
					caseScopes.push(new Scope(scope));
				}
			}
		}
		var defaultScope = new Scope(scope),
			defMark = builder.markStmts(),
			continuing:Array<Scope> = [];
		bodyTyper.typeStatementsDirect(defaultBranch, defaultScope, result);
		var defCount = builder.stmtStack.length - defMark;
		var defStart = builder.commitStmts(defMark);
		if (unmatchedEnumAbstract != null) {
			var unmMark = builder.markStmts();
			builder.pushStmt(builder.emitThrow(unmatchedEnumAbstract, span));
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
		} else if (tupleTypes == null && !bodyTyper.exhaustiveSwitch(typedExpression.type, typedCases))
			continuing.push(scope);
		scope.join(continuing);
		return builder.emitSwitch(typedExpression, builtCases, defStart, defCount, hasDefault, span);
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

	static function rejectFinalAnonymousFieldMutation(type:CompilerType, name:String, span:SourceSpan):Void
		switch type {
			case TAnonymous(_, fields):
				for (field in fields)
					if (field.name == name && field.isFinal)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Final anonymous field "$name" cannot be assigned',
							span);
			default:
		}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
