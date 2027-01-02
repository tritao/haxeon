package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.semantic.LambdaName;
import compiler.core.InternalError;
import compiler.syntax.ArgumentFlags;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.AstBody;
import compiler.syntax.AstPredicates;
import compiler.syntax.AsyncPlan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.types.analysis.ClosureEscapes;
import compiler.types.analysis.ClosureEscapes.CheckedParameter;
import compiler.types.analysis.ScopedSpans;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.CellStorageKind;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.ControlFlow;
import compiler.types.analysis.BodyResolution;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.types.analysis.StorageRequirements;
import compiler.types.analysis.Scope;
import compiler.types.typing.calls.DefaultArguments;
import compiler.types.typing.calls.VoidArguments;

/** Types lambda bodies and coordinates their capture and closure-conversion records. */
class ClosureTyper {
	final session:TypingSession;
	final bodyTyper:BodyTyping;

	public function new(session:TypingSession, bodyTyper:BodyTyping) {
		this.session = session;
		this.bodyTyper = bodyTyper;
	}

	static function requiredCell(cell:Null<String>, name:String):String {
		if (cell == null)
			throw new InternalError('Missing capture cell for "$name"');
		return cell;
	}

	/**
	 * What the lambda sees of the locals around it and writes of its own (`BodyResolution.lambdaFacts`): from its function's
	 * resolution, or, for a lambda the typer built (`resolved` null), from resolving its statements, prologue first, within the
	 * locals `scope` makes visible. A source lambda's resolution leaves out its default-argument prologue, whose fills run before the
	 * body can make a closure and are no write one must share (`BodyTyper.typeFunction`).
	 */
	function lambdaFacts(arguments:Array<AstArgument>,
			resolved:Null<compiler.types.analysis.BodyResolution.LambdaFacts>,
			built:() -> Array<AstStatement>, scope:Scope):compiler.types.analysis.BodyResolution.LambdaFacts
		return resolved != null ? resolved : BodyResolution.of(arguments, built(),
			scope.visibleDeclarations()).bodyFacts();

	/** Whether a place of type `type` holds a struct, or room for one, rather than a reference. */
	function holdsStruct(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TNullable(inner): holdsStruct(inner);
			case other: session.relations.isStruct(other);
		};

	/** Whether the last statement of a typed body is an expression of type Void, whose value an arrow returning it is nothing. */
	static function endsInVoid(statements:Array<compiler.types.TypedAst.TypedStatement>):Bool
		return statements.length > 0 && switch statements[statements.length - 1] {
			case TExpression(expression, _): compiler.types.Monomorphs.follow(expression.type).match(TVoid);
			default: false;
		};

	/** Columnar version of `typeLambda`: emits `KLambda` directly onto `bodyTyper.activeBuilder`. */
	public function typeLambdaId(arguments:Array<AstArgument>, body:AstBody, start:Int, count:Int, identity:String,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, inferDynamicLambdaResult:Bool,
			outerContext:TypingContext, ?generic:LocalGenericFunction,
			?variantSubstitutions:Map<String, CompilerType>, isAsync:Bool = false):TypedExprId {
		var parts = typeLambdaParts(arguments, body, start, count, identity, span, scope, expectedType,
			inferDynamicLambdaResult, outerContext, generic, variantSubstitutions, isAsync);
		return bodyTyper.activeBuilder.emitLambda(parts.name, parts.environment, parts.captures, parts.type,
			parts.span);
	}

	public function typeLambdaParts(arguments:Array<AstArgument>, body:AstBody, start:Int, count:Int, identity:String,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>, inferDynamicLambdaResult:Bool,
			outerContext:TypingContext, ?generic:LocalGenericFunction,
			?variantSubstitutions:Map<String, CompilerType>, isAsync:Bool = false):{
				name:String,
				environment:Null<String>,
				captures:Array<TypedCapture>,
				type:CompilerType,
				span:SourceSpan
			} {
		// The lambda, and its variants typed later, keep the scope they are made in.
		compiler.types.analysis.ScopePool.worker().keep();
		var lambdaSubstitutions = variantSubstitutions
			?? (generic == null ? outerContext.typeSubstitutions : generic.own);
		var elaborationMark = generic == null ? null : session.closureConversion.mark(),
			usesMark = session.output.parameterUseCount();
		var lambdaKey = '${outerContext.name}:${span.file.path}:${span.start}';
		if (span.generatedReason != null)
			lambdaKey += ':${span.end}:${span.generatedReason}';
		if (variantSubstitutions != null)
			lambdaKey += ':$identity';
		var expectedFunction = expectedFunctionType(expectedType),
			inferContextualResult = expectedFunction != null && (switch (expectedFunction.result) {
				case TDynamic: true;
				default: false;
			}) && inferDynamicLambdaResult;
		var asyncTaskType:Null<CompilerType> = null;
		if (isAsync) {
			var decoded = body.decodeBlock(start, count);
			var isVoid = false;
			var isInferredValue = false;
			var innerType:CompilerType = TVoid;
			if (expectedFunction != null) {
				var followedRes = compiler.types.Monomorphs.follow(expectedFunction.result);
				switch followedRes {
					case TDynamic | TMonomorph(_):
						isVoid = AsyncLowerer.answersNothing(decoded);
						isInferredValue = !isVoid;
						if (!isVoid) {
							var created = session.monomorphs.create("async lambda return value", span);
							innerType = created != null ? created : TDynamic;
						}
					case TInstance(compiler.types.Type.NominalKind.Class, decl, args)
						if (decl.name == compiler.core.StdlibNames.FUTURE && args.length == 1):
						innerType = args[0];
						// As for a lambda that is not async, a body without a value makes a callback's open `T` Void. One whose value
						// turns out to be Void does as it is typed (`AsyncLowerer.storeResultStmt`).
						if (compiler.types.Monomorphs.isUnbound(innerType) && AsyncLowerer.answersNothing(decoded))
							compiler.types.Monomorphs.close(innerType, TVoid);
						isVoid = compiler.types.Monomorphs.follow(innerType).match(TVoid);
						// A callback's open `T` is known only once the body is typed, as an unannotated lambda's result is: a promise
						// made before would be one of an unknown type, shared by every such lambda.
						isInferredValue = compiler.types.Monomorphs.isUnbound(innerType);
					default:
						fail(DiagnosticCode.TYPE_CONSTRAINT,
							'An `async` function must return `std.async.Future<T>`, got `${compiler.semantic.SemanticSignature.type(followedRes)}`',
							span);
				}
			} else {
				isVoid = AsyncLowerer.answersNothing(decoded);
				isInferredValue = !isVoid;
				if (!isVoid) {
					var created = session.monomorphs.create("async lambda return value", span);
					innerType = created != null ? created : TDynamic;
				}
			}
			asyncTaskType = TInstance(compiler.types.Type.NominalKind.Class,
				compiler.types.DeclarationIndex.DeclarationId.of(compiler.core.StdlibNames.ASYNC_TASK),
				[innerType]);
			var lowered = AsyncLowerer.lower(decoded, span, isVoid, isInferredValue, outerContext.temporaries);
			var encoded = AstBody.encode(lowered);
			body = encoded;
			start = encoded.rootStart;
			count = encoded.rootCount;
			span = SourceSpan.generatedIn(span.file, span.start, span.end, 'async:lambda:${span.start}');
		}
		if (expectedFunction != null)
			arguments = VoidArguments.fill(arguments, expectedFunction.arguments,
				({optional: false, name: "_", type: InferredType, span: span}:AstArgument));
		if (expectedFunction != null && expectedFunction.arguments.length != arguments.length)
			fail(DiagnosticCode.CALL_FORM,
				'Lambda expects ${expectedFunction.arguments.length} arguments, got ${arguments.length}',
				span);
		BodyTyper.rejectDuplicateParameters(arguments);
		var lambdaArguments:Array<TypedArgument> = [],
			lambdaScope = new Scope();
		for (i in 0...arguments.length) {
			var argument = arguments[i],
				localName = argument.name == "_" ? '$' + 'discard:$i' : argument.name;
			var argumentType = (switch (argument.type) {
				case InferredType: true;
				default: false;
			}) ? (expectedFunction == null ? null : expectedFunction.arguments[i]) : (generic == null
				&& variantSubstitutions == null)
				? bodyTyper.lowerType(argument.type, argument.span)
				: session.declarations.resolve(argument.type, argument.span, lambdaSubstitutions);
			if (argumentType != null
				&& (switch (argument.type) {
					case InferredType: false;
					default: true;
				})
					&& compiler.syntax.AstPredicates.isNullableArgument(argument))
					argumentType = switch argumentType {
				case TNullable(_): argumentType;
				default: TNullable(argumentType);
			};
			if (argumentType == null)
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer lambda parameter "${argument.name}" without a function context',
					argument.span);
			else {
				// A lambda has no direct entry: it takes `Null<T>` for an argument with a value default and fills it itself.
				var declaredType:CompilerType = argumentType;
				var resolvedType:CompilerType = DefaultArguments.valueDefault(argument, declaredType, session.relations)
					? TNullable(declaredType) : declaredType;
				// A typed argument need only take what the context passes, as Haxe unifies a function's arguments the
				// other way round: `(text:String) -> ...` stands for a `Dynamic->Void`.
				if (expectedFunction != null && !TypeRelations.equals(resolvedType, expectedFunction.arguments[i])
					&& !TypeRelations.equals(declaredType, expectedFunction.arguments[i])
					&& !session.relations.convertsInFunction(expectedFunction.arguments[i], resolvedType))
					fail(DiagnosticCode.TYPE_CONSTRAINT, "Lambda argument type does not match its context",
						argument.span);
				var filledByCallee = DefaultArguments.filledByCallee(argument, resolvedType, session.relations);
				lambdaArguments.push({
					local: lambdaScope.define(localName, resolvedType, argument.span).local,
					type: resolvedType,
					filledByCallee: filledByCallee ? true : null
				});
			}
		}
		var argumentTypes = [for (argument in lambdaArguments) argument.type];
		var prologue = DefaultArguments.prologue(arguments, argumentTypes, session.relations);
		// A lambda the typer built has no place in its function's resolution: its own statements are resolved.
		var outerResolution = outerContext.resolution,
			resolved = (outerResolution == null
				|| span.generatedReason != null) ? null : outerResolution.lambdaFacts(span.start),
			builtStatements:Null<Array<AstStatement>> = null;
		function built():Array<AstStatement> {
			var statements = builtStatements;
			if (statements == null)
				builtStatements = statements = DefaultArguments.withPrologue(arguments, argumentTypes,
					body.decodeBlock(start, count), session.relations);
			return statements;
		}
		var facts = lambdaFacts(arguments, resolved, built, scope),
			freeVariables = facts.free,
			lambdaAssignments:Map<Int, Bool> = [];
		// The local a free name of the lambda refers to: its declaration's binding, or the receiver for `this`.
		function freeBinding(name:String):Null<LocalBinding> {
			if (name == "this")
				return scope.receiverBinding();
			var declaration = facts.freeDeclarations.get(name);
			return declaration == null ? null : scope.bindingOf(declaration);
		}
		for (name in facts.freeAssigned.keys()) {
			var written = freeBinding(name);
			if (written != null)
				lambdaAssignments.set(written.declaration, true);
		}
		// An unqualified instance method in a lambda is resolved through the lexical receiver even without a `this` reference in the syntax,
		// as an abstract's `abstract` is, and `super.method()` calls the base's body on it.
		if (scope.receiverBinding() != null && !freeVariables.exists("this")) {
			var receiverType = scope.receiverType(),
				usesReceiver = false;
			for (name in freeVariables.keys())
				if (freeBinding(name) == null) {
					var method = bodyTyper.lexicalMethod(name);
					if (name == "abstract" || name == "super" || name.startsWith("super.")
						|| (method != null && !method.isStatic) || (receiverType != null
						&& bodyTyper.findFieldType(receiverType, name) != null)) {
						usesReceiver = true;
						break;
					}
				}
			if (usesReceiver)
				freeVariables.set("this", true);
		}
		var pathConstants:Map<String, String> = [],
			inlineFunctions:Array<String> = [],
			freeBindings:Map<String, LocalBinding> = [],
			captures:Array<TypedCapture> = [],
			captureCells:Map<String, String> = [],
			captureTypes:Map<String, CompilerType> = [];
		// Map iteration order differs between hosts; sort so closure layouts are deterministic.
		var freeNames = [for (name in freeVariables.keys()) name];
		std.Comparison.sort(freeNames);
		for (name in freeNames) {
			var binding = freeBinding(name);
			if (binding != null) {
				freeBindings.set(name, binding);
				var called = binding.localFunction;
				// A local inline function has no value to capture: its calls in the lambda are its body there.
				if (called != null && called.isInline == true) {
					inlineFunctions.push(name);
					continue;
				}
				var constant = binding.keyPathConstant;
				if (constant != null) {
					pathConstants.set(name, constant);
					continue;
				}
				// A closure that only reads a local sees whatever it holds when the closure is created, so it must be assigned by then.
				if (!facts.freeAssigned.exists(name) && !scope.isAssignedBinding(binding))
					fail(DiagnosticCode.DEFINITE_ASSIGNMENT, 'Local "$name" may be used before assignment', span);
				var captureType:CompilerType = scope.typeOf(binding);
				var declaredCaptureType = scope.declaredTypeOf(binding);
				var cellClass:Null<String> = session.currentContext.storage.cell(binding.local),
					capturedCell = scope.cellClassOf(binding);
				if (cellClass == null && scope.isCellCaptured(binding))
					cellClass = capturedCell;
				var captured = binding.declaration;
				if (cellClass == null
					&& (outerContext.assignsDeclaration(captured) || lambdaAssignments.exists(captured))) {
					var newCellClass = '$' + 'cell:' + outerContext.name + ':' + name;
					cellClass = outerContext.storage.requestBinding(binding.local, newCellClass, MutableCapture,
						declaredCaptureType == null ? captureType : declaredCaptureType);
				}
				var captureSource:TypedCaptureSource = if (scope.isCellCaptured(binding))
					CaptureCellEnvironmentField(name,
					requiredCell(capturedCell, name)) else if (scope.isCaptured(binding))
					CaptureEnvironmentField(name) else if (cellClass != null) CaptureCellLocal(binding.local,
					cellClass) else if (binding.receiver) CaptureReceiver else CaptureLocal(binding.local);
				// The capture is the variable it captures: the lambda reads it through its environment (`TCaptured`), never as a
				// local of its own, so its binding keeps the captured local, which flow facts and storage know it by.
				lambdaScope.defineCapture(name, captureType, binding.declaration, cellClass != null, cellClass,
					binding.local, declaredCaptureType == null ? captureType : declaredCaptureType,
					binding.localFunction);
				if (cellClass != null)
					captureCells.set(name, cellClass);
				captureTypes.set(name, captureType);
				captures.push({
					field: name,
					local: binding.local,
					type: captureType,
					storageType: declaredCaptureType == null ? captureType : declaredCaptureType,
					source: captureSource
				});
			}
		}
		// A switch arm with several patterns is typed once per pattern, so one lambda position can capture different bindings:
		// each distinct set of captures is its own lambda, and the first keeps the name the position gives it.
		var constantIdentity =
			[for (name in freeNames) if (pathConstants.exists(name)) name + "=" + pathConstants.get(name)].join(",");
		var variantKey = lambdaKey + "|"
			+ [for (capture in captures) capture.field + "=" + capture.local.text].join(",")
			+ "|" + constantIdentity;
		var cached = (generic == null
			&& variantSubstitutions == null) ? session.counters.cachedLambda(variantKey) : null;
		if (cached != null)
			return reusedLambdaParts(cached, captures);
		var variant = session.counters.nextLambdaVariant(lambdaKey);
		if (variant > 0)
			identity = LambdaName.variant(identity, variant);
		var typedBodyScope = new Scope(), parameters:Array<LocalBinding> = [];
		for (i in 0...lambdaArguments.length) {
			var localName = arguments[i].name == "_" ? '$' + 'discard:$i' : arguments[i].name;
			var parameter = typedBodyScope.define(localName, lambdaArguments[i].type, arguments[i].span, true, null,
				false, null, arguments[i].local);
			parameters.push(parameter);
			lambdaArguments[i] = {
				local: parameter.local,
				type: lambdaArguments[i].type,
				filledByCallee: lambdaArguments[i].filledByCallee
			};
		}
		for (capture in captures) {
			var binding = freeBindings.get(capture.field);
			var inBody = typedBodyScope.defineCapture(capture.field, capture.type,
				binding == null ? span.start : binding.declaration,
				captureCells.exists(capture.field), captureCells.get(capture.field), capture.local, capture.storageType,
				binding == null ? null : binding.localFunction);
			if (binding != null) {
				inBody.declaredVar = binding.declaredVar;
				var views = scope.viewsOf(binding);
				if (views != null)
					typedBodyScope.refineBinding(inBody, capture.type, views);
			}
		}
		for (name in inlineFunctions) {
			var outer = freeBindings.get(name);
			if (outer == null)
				throw new InternalError('Missing the binding of inline function "$name"');
			typedBodyScope.defineAs(outer.declaration, name, scope.typeOf(outer), true, null, false,
				outer.localFunction);
		}
		for (name in freeNames) if (pathConstants.exists(name)) {
			// Like a capture, the same local as the one outside, with that declaration's identity.
			var outer = freeBindings.get(name);
			if (outer == null)
				throw new InternalError('Missing the binding of key path constant "$name"');
			typedBodyScope.defineAs(outer.declaration, name, scope.typeOf(outer), true, null, false,
				null).keyPathConstant =
				pathConstants.get(name);
		}
		// A lambda that captures is named after what it captures too, so an edit that changes its environment makes a new
		// function with a new environment type: closures made before the edit keep the code that reads their environment. The
		// captures' types are the body's own: an elaborated body's lambda is told apart by the body's name, which names its
		// representation (docs/design/GENERIC_TYPING_ONCE.md, contract point 4).
		var capturedIdentity = LambdaName.withCaptures(identity, [for (capture in captures)
			capture.field + ":" + compiler.types.DeclarationIndex.typeKey(capture.storageType)]);
		var lambdaName = LambdaName.of(outerContext.name, capturedIdentity),
			lambdaContext = session.enterBody(lambdaName, lambdaSubstitutions, null),
			context = session.currentContext,
			elaboration = generic == null ? null : new GenericElaboration([generic.owner], generic.erased, bodyTyper);
		// A lambda of a body typed for the editor is typed as far as it types too.
		context.keepsPartial = outerContext.keepsPartial;
		if (isAsync) {
			context.inAsyncLowering = true;
			context.asyncTaskType = asyncTaskType;
		}
		var isStep = !isAsync && outerContext.inAsyncLowering && span.generatedReason != null
			&& (span.generatedReason ?? "").startsWith(AsyncPlan.STEP_REASON);
		if (isStep) {
			context.inAsyncLowering = true;
			context.unsafeDepth = outerContext.unsafeDepth;
		}
		if (session.immediateLambda != span)
			context.nullSafetyClosure = true;
		session.immediateLambda = null;
		// The environment of a closure holds the value of a local that is never written again, so what flow proved of it where the
		// closure is made still holds whenever it runs.
		for (capture in captures) {
			var binding = freeBindings.get(capture.field);
			if (binding != null && !binding.declaredVar && !captureCells.exists(capture.field))
				context.keepCaptureNarrowing(capture.field);
		}
		context.scope = typedBodyScope;
		context.receiver = typedBodyScope.receiverType();
		// A result that is an empty type variable (a callback's `T`, `CallArguments.openResult`) is the body's, as an unannotated
		// lambda's is: a statement body makes it Void, as in Haxe.
		var openResult:Null<CompilerType> = null;
		if (expectedFunction != null && !inferContextualResult
			&& compiler.types.Monomorphs.isUnbound(expectedFunction.result)) {
			openResult = expectedFunction.result;
			inferContextualResult = true;
		}
		context.expectedReturnType = expectedFunction == null || inferContextualResult ? null : expectedFunction.result;
		context.contextualVoidLambda = expectedFunction != null && (switch (expectedFunction.result) {
			case TVoid: true;
			default: false;
		});
		for (declaration in facts.assigned.keys())
			context.recordAssignedDeclaration(declaration);
		for (declaration in lambdaAssignments.keys())
			context.recordAssignedDeclaration(declaration);
		var lambdaStorage = (outerResolution == null
			|| span.generatedReason != null) ? null : StorageRequirements.ofLambda(outerResolution,
			outerContext.parameters, span.start,
			session.mayHoldValue, session.mayBeKeyPath);
		// Syntax the typer built has no place in the body's resolution.
		if (lambdaStorage == null) {
			var builtResolution = BodyResolution.of(arguments, built(), scope.visibleDeclarations());
			if (isAsync)
				context.resolution = builtResolution;
			lambdaStorage = StorageRequirements.ofBody(builtResolution, arguments,
				session.mayHoldValue,
				session.mayBeKeyPath);
		}
		for (binding in lambdaStorage.closureWrites.keys())
			context.storage.addClosureWrite(binding);
		for (capture in captures) {
			var captured = freeBindings.get(capture.field);
			if (captured != null && outerContext.storage.isClosureWrite(captured.declaration))
				context.storage.addClosureWrite(captured.declaration);
		}
		for (binding => name in lambdaStorage.mutableCaptures)
			context.storage.request(binding, LambdaName.CELL_PREFIX + lambdaName + ":" + name, MutableCapture);
		for (binding => name in lambdaStorage.exceptionCells)
			context.storage.request(binding, LambdaName.CELL_PREFIX + lambdaName + ":" + name, ExceptionEdge);
		for (i in 0...arguments.length)
			bodyTyper.bindCell(parameters[i], lambdaArguments[i].type);
		var variantFrame = variantSubstitutions == null && generic == null ? null
			: session.monomorphs.begin(session.closureConversion.mark());
		var flags = lambdaFlags(arguments, expectedFunction == null ? null : expectedFunction.flags),
			checkedParameters:Array<CheckedParameter> = [
				for (index in 0...arguments.length)
					if (ClosureEscapes.isBorrowedParameter(lambdaArguments[index].type,
					ArgumentFlags.flag(flags, index)))
					{local: lambdaArguments[index].local, name: arguments[index].name, span: arguments[index].span}
			],
			capturedClosures = [
				for (capture in captures)
					if (compiler.types.Monomorphs.follow(capture.type).match(TFunction(_, _, _))) capture.field
			],
			scopedParameters:Array<CheckedParameter> = [],
			capturedSpans = [for (capture in captures) if (bodyTyper.isSpanType(capture.type)) capture.field];
		for (index in 0...arguments.length)
			if (ArgumentFlags.isScoped(flags, index)) {
				bodyTyper.rejectUnscopable(arguments[index].name, lambdaArguments[index].type, arguments[index].span);
				scopedParameters.push({
					local: lambdaArguments[index].local,
					name: arguments[index].name,
					span: arguments[index].span
				});
			}
		var needsSpanCheck = scopedParameters.length > 0 || capturedSpans.length > 0,
			needsEscapeCheck = checkedParameters.length > 0 || capturedClosures.length > 0 || needsSpanCheck;
		var compactBody:Null<compiler.types.TypedBody> = null;
		var usedBuilder:Null<compiler.types.TypedBody.TypedBodyBuilder> = null;
		if (count > 0 || prologue != null) {
			var b = bodyTyper.pushBuilder(needsEscapeCheck ? context.borrowedArguments() : null);
			usedBuilder = b;
			try {
				var mark = b.markStmts();
				bodyTyper.typeColumnarBlock(body, start, count, typedBodyScope, (expectedFunction == null
					|| inferContextualResult) ? null : expectedFunction.result, prologue);
				var count = b.stmtStack.length - mark;
				var start = b.commitStmts(mark);
				compactBody = bodyTyper.finishBuilder(start, count);
			} catch (error:Exception) {
				bodyTyper.abortBuilder();
				throw error;
			}
			var finishedBody = compactBody;
			if (finishedBody != null && finishedBody.rootCount == 0) {
				finishedBody.release();
				compactBody = null;
			}
		}
		var inferredResult:CompilerType;
		// On the body as typed (`ClosureEscapes`, `ScopedSpans`): the lambda's own closure and scoped span parameters, and which
		// closures and spans it captures it keeps.
		var keptCaptures = if (needsEscapeCheck && compactBody != null && usedBuilder != null) {
			var decodedBorrowed = new runtime.ObjectMap<compiler.types.TypedAst.TypedExpression, Bool>();
			var decodedForEscapes = compactBody.decodeWithBorrowed(usedBuilder.lastBorrowedExprIds,
				decodedBorrowed);
			var keeps = context.lambdaKeeps();
			var kept = ClosureEscapes.check(decodedForEscapes, checkedParameters, capturedClosures, decodedBorrowed,
				keeps, false);
			if (needsSpanCheck)
				for (field => escape in ScopedSpans.check(decodedForEscapes, scopedParameters, capturedSpans,
					decodedBorrowed, keeps, bodyTyper.isSpanType))
					kept.set(field, escape);
			kept;
		} else new Map();
		if (compactBody != null && usedBuilder != null) {
			var made = span.generatedReason, states = typedBodyScope.places.asyncFacts;
			session.borrowedViews.check(compactBody, lambdaArguments, TVoid, usedBuilder.lastBorrowedExprIds, span,
				captures, states == null ? null : states.plan);
			if (made != null
				&& (made.startsWith("async:defer:") || made.startsWith("async:scoped:")))
				session.borrowedViews.recordCleanup(lambdaName, compactBody, captures);
		}
		if (session.recordsLambdaTrailingValues && span.generatedReason == null
			&& AstPredicates.endsInExpressionBlock(body, start, count))
			session.output.records.lintFacts().lambdaTrailingValues.push({
				span: span,
				arrowAgrees: context.contextualVoidLambda
					|| (compactBody != null && endsInVoid(compactBody.decode())),
				unit: session.currentContext.name
			});
		if (expectedFunction != null && !inferContextualResult)
			inferredResult = expectedFunction.result;
		else {
			var contextualResult = context.inferredResult;
			inferredResult = contextualResult == null ? CompilerType.TVoid : contextualResult;
		}
		var variable = openResult;
		if (variable != null) {
			if (inferredResult.match(TVoid))
				compiler.types.Monomorphs.close(variable, TVoid);
			else
				compiler.types.Monomorphs.unify(inferredResult, variable);
		}
		if (variantFrame != null) {
			if (compactBody != null)
				compactBody = bodyTyper.settleMonomorphsBody(variantFrame, compactBody);
			else
				bodyTyper.settleMonomorphsEmpty(variantFrame);
			inferredResult = session.monomorphs.settled(inferredResult);
		}
		context.expectedReturnType = inferredResult;
		if (!context.keepsPartial && (switch (inferredResult) {
			case TVoid: false;
			default: true;
		}) && (compactBody == null || !ControlFlow.returnsOnEveryPathBody(compactBody,
			(type, cases) -> bodyTyper.exhaustiveSwitch(type, cases))))
			fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function $lambdaName does not return on every path', span);
		if (context.fusedIteratorLambda && context.storage.hasCells()) {
			var usedCells:Map<String, Bool> = [];
			if (compactBody != null)
				compactBody.collectCapturedCellClasses(usedCells);
			context.storage.pruneUnusedMutableCaptures(usedCells);
		}
		var lambdaCells = context.storage.cellsCopy(),
			environment:Null<String> = null;
		if (captures.length > 0)
			environment = LambdaName.ENVIRONMENT_PREFIX
				+ '${outerContext.name}:$capturedIdentity';
		var task:Null<compiler.types.TypedAst.TypedTaskEnvironment> = null;
		if (isStep && compactBody != null) {
			var taskType = outerContext.asyncTaskType ?? lambdaArguments[0].type,
				taken = [for (capture in captures) if (bodyTyper.findFieldType(taskType, capture.field) != null)
					capture.field => true];
			var frame = AsyncFrame.layOut(compactBody, captures, captureCells, taken,
				type -> holdsStruct(type));
			compactBody = frame.body;
			captures = frame.captures;
			captureCells = frame.cells;
			for (field => renamed in frame.renamed) {
				var kept = keptCaptures.get(field);
				if (kept != null) {
					keptCaptures.remove(field);
					keptCaptures.set(renamed, kept);
				}
			}
			task = {type: taskType, step: lambdaName};
			// A step that captures nothing is a task all the same.
			if (environment == null)
				environment = LambdaName.ENVIRONMENT_PREFIX + '${outerContext.name}:$capturedIdentity';
		}
		if (environment != null)
			session.closureConversion.addEnvironment(environment, captures, task);
		session.closureConversion.addFunction({
			name: lambdaName,
			role: LambdaFunction,
			origin: outerContext.name,
			originKind: compiler.types.TypedAst.FunctionOriginKind.Lambda,
			owner: environment,
			isStatic: environment == null,
			isConstructor: false,
			arguments: lambdaArguments,
			result: inferredResult,
			body: compactBody,
			cells: lambdaCells,
			cellCaptures: copyMap(captureCells),
			span: span
		});
		if (context.storage.hasCells())
			context.storage.forEachCell((cellClass, type, kind) -> session.closureConversion.addCell(cellClass, type,
				kind));
		var lambdaType = TFunction([for (argument in lambdaArguments) argument.type], inferredResult, flags);
		var resultName = lambdaName,
			resultEnvironment = environment,
			resultCaptures = captures,
			resultType = lambdaType,
			resultSpan = span;
		if (generic != null && elaboration != null && elaborationMark != null) {
			generic.finish(inferredResult, elaboration);
			session.closureConversion.mapTypesSince(elaborationMark, elaboration);
			session.elaborateParameterUses(usesMark, elaboration.type);
			var elaborated = elaboration.mapLambdaParts({
				name: lambdaName,
				environment: environment,
				captures: captures,
				type: lambdaType,
				span: span
			});
			resultName = elaborated.name;
			resultEnvironment = elaborated.environment;
			resultCaptures = elaborated.captures;
			resultType = elaborated.type;
			resultSpan = elaborated.span;
		}
		session.leaveBody(lambdaContext);
		if (session.inBody())
			session.currentContext.lambdaKeeps().set(lambdaName, keptCaptures);
		var resultParts:compiler.types.typing.LocalGenericFunction.LocalLambdaParts = {
			name: resultName,
			environment: resultEnvironment,
			captures: resultCaptures,
			type: resultType,
			span: resultSpan
		};
		if (generic == null && variantSubstitutions == null) {
			session.counters.cacheLambda(variantKey, resultParts);
			session.monomorphs.recordLambda(variantKey);
		}
		return resultParts;
	}

	/**
	 * The lambda `cached` made for this position and captures, as a value of the body typing now: the function is shared, but
	 * a capture that reads a local of the enclosing function reads this typing's local (`current`), not the one of the typing
	 * that made the lambda, as a body can be typed more than once.
	 */
	static function reusedLambdaParts(cached:compiler.types.typing.LocalGenericFunction.LocalLambdaParts,
			current:Array<TypedCapture>):compiler.types.typing.LocalGenericFunction.LocalLambdaParts {
		var sources:Map<String, TypedCaptureSource> = [for (capture in current) capture.field => capture.source];
		return {name: cached.name,
			environment: cached.environment,
			captures: [for (capture in cached.captures) {field: capture.field,
			local: capture.local,
			type: capture.type,
			storageType: capture.storageType,
			source: switch capture.source {
				case CaptureLocal(_), CaptureCellLocal(_, _): sources.get(capture.field) ?? capture.source;
				default: capture.source;
			}
		}],
			type: cached.type,
			span: cached.span};
	}

	/**
	 * A lambda's argument flags: those its arguments are written with, `@:escaping` where the function type it is typed
	 * against has it, so `(f) -> kept = f` may keep `f` where that type says its callers expect it kept (ADR 0015), and
	 * `@:scoped` where that type has it, so `span -> ...` borrows the span its caller lends (ADR 0029). A package's
	 * default (`AstArgument.escapesByDefault`) applies only to a lambda typed against no function type: one that is passes the
	 * closures its callers made under that type's rule, so the lambda follows it.
	 */
	static function lambdaFlags(arguments:Array<AstArgument>, expected:Null<Array<Int>>):Array<Int>
		return ArgumentFlags.canonical([for (index in 0...arguments.length) {
			var argument = arguments[index],
				own = ArgumentFlags.ofArgument(argument);
			if (expected != null && AstPredicates.escapesOnlyByDefault(argument))
				own &= ~ArgumentFlags.ESCAPING;
			own | ((expected != null
				&& ArgumentFlags.isEscaping(expected, index)) ? ArgumentFlags.ESCAPING : ArgumentFlags.NONE)
				| ((expected != null
				&& ArgumentFlags.isScoped(expected, index)) ? ArgumentFlags.SCOPED : ArgumentFlags.NONE);
		}]);

	static function expectedFunctionType(type:Null<CompilerType>):Null<{
		arguments:Array<CompilerType>,
		result:CompilerType,
		flags:Array<Int>
	}> {
		if (type == null)
			return null;
		return switch type {
			case TFunction(arguments, result, flags): {arguments: arguments, result: result, flags: flags};
			case TNullable(inner): expectedFunctionType(inner);
			default: null;
		};
	}

	static function copyMap<T>(source:Map<String, T>):Map<String, T> {
		var result:Map<String, T> = [];
		for (key => value in source)
			result.set(key, value);
		return result;
	}

	static function requiredMapValue<T>(source:Map<String, T>, name:String):T {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Missing map entry "$name"');
		return value;
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
