package compiler.types.typing;

import compiler.syntax.ArgumentFlags;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.syntax.Ast.AstTypeConstraint;
import compiler.syntax.Ast.AstArgument;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.semantic.GenericSpecializationPolicy;
import compiler.semantic.GenericSpecializationRegistry.GenericSpecializationRequest;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstFunctions;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.TypeRelations;
import compiler.types.IterationProtocol;
import compiler.types.Monomorphs;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.core.StdlibNames;
import compiler.types.typing.keypaths.KeyPathTyping;
import compiler.types.typing.calls.CallArguments;
import compiler.types.typing.calls.VoidArguments;
import runtime.NumberText;

/** Resolves generic substitutions and requests/reuses emitted function specializations. */
class GenericInstantiation {
	/**
	 * The prefix of the type name a specialized body declares an iteration parameter with, which stands for the concrete
	 * collection the call passes.
	 */
	public static inline final ITERATION_ARGUMENT = "$iteration-argument:";

	final session:TypingSession;
	final bodyTyper:BodyTyping;

	public function new(session:TypingSession, bodyTyper:BodyTyping) {
		this.session = session;
		this.bodyTyper = bodyTyper;
	}

	/**
	 * The call of `fn`, specialized for its arguments. `implementsBuiltin` is for a library function a target runs in place of
	 * a built-in operation: the operation says what it can change (`BuiltinMethodCalls`), the same on every target, so the
	 * function's own body forgets nothing in `scope`.
	 */
	public function specializeId(baseName:String, fn:AstFunction, argumentIds:Array<TypedExprId>, span:SourceSpan,
			scope:Scope, owner:Null<String>, isStatic:Bool, ?presetSubstitutions:Map<String, CompilerType>,
			receiverId:TypedExprId = -1, implementsBuiltin = false):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var substitutions:Map<String, CompilerType> = (presetSubstitutions == null
			|| compiler.types.DeclarationIndex.isEmpty(presetSubstitutions))
			? [] : [for (parameter => type in presetSubstitutions) parameter => type];
		var semanticExpected = instantiateId(baseName, fn, argumentIds, span, scope, substitutions);
		// The function is checked once, for any type its parameters stand for, so none of them may be one it must not keep.
		for (type in substitutions)
			if (session.borrowedViews.mentionsView(type))
				compiler.types.analysis.BorrowedViews.fail(type, 'is a type argument of "$baseName"', span);
		var concrete:Array<CompilerType> = [],
			specializedArguments = fn.arguments.copy();
		var semanticArgumentIds:Array<TypedExprId> = [];
		var hasIterationParameter = false;
		for (expected in semanticExpected)
			if (IterationProtocol.name(expected) != null)
				hasIterationParameter = true;
		var aliases = hasIterationParameter
			? new compiler.types.analysis.MutableIterationAliases(fn, session.syntaxResolutions) : null;
		for (index in 0...argumentIds.length) {
			var argumentId = argumentIds[index],
				argType = b.exprTypeAt(argumentId),
				expected = semanticExpected[index];
			var protocol = IterationProtocol.name(expected);
			if (protocol != null
				&& (switch (argType) {
					case TNull: false;
					case TMap(_, _): protocol == "Iterable";
					default: true;
				})
					&& (switch (argType) {
				case TNever: false;
				default: true;
			})
				&& aliases != null
				&& !aliases.contains(compiler.types.analysis.BindingWalker.parameterIdentity(fn.arguments[index])))
				{
				var actualElement = IterationProtocol.protocolElement(session.declarations, argType, protocol),
					expectedElement = IterationProtocol.protocolElement(session.declarations, expected, protocol);
				if (actualElement != null && expectedElement != null)
					Monomorphs.unify(actualElement, expectedElement);
				if (!session.relations.isAssignable(argType, expected))
					fail(DiagnosticCode.VALUE_CONVERSION,
						'Type mismatch for iterable argument ${index + 1} to "$baseName"', b.exprSpanAt(argumentId));
				var iterable = session.monomorphs.closeReached(argType);
				substitutions.set(ITERATION_ARGUMENT + index, iterable);
				specializedArguments[index] = iterationArgument(fn.arguments[index], index);
				concrete.push(iterable);
				semanticArgumentIds.push(argumentId);
			} else {
				if (IterationProtocol.name(expected) != null)
					concrete.push(expected);
				var coercedId = bodyTyper.coerceArgumentId(argumentId, expected, baseName, index + 1);
				bodyTyper.recordBorrowedArgumentId(coercedId, expected, ArgumentFlags.ofArgument(fn.arguments[index]));
				semanticArgumentIds.push(coercedId);
			}
		}
		if (concrete.length > 0)
			fn = AstFunctions.withArguments(fn, specializedArguments);
		var constants:Map<String, String> = [],
			constantIndices:Map<Int, Bool> = [],
			constantPolicies:Array<String> = [],
			assigned = aliases?.assignments;
		for (index in 0...semanticArgumentIds.length) {
			var definition = KeyPathTyping.knownId(session, b, semanticArgumentIds[index]),
				parameter = fn.arguments[index];
			if (definition == null)
				continue;
			if (assigned == null)
				assigned = session.syntaxResolutions.ofFunction(fn).writes();
			if (!assigned.exists(compiler.types.analysis.BindingWalker.parameterIdentity(parameter))) {
				constants.set(parameter.name, definition.name);
				constantIndices.set(index, true);
				constantPolicies.push("keypath:" + index + "=" + definition.name);
			}
		}
		var hasReceiver = receiverId != TypedExprId.NONE;
		var call = new compiler.types.TypedAst.ParameterGenericCall(baseName, fn, owner, isStatic, hasReceiver,
			substitutions, concrete, constants, constantIndices, constantPolicies),
			callArgumentIds = hasReceiver ? [receiverId].concat(semanticArgumentIds) : semanticArgumentIds,
			madeId = if (mentionsTypeParameterType(call, hasReceiver ? b.exprTypeAt(receiverId) : null)) {
				var result = session.declarations.types.resultType(fn, substitutions);
				var innerMark = b.markExprs();
				for (id in callArgumentIds)
					b.pushExpr(id);
				var innerStart = b.commitExprs(innerMark);
				var innerCallId = b.emitCallIds(baseName, innerStart, callArgumentIds.length, result, span);
				var opMark = b.markExprs();
				b.pushExpr(innerCallId);
				var opStart = b.commitExprs(opMark);
				b.emitParameterOperationIds(GenericCall(call), opStart, 1, result, span);
			} else makeCallId(call, callArgumentIds, span, null);
		if (!implementsBuiltin)
			session.invalidateCallEffects(baseName, scope);
		return madeId;
	}

	/**
	 * Whether the generic call `call` on `receiverType` names a type parameter among its types: its callee's specialization is
	 * then the elaboration pass's to choose (`GenericElaboration`), for the types the parameter stands for.
	 */
	function mentionsTypeParameterType(call:compiler.types.TypedAst.ParameterGenericCall,
			receiverType:Null<CompilerType>):Bool {
		if (receiverType != null && TypeRepresentation.mentionsTypeParameter(Monomorphs.resolve(receiverType)))
			return true;
		for (type in call.substitutions)
			if (TypeRepresentation.mentionsTypeParameter(Monomorphs.resolve(type)))
				return true;
		for (type in call.concrete)
			if (TypeRepresentation.mentionsTypeParameter(Monomorphs.resolve(type)))
				return true;
		return false;
	}

	public function makeCallId(call:compiler.types.TypedAst.ParameterGenericCall, argumentIds:Array<TypedExprId>,
			span:SourceSpan, represent:Null<(CompilerType) -> CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder,
			fn = call.fn,
			owner = call.owner,
			receiverId = call.hasReceiver ? argumentIds[0] : TypedExprId.NONE,
			receiverType = receiverId == TypedExprId.NONE ? null : b.exprTypeAt(receiverId),
			semanticArgumentIds = call.hasReceiver ? argumentIds.slice(1) : argumentIds,
			abstractDeclaration = (receiverType == null
				|| owner == null) ? null : session.declarations.abstracts.get(owner),
			ownerLayout = (receiverType == null
				|| owner == null) ? null : session.representation.ownerLayout(receiverType, owner),
			genericCall = session.representation.resolveGenericCallId(b, fn, call.substitutions, semanticArgumentIds,
				(callee, calleeSubstitutions) -> bodyTyper.argumentTypesOf(callee, calleeSubstitutions), represent,
				abstractDeclaration == null ? null : abstractDeclaration.underlying, ownerLayout),
			genericRepresentation = genericCall.representation,
			representationSubstitutions = genericRepresentation.substitutions,
			specializationPolicies = genericRepresentation.policies.concat(call.constantPolicies),
			representationResult = genericCall.result.physical,
			representationArguments = genericCall.typeArguments.concat(represent == null ? call.concrete : [
				for (collection in call.concrete) represent(collection)
			]),
			specialization = session.genericSpecializations.request(call.baseName, representationArguments,
				specializationPolicies),
			result = genericCall.result.semantic,
			typedIds = [
				for (index in 0...genericCall.argumentIds.length) if (!call.constantIndices.exists(index))
					genericCall.argumentIds[index]
			];
		var representationReceiver:Null<CompilerType> = null;
		if (receiverType != null)
			representationReceiver = session.declarations.abstracts.exists(requiredString(owner))
				? abstractReceiverType(requiredString(owner),
				representationSubstitutions) : ownerLayout ?? receiverType;
		session.useSharedUnit(specialization.name);
		var skipValidated = !specialization.isNew && !session.genericSpecializations.checkRequests
			&& session.skipValidatedSpecialization != null
			&& session.skipValidatedSpecialization(call.baseName, specialization.name);
		if (!skipValidated
			&& (session.genericSpecializations.checkRequests
			|| !session.emittedGenericBodies.exists(specialization.name))) {
			var request:GenericSpecializationRequest = {
				name: specialization.name,
				origin: call.baseName,
				representations: representationArguments,
				policies: specializationPolicies,
				owner: owner,
				functionName: fn.name,
				isStatic: receiverType == null ? call.isStatic : true,
				receiver: representationReceiver,
				substitutions: representationSubstitutions,
				constants: call.constants
			};
			session.genericSpecializations.recordRequest(request);
			typeSpecializationBody(request, fn, false);
		}
		if (receiverId != TypedExprId.NONE) {
			var recType = representationReceiver;
			if (recType == null)
				throw new InternalError("Generic receiver representation was not resolved");
			typedIds.unshift(session.representation.boundaryCastId(b, receiverId, recType));
		}
		var mark = b.markExprs();
		for (id in typedIds)
			b.pushExpr(id);
		var start = b.commitExprs(mark);
		var madeId = b.emitCallIds(specialization.name, start, typedIds.length, representationResult, span);
		return session.representation.boundaryCastId(b, madeId, result);
	}

	/**
	 * The generic call `call` on `arguments` (the receiver first when it has one) made into a call of its callee's specialization,
	 * which is requested and typed: `represent` gives the types the calling body stands for, where its own type parameters are
	 * not themselves (`GenericElaboration`).
	 */
	/**
	 * Completes a generic call's type arguments: `substitutions` holds those known already (a receiver's, an expected
	 * result's) and receives the ones `arguments` give, which are then closed and checked against their constraints. The
	 * omitted arguments' defaults are appended to `arguments`. Returns the arguments' types under the substitutions.
	 */
	/**
	 * The parameter types of a call of the generic `fn` that is specialized: its type arguments inferred from `arguments`,
	 * which take the defaults of those omitted. The specialization is a unit of its own, named after its type arguments, so
	 * they must be known now, and a literal's structure among them closes here.
	 */
	public function instantiateId(baseName:String, fn:AstFunction, argumentIds:Array<TypedExprId>, span:SourceSpan,
			scope:Scope, substitutions:Map<String, CompilerType>):Array<CompilerType> {
		bindTypeArgumentsId(baseName, fn, argumentIds, span, substitutions);
		settleTypeArgumentsId(baseName, fn, argumentIds, substitutions, span);
		if (!compiler.types.DeclarationIndex.isEmpty(substitutions))
			for (parameter in [for (parameter in substitutions.keys()) parameter])
				substitutions.set(parameter,
					session.monomorphs.closeReached(requiredMapValue(substitutions, parameter)));
		return argumentTypesId(baseName, fn, argumentIds, span, scope, substitutions);
	}

	public function instantiateExpandedId(baseName:String, fn:AstFunction, argumentIds:Array<TypedExprId>,
			span:SourceSpan, scope:Scope, substitutions:Map<String, CompilerType>):Array<CompilerType> {
		bindTypeArgumentsId(baseName, fn, argumentIds, span, substitutions);
		return argumentTypesId(baseName, fn, argumentIds, span, scope, substitutions);
	}

	function bindTypeArgumentsId(baseName:String, fn:AstFunction, argumentIds:Array<TypedExprId>, span:SourceSpan,
			substitutions:Map<String, CompilerType>):Void {
		var b = bodyTyper.activeBuilder;
		var required = fn.arguments.length;
		while (required > 0 && compiler.syntax.AstPredicates.isOptionalArgument(fn.arguments[required - 1]))
			required--;
		if (argumentIds.length < required || argumentIds.length > fn.arguments.length) {
			var expected = required == fn.arguments.length ? '$required' : '$required to ${fn.arguments.length}';
			fail(DiagnosticCode.CALL_FORM,
				'Function "$baseName" expects $expected arguments, got ${argumentIds.length}', span);
		}
		var parameters = functionTypeParameters(fn);
		for (i in 0...argumentIds.length)
			inferArgumentTypeParameters(fn, i, fn.arguments[i], b.exprTypeAt(argumentIds[i]), parameters,
				substitutions, b.exprSpanAt(argumentIds[i]));
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT, 'Cannot infer generic type parameter "$parameter" for "$baseName"',
					span);
		settleNullArguments(substitutions);
	}

	function argumentTypesId(baseName:String, fn:AstFunction, argumentIds:Array<TypedExprId>, span:SourceSpan,
			scope:Scope, substitutions:Map<String, CompilerType>):Array<CompilerType> {
		var b = bodyTyper.activeBuilder;
		validateConstraints(fn, substitutions, span);
		var semanticExpected = bodyTyper.argumentTypesOf(fn, substitutions);
		for (index in argumentIds.length...fn.arguments.length) {
			var parameter = fn.arguments[index],
				defaultValue = parameter.defaultValue,
				expected = semanticExpected[index];
			if (CallArguments.isSourceLocationParameter(parameter))
				argumentIds.push(bodyTyper.coerceId(bodyTyper.typeExpressionId(bodyTyper.posInfosExpression(span),
					scope, expected), expected, 'position argument ${index + 1} to "$baseName"'));
			else if (defaultValue == null)
				argumentIds.push(bodyTyper.coerceId(b.emitNullLiteral(TNull, span), expected,
					'default argument ${index + 1} to "$baseName"'));
			else
				argumentIds.push(bodyTyper.coerceId(bodyTyper.typeDefaultExpressionId(parameter, expected, baseName),
					expected, 'default argument ${index + 1} to "$baseName"'));
		}
		return semanticExpected;
	}

	public function validateConstraints(fn:AstFunction, substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		if (fn.typeConstraints != null)
			for (constraint in fn.typeConstraints)
				checkConstraint(constraint, substitutions, span);
	}

	/**
	 * `argumentId`, given for a parameter whose type is a type parameter of `fn`, as its first view that meets the constraints the
	 * type it reads as does not (`FlowAnalysis.convertibleViewId` where the parameter's type is known).
	 */
	public function constrainedViewId(fn:AstFunction, declared:AstArgument, argumentId:TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder,
			views = b.exprViewsAt(argumentId),
			constraints = fn.typeConstraints,
			parameter = switch declared.type {
				case NamedType(name) if (functionTypeParameters(fn).contains(name)): name;
				default: null;
			};
		if (views == null || constraints == null || parameter == null)
			return argumentId;
		var name:String = parameter,
			bounds:Array<AstTypeConstraint> = constraints;
		function meets(type:CompilerType):Bool {
			// What the other parameters stand for is not known yet, and is checked once it is.
			var trial:Map<String, CompilerType> = [
				for (each in functionTypeParameters(fn)) each => each == name ? type : TDynamic
			];
			for (bound in bounds)
				if (bound.parameter == name && !session.relations.satisfiesConstraint(type,
					session.declarations.resolve(bound.type, bound.span, trial)))
					return false;
			return true;
		}
		if (!meets(b.exprTypeAt(argumentId)))
			for (view in views)
				if (meets(view))
					return FlowAnalysis.viewId(b, argumentId, view);
		return argumentId;
	}

	public function checkConstraint(constraint:AstTypeConstraint,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		var actual = Monomorphs.resolve(requiredMapValue(substitutions, constraint.parameter)),
			expected = session.declarations.resolve(constraint.type, constraint.span, substitutions);
		if (!session.relations.satisfiesConstraint(actual, expected)) {
			var detail = session.relations.constraintFailure(actual, expected);
			fail(session.relations.structureCapabilityFailure(actual, expected)
				? DiagnosticCode.CONFORMANCE : DiagnosticCode.TYPE_CONSTRAINT,
				'Type argument for "${constraint.parameter}" does not satisfy constraint "${SemanticSignature.type(expected)}"'
				+ (detail == null ? "" : ': $detail'), span);
		}
	}

	/**
	 * A specialization is named and typed after its type arguments when the call is typed, so they must be known then. One that is
	 * an empty type variable only an argument's own value carries (`Lambda.empty([])`, whose element type nothing else can fix) is
	 * Dynamic already, as Haxe makes it, and settles here. One that something after the call could still fix (a local's, or one
	 * the call's result carries) is an error: a specialization cannot follow it. The call's lambdas are typed already, so they fix
	 * nothing later and do not count as carriers. An unannotated function's result is the one its body gives it.
	 */
	function settleTypeArgumentsId(baseName:String, fn:AstFunction, argumentIds:Array<TypedExprId>,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		var b = bodyTyper.activeBuilder;
		var result = session.declarations.types.resultType(fn, substitutions);
		for (parameter in substitutions.keys())
			for (cell in Monomorphs.unboundCells(requiredMapValue(substitutions, parameter))) {
				if (!Monomorphs.isUnbound(TMonomorph(cell)))
					continue;
				var carriers = [
					for (argumentId in argumentIds)
						if (Monomorphs.mentions(cell, b.exprTypeAt(argumentId)) && b.exprKindAt(argumentId) != KLambda)
						argumentId
				];
				var lambdaOnly = carriers.length == 0;
				if (lambdaOnly ? session.monomorphs.carriedOnlyBy(cell, span) : !Monomorphs.mentions(cell, result)
					&& carriers.length == 1 && session.monomorphs.carriedOnlyBy(cell, b.exprSpanAt(carriers[0])))
					Monomorphs.unify(TMonomorph(cell), TDynamic);
				else
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Cannot infer ${cell.origin} where it is passed to "$baseName": a generic call needs its type arguments'
						+ ' when it is typed; give it a type',
						cell.span);
			}
	}

	/** Demand from retained callers has no new call expression to supply the declaration. */
	public function rebuildRequested():Void {
		for (request in session.genericSpecializations.takeRebuilds()) {
			session.genericSpecializations.recordRequest(request);
			if (!session.emittedGenericBodies.exists(request.name))
				typeSpecializationBody(request, null, true);
			session.useSharedUnit(request.name);
		}
	}

	/** Reserve the name before typing dependencies so recursive requests share one output. */
	function typeSpecializationBody(request:GenericSpecializationRequest, requested:Null<AstFunction>,
			unused:Bool):Void {
		var name = request.name;
		if (session.emittedGenericBodies.exists(name))
			return;
		session.emittedGenericBodies.set(name, true);
		var replayed = requestedDeclaration(request);
		if (replayed != null && requested != null) {
			var difference = declarationDifference(replayed, requested);
			if (difference != null) {
				if (session.genericSpecializations.checkRequests)
					throw new InternalError('Generic specialization "$name" replays a different declaration: $difference');
				replayed = null;
			}
		}
		var found = replayed ?? requested;
		if (found == null)
			throw new InternalError('Missing declaration for requested specialization "$name"');
		// Non-null by its type, not by narrowing: an older compiler building this one narrows no captured local.
		var fn:AstFunction = found;
		session.genericSpecializations.recordReplay(name, replayed != null);
		session.genericSpecializations.remember(request, replayed != null);
		session.keyPaths.setConstants(name, request.constants);
		var owner = request.owner,
			isStatic = request.isStatic,
			receiver = request.receiver,
			substitutions = request.substitutions;
		var elaborated = !typedForArguments(name, substitutions, request.policies);
		session.typeSharedUnit(name,
			() -> session.closureConversion.addFunction(elaborated ? elaboratedBody(name, fn, owner, isStatic, receiver,
			substitutions) : bodyTyper.typeFunction(fn, owner, isStatic, substitutions, name, receiver)), unused);
	}

	/**
	 * The declaration `request` specializes, resolved from the current declarations without a caller: its origin's method, with
	 * each iteration parameter standing for the collection its substitutions name (`iterationArgument`), an abstract's constructor
	 * as its constructions call it. Null where replay is not supported yet: a module function, a class's constructor, or a method
	 * the origin no longer names as `request` does. Records no read on the unit being typed.
	 */
	function requestedDeclaration(request:GenericSpecializationRequest):Null<AstFunction> {
		var owner = request.owner;
		if (owner == null)
			return null;
		// The original lookup belongs to the caller. A retained caller already validated it.
		var info = session.env.methodInfo.get(request.origin);
		if (info == null || info.owner != owner || info.signature.name != request.functionName)
			return null;
		var fn = info.signature, abstractDecl = session.declarations.abstracts.loadedEntries().get(owner);
		if (abstractDecl != null) {
			// The signature table's member has the abstract's type parameters among its own, as its calls take it.
			fn = session.signatures.entry(request.origin);
			if (fn == null)
				return null;
			if (info.isConstructor)
				fn = session.constructorFunction(fn, abstractDecl.underlying);
		} else if (info.isConstructor)
			return null;
		var arguments = fn.arguments;
		for (parameter in request.substitutions.keys())
			if (parameter.startsWith(ITERATION_ARGUMENT)) {
				var index = NumberText.parseIntPrefix(parameter.removePrefix(ITERATION_ARGUMENT));
				if (index == null || index < 0 || index >= arguments.length)
					return null;
				if (arguments == fn.arguments)
					arguments = fn.arguments.copy();
				arguments[index] = iterationArgument(fn.arguments[index], index);
			}
		return arguments == fn.arguments ? fn : AstFunctions.withArguments(fn, arguments);
	}

	/** How the replayed declaration `replayed` differs from `requested`, null when they type the same body. */
	static function declarationDifference(replayed:AstFunction, requested:AstFunction):Null<String> {
		if (replayed == requested)
			return null;
		if (replayed.body != requested.body || replayed.name != requested.name)
			return "another body";
		if (replayed.arguments.length != requested.arguments.length)
			return "another argument count";
		for (index in 0...replayed.arguments.length) {
			var mine = replayed.arguments[index], theirs = requested.arguments[index];
			if (mine == theirs)
				continue;
			var same = mine.name == theirs.name && switch [mine.type, theirs.type] {
				case [NamedType(left), NamedType(right)]: left == right && left.startsWith(ITERATION_ARGUMENT);
				default: false;
			}
			if (!same)
				return 'argument ${index + 1} "${theirs.name}"';
		}
		return null;
	}

	/** `parameter`, argument `index` of a generic function, as a specialization's iteration parameter declares it. */
	static function iterationArgument(parameter:AstArgument, index:Int):AstArgument
		return {
			name: parameter.name,
			type: NamedType(ITERATION_ARGUMENT + index),
			optional: parameter.optional,
			defaultValue: parameter.defaultValue,
			span: parameter.span,
			metadata: parameter.metadata,
			local: parameter.local
		};

	/**
	 * Whether the specialization `name` was made for an argument that changes how its body is typed, not only the types it
	 * types: a concrete collection passed for an iteration parameter, whose loops take the collection's own form (an indexed
	 * loop over an array, a direct `iterator()` call on a class), a constant key path, whose reads are resolved against it,
	 * or a type argument for a constrained parameter (`policies` has `constrained`), whose members are the argument's own
	 * (`Value.read`) where the parameter reaches them through its bound (`Readable.read`, an interface call). Such a body is
	 * typed for its arguments: the elaboration pass substitutes types, and resolves no loop, key path or member (ADR 0032).
	 * Its body typed once (`genericBody`) is still its check.
	 */
	function typedForArguments(name:String, substitutions:Map<String, CompilerType>, policies:Array<String>):Bool {
		if (policies.indexOf(GenericSpecializationPolicy.CONSTRAINED) >= 0)
			return true;
		for (parameter in substitutions.keys())
			if (parameter.startsWith(ITERATION_ARGUMENT))
				return true;
		var constants = session.keyPaths.constantsOf(name);
		return constants != null && constants.iterator().hasNext();
	}

	/**
	 * The specialization `name` of `fn` made by the elaboration pass: from the body typed once with its own and its owner's type
	 * parameters as themselves (`genericBody`), elaborated for `substitutions` (`GenericElaboration`).
	 */
	function elaboratedBody(name:String, fn:AstFunction, owner:Null<String>, isStatic:Bool, receiver:Null<CompilerType>,
			substitutions:Map<String, CompilerType>):compiler.types.TypedAst.TypedFunction {
		var key = owner == null ? fn.name : owner + "." + fn.name;
		return bodyTyper.elaborateFunction(genericBody(fn, owner, isStatic, receiver != null), name, null, null,
			new GenericElaboration(owner == null ? [key] : [requiredString(owner), key], substitutions, bodyTyper));
	}

	/**
	 * The body of `fn`, a generic function or a member of `owner` whose code is made per representation, typed once with its own
	 * and its owner's type parameters as themselves (`GenericBody`): `receiver` when its receiver is its first argument, as each
	 * specialization of an abstract's member or of an instance method, and each enum instance's method, takes it.
	 */
	public function genericBody(fn:AstFunction, owner:Null<String>, isStatic:Bool, receiver:Bool):GenericBody {
		var key = owner == null ? fn.name : owner + "." + fn.name;
		return session.genericBody(GenericBody.key(key, isStatic, receiver),
			() -> bodyTyper.typeGenericBody(fn, owner, isStatic, () -> {
				var ownerParameters = ownerTypeParameters(owner),
					own = BodyTyper.ownSubstitutions(owner ?? key, ownerParameters, key, fn);
				{
					substitutions: own,
					receiver: receiver ? ownReceiver(requiredString(owner), ownerParameters, own) : null
				};
			}));
	}

	/** The receiver of a member of `owner` in its own type parameters, `ownerParameters`, as `own` substitutes them. */
	function ownReceiver(owner:String, ownerParameters:Array<String>, own:Map<String, CompilerType>):CompilerType {
		if (session.declarations.abstracts.exists(owner))
			return abstractReceiverType(owner, own);
		var id = DeclarationId.of(owner),
			kind = session.hasEnum(owner)
				? compiler.types.Type.NominalKind.Enum : compiler.types.Type.NominalKind.Class;
		return TInstance(kind, id, [for (parameter in ownerParameters) TTypeParameter(id, parameter)]);
	}

	/** The type parameters of the class, abstract or enum `owner`, none for a module function. */
	function ownerTypeParameters(owner:Null<String>):Array<String> {
		if (owner == null)
			return [];
		var abstractDecl = session.declarations.abstracts.get(owner);
		if (abstractDecl != null)
			return abstractDecl.typeParameters;
		var classDecl = session.classDecls.header(owner);
		if (classDecl != null)
			return classDecl.typeParameters;
		var enumDecl = session.hasEnum(owner) ? session.enumDecls.get(owner) : null;
		return enumDecl == null ? [] : enumDecl.typeParameters;
	}

	/**
	 * Types the one body of `fn`, a member of the non-generic abstract `owner` whose code is typed per call (an instance method, or
	 * the constructor normalized, `instanceMember` false): the specialization every call without an iteration or key-path argument
	 * makes, as `specialize` names it. It is typed once, here or by the first call, and reused by the other; a call records its use,
	 * so a body nothing calls is typed for its errors and never merged, and kept for the editor (`TypingSession.takeCheckedBodies`).
	 */
	public function typeMemberBody(baseName:String, fn:AstFunction, owner:String, instanceMember:Bool):Void {
		var underlying = instanceMember ? session.declarations.abstracts.required(owner).underlying : null,
			representation = session.representation.genericFunction(fn, [], underlying),
			specialization = session.genericSpecializations.request(baseName, [], representation.policies),
			constants:Map<String, String> = [];
		var receiver = instanceMember ? abstractReceiverType(owner, representation.substitutions) : null;
		var request:GenericSpecializationRequest = {
			name: specialization.name,
			origin: baseName,
			representations: [],
			policies: representation.policies,
			owner: owner,
			functionName: fn.name,
			isStatic: true,
			receiver: receiver,
			substitutions: representation.substitutions,
			constants: constants
		};
		session.genericSpecializations.recordRequest(request);
		typeSpecializationBody(request, fn, true);
		session.recordMemberBody(baseName, specialization.name);
	}

	/**
	 * The instance of the enum `name` that one of its constructors makes where no expected type names one, as Haxe types it: each
	 * type parameter in `typeParameters` is what `inferred` gives from the arguments (`Some(Move(4))` is an `Option<Ins>`), else a
	 * type variable that what the value meets fixes (`var o = None; o = Some(1);`), settled like a local's (`Monomorphs`), or
	 * Dynamic where no body is being typed. Null, Void and Never fix nothing.
	 */
	public function constructedEnumType(name:String, typeParameters:Array<String>,
			inferred:Null<Map<String, CompilerType>>,
			span:SourceSpan):CompilerType
		return TInstance(Enum, DeclarationId.of(name), [for (parameter in typeParameters) {
			var type = inferred == null ? null : inferred.get(parameter);
			if (type == null)
				session.monomorphs.create('the type parameter "$parameter" of $name', span) ?? TDynamic;
			else switch type {
				case TNull | TVoid | TNever:
					session.monomorphs.create('the type parameter "$parameter" of $name', span) ?? TDynamic;
				default: type;
			}
		}]);

	/**
	 * Infers `parameters` from the value `actual` passed as argument `index` (`argument`) of `fn`: from its annotation, or, for an
	 * unannotated argument, from the type the function's body gave it, which is in the function's own and its owner's type
	 * parameters as an annotation is (`DeclarationTypeTable.inferredArgumentType`). Without `fn` (an enum constructor's
	 * parameters), from the annotation.
	 */
	public function inferArgumentTypeParameters(fn:Null<AstFunction>, index:Int,
			argument:AstArgument,
			actual:CompilerType, parameters:Array<String>, substitutions:Map<String, CompilerType>,
			span:SourceSpan):Void {
		if (fn == null || !AstFunctions.isInferred(argument.type)) {
			inferTypeParameters(argument.type, actual, parameters, substitutions, span);
			return;
		}
		var pattern = inferredArgumentPattern(fn, index);
		if (pattern != null)
			inferFromType(pattern, actual, parameters, substitutions, span);
	}

	/** The type argument `index` of `fn` expects once `substitutions` binds every type parameter it mentions. */
	public function expectedArgumentType(fn:Null<AstFunction>, index:Int, argument:AstArgument,
			substitutions:Map<String, CompilerType>):CompilerType {
		// As callers see it: an optional argument (`?start:Int`) is nullable.
		if (fn == null || !AstFunctions.isInferred(argument.type))
			return compiler.types.DeclarationTypes.DeclaredTypes.optional(argument,
				session.declarations.resolve(argument.type, argument.span, substitutions));
		var pattern = inferredArgumentPattern(fn, index);
		return pattern == null ? TDynamic : DeclarationTypeTable.substitute(pattern, substitutions);
	}

	function inferredArgumentPattern(fn:AstFunction, index:Int):Null<CompilerType> {
		var table = session.types;
		return table == null ? null : table.inferredArgumentType(fn, index);
	}

	/** `inferTypeParameters` for a pattern that is a resolved type, whose type parameters are `TTypeParameter`s. */
	public function inferFromType(pattern:CompilerType, actual:CompilerType, parameters:Array<String>,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		function each(patterns:Array<CompilerType>, actuals:Array<CompilerType>):Void
			if (patterns.length == actuals.length)
				for (index in 0...patterns.length)
					inferFromType(patterns[index], actuals[index], parameters, substitutions, span);
		switch pattern {
			case TTypeParameter(_, name) if (parameters.indexOf(name) >= 0):
				bindTypeParameter(name, actual, substitutions, span);
			case TNullable(element):
				switch actual {
					case TNullable(actualElement): inferFromType(element, actualElement, parameters, substitutions,
						span);
					default: inferFromType(element, actual, parameters, substitutions, span);
				}
			case TArray(element):
				switch actual {
					case TArray(actualElement): inferFromType(element, actualElement, parameters, substitutions, span);
					default:
				}
			case TIterator(element):
				switch actual {
					case TIterator(actualElement): inferFromType(element, actualElement, parameters, substitutions,
						span);
					default:
				}
			case TMap(key, value):
				switch actual {
					case TMap(actualKey, actualValue):
						inferFromType(key, actualKey, parameters, substitutions, span);
						inferFromType(value, actualValue, parameters, substitutions, span);
					default:
				}
			case TFunction(patternArguments, patternResult, patternOptional):
				switch actual {
					case TFunction(actualArguments, actualResult, actualOptional):
						if (patternArguments.length != actualArguments.length) {
							patternArguments = compiler.types.FunctionTypes.withoutUnits(patternArguments,
								patternOptional).arguments;
							actualArguments = compiler.types.FunctionTypes.withoutUnits(actualArguments,
								actualOptional).arguments;
						}
						each(patternArguments, actualArguments);
						inferFromType(patternResult, actualResult, parameters, substitutions, span);
					default:
				}
			case TInstance(_, name, patternArguments):
				var projected = session.declarations.inheritance.project(actual, name.name);
				switch projected == null ? actual : projected {
					case TInstance(_, actualName, actualArguments) if (actualName == name): each(patternArguments,
						actualArguments);
					default:
				}
			case TAbstract(name, patternArguments, _):
				switch actual {
					case TAbstract(actualName, actualArguments, _) if (actualName == name): each(patternArguments,
						actualArguments);
					default:
				}
			default:
		}
	}

	public function settleNullArguments(substitutions:Map<String, CompilerType>):Bool {
		var settled = false;
		for (name => type in substitutions)
			if (type.match(TNull)) {
				substitutions.set(name, TDynamic);
				settled = true;
			}
		return settled;
	}

	function bindTypeParameter(name:String, actual:CompilerType, substitutions:Map<String, CompilerType>,
			span:SourceSpan):Void {
		if (substitutions.exists(name)) {
			var previous = requiredMapValue(substitutions, name);
			// Like monomorph unification, null leaves other evidence intact. A null-only binding stays provisional.
			if (Monomorphs.follow(actual).match(TNull))
				return;
			if (previous.match(TNull)) {
				substitutions.set(name, actual);
				return;
			}
			// A type variable meets the type inferred before, as Haxe unifies them: `Lambda.concat([1], [])` fills the element of `[]`
			// with Int, and `Lambda.concat([], [2])` the first one's.
			if (Monomorphs.containsUnbound(previous) || Monomorphs.containsUnbound(actual)) {
				Monomorphs.unify(actual, previous);
				previous = Monomorphs.resolve(previous);
				actual = Monomorphs.resolve(actual);
				substitutions.set(name, previous);
			}
			if ((switch (previous) {
				case TDynamic: true;
				default: false;
			}))
				substitutions.set(name, actual);
			else if ((switch (actual) {
				case TDynamic: false;
				default: true;
			}) && !TypeRelations.equals(previous, actual)) {
				if (session.relations.isAssignable(actual, previous))
					substitutions.set(name, actual);
				else if (!session.relations.isAssignable(previous, actual))
					fail(DiagnosticCode.TYPE_CONSTRAINT, 'Conflicting types inferred for generic parameter "$name"',
						span);
			}
		} else
			substitutions.set(name, actual);
	}

	/** Whether the written argument type `argument` is `Void`, as written or as `substitutions` binds its type parameter. */
	static function isUnitArgument(argument:AstType, substitutions:Map<String, CompilerType>):Bool
		return switch argument {
			case VoidType: true;
			case NamedType(name): VoidArguments.isVoid(substitutions.get(name));
			default: false;
		};

	public function inferTypeParameters(pattern:AstType, actual:CompilerType, parameters:Array<String>,
			substitutions:Map<String, CompilerType>,
			span:SourceSpan, ?seenAliases:Map<String, Bool>):Void
		switch pattern {
			case NamedType(name) if (parameters.indexOf(name) >= 0):
				bindTypeParameter(name, actual, substitutions, span);
			case ArrayType(element):
				switch actual {
					case TArray(actualElement): inferTypeParameters(element, actualElement, parameters, substitutions,
						span, seenAliases);
					default:
				}
			case MapType(key, value):
				switch actual {
					case TMap(actualKey, actualValue):
						inferTypeParameters(key, actualKey, parameters, substitutions, span, seenAliases);
						inferTypeParameters(value, actualValue, parameters, substitutions, span, seenAliases);
					default:
				}
			case NullableType(element):
				// `Null<T>` takes a value that is not nullable too, binding `T` to its type, as `inferFromType` does and Haxe unifies.
				switch actual {
					case TNullable(actualElement): inferTypeParameters(element, actualElement, parameters,
						substitutions, span, seenAliases);
					default: inferTypeParameters(element, actual, parameters, substitutions, span, seenAliases);
				}
			case AppliedType(name, patternArguments):
				// A rest parameter's arguments arrive packed in an array (`RestArguments`): its element fixes the type's.
				if (name == StdlibNames.REST && patternArguments.length == 1)
					switch actual {
						case TArray(actualElement):
							inferTypeParameters(patternArguments[0], actualElement, parameters, substitutions, span,
								seenAliases);
						default:
					}
				if ((name == "Iterable" || name == "Iterator") && patternArguments.length == 1) {
					var element = IterationProtocol.element(session.declarations, actual, name == "Iterable");
					if (element != null)
						inferTypeParameters(patternArguments[0], element, parameters, substitutions, span,
							seenAliases);
				}
				// A key-value iterator's entries fix its key and value types: `{key:K, value:V}`.
				if ((name == "KeyValueIterator" || name == "KeyValueIterable") && patternArguments.length == 2) {
					var entry = IterationProtocol.protocolElement(session.declarations, actual,
						name == "KeyValueIterator" ? "Iterator" : name);
					if (entry != null)
						for (index => field in ["key", "value"]) {
							var found = IterationProtocol.method(session.declarations, entry, field);
							if (found != null)
								inferTypeParameters(patternArguments[index], found.type, parameters, substitutions,
									span, seenAliases);
						}
				}
				var projected = session.declarations.inheritance.project(actual, name);
				if (projected != null)
					actual = projected;
				switch actual {
					case TKeyPath(root, value,
						_) if ((name == "KeyPath" || name == "WritableKeyPath") && patternArguments.length == 2):
						inferTypeParameters(patternArguments[0], root, parameters, substitutions, span, seenAliases);
						inferTypeParameters(patternArguments[1], value, parameters, substitutions, span, seenAliases);
					case TIterator(actualElement) if (name == "Iterator" && patternArguments.length == 1):
						inferTypeParameters(patternArguments[0], actualElement, parameters, substitutions, span,
							seenAliases);
					case TInstance(_, actualName, actualArguments) if (actualName.name == name
						&& patternArguments.length == actualArguments.length):
						for (index in 0...patternArguments.length)
							inferTypeParameters(patternArguments[index], actualArguments[index], parameters,
								substitutions, span, seenAliases);
					case TAbstract(actualName, actualArguments, _) if (actualName.name == name
						&& patternArguments.length == actualArguments.length):
						for (index in 0...patternArguments.length)
							inferTypeParameters(patternArguments[index], actualArguments[index], parameters,
								substitutions, span, seenAliases);
					default:
						var alias = session.declarations.aliases.get(name);
						if (alias != null && alias.typeParameters.length == patternArguments.length
							&& (seenAliases == null || !seenAliases.exists(name))) {
							var nextSeen = seenAliases == null ? [name => true] : seenAliases.copy();
							nextSeen.set(name, true);
							var inner:Map<String, CompilerType> = [];
							inferTypeParameters(alias.type, actual, alias.typeParameters, inner, span, nextSeen);
							for (index in 0...alias.typeParameters.length) {
								var bound = inner.get(alias.typeParameters[index]);
								if (bound != null)
									inferTypeParameters(patternArguments[index], bound, parameters, substitutions,
										span, nextSeen);
							}
						} else {
							var converted = convertedArguments(name, actual, span);
							if (converted != null && converted.length == patternArguments.length)
								for (index in 0...patternArguments.length)
									inferTypeParameters(patternArguments[index], converted[index], parameters,
										substitutions, span, seenAliases);
						}
				}
			case FunctionType(writtenArguments, patternResult, _):
				// A written `T` that is `Void` here takes no argument (`VoidArguments`): `T->U` matches `() -> u`.
				var patternArguments = writtenArguments;
				switch actual {
					case TFunction(actualArguments, _, _) if (writtenArguments.length != actualArguments.length):
						patternArguments = [
							for (argument in writtenArguments)
								if (!isUnitArgument(argument, substitutions)) argument
						];
					default:
				}
				switch actual {
					case TFunction(actualArguments,
						actualResult, _) if (patternArguments.length == actualArguments.length):
						for (i in 0...patternArguments.length)
							inferTypeParameters(patternArguments[i], actualArguments[i], parameters, substitutions,
								span, seenAliases);
						inferTypeParameters(patternResult, actualResult, parameters, substitutions, span, seenAliases);
					default:
				}
			case AnonymousType(patternFields):
				for (field in patternFields) {
					var actualField = session.relations.structureFieldOf(actual, field.name);
					if (actualField != null)
						inferTypeParameters(field.type, actualField.type, parameters, substitutions, span, seenAliases);
				}
			default:
		}

	/**
	 * The type arguments of the abstract `name` that a value of `actual` implicitly converts to, as Haxe finds them: those of a
	 * result `actual`'s own abstract has a conversion to, else those a type `name` is declared `from` gives when it meets
	 * `actual` (`Array<Int>` meets the `Array<T>` of a `ReadonlyArray<T>`). Null when neither decides every one.
	 */
	function convertedArguments(name:String, actual:CompilerType, span:SourceSpan):Null<Array<CompilerType>> {
		var target = session.declarations.abstracts.get(name);
		if (target == null || target.typeParameters.length == 0 || actual.match(TDynamic | TNull))
			return null;
		switch actual {
			case TAbstract(id, arguments, _):
				var source = session.declarations.abstractDeclarationById(id.symbol);
				if (source != null) {
					var own = session.representation.typeParameterSubstitutions(source.typeParameters, arguments);
					for (method in source.methods)
						if (!method.isStatic && method.arguments.length == 0
							&& AstFunctions.hasMetadata(method, "to"))
							switch session.declarations.types.resultType(method, own) {
								case TAbstract(result, resultArguments,
									_) if (result.name == name): return resultArguments;
								default:
							}
					for (type in source.toTypes)
						switch session.declarations.resolve(type, source.span, own) {
							case TAbstract(result, resultArguments, _) if (result.name == name): return resultArguments;
							default:
						}
				}
			default:
		}
		for (type in target.fromTypes) {
			var found:Map<String, CompilerType> = [];
			inferTypeParameters(type, actual, target.typeParameters, found, span);
			var arguments = [for (parameter in target.typeParameters) {
				var argument = found.get(parameter);
				if (argument != null) argument;
			}];
			if (arguments.length == target.typeParameters.length)
				return arguments;
		}
		return null;
	}

	function abstractReceiverType(name:String, substitutions:Map<String, CompilerType>):CompilerType {
		var decl = session.declarations.abstracts.required(name),
			arguments = [
				for (parameter in decl.typeParameters)
					requiredMapValue(substitutions, parameter)
			],
			representation = session.representation.semanticType(decl.underlying, decl.span, substitutions);
		return TAbstract(DeclarationId.of(name), arguments, representation);
	}

	static function anonymousField(fields:Null<Array<compiler.types.Type.AnonymousField>>,
			name:String):Null<compiler.types.Type.AnonymousField> {
		if (fields != null)
			for (field in fields)
				if (field.name == name)
					return field;
		return null;
	}

	static function functionTypeParameters(fn:AstFunction):Array<String>
		return fn.typeParameters == null ? [] : fn.typeParameters;

	static function requiredMapValue<T>(source:Map<String, T>, name:String):T {
		var value = source.get(name);
		if (value == null)
			throw new InternalError('Missing map entry "$name"');
		return value;
	}

	static function requiredString(value:Null<String>):String {
		if (value == null)
			throw new InternalError("Expected string");
		return value;
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
