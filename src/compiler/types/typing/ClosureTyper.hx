package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.semantic.LambdaName;
import compiler.core.InternalError;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.AstPredicates;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.types.FunctionTypes;
import compiler.types.analysis.ClosureEscapes;
import compiler.types.analysis.ClosureEscapes.CheckedParameter;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.CellStorageKind;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.ControlFlow;
import compiler.types.analysis.BodyResolution;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.types.analysis.StorageRequirements;
import compiler.types.analysis.Scope;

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
	 * resolution, or, for a lambda the typer built, from resolving it within the locals `scope` makes visible. `filled` are
	 * the declarations of the parameters its default-argument prologue writes, which the typer adds after the resolution.
	 */
	function lambdaFacts(arguments:Array<AstArgument>, body:Array<AstStatement>, span:SourceSpan,
			outerContext:TypingContext, scope:Scope,
			filled:Array<String>):compiler.types.analysis.BodyResolution.LambdaFacts {
		var resolution = outerContext.resolution,
			resolved = resolution == null || span.generatedReason != null ? null : resolution.lambdaFacts(span.start);
		if (resolved == null)
			return BodyResolution.of(arguments, body, scope.visibleDeclarations()).bodyFacts();
		for (declaration in filled)
			resolved.assigned.set(declaration, true);
		return resolved;
	}

	/** Whether the last statement of a typed body is an expression of type Void, whose value an arrow returning it is nothing. */
	static function endsInVoid(statements:Array<compiler.types.TypedAst.TypedStatement>):Bool
		return statements.length > 0 && switch statements[statements.length - 1] {
			case TExpression(expression, _): compiler.types.Monomorphs.follow(expression.type).match(TVoid);
			default: false;
		};

	public function typeLambda(arguments:Array<AstArgument>, body:Array<AstStatement>, identity:String, span:SourceSpan,
			scope:Scope,
			expectedType:Null<CompilerType>, inferDynamicLambdaResult:Bool,
			outerContext:TypingContext, ?generic:LocalGenericFunction,
			?variantSubstitutions:Map<String, CompilerType>):TypedExpression {
		var lambdaSubstitutions = variantSubstitutions
			?? (generic == null ? outerContext.typeSubstitutions : generic.own);
		var elaborationMark = generic == null ? null : session.closureConversion.mark();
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
			}) ? (expectedFunction == null ? null : expectedFunction.arguments[i]) : generic == null
				&& variantSubstitutions == null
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
			// A lambda has no direct entry: it takes `Null<T>` for an argument with a value default and fills it itself.
			var declaredType = argumentType;
			if (DefaultArguments.valueDefault(argument, argumentType, session.relations))
				argumentType = TNullable(argumentType);
			// A typed argument need only take what the context passes, as Haxe unifies a function's arguments the
			// other way round: `(text:String) -> ...` stands for a `Dynamic->Void`.
			if (expectedFunction != null && !TypeRelations.equals(argumentType, expectedFunction.arguments[i])
				&& !TypeRelations.equals(declaredType, expectedFunction.arguments[i])
				&& !session.relations.convertsInFunction(expectedFunction.arguments[i], argumentType))
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Lambda argument type does not match its context", argument.span);
			lambdaArguments.push({
				local: lambdaScope.define(localName, argumentType, argument.span).local,
				type: argumentType
			});
		}
		var argumentTypes = [for (argument in lambdaArguments) argument.type];
		body = DefaultArguments.withPrologue(arguments, argumentTypes, body, session.relations);
		var facts = lambdaFacts(arguments, body, span, outerContext, scope,
			DefaultArguments.filledDeclarations(arguments, argumentTypes, session.relations)),
			freeVariables = facts.free,
			lambdaAssignments:Map<String, Bool> = [];
		// The local a free name of the lambda refers to: its declaration's binding, or the receiver for `this`.
		function freeBinding(name:String):Null<LocalBinding> {
			var key = facts.freeDeclarations.get(name);
			return name == "this" ? scope.receiverBinding() : key == null ? null : scope.bindingOf(key);
		}
		for (name in facts.freeAssigned.keys()) {
			var written = freeBinding(name);
			if (written != null)
				lambdaAssignments.set(written.declaration, true);
		}
		// An unqualified instance method in a lambda is resolved through the lexical receiver even without a `this` reference in the syntax,
		// as an abstract's `abstract` is.
		if (scope.receiverBinding() != null && !freeVariables.exists("this")) {
			var receiverType = scope.receiverType(),
				usesReceiver = false;
			for (name in freeVariables.keys())
				if (freeBinding(name) == null) {
					var method = bodyTyper.lexicalMethod(name);
					if (name == "abstract" || method != null && !method.isStatic || receiverType != null
						&& bodyTyper.findFieldType(receiverType, name) != null) {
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
		freeNames.sort(Reflect.compare);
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
				var cellClass:Null<String> = session.currentContext.storage.cell(binding.id),
					capturedCell = scope.cellClassOf(binding);
				if (cellClass == null && scope.isCellCaptured(binding))
					cellClass = capturedCell;
				var captured = binding.declaration;
				if (cellClass == null
					&& (outerContext.assignedDeclarations.exists(captured) || lambdaAssignments.exists(captured))) {
					var newCellClass = '$' + 'cell:' + outerContext.name + ':' + name;
					cellClass = outerContext.storage.requestBinding(binding.id, newCellClass, MutableCapture,
						declaredCaptureType == null ? captureType : declaredCaptureType);
				}
				var bindingId = binding.id,
					captureSource:TypedCaptureSource = if (scope.isCellCaptured(binding))
						CaptureCellEnvironmentField(name,
						requiredCell(capturedCell, name)) else if (scope.isCaptured(binding))
						CaptureEnvironmentField(name) else if (cellClass != null) CaptureCellLocal(binding.local,
						cellClass) else if (binding.receiver) CaptureReceiver else CaptureLocal(binding.local);
				// The capture is a variable of the lambda, a function of its own: a local of its own, spelt as the binding.
				lambdaScope.defineCapture(name, captureType, span, cellClass != null, cellClass,
					new TypedLocal(bindingId),
					declaredCaptureType == null ? captureType : declaredCaptureType, binding.localFunction,
					binding.declaration, binding.temporary);
				if (cellClass != null)
					captureCells.set(name, cellClass);
				captureTypes.set(name, captureType);
				captures.push({
					field: name,
					bindingId: bindingId,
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
		var variantKey = lambdaKey + "|" + [for (capture in captures) capture.field + "=" + capture.bindingId].join(",")
			+ "|" + constantIdentity;
		var cached = generic == null
			&& variantSubstitutions == null ? session.counters.lambdaCache.get(variantKey) : null;
		if (cached != null)
			return reusedLambda(cached, captures);
		var variant = session.counters.nextLambdaVariant(lambdaKey);
		if (variant > 0)
			identity = LambdaName.variant(identity, variant);
		var typedBodyScope = new Scope(), parameters:Array<LocalBinding> = [];
		for (i in 0...lambdaArguments.length) {
			var localName = arguments[i].name == "_" ? '$' + 'discard:$i' : arguments[i].name;
			var parameter = typedBodyScope.define(localName, lambdaArguments[i].type, arguments[i].span, true, null,
				false,
				null, null, arguments[i].local);
			parameters.push(parameter);
			lambdaArguments[i] = {local: parameter.local, type: lambdaArguments[i].type};
		}
		for (capture in captures) {
			var binding = freeBindings.get(capture.field);
			typedBodyScope.defineCapture(capture.field, capture.type, span, captureCells.exists(capture.field),
				captureCells.get(capture.field), new TypedLocal(capture.bindingId), capture.storageType,
				binding == null ? null : binding.localFunction, binding == null ? null : binding.declaration,
				binding == null ? null : binding.temporary);
		}
		for (name in inlineFunctions) {
			var outer = freeBindings.get(name);
			if (outer == null)
				throw new InternalError('Missing the binding of inline function "$name"');
			typedBodyScope.define(name, scope.typeOf(outer), span, true, null, false, outer.localFunction,
				outer.declaration, outer.temporary);
		}
		for (name in freeNames) if (pathConstants.exists(name)) {
			// Like a capture, the same local as the one outside, with that declaration's identity.
			var outer = freeBindings.get(name);
			if (outer == null)
				throw new InternalError('Missing the binding of key path constant "$name"');
			typedBodyScope.define(name, scope.typeOf(outer), span, true, null, false, null,
				outer.declaration, outer.temporary).keyPathConstant = pathConstants.get(name);
		}
		// A lambda that captures is named after what it captures too, so an edit that changes its environment makes a new
		// function with a new environment type: closures made before the edit keep the code that reads their environment. The
		// environment holds the captures as the body represents them (`localTypeRepresentation`).
		var capturedRepresentation = outerContext.localTypeRepresentation;
		var capturedIdentity = LambdaName.withCaptures(identity, [for (capture in captures)
			capture.field + ":" + compiler.types.DeclarationIndex.typeKey(capturedRepresentation == null
			? capture.storageType : capturedRepresentation(capture.storageType))]);
		var lambdaName = LambdaName.of(outerContext.name, capturedIdentity),
			lambdaContext = session.enterBody(lambdaName, lambdaSubstitutions, null),
			context = session.currentContext,
			elaboration = generic == null ? null : new GenericElaboration([generic.owner], generic.erased, bodyTyper),
			enclosingRepresentation = outerContext.localTypeRepresentation;
		context.localTypeRepresentation = elaboration == null ? enclosingRepresentation : type -> {
			var erased = elaboration.type(type);
			return enclosingRepresentation == null ? erased : enclosingRepresentation(erased);
		};
		if (session.immediateLambda != span)
			context.nullSafetyClosure = true;
		session.immediateLambda = null;
		context.scope = typedBodyScope;
		context.receiver = typedBodyScope.receiverType();
		// A result that is an empty type variable (a callback's `T`, `CallResolver.openResult`) is the body's, as an unannotated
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
			context.assignedDeclarations.set(declaration, true);
		for (declaration in lambdaAssignments.keys())
			context.assignedDeclarations.set(declaration, true);
		var outerResolution = outerContext.resolution,
			lambdaStorage = outerResolution == null
				|| span.generatedReason != null ? null : StorageRequirements.ofLambda(outerResolution, span.start,
				session.mayHoldValue, session.mayBeKeyPath);
		// Syntax the typer built has no place in the body's resolution.
		if (lambdaStorage == null)
			lambdaStorage = StorageRequirements.ofBody(BodyResolution.of(arguments, body), session.mayHoldValue,
				session.mayBeKeyPath);
		for (binding in lambdaStorage.closureWrites.keys())
			context.storage.addClosureWrite(binding);
		for (capture in captures) {
			var captured = freeBindings.get(capture.field),
				declaration = captured == null ? null : captured.declaration;
			if (declaration != null && outerContext.storage.isClosureWrite(declaration))
				context.storage.addClosureWrite(declaration);
		}
		for (binding in lambdaStorage.mutableCaptures.keys())
			context.storage.request(binding, '$' + 'cell:' + lambdaName + ':' + BindingWalker.nameOf(binding),
				MutableCapture);
		for (binding in lambdaStorage.exceptionCells.keys())
			context.storage.request(binding, "$cell:" + lambdaName + ":" + BindingWalker.nameOf(binding),
				ExceptionEdge);
		for (i in 0...arguments.length)
			bodyTyper.bindCell(parameters[i], lambdaArguments[i].type);
		var variantFrame = variantSubstitutions == null && generic == null ? null
			: session.monomorphs.begin(session.closureConversion.mark());
		var typedBody = bodyTyper.typeStatements(body, typedBodyScope, expectedFunction == null
			|| inferContextualResult ? null : expectedFunction.result),
			inferredResult:CompilerType;
		// On the body as typed (`ClosureEscapes`): the lambda's own closure parameters, and which closures it captures it keeps.
		var flags = lambdaFlags(arguments, expectedFunction == null ? null : expectedFunction.flags),
			checkedParameters:Array<CheckedParameter> = [
				for (index in 0...arguments.length)
					if (ClosureEscapes.isBorrowedParameter(lambdaArguments[index].type,
					FunctionTypes.flag(flags, index)))
					{id: lambdaArguments[index].local.text, name: arguments[index].name, span: arguments[index].span}
			],
			capturedClosures = [
				for (capture in captures)
					if (compiler.types.Monomorphs.follow(capture.type).match(TFunction(_, _, _))) capture.field
			],
			keptCaptures = ClosureEscapes.check(typedBody, checkedParameters, capturedClosures,
				context.borrowedArguments,
				context.lambdaKeeps, false);
		if (session.recordsLambdaTrailingValues && span.generatedReason == null
			&& compiler.syntax.AstPredicates.endsInExpression(body))
			session.output.records.lambdaTrailingValues.push({
				span: span,
				arrowAgrees: context.contextualVoidLambda || endsInVoid(typedBody)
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
			typedBody = bodyTyper.settleMonomorphs(variantFrame, typedBody);
			inferredResult = session.monomorphs.settled(inferredResult);
		}
		context.expectedReturnType = inferredResult;
		if ((switch (inferredResult) {
			case TVoid: false;
			default: true;
		}) && !ControlFlow.returnsOnEveryPath(typedBody,
			(type, cases) -> bodyTyper.exhaustiveSwitch(type, cases)))
			fail(DiagnosticCode.FUNCTION_COMPLETION, 'Function $lambdaName does not return on every path', span);
		var lambdaCells = copyMap(context.storage.cells),
			lambdaCellTypes = copyMap(context.storage.types),
			lambdaCellKinds = copyMap(context.storage.kinds),
			environment:Null<String> = null;
		if (captures.length > 0)
			environment = LambdaName.ENVIRONMENT_PREFIX
				+ '${outerContext.name}:$capturedIdentity';
		if (environment != null)
			session.closureConversion.addEnvironment(environment, captures);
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
			statements: typedBody,
			cells: lambdaCells,
			cellCaptures: copyMap(captureCells),
			span: span
		});
		for (name in lambdaCells.keys())
			if (lambdaCellTypes.exists(name) && lambdaCellKinds.exists(name))
				session.closureConversion.addCell(requiredMapValue(lambdaCells, name),
					requiredMapValue(lambdaCellTypes, name),
					requiredMapValue(lambdaCellKinds, name));
		var lambdaResult = new TypedExpression(TLambda(lambdaName, environment, captures),
			TFunction([for (argument in lambdaArguments) argument.type], inferredResult, flags),
			span);
		if (generic != null && elaboration != null && elaborationMark != null) {
			generic.finish(inferredResult, elaboration);
			session.closureConversion.mapTypesSince(elaborationMark, elaboration);
			lambdaResult = elaboration.expression(lambdaResult);
		}
		session.leaveBody(lambdaContext);
		if (session.inBody())
			session.currentContext.lambdaKeeps.set(lambdaName, keptCaptures);
		if (generic == null && variantSubstitutions == null) {
			session.counters.lambdaCache.set(variantKey, lambdaResult);
			session.monomorphs.recordLambda(variantKey);
		}
		return lambdaResult;
	}

	/**
	 * The lambda `cached` made for this position and captures, as a value of the body typing now: the function is shared, but
	 * a capture that reads a local of the enclosing function reads this typing's local (`current`), not the one of the typing
	 * that made the lambda, as a body can be typed more than once.
	 */
	static function reusedLambda(cached:TypedExpression, current:Array<TypedCapture>):TypedExpression {
		var sources:Map<String, TypedCaptureSource> = [for (capture in current) capture.field => capture.source];
		return switch cached.expression {
			case TLambda(name, environment, captures):
				new TypedExpression(TLambda(name, environment, [for (capture in captures) {field: capture.field,
					bindingId: capture.bindingId,
					type: capture.type,
					storageType: capture.storageType,
					source: switch capture.source {
						case CaptureLocal(_), CaptureCellLocal(_, _): sources.get(capture.field) ?? capture.source;
						default: capture.source;
					}
				}]), cached.type, cached.span);
			default: throw new InternalError("A cached lambda is not a lambda");
		};
	}

	/**
	 * A lambda's argument flags: those its arguments are written with, and `@:escaping` where the function type it is typed
	 * against has it, so `(f) -> kept = f` may keep `f` where that type says its callers expect it kept (ADR 0015). A package's
	 * default (`AstArgument.escapesByDefault`) applies only to a lambda typed against no function type: one that is passes the
	 * closures its callers made under that type's rule, so the lambda follows it.
	 */
	static function lambdaFlags(arguments:Array<AstArgument>, expected:Null<Array<Int>>):Array<Int>
		return FunctionTypes.canonical([for (index in 0...arguments.length) {
			var argument = arguments[index],
				own = FunctionTypes.ofArgument(argument);
			if (expected != null && AstPredicates.escapesOnlyByDefault(argument))
				own &= ~FunctionTypes.ESCAPING;
			own | (expected != null
				&& FunctionTypes.isEscaping(expected, index) ? FunctionTypes.ESCAPING : FunctionTypes.NONE);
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
		if (!source.exists(name))
			throw new InternalError('Missing map entry "$name"');
		return source.get(name);
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
