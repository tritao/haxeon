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
import compiler.types.TypeRelations;
import compiler.types.IterationProtocol;
import compiler.types.Monomorphs;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.analysis.Scope;
import compiler.core.StdlibNames;
import compiler.types.typing.keypaths.KeyPathTyping;
import compiler.types.typing.calls.CallArguments;
import compiler.types.typing.calls.VoidArguments;

/** Resolves generic substitutions and requests/reuses emitted function specializations. */
@:nullSafety(Strict)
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

	public function specialize(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>, span:SourceSpan,
			scope:Scope, owner:Null<String>,
			isStatic:Bool, ?presetSubstitutions:Map<String, CompilerType>, ?receiver:TypedExpression):TypedExpression {
		var substitutions:Map<String, CompilerType> = presetSubstitutions == null
			|| compiler.types.DeclarationIndex.isEmpty(presetSubstitutions)
			? [] : [for (parameter => type in presetSubstitutions) parameter => type];
		var semanticExpected = instantiate(baseName, fn, arguments, span, scope, substitutions);
		// An iterable parameter is structural, but a generic body can keep its concrete
		// collection representation. Include it in the specialization identity so
		// arrays retain indexed loops and classes retain direct method dispatch.
		var concrete:Array<CompilerType> = [],
			specializedArguments = fn.arguments.copy();
		var semanticArguments:Array<TypedExpression> = [];
		var hasIterationParameter = false;
		for (expected in semanticExpected)
			if (IterationProtocol.name(expected) != null)
				hasIterationParameter = true;
		var resolution = session.syntaxResolutions.ofFunction(fn);
		var mutableAliases:Map<Int, Bool> = hasIterationParameter
			? compiler.types.analysis.MutableIterationAliases.ofFunction(fn, resolution) : [];
		for (index in 0...arguments.length) {
			var argument = arguments[index],
				expected = semanticExpected[index];
			// A map for a key-value iterable stays erased: a loop over the parameter takes `keyValueIterator()`, a copy,
			// and has no copy of both keys and values to read in a specialized body (ADR 0029).
			var protocol = IterationProtocol.name(expected);
			if (protocol != null
				&& (switch (argument.type) {
					case TNull: false;
					case TMap(_, _): protocol == "Iterable";
					default: true;
				})
					&& (switch (argument.type) {
				case TNever: false;
				default: true;
			})
				&& !mutableAliases.exists(compiler.types.analysis.BindingWalker.parameterIdentity(fn.arguments[index])))
				{
				// The value's element meets the parameter's, as a coerced argument's type does: `Lambda.has([], 3)` makes `[]` an
				// Array<Int>.
				var actualElement = IterationProtocol.protocolElement(session.declarations, argument.type, protocol),
					expectedElement = IterationProtocol.protocolElement(session.declarations, expected, protocol);
				if (actualElement != null && expectedElement != null)
					Monomorphs.unify(actualElement, expectedElement);
				if (!session.relations.isAssignable(argument.type, expected))
					fail(DiagnosticCode.VALUE_CONVERSION,
						'Type mismatch for iterable argument ${index + 1} to "$baseName"', argument.span);
				var iterable = session.monomorphs.closeReached(argument.type);
				substitutions.set(ITERATION_ARGUMENT + index, iterable);
				specializedArguments[index] = iterationArgument(fn.arguments[index], index);
				concrete.push(iterable);
				semanticArguments.push(argument);
			} else {
				// Keep protocol positions in the key even when null or mutable storage
				// requires erasure; otherwise two calls can specialize different slots
				// under the same concrete-type list.
				if (IterationProtocol.name(expected) != null)
					concrete.push(expected);
				var coerced = bodyTyper.coerceArgument(argument, expected, baseName, index + 1);
				bodyTyper.recordBorrowedArgument(coerced, expected, ArgumentFlags.ofArgument(fn.arguments[index]));
				semanticArguments.push(coerced);
			}
		}
		if (concrete.length > 0)
			fn = AstFunctions.withArguments(fn, specializedArguments);
		var constants:Map<String, String> = [],
			constantIndices:Map<Int, Bool> = [],
			constantPolicies:Array<String> = [],
			assigned = resolution.writes();
		for (index in 0...semanticArguments.length) {
			var definition = KeyPathTyping.known(session, semanticArguments[index]),
				parameter = fn.arguments[index];
			if (definition != null
				&& !assigned.exists(compiler.types.analysis.BindingWalker.parameterIdentity(parameter))) {
				constants.set(parameter.name, definition.name);
				constantIndices.set(index, true);
				constantPolicies.push("keypath:" + index + "=" + definition.name);
			}
		}
		var call = new compiler.types.TypedAst.ParameterGenericCall(baseName, fn, owner, isStatic, receiver != null,
			substitutions, concrete, constants, constantIndices, constantPolicies),
			callArguments = receiver == null ? semanticArguments : [receiver].concat(semanticArguments),
			made = if (mentionsTypeParameter(call, receiver)) {
				var result = session.declarations.types.resultType(fn, substitutions);
				new TypedExpression(TParameterOperation(GenericCall(call), [
					new TypedExpression(TCall(baseName, callArguments), result, span)
				]), result, span);
			} else makeCall(call, callArguments, span, null);
		session.invalidateCallEffects(baseName, scope);
		return made;
	}

	/**
	 * Whether the generic call `call` on `receiver` names a type parameter among its types: its callee's specialization is then the
	 * elaboration pass's to choose (`GenericElaboration`), for the types the parameter stands for.
	 */
	function mentionsTypeParameter(call:compiler.types.TypedAst.ParameterGenericCall,
			receiver:Null<TypedExpression>):Bool {
		if (receiver != null && TypeRepresentation.mentionsTypeParameter(Monomorphs.resolve(receiver.type)))
			return true;
		for (type in call.substitutions)
			if (TypeRepresentation.mentionsTypeParameter(Monomorphs.resolve(type)))
				return true;
		for (type in call.concrete)
			if (TypeRepresentation.mentionsTypeParameter(Monomorphs.resolve(type)))
				return true;
		return false;
	}

	/**
	 * The generic call `call` on `arguments` (the receiver first when it has one) made into a call of its callee's specialization,
	 * which is requested and typed: `represent` gives the types the calling body stands for, where its own type parameters are
	 * not themselves (`GenericElaboration`).
	 */
	public function makeCall(call:compiler.types.TypedAst.ParameterGenericCall, arguments:Array<TypedExpression>,
			span:SourceSpan, represent:Null<CompilerType->CompilerType>):TypedExpression {
		var fn = call.fn,
			owner = call.owner,
			receiver = call.hasReceiver ? arguments[0] : null,
			semanticArguments = call.hasReceiver ? arguments.slice(1) : arguments,
			abstractDeclaration = receiver == null || owner == null ? null : session.declarations.abstracts.get(owner),
			ownerLayout = receiver == null
				|| owner == null ? null : session.representation.ownerLayout(receiver.type, owner),
			genericCall = session.representation.resolveGenericCall(fn, call.substitutions, semanticArguments,
				(callee, calleeSubstitutions) -> bodyTyper.argumentTypesOf(callee, calleeSubstitutions), represent,
				abstractDeclaration == null ? null : abstractDeclaration.underlying, ownerLayout),
			genericRepresentation = genericCall.representation,
			representationSubstitutions = genericRepresentation.substitutions,
			specializationPolicies = genericRepresentation.policies.concat(call.constantPolicies),
			representationResult = genericCall.result.physical,
			// The collections are named as the calling body represents them, as its type arguments are (`resolveGenericCall`):
			// an elaborated `Map<K, V>.toString` passes `Iterator<K>` for `Iterator<String>`.
			representationArguments = genericCall.typeArguments.concat(represent == null ? call.concrete : [
				for (collection in call.concrete) represent(collection)
			]),
			specialization = session.genericSpecializations.request(call.baseName, representationArguments,
				specializationPolicies),
			result = genericCall.result.semantic,
			typed = [
				for (index in 0...genericCall.arguments.length) if (!call.constantIndices.exists(index))
					genericCall.arguments[index]
			];
		session.keyPaths.setConstants(specialization.name, call.constants);
		var representationReceiver:Null<CompilerType> = null;
		if (receiver != null)
			representationReceiver = session.declarations.abstracts.exists(requiredString(owner))
				? abstractReceiverType(requiredString(owner),
				representationSubstitutions) : ownerLayout ?? receiver.type;
		session.useSharedUnit(specialization.name);
		// Record every use. Only the producer and the optional consistency check need a request object.
		if (session.genericSpecializations.checkRequests || !session.emittedGenericBodies.exists(specialization.name)) {
			var request:GenericSpecializationRequest = {
				name: specialization.name,
				origin: call.baseName,
				representations: representationArguments,
				policies: specializationPolicies,
				owner: owner,
				functionName: fn.name,
				isStatic: receiver == null ? call.isStatic : true,
				receiver: representationReceiver,
				substitutions: representationSubstitutions,
				constants: call.constants
			};
			session.genericSpecializations.recordRequest(request);
			typeSpecializationBody(request, fn, false);
		}
		if (receiver != null) {
			var receiverType = representationReceiver;
			if (receiverType == null)
				throw new InternalError("Generic receiver representation was not resolved");
			typed.unshift(session.representation.boundaryCast(receiver, receiverType));
		}
		var made = new TypedExpression(TCall(specialization.name, typed), representationResult, span);
		return session.representation.boundaryCast(made, result);
	}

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
	public function instantiate(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>, span:SourceSpan,
			scope:Scope, substitutions:Map<String, CompilerType>):Array<CompilerType> {
		bindTypeArguments(baseName, fn, arguments, span, substitutions);
		settleTypeArguments(baseName, fn, arguments, substitutions, span);
		if (!compiler.types.DeclarationIndex.isEmpty(substitutions))
			for (parameter in [for (parameter in substitutions.keys()) parameter])
				substitutions.set(parameter,
					session.monomorphs.closeReached(requiredMapValue(substitutions, parameter)));
		return argumentTypes(baseName, fn, arguments, span, scope, substitutions);
	}

	/**
	 * The parameter types of a call the compiler expands, of a generic `fn` it implements (a built-in type's method): as
	 * `instantiate`, but no specialization is named, so the type arguments stay open for what follows the call to fix, as an
	 * assignment's do.
	 */
	public function instantiateExpanded(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>,
			span:SourceSpan,
			scope:Scope, substitutions:Map<String, CompilerType>):Array<CompilerType> {
		bindTypeArguments(baseName, fn, arguments, span, substitutions);
		return argumentTypes(baseName, fn, arguments, span, scope, substitutions);
	}

	/** Checks the count of `arguments` and infers from them each type parameter of `fn` into `substitutions`. */
	function bindTypeArguments(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>, span:SourceSpan,
			substitutions:Map<String, CompilerType>):Void {
		var required = fn.arguments.length;
		while (required > 0 && compiler.syntax.AstPredicates.isOptionalArgument(fn.arguments[required - 1]))
			required--;
		if (arguments.length < required || arguments.length > fn.arguments.length) {
			var expected = required == fn.arguments.length ? '$required' : '$required to ${fn.arguments.length}';
			fail(DiagnosticCode.CALL_FORM, 'Function "$baseName" expects $expected arguments, got ${arguments.length}',
				span);
		}
		var parameters = functionTypeParameters(fn);
		for (i in 0...arguments.length)
			inferArgumentTypeParameters(fn, i, fn.arguments[i], arguments[i].type, parameters, substitutions,
				arguments[i].span);
		for (parameter in parameters)
			if (!substitutions.exists(parameter))
				fail(DiagnosticCode.TYPE_CONSTRAINT, 'Cannot infer generic type parameter "$parameter" for "$baseName"',
					span);
		settleNullArguments(substitutions);
	}

	/** The parameter types of `fn` under `substitutions`, checked against its constraints; omitted arguments take defaults. */
	function argumentTypes(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>, span:SourceSpan,
			scope:Scope,
			substitutions:Map<String, CompilerType>):Array<CompilerType> {
		validateConstraints(fn, substitutions, span);
		var semanticExpected = bodyTyper.argumentTypesOf(fn, substitutions);
		for (index in arguments.length...fn.arguments.length) {
			var parameter = fn.arguments[index],
				defaultValue = parameter.defaultValue,
				expected = semanticExpected[index];
			if (CallArguments.isSourceLocationParameter(parameter))
				arguments.push(bodyTyper.coerce(bodyTyper.typeExpression(bodyTyper.posInfosExpression(span), scope,
					expected), expected,
					'position argument ${index + 1} to "$baseName"'));
			else if (defaultValue == null)
				arguments.push(bodyTyper.coerce(new TypedExpression(TNullLiteral, TNull, span), expected,
					'default argument ${index + 1} to "$baseName"'));
			else
				arguments.push(bodyTyper.coerce(bodyTyper.typeDefaultExpression(parameter, expected, baseName),
					expected,
					'default argument ${index + 1} to "$baseName"'));
		}
		return semanticExpected;
	}

	public function validateConstraints(fn:AstFunction, substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		if (fn.typeConstraints != null)
			for (constraint in fn.typeConstraints)
				checkConstraint(constraint, substitutions, span);
	}

	public function checkConstraint(constraint:AstTypeConstraint,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		var actual = Monomorphs.resolve(requiredMapValue(substitutions, constraint.parameter)),
			expected = session.declarations.resolve(constraint.type, constraint.span, substitutions);
		if (!session.relations.satisfiesConstraint(actual, expected)) {
			var detail = session.relations.constraintFailure(actual, expected);
			fail(session.relations.recursiveCapabilityFailure(actual, expected)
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
	function settleTypeArguments(baseName:String, fn:AstFunction, arguments:Array<TypedExpression>,
			substitutions:Map<String, CompilerType>, span:SourceSpan):Void {
		var result = session.declarations.types.resultType(fn, substitutions);
		for (parameter in substitutions.keys())
			for (cell in Monomorphs.unboundCells(requiredMapValue(substitutions, parameter))) {
				if (!Monomorphs.isUnbound(TMonomorph(cell)))
					continue;
				var carriers = [
					for (argument in arguments)
						if (Monomorphs.mentions(cell, argument.type) && !argument.expression.match(TLambda(_, _, _)))
						argument
				];
				// A variable no other argument carries is a lambda's result's, which its body left empty (`opt(i -> null)`): Haxe
				// leaves it unknown, so Dynamic, even where the call's result mentions it.
				var lambdaOnly = carriers.length == 0;
				if (lambdaOnly ? session.monomorphs.carriedOnlyBy(cell, span) : !Monomorphs.mentions(cell, result)
					&& carriers.length == 1 && session.monomorphs.carriedOnlyBy(cell, carriers[0].span))
					Monomorphs.unify(TMonomorph(cell), TDynamic);
				else
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Cannot infer ${cell.origin} where it is passed to "$baseName": a generic call needs its type arguments'
						+ ' when it is typed; give it a type',
						cell.span);
			}
	}

	/**
	 * Types the body of the specialization `request` names once, as a shared unit of its own, unless it was typed already: the unit
	 * is merged where its first user in declaration order used it (`TypingSession.useSharedUnit`). With `unused`, no user has asked
	 * for it yet, so it is typed into an output of its own wherever typing is. The body is typed from `request` alone, whose
	 * key-path constants are already set (`KeyPathTyping`); `requested` is the declaration as its first requester resolved it.
	 * With request checks on, a supported request instead rebuilds its declaration from the current ones
	 * (`requestedDeclaration`), as a replay without a caller would; one that disagrees with `requested` fails the compile, and
	 * an unsupported one keeps `requested`.
	 */
	function typeSpecializationBody(request:GenericSpecializationRequest, requested:AstFunction, unused:Bool):Void {
		var name = request.name;
		if (session.emittedGenericBodies.exists(name))
			return;
		session.emittedGenericBodies.set(name, true);
		var fn = requested;
		if (session.genericSpecializations.checkRequests) {
			var replayed = requestedDeclaration(request);
			if (replayed != null) {
				var difference = declarationDifference(replayed, requested);
				if (difference != null)
					throw new InternalError('Generic specialization "$name" replays a different declaration: $difference');
				fn = replayed;
			}
			session.genericSpecializations.recordReplay(name, replayed != null);
		}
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
	 * each iteration parameter standing for the collection its substitutions name (`iterationArgument`). Null where replay is
	 * not supported yet: a module function, a constructor, an abstract's member (whose signature its caller normalizes), or a
	 * method the origin no longer names as `request` does. Records no read on the unit being typed.
	 */
	function requestedDeclaration(request:GenericSpecializationRequest):Null<AstFunction> {
		var owner = request.owner;
		if (owner == null)
			return null;
		// The program's facts as they are, without reading or demanding a declaration: the requester resolved these already.
		var info = session.env.methodInfo.get(request.origin);
		if (info == null || info.isConstructor || info.owner != owner || info.signature.name != request.functionName
			|| session.declarations.abstracts.loadedEntries().exists(owner))
			return null;
		var fn = info.signature, arguments = fn.arguments.copy(), iterated = false;
		for (parameter in request.substitutions.keys())
			if (StringTools.startsWith(parameter, ITERATION_ARGUMENT)) {
				var index = Std.parseInt(parameter.substr(ITERATION_ARGUMENT.length));
				if (index == null || index < 0 || index >= arguments.length)
					return null;
				arguments[index] = iterationArgument(fn.arguments[index], index);
				iterated = true;
			}
		return iterated ? AstFunctions.withArguments(fn, arguments) : fn;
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
				case [NamedType(left), NamedType(right)]: left == right && StringTools.startsWith(left,
					ITERATION_ARGUMENT);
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
			if (StringTools.startsWith(parameter, ITERATION_ARGUMENT))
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
					substitutions:own,
						receiver:receiver ? ownReceiver(requiredString(owner), ownerParameters, own) : null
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
		session.keyPaths.setConstants(specialization.name, constants);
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
			span:SourceSpan):Void
		switch pattern {
			case NamedType(name) if (parameters.indexOf(name) >= 0):
				bindTypeParameter(name, actual, substitutions, span);
			case ArrayType(element):
				switch actual {
					case TArray(actualElement): inferTypeParameters(element, actualElement, parameters, substitutions,
						span);
					default:
				}
			case MapType(key, value):
				switch actual {
					case TMap(actualKey, actualValue):
						inferTypeParameters(key, actualKey, parameters, substitutions, span);
						inferTypeParameters(value, actualValue, parameters, substitutions, span);
					default:
				}
			case NullableType(element):
				// `Null<T>` takes a value that is not nullable too, binding `T` to its type, as `inferFromType` does and Haxe unifies.
				switch actual {
					case TNullable(actualElement): inferTypeParameters(element, actualElement, parameters,
						substitutions, span);
					default: inferTypeParameters(element, actual, parameters, substitutions, span);
				}
			case AppliedType(name, patternArguments):
				// A rest parameter's arguments arrive packed in an array (`RestArguments`): its element fixes the type's.
				if (name == StdlibNames.REST && patternArguments.length == 1)
					switch actual {
						case TArray(actualElement):
							inferTypeParameters(patternArguments[0], actualElement, parameters, substitutions, span);
						default:
					}
				if ((name == "Iterable" || name == "Iterator") && patternArguments.length == 1) {
					var element = IterationProtocol.element(session.declarations, actual, name == "Iterable");
					if (element != null)
						inferTypeParameters(patternArguments[0], element, parameters, substitutions, span);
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
									span);
						}
				}
				var projected = session.declarations.inheritance.project(actual, name);
				if (projected != null)
					actual = projected;
				switch actual {
					case TKeyPath(root, value,
						_) if ((name == "KeyPath" || name == "WritableKeyPath") && patternArguments.length == 2):
						inferTypeParameters(patternArguments[0], root, parameters, substitutions, span);
						inferTypeParameters(patternArguments[1], value, parameters, substitutions, span);
					case TIterator(actualElement) if (name == "Iterator" && patternArguments.length == 1):
						inferTypeParameters(patternArguments[0], actualElement, parameters, substitutions, span);
					case TInstance(_, actualName, actualArguments) if (actualName.name == name
						&& patternArguments.length == actualArguments.length):
						for (index in 0...patternArguments.length)
							inferTypeParameters(patternArguments[index], actualArguments[index], parameters,
								substitutions, span);
					case TAbstract(actualName, actualArguments, _) if (actualName.name == name
						&& patternArguments.length == actualArguments.length):
						for (index in 0...patternArguments.length)
							inferTypeParameters(patternArguments[index], actualArguments[index], parameters,
								substitutions, span);
					default:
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
								span);
						inferTypeParameters(patternResult, actualResult, parameters, substitutions, span);
					default:
				}
			case AnonymousType(patternFields):
				switch actual {
					case TAnonymous(_, actualFields):
						for (field in patternFields) {
							var actualField = anonymousField(actualFields, field.name);
							if (actualField != null)
								inferTypeParameters(field.type, actualField.type, parameters, substitutions, span);
						}
					default:
				}
			default:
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
