package compiler.types.typing;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.NativeLayout;
import compiler.runtime.PlatformAbi;
import compiler.semantic.DeclarationReads;
import compiler.semantic.GenericSpecializationPolicy;
import compiler.semantic.SemanticSignature;
import compiler.semantic.SemanticTypeMap;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstEnumParameter;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypeRelations;
import compiler.core.StdlibNames;
import compiler.types.typing.calls.DefaultArguments;

/** Semantic and physical types for one ABI-sensitive operation. */
typedef TypeRepresentationResult = {
	final semantic:CompilerType;
	final physical:CompilerType;
};

/** Generic substitutions selected for a shared generic function body. */
typedef GenericRepresentationResult = {
	final substitutions:Map<String, CompilerType>;
	final policies:Array<String>;
};

/** One concrete physical owner and the substitutions used to type its instance members. */
typedef GenericOwnerRepresentation = {
	final origin:String;
	final name:String;
	final typeArguments:Array<CompilerType>;
	final substitutions:Map<String, CompilerType>;
	final policies:Array<String>;
};

/** Complete semantic and physical contract for one generic function call. */
typedef GenericCallRepresentationResult = {
	final representation:GenericRepresentationResult;
	final argumentTypes:Array<CompilerType>;
	final arguments:Array<TypedExpression>;
	final result:TypeRepresentationResult;
	final typeArguments:Array<CompilerType>;
};

typedef GenericArgumentTypesResolver = (AstFunction, Null<Map<String, CompilerType>>) -> Array<CompilerType>;

typedef ScalarMapRecordPair = {
	final semantic:Array<compiler.types.Type.AnonymousField>;
	final physical:Array<compiler.types.Type.AnonymousField>;
};

/** A walk for generic enums through owners' members: the owners and aliases on its path, and the methods it read. */
@:nullSafety(Strict)
private class EnumUseWalk {
	public final seen:Array<String> = [];
	public final methods:Array<String> = [];

	public function new() {}
}

/** A search of a body for a type that reaches a generic enum through an owner's type parameter (`enumContainsParameter`). */
@:access(compiler.types.typing.TypeRepresentation)
@:nullSafety(Strict)
private class ParameterEnumUsage extends compiler.types.analysis.GenericEnumUsage {
	final representation:TypeRepresentation;
	final parameter:String;
	final walk:EnumUseWalk;

	public function new(representation:TypeRepresentation, parameter:String, walk:EnumUseWalk) {
		super();
		this.representation = representation;
		this.parameter = parameter;
		this.walk = walk;
	}

	override function mentions(type:AstType):Bool
		return representation.enumContainsParameter(type, parameter, walk);
}

/**
 * Walks an unannotated instance member's body or field initializer to detect whether it constructs a structure
 * holding a generic owner's type parameter `parameter` (e.g. `function wrap(key:Int) return {key: key, value: item};`).
 */
@:nullSafety(Strict)
private class ParameterStructureUsage extends compiler.types.analysis.BindingWalker {
	final parameter:String;
	final paramNames:Map<String, Bool>;
	var inObjectLiteral = 0;
	var found = false;

	public function new(parameter:String, fieldNames:Map<String, Bool>) {
		super();
		this.parameter = parameter;
		this.paramNames = fieldNames.copy();
	}

	public function usesMethod(fn:AstFunction):Bool {
		found = false;
		inObjectLiteral = 0;
		walkFunctionBody(fn.arguments, fn.body);
		return found;
	}

	public function usesExpression(expr:AstExpression):Bool {
		found = false;
		inObjectLiteral = 0;
		expression(expr);
		return found;
	}

	override function declared(name:String, declaration:Int, kind:compiler.types.analysis.BindingWalker.BindingKind,
			type:Null<AstType>, initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		if (type != null && TypeRepresentation.containsSyntaxParameter(type, parameter))
			paramNames.set(name, true);
	}

	override function expression(value:AstExpression):Void {
		if (found)
			return;
		switch value {
			case ObjectLiteral(_, _):
				inObjectLiteral++;
				super.expression(value);
				inObjectLiteral--;
				return;
			case Variable(name, _, _) if (inObjectLiteral > 0 && paramNames.exists(name)):
				found = true;
				return;
			case Member(Variable("this", _, _), fieldName, _) if (inObjectLiteral > 0 && paramNames.exists(fieldName)):
				found = true;
				return;
			default:
		}
		super.expression(value);
	}

	override function columnarExpression(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId):Void {
		if (found)
			return;
		switch body.exprKindAt(id) {
			case KObjectLiteral:
				inObjectLiteral++;
				super.columnarExpression(body, id);
				inObjectLiteral--;
				return;
			case KVariable:
				if (inObjectLiteral > 0 && paramNames.exists(body.strings[body.exprArg0At(id)])) {
					found = true;
					return;
				}
			case KMember:
				if (inObjectLiteral > 0) {
					var recv = body.exprArg0At(id);
					if (body.exprKindAt(recv) == KVariable && body.strings[body.exprArg0At(recv)] == "this"
						&& paramNames.exists(body.strings[body.exprArg1At(id)])) {
						found = true;
						return;
					}
				}
			default:
		}
		super.columnarExpression(body, id);
	}
}

/**
 * An answer a session works out once (`TypeRepresentation.kept`), with the facts working it out read: each unit that asks records
 * them again, as working it out again would, so what a unit reads does not depend on which unit asked first. The reads are fact ids
 * of `recorder`, the recorder of the units that asked first; null when nothing recorded then.
 */
@:nullSafety(Strict)
private class KeptAnswer {
	public final found:Bool;
	public final reads:Array<Int>;
	public final recorder:Null<compiler.semantic.DeclarationReads>;

	public function new(found:Bool, reads:Array<Int>, recorder:Null<compiler.semantic.DeclarationReads>) {
		this.found = found;
		this.reads = reads;
		this.recorder = recorder;
	}
}

/**
 * Owns the boundary between source-level types and emitted representations.
 *
 * A semantic type describes what Haxe code means. A physical type describes
 * the type published by the emitted body at an ABI boundary. They are often
 * equal, but generic class and interface owners erase their own parameters
 * in shared bodies. Keeping both values here prevents individual typing
 * paths from making independent Dynamic decisions.
 */
@:nullSafety(Strict)
class TypeRepresentation {
	/** Bound polymorphic owner recursion before it can exhaust the compiler. */
	static inline var MAX_OWNER_TYPE_DEPTH:Int = 64;
	static inline var MAX_OWNER_TYPE_NODES:Int = 4096;
	final session:TypingSession;
	/** `functionUsesGenericEnum` by function and parameter. */
	final enumBodyUses:Map<String, KeptAnswer> = [];
	/** `ownerSignaturesHold` by question, owner and parameter. */
	final signatureUses:Map<String, KeptAnswer> = [];
	/** `ownerUsesGenericEnum` by owner and parameter. */
	final ownerEnumUses:Map<String, KeptAnswer> = [];
	/** `keepsParameterExact` by owner and parameter, for the answers no question still under way decided. */
	final exactParameters:Map<String, Bool> = [];
	/** The `keepsParameterExact` questions under way, innermost last, and whether one of them was asked again inside them. */
	final exactAsked:Array<String> = [];
	var exactCycle = false;
	/** The body typer's conversions, which adapt a function value (`useConversions`). */
	var conversions:Null<ConversionResolver> = null;
	/** Closed map types registered in this typing session, including their source and physical aliases. */
	final mapOwners = new SemanticTypeMap<{
		owner:GenericOwnerRepresentation, aliases:Array<String>, recorder:Null<DeclarationReads>, facts:Array<Int>
	}>();
	final ownerRequests:Map<String, GenericOwnerRepresentation> = [];
	final ownerAliases:Map<String, String> = [];
	var addedOwners:Null<Array<GenericOwnerRepresentation>> = null;
	var addedOwnerAliases:Null<Array<{key:String, name:String}>> = null;

	public function new(session:TypingSession)
		this.session = session;

	/** Seeds this worker representation with caches and already-known owners from `parent`, enabling per-class delta tracking. */
	public function seedFrom(parent:TypeRepresentation):Void {
		for (k => v in parent.enumBodyUses)
			enumBodyUses.set(k, v);
		for (k => v in parent.signatureUses)
			signatureUses.set(k, v);
		for (k => v in parent.ownerEnumUses)
			ownerEnumUses.set(k, v);
		for (k => v in parent.exactParameters)
			exactParameters.set(k, v);
		for (k => v in parent.ownerRequests)
			ownerRequests.set(k, v);
		for (k => v in parent.ownerAliases)
			ownerAliases.set(k, v);
		addedOwners = [];
		addedOwnerAliases = [];
	}

	/** Drains generic owner requests and aliases added since the last drain. */
	public function drainOwnerDelta():Null<{
		owners:Array<GenericOwnerRepresentation>,
		aliases:Array<{key:String, name:String}>
	}> {
		var owners = addedOwners, aliases = addedOwnerAliases;
		if ((owners == null || owners.length == 0) && (aliases == null || aliases.length == 0))
			return null;
		var takenOwners = owners == null ? [] : owners.copy();
		var takenAliases = aliases == null ? [] : aliases.copy();
		if (owners != null)
			owners.truncate(0);
		if (aliases != null)
			aliases.truncate(0);
		return {owners: takenOwners, aliases: takenAliases};
	}

	/** Merges a drained worker delta into this representation in declaration order, replaying `requestShape`. */
	public function mergeOwnerDelta(delta:Null<{
		owners:Array<GenericOwnerRepresentation>,
		aliases:Array<{key:String, name:String}>
	}>):Void {
		if (delta == null)
			return;
		for (alias in delta.aliases)
			ownerAliases.set(alias.key, alias.name);
		for (owner in delta.owners) {
			if (!ownerRequests.exists(owner.name))
				ownerRequests.set(owner.name, owner);
			requestShape(owner);
		}
	}

	/** Adapts function values with `resolver`, the conversions of the body typer this representation's session belongs to. */
	public function useConversions(resolver:ConversionResolver):Void
		conversions = resolver;

	public function semanticType(type:AstType, ?span:SourceSpan, ?substitutions:Map<String, CompilerType>):CompilerType
		return session.declarations.resolve(type, span, substitutions);

	public function physicalType(type:AstType, ?span:SourceSpan, ?substitutions:Map<String, CompilerType>):CompilerType
		return semanticType(type, span, substitutions);

	/** Resolve a method result through the receiver's nominal projection. */
	static inline function isOwnNonGeneric(receiver:CompilerType, owner:String):Bool
		return switch receiver {
			case TInstance(Class, name, arguments), TInstance(Interface, name, arguments):
				arguments.length == 0 && name.name == owner;
			default: false;
		};

	public function resolveMethodResult(receiver:CompilerType, owner:String,
			method:AstFunction):TypeRepresentationResult {
		if (isOwnNonGeneric(receiver, owner)) {
			var semantic = session.declarations.types.resultType(method,
				compiler.types.DeclarationIndex.NO_SUBSTITUTIONS);
			return {semantic: semantic, physical: semantic};
		}
		var substitutions = methodSubstitutions(receiver, owner),
			semantic = session.declarations.types.resultType(method, substitutions.semantic);
		return {
			semantic: semantic,
			physical: substitutions.physical == substitutions.semantic
				? semantic : session.declarations.types.resultType(method,
				substitutions.physical)
		};
	}

	/** Resolve one method parameter through the receiver's nominal projection, as the dispatch entry takes it. */
	public function resolveMethodArgument(receiver:CompilerType, owner:String,
			argument:AstArgument):TypeRepresentationResult
		return dispatchArgument(argument, methodSubstitutions(receiver, owner));

	/** Adapt semantic call arguments to the physical method signature, of the body or of the dispatch entry. */
	public function adaptMethodArguments(receiver:CompilerType, owner:String, method:AstFunction,
			arguments:Array<TypedExpression>, dispatch:Bool = false):Array<TypedExpression> {
		if (arguments.length == 0)
			return arguments;
		if (isOwnNonGeneric(receiver, owner)) {
			var physical = session.declarations.types.argumentTypes(method,
				compiler.types.DeclarationIndex.NO_SUBSTITUTIONS);
			return [for (index in 0...arguments.length) {
				var target = dispatch
					&& DefaultArguments.valueDefault(method.arguments[index], physical[index], session.relations)
					? CompilerTypes.nullable(physical[index]) : physical[index];
				boundaryCast(arguments[index], target, receiver);
			}];
		}
		var targets = methodArgumentTargets(receiver, owner, method, dispatch);
		// Each argument is passed as the owner specialization the body's representation makes of `receiver`.
		if (dependsOnRepresentation(receiver))
			return [for (index in 0...arguments.length)
				throughOwner(receiver, [arguments[index]], targets[index], Converts, arguments[index].span,
				(ownerType, values) -> boundaryCast(values[0], methodArgumentTargets(ownerType, owner, method,
				dispatch)[index], ownerType))];
		return [for (index in 0...arguments.length) boundaryCast(arguments[index], targets[index], receiver)];
	}

	/** Columnar adaptation of a single method argument when `!dependsOnRepresentation(receiver)`. */
	public function adaptSingleMethodArgumentId(b:TypedBodyBuilder, receiver:CompilerType, owner:String,
			method:AstFunction, argumentId:TypedExprId, dispatch:Bool = false):TypedExprId {
		if (isOwnNonGeneric(receiver, owner)) {
			var physical = session.declarations.types.argumentTypes(method,
				compiler.types.DeclarationIndex.NO_SUBSTITUTIONS);
			var target = dispatch
				&& DefaultArguments.valueDefault(method.arguments[0], physical[0], session.relations)
				? CompilerTypes.nullable(physical[0]) : physical[0];
			return boundaryCastId(b, argumentId, target, receiver);
		}
		var targets = methodArgumentTargets(receiver, owner, method, dispatch);
		return boundaryCastId(b, argumentId, targets[0], receiver);
	}

	/** Columnar adaptation of method arguments when `!dependsOnRepresentation(receiver)`. */
	public function adaptMethodArgumentsId(b:TypedBodyBuilder, receiver:CompilerType, owner:String,
			method:AstFunction, argumentIds:Array<TypedExprId>, dispatch:Bool = false):Array<TypedExprId> {
		if (argumentIds.length == 0)
			return argumentIds;
		if (isOwnNonGeneric(receiver, owner)) {
			var physical = session.declarations.types.argumentTypes(method,
				compiler.types.DeclarationIndex.NO_SUBSTITUTIONS);
			return [for (index in 0...argumentIds.length) {
				var target = dispatch
					&& DefaultArguments.valueDefault(method.arguments[index], physical[index], session.relations)
					? CompilerTypes.nullable(physical[index]) : physical[index];
				boundaryCastId(b, argumentIds[index], target, receiver);
			}];
		}
		var targets = methodArgumentTargets(receiver, owner, method, dispatch);
		if (dependsOnRepresentation(receiver))
			return [for (index in 0...argumentIds.length)
				b.encodeExpr(throughOwner(receiver, [b.decodeExpr(argumentIds[index])], targets[index], Converts,
				b.exprSpanAt(argumentIds[index]),
				(ownerType, values) -> boundaryCast(values[0], methodArgumentTargets(ownerType, owner, method,
				dispatch)[index], ownerType)))];
		return [for (index in 0...argumentIds.length) boundaryCastId(b, argumentIds[index], targets[index], receiver)];
	}

	/** The types the body of `method` of `owner` takes its arguments as on `receiver`, or its dispatch entry with `dispatch`. */
	function methodArgumentTargets(receiver:CompilerType, owner:String, method:AstFunction,
			dispatch:Bool):Array<CompilerType> {
		var substitutions = methodSubstitutions(receiver, owner),
			semantic = session.declarations.types.argumentTypes(method, substitutions.semantic),
			physical = substitutions.physical == substitutions.semantic
				? semantic : session.declarations.types.argumentTypes(method, substitutions.physical);
		return [for (index in 0...method.arguments.length)
			dispatch && DefaultArguments.valueDefault(method.arguments[index], semantic[index], session.relations)
			? CompilerTypes.nullable(physical[index]) : physical[index]];
	}

	function dispatchArgument(argument:AstArgument, substitutions:{
		semantic:Map<String, CompilerType>,
		physical:Map<String, CompilerType>
	}):TypeRepresentationResult {
		return dispatchResult(argument, resolveArgument(argument, substitutions));
	}

	/** `resolved`, the type of `argument`, as the dispatch entry takes it: `Null<T>` for an argument with a value default. */
	function dispatchResult(argument:AstArgument, resolved:TypeRepresentationResult):TypeRepresentationResult
		return DefaultArguments.valueDefault(argument, resolved.semantic, session.relations) ? {
			semantic: CompilerTypes.nullable(resolved.semantic),
			physical: CompilerTypes.nullable(resolved.physical)
		} : resolved;

	/** Adapt constructor arguments, including constructors without a declaration. */
	public function adaptConstructorArguments(receiver:CompilerType, owner:String, method:Null<AstFunction>,
			arguments:Array<TypedExpression>):Array<TypedExpression> {
		genericOwner(receiver);
		if (method != null)
			return adaptMethodArguments(receiver, owner, method, arguments);
		return isGenericNominal(receiver) ? [for (argument in arguments) boundaryCast(argument, TDynamic)] : arguments;
	}

	/** Columnar adaptation of constructor arguments when `!dependsOnRepresentation(receiver)`. */
	public function adaptConstructorArgumentsId(b:TypedBodyBuilder, receiver:CompilerType, owner:String,
			method:Null<AstFunction>, argumentIds:Array<TypedExprId>):Array<TypedExprId> {
		genericOwner(receiver);
		if (method != null)
			return adaptMethodArgumentsId(b, receiver, owner, method, argumentIds);
		return isGenericNominal(receiver) ? [for (id in argumentIds) boundaryCastId(b, id, TDynamic)] : argumentIds;
	}

	/** Build substitutions for a declaration when an omitted argument is erased. */
	public function typeParameterSubstitutions(parameters:Array<String>,
			arguments:Array<CompilerType>):Map<String, CompilerType> {
		if (parameters.length == 0)
			return compiler.types.DeclarationIndex.NO_SUBSTITUTIONS;
		var result:Map<String, CompilerType> = [];
		for (index in 0...parameters.length)
			result.set(parameters[index], index < arguments.length ? arguments[index] : TDynamic);
		return result;
	}

	/** Resolve an enum payload through the use-site instance. */
	public function enumParameterType(typeParameters:Array<String>, parameter:AstEnumParameter,
			instance:Null<CompilerType>):CompilerType {
		var arguments = switch enumInstance(instance) {
			case TInstance(Enum, _, values): values;
			default: [];
		};
		var substitutions = typeParameters.length == 0 ? null : typeParameterSubstitutions(typeParameters, arguments),
			resolved = session.declarations.declaredTypes.enumParameterType(parameter, substitutions);
		return parameter.optional ? CompilerTypes.nullable(resolved) : resolved;
	}

	/** Build the receiver type used while typing a generic class body. */
	public function receiverType(owner:String, substitutions:Map<String, CompilerType>):CompilerType {
		var declaration = session.classDecls.get(owner);
		// An interface's own default method is typed with the interface as `this` (`ProgramTyper.checkDefaults`).
		var contract = declaration == null ? session.interfaceDecls.get(owner) : null;
		var parameters = declaration != null ? declaration.typeParameters : [];
		if (contract != null)
			parameters = contract.typeParameters;
		var arguments:Array<CompilerType> = [for (parameter in parameters) {
			var resolved = substitutions != null ? substitutions.get(parameter) : null;
			resolved != null ? resolved : TDynamic;
		}];
		return CompilerTypes.instance(contract != null ? NominalKind.Interface : NominalKind.Class,
			DeclarationId.of(owner), arguments);
	}

	/**
	 * Select the physical substitutions for a generic function body. This is
	 * the only typing service entry point that applies shape specialization.
	 */
	public function genericFunction(fn:AstFunction, semanticSubstitutions:Map<String, CompilerType>,
			?receiver:AstType):GenericRepresentationResult {
		var substitutions = copyMap(semanticSubstitutions),
			policies:Array<String> = [];
		for (parameter in functionTypeParameters(fn)) {
			var semantic = requiredMapValue(semanticSubstitutions, parameter),
				decision = GenericSpecializationPolicy.decide(fn, parameter, semantic,
					type -> requiresLayoutSpecialization(type)
					|| functionUsesGenericEnum(fn, parameter), receiver);
			substitutions.set(parameter, decision.representation);
			policies.push(decision.policy);
		}
		return {substitutions: substitutions, policies: policies};
	}

	function functionUsesGenericEnum(fn:AstFunction, parameter:String):Bool
		return kept(enumBodyUses, fn.span.file.path + ":" + fn.span.start + ":" + fn.name + ":" + parameter, () -> {
			var walk = new EnumUseWalk();
			var uses = new ParameterEnumUsage(this, parameter, walk).uses(fn);
			readMethods(walk.methods);
			uses;
		});

	/**
	 * The answer `table` keeps under `key`, worked out by `work` the first time it is asked for. A unit that asks records what
	 * working it out read (`KeptAnswer`); one kept where nothing recorded, or by another recorder (a parallel worker's, whose fact
	 * ids are its own), is worked out again for a unit that records.
	 */
	function kept(table:Map<String, KeptAnswer>, key:String, work:() -> Bool):Bool {
		var declarations = session.declarations,
			reads = declarations == null ? null : declarations.reads,
			recorder = reads != null && reads.recording ? reads : null,
			known = table.get(key);
		if (known != null && (recorder == null || known.recorder == recorder)) {
			if (recorder != null)
				recorder.replay(known.reads, 0, known.reads.length);
			return known.found;
		}
		if (recorder == null || !recorder.collect()) {
			var found = work();
			table.set(key, new KeptAnswer(found, [], null));
			return found;
		}
		var found = try work() catch (error:haxe.Exception) {
			recorder.collected();
			throw error;
		}
		table.set(key, new KeptAnswer(found, recorder.collected(), recorder));
		return found;
	}

	/**
	 * Discover the physical owner for a class instance with a value or constrained argument.
	 * The queue belongs to this typing session, independently of the persistent naming
	 * registry: a known name still needs its body emitted in a fresh compilation.
	 * `aliases`, when given, gets each signature the owner is known by from here on (`askAgain`).
	 */
	public function genericOwner(type:CompilerType, ?aliases:Array<String>):Null<GenericOwnerRepresentation> {
		var owner:DeclarationId, arguments:Array<CompilerType>;
		switch type {
			case TInstance(NominalKind.Class, id, values): owner = id;
				arguments = values;
			default: return null;
		}
		var name = owner.name,
			declaration = session.classDecls.getById(owner.symbol);
		if (declaration == null || declaration.typeParameters.length == 0
			|| arguments.length != declaration.typeParameters.length)
			return null;
		// A generic struct has one layout, its type parameters' fields held as references (docs/design/STRUCTS.md).
		if (declaration.isStruct == true)
			return null;
		var typeConstraints = declaration.typeConstraints,
			hasTypeConstraints = if (typeConstraints != null) typeConstraints.length > 0 else false;
		var needsSpecialization = hasTypeConstraints
			|| GenericSpecializationPolicy.isGeneric(declaration);
		if (typeConstraints != null)
			for (constraint in typeConstraints) {
				var index = declaration.typeParameters.indexOf(constraint.parameter);
				if (index >= 0 && (switch (arguments[index]) {
					case TDynamic: true;
					default: false;
				})) return null;
			}
		for (index in 0...arguments.length) {
			var argument = arguments[index];
			if (containsTypeParameter(argument, [])) return null;
			// A generic implementation of a generic interface must retain scalar carriers in
			// its physical methods. Follow inherited interfaces as well as direct ones.
			if (switch argument {
				case TInt | TInt64 | TFloat | TBool: true;
				default: false;
			})
				for (interfaceType in session.declarations.inheritance.inheritedInterfaces(type))
				switch interfaceType {
				case TInstance(Interface, _, parameters):
					for (parameter in parameters) if (TypeRelations.equals(argument, parameter)) needsSpecialization =
						true;
				default:
			}
			if (ownerContainsValue(argument) || (switch argument {
				case TDynamic: false;
				default: ownerUsesGenericEnum(declaration, declaration.typeParameters[index])
					|| ownerNestsInStructure(declaration, declaration.typeParameters[index])
					|| heldAsHandle(argument) && ownerHoldsInMap(declaration, declaration.typeParameters[index]);
			}))
				needsSpecialization = true;
		}
		if (!needsSpecialization)
			return null;
		// The specialization is named from its arguments, which must not change after: a literal's open structure among them
		// (`new Table(["a" => {x: 1}])`) is closed now.
		if (session.monomorphs.mentionsOpen(type)) {
			arguments = [for (argument in arguments) session.monomorphs.closeReached(argument)];
			type = CompilerTypes.instance(NominalKind.Class, DeclarationId.of(name), arguments);
		}
		var substitutions:Map<String, CompilerType> = [],
			policies:Array<String> = [],
			representations:Array<CompilerType> = [];
		for (index in 0...arguments.length) {
			var parameter = declaration.typeParameters[index],
				decision = GenericSpecializationPolicy.decideOwner(declaration, parameter, arguments[index],
					type -> ownerNeedsLayout(declaration, parameter, type));
			substitutions.set(parameter, decision.representation);
			policies.push(decision.policy);
			representations.push(decision.representation);
		}
		validateOwnerComplexity(representations, name, declaration.span);
		if (GenericSpecializationPolicy.isGeneric(declaration))
			rejectGenericStatics(declaration, arguments);
		var specialization = session.genericSpecializations.request(compiler.semantic.GeneratedNames.ownerOrigin(name),
			representations, policies),
			existing = ownerRequests.get(specialization.name);
		var aliasKey = SemanticSignature.type(type);
		alias(aliasKey, specialization.name, aliases);
		// The class's own type in a shared body is its representation (`Slot<SharedReference>`), which names the same class.
		if (GenericSpecializationPolicy.isGeneric(declaration) && policies.indexOf("shape") >= 0) {
			var representationKey = SemanticSignature.type(CompilerTypes.instance(NominalKind.Class, owner,
				representations));
			if (representationKey != aliasKey)
				alias(representationKey, specialization.name, aliases);
		}
		return existing != null ? requeue(existing) : request({
			origin: name,
			name: specialization.name,
			typeArguments: representations,
			substitutions: substitutions,
			policies: policies
		});
	}

	/**
	 * Asks again for `owner`, which a type resolved to at the same declarations (`ProgramTypeUses.register`), known by the
	 * signatures `aliases` (`genericOwner`'s): what `genericOwner` asking for it then did, without deciding it again.
	 */
	public function askAgain(owner:GenericOwnerRepresentation, aliases:Array<String>, from:Int, to:Int):Void {
		for (index in from...to)
			alias(aliases[index], owner.name, null);
		request(owner);
	}

	/** Names owner `name` by signature `key`, which `into` gets too when given. */
	function alias(key:String, name:String, into:Null<Array<String>>):Void {
		ownerAliases.set(key, name);
		if (addedOwnerAliases != null)
			addedOwnerAliases.push({key: key, name: name});
		if (into != null)
			into.push(key);
	}

	/** Queues `owner` and its shape, unless this session has an owner of its name already, which is queued again instead. */
	function request(owner:GenericOwnerRepresentation):GenericOwnerRepresentation {
		var existing = ownerRequests.get(owner.name);
		if (existing != null)
			return requeue(existing);
		ownerRequests.set(owner.name, owner);
		if (addedOwners != null)
			addedOwners.push(owner);
		return requeue(owner);
	}

	/** Queues `owner`, which this session has, and its shape for the unit being typed. */
	function requeue(owner:GenericOwnerRepresentation):GenericOwnerRepresentation {
		session.output.requestOwner(owner);
		requestShape(owner);
		return owner;
	}

	/**
	 * Enqueues a generic owner specialization already kept from the previous build without re-running policy walks or
	 * `requestShape`; if newly typed code references the same owner later in this build, `genericOwner` computes its full
	 * representation and shape on demand.
	 */
	public function restoreKeptGenericOwner(name:String, origin:String, arguments:Array<CompilerType>):Void {
		session.output.requestOwner({
			origin: origin,
			name: name,
			typeArguments: arguments,
			substitutions: [],
			policies: []
		});
	}

	/**
	 * `owner` with the substitutions and policies its members are typed with. A kept owner is restored without them
	 * (`restoreKeptGenericOwner`); they are decided again from its arguments, its parameters' representations, which name the
	 * same owner.
	 */
	public function withSubstitutions(owner:GenericOwnerRepresentation):GenericOwnerRepresentation {
		var declaration = session.classDecls.get(owner.origin);
		if (owner.policies.length > 0 || declaration == null
			|| declaration.typeParameters.length != owner.typeArguments.length)
			return owner;
		var substitutions:Map<String, CompilerType> = [], policies:Array<String> = [];
		for (index in 0...owner.typeArguments.length) {
			var parameter = declaration.typeParameters[index],
				decision = GenericSpecializationPolicy.decideOwner(declaration, parameter, owner.typeArguments[index],
					type -> ownerNeedsLayout(declaration, parameter, type));
			substitutions.set(parameter, decision.representation);
			policies.push(decision.policy);
		}
		return {
			origin: owner.origin,
			name: owner.name,
			typeArguments: owner.typeArguments,
			substitutions: substitutions,
			policies: policies
		};
	}

	/**
	 * Whether `type`, the argument of `owner`'s `parameter`, needs its exact layout in the owner's specialization: a value, a
	 * generic enum or a structure the owner holds the parameter in, an `Equatable` interface, whose `==` is its values' own, or a
	 * parameter a `@:generic` owner keeps exact for every argument (`keepsParameterExact`) (`GenericSpecializationPolicy.decideOwner`).
	 */
	function ownerNeedsLayout(owner:AstClass, parameter:String, type:CompilerType):Bool
		return requiresLayoutSpecialization(type) || ownerUsesGenericEnum(owner, parameter)
			|| ownerNestsInStructure(owner, parameter) || DeclaredConformance.isEquatableInterface(session, type)
			|| GenericSpecializationPolicy.isGeneric(owner) && keepsParameterExact(owner, parameter);

	/**
	 * Whether the `@:generic` `owner` keeps `parameter` exact, whatever reference its argument is, because its signatures hold it
	 * - in a function type: a function crosses to the shared representation only through an adapter, a closure made at each
	 *   crossing that casts every argument and result at each call, which costs more than the specialization saves;
	 * - as the argument of another `@:generic` class that keeps that parameter exact for every argument (`alwaysExact`): a shared
	 *   owner would hold that class's `Dynamic` specialization, not the one its caller made and passes it.
	 * Owners that hold each other are answered together: one asked again while it is under way is taken as not exact, the least
	 * answer, and an answer that assumed that is kept only for the question that started them.
	 */
	function keepsParameterExact(owner:AstClass, parameter:String):Bool {
		var key = owner.name + ":" + parameter, known = exactParameters.get(key);
		if (known != null)
			return known;
		if (exactAsked.indexOf(key) >= 0) {
			exactCycle = true;
			return false;
		}
		var enclosingCycle = exactCycle;
		exactCycle = false;
		exactAsked.push(key);
		var found = ownerSignaturesHold(owner, parameter, "function",
			type -> functionHolds(type, owner.name, parameter))
			|| signatureHolds(owner, parameter, type -> exactOwnerHolds(type, owner.name, parameter));
		exactAsked.pop();
		if (found || !exactCycle || exactAsked.length == 0)
			exactParameters.set(key, found);
		exactCycle = exactCycle || enclosingCycle;
		return found;
	}

	/**
	 * Whether the `@:generic` `owner` keeps `parameter` exact for every argument: a constraint, a base or interface that takes it,
	 * a generic enum or structure that holds it, or `keepsParameterExact`.
	 */
	function alwaysExact(owner:AstClass, parameter:String):Bool
		return GenericSpecializationPolicy.isConstrained(owner, parameter)
			|| GenericSpecializationPolicy.inheritsParameter(owner, parameter) || ownerUsesGenericEnum(owner, parameter)
			|| ownerNestsInStructure(owner, parameter) || keepsParameterExact(owner, parameter);

	/** Whether `type` has among its parts a function type that mentions the type parameter `parameter` of `owner`. */
	static function functionHolds(type:CompilerType, owner:String, parameter:String):Bool
		return switch type {
			case TFunction(_, _, _): mentionsParameter(type, owner, parameter, []);
			case TInstance(_, _, arguments), TAbstract(_, arguments, _):
				var found = false;
				for (argument in arguments)
					if (functionHolds(argument, owner, parameter))
						found = true;
				found;
			case TNullable(inner), TArray(inner), TIterator(inner): functionHolds(inner, owner, parameter);
			case TMap(key, value): functionHolds(key, owner, parameter) || functionHolds(value, owner, parameter);
			default: false;
		};

	/**
	 * Whether `type` has among its parts a `@:generic` class whose argument mentions the type parameter `parameter` of `owner` at a
	 * parameter that class keeps exact for every argument (`alwaysExact`).
	 */
	function exactOwnerHolds(type:CompilerType, owner:String, parameter:String):Bool
		return switch type {
			case TInstance(NominalKind.Class, id, arguments):
				var declaration = session.classDecls.getById(id.symbol), found = false;
				for (index in 0...arguments.length)
					if (exactOwnerHolds(arguments[index], owner, parameter)
						|| declaration != null && GenericSpecializationPolicy.isGeneric(declaration)
						&& index < declaration.typeParameters.length
						&& mentionsParameter(arguments[index], owner, parameter, [])
						&& alwaysExact(declaration, declaration.typeParameters[index]))
						found = true;
				found;
			case TInstance(_, _, arguments), TAbstract(_, arguments, _):
				var found = false;
				for (argument in arguments)
					if (exactOwnerHolds(argument, owner, parameter))
						found = true;
				found;
			case TNullable(inner), TArray(inner), TIterator(inner): exactOwnerHolds(inner, owner, parameter);
			case TMap(key, value): exactOwnerHolds(key, owner, parameter) || exactOwnerHolds(value, owner, parameter);
			case TFunction(arguments, result, _):
				var found = exactOwnerHolds(result, owner, parameter);
				for (argument in arguments)
					if (exactOwnerHolds(argument, owner, parameter))
						found = true;
				found;
			default: false;
		};

	/** Makes the shape of `owner` when this build first requests it (`DeclarationTypeTable.requestOwnerShape`). */
	function requestShape(owner:GenericOwnerRepresentation):Void {
		var types = session.types;
		if (types != null)
			types.requestOwnerShape(owner);
	}

	/**
	 * The owner specialization of `type` as the body being typed stands for it. An elaborated body's own type parameters are its
	 * representation's (`TypingContext.localTypeRepresentation`): a member of `HashMap<T, Bool>` in `Set<T>`'s body is typed as
	 * the member of `HashMap<Int, Bool>` that typing `Set<Int>`'s body again reaches, not as the erased owner's. A class's
	 * instance in its own parameters keeps none (`isOwnInstance`), and neither does a `@:generic` class's own erased body's
	 * receiver (`isErasedGenericReceiver`).
	 */
	public function representedOwner(type:CompilerType):Null<GenericOwnerRepresentation> {
		if (isErasedGenericReceiver(type))
			return null;
		var representation = session.currentContext.localTypeRepresentation;
		return genericOwner(representation == null || isOwnInstance(type) ? type : representation(type));
	}

	/**
	 * Whether how the members of `type` are stored and called depends on what the body's type parameters stand for: an instance of
	 * a generic class whose arguments, as the code being typed stands for them, name a type parameter, read through the owner
	 * specialization each representation makes (`representedOwner`).
	 */
	public function dependsOnRepresentation(type:CompilerType):Bool {
		var followed = compiler.types.Monomorphs.follow(type);
		switch followed {
			case TInstance(Class, name, arguments) if (arguments.length > 0):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null || declaration.isStruct == true)
					return false;
			default:
				return false;
		}
		return !isErasedGenericReceiver(followed) && !isOwnInstance(followed) && session.namesParameter(followed);
	}

	/**
	 * Code of type `type` that reads, writes or calls a member of `owner` with `arguments`, which `make` makes of the owner's type
	 * and `arguments`: made now, or, where how the members of `owner` are stored depends on what the body's type parameters stand
	 * for (`dependsOnRepresentation`), by the elaboration pass for each representation (`TypingSession.represent`), read as
	 * `shape` until then.
	 */
	public function throughOwner(owner:CompilerType, arguments:Array<TypedExpression>, type:CompilerType,
			shape:compiler.types.TypedAst.DecisionShape, span:SourceSpan,
			@:escaping make:(CompilerType, Array<TypedExpression>) -> TypedExpression):TypedExpression
		return dependsOnRepresentation(owner) ? session.represent([owner], arguments, shape, type, span,
			(types, values) -> make(types[0], values)) : make(owner, arguments);

	/** `value` as field `name` of an `owner` stores it (`resolveField`). */
	public function storedField(owner:CompilerType, name:String, value:TypedExpression, span:SourceSpan):TypedExpression
		return throughOwner(owner, [value], resolveField(owner, name, span).physical, Converts, span,
			(ownerType, values) -> boundaryCast(values[0], resolveField(ownerType, name, span).physical));

	/** Columnar version of `storedField`. */
	public function storedFieldId(b:TypedBodyBuilder, owner:CompilerType, name:String, valueId:TypedExprId,
			span:SourceSpan):TypedExprId
		return dependsOnRepresentation(owner)
			? b.encodeExpr(storedField(owner, name, b.decodeExpr(valueId), span))
			: boundaryCastId(b, valueId, resolveField(owner, name, span).physical);

	/**
	 * Each instance of a `@:generic` class is a class of its own, which a static would not belong to: Haxe rejects one where the
	 * class is first made for its arguments, at the static.
	 */
	static function rejectGenericStatics(declaration:AstClass, arguments:Array<CompilerType>):Void {
		// A static read through the class names it with `Dynamic` arguments, which makes no instance of its own.
		var made = false;
		for (argument in arguments)
			switch argument {
				case TDynamic:
				default: made = true;
			}
		if (!made)
			return;
		var span:Null<SourceSpan> = null;
		for (field in declaration.fields)
			if (field.isStatic && span == null)
				span = field.declarationSpan ?? field.span;
		for (method in declaration.methods)
			if (method.isStatic && span == null)
				span = method.span;
		if (span != null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"A generic class can't have static fields", span));
	}

	static function validateOwnerComplexity(arguments:Array<CompilerType>, name:String, span:SourceSpan):Void {
		var remaining = [MAX_OWNER_TYPE_NODES];
		for (argument in arguments)
			if (exceedsOwnerComplexity(argument, 1, [], remaining))
				throw new CompileError(new Diagnostic(DiagnosticCode.SPECIALIZATION_COMPLEXITY,
					'Generic owner "$name" exceeds the specialization type complexity limit ($MAX_OWNER_TYPE_DEPTH nesting levels or $MAX_OWNER_TYPE_NODES type nodes); check for polymorphic recursion',
					span));
	}

	/** Follow structural type arguments, stopping at recursive anonymous records. */
	static function exceedsOwnerComplexity(type:CompilerType, depth:Int,
			active:Array<Array<compiler.types.Type.AnonymousField>>, remaining:Array<Int>):Bool {
		remaining[0]--;
		if (depth > MAX_OWNER_TYPE_DEPTH || remaining[0] < 0) return true;
		return switch type {
			case TInstance(_, _, arguments): anyExceedsOwnerComplexity(arguments, depth + 1, active, remaining);
			case TAbstract(_, arguments, representation):
				anyExceedsOwnerComplexity(arguments, depth + 1, active, remaining)
					|| exceedsOwnerComplexity(representation, depth + 1, active, remaining);
			case TNullable(inner), TArray(inner),
				TIterator(inner): exceedsOwnerComplexity(inner, depth + 1, active, remaining);
			case TMap(key, value): exceedsOwnerComplexity(key, depth + 1, active, remaining)
				|| exceedsOwnerComplexity(value, depth + 1, active, remaining);
			case TKeyPath(root, value, _): exceedsOwnerComplexity(root, depth + 1, active, remaining)
				|| exceedsOwnerComplexity(value, depth + 1, active, remaining);
			case TFunction(arguments, result, _):
				anyExceedsOwnerComplexity(arguments, depth + 1, active, remaining)
					|| exceedsOwnerComplexity(result, depth + 1, active, remaining);
			case TAnonymous(_, fields):
				if (active.indexOf(fields) >= 0) false else {
					active.push(fields);
					var exceeded = false;
					for (field in fields) if (exceedsOwnerComplexity(field.type, depth + 1, active, remaining)) {
						exceeded = true;
						break;
					}
					active.pop();
					exceeded;
				}
			default: false;
		};
	}

	static function anyExceedsOwnerComplexity(types:Array<CompilerType>, depth:Int,
			active:Array<Array<compiler.types.Type.AnonymousField>>, remaining:Array<Int>):Bool {
		for (type in types) if (exceedsOwnerComplexity(type, depth, active, remaining)) return true;
		return false;
	}

	/** Requests can grow as specialized member bodies are typed; callers drain to a fixed point. */
	public function genericOwnerRequestCount():Int
		return session.programOutput.ownerCount();

	public function genericOwnerRequest(index:Int):GenericOwnerRepresentation
		return session.programOutput.owner(index);

	public function genericOwnerAliases():Map<String, String> {
		var result:Map<String, String> = [];
		for (signature => name in ownerAliases) result.set(signature, name);
		return result;
	}

	/** Whether every class, enum and interface named in `types` is declared, so a specialization of them can still be made. */
	public function typeNamesExist(types:Array<CompilerType>):Bool {
		for (type in types)
			switch type {
				case TInstance(kind, name, arguments):
					var declared = switch kind {
						case NominalKind.Class: session.classDecls.existsById(name.symbol);
						case NominalKind.Enum: session.enumDecls.existsById(name.symbol);
						case NominalKind.Interface: session.interfaceDecls.existsById(name.symbol);
						default: true;
					};
					if (!declared || !typeNamesExist(arguments))
						return false;
				case TNullable(element), TArray(element), TIterator(element):
					if (!typeNamesExist([element]))
						return false;
				case TMap(key, value):
					if (!typeNamesExist([key, value]))
						return false;
				case TFunction(arguments, result, _):
					if (!typeNamesExist(arguments) || !typeNamesExist([result]))
						return false;
				default:
			}
		return true;
	}

	/** Preserve aliases referenced by unchanged cached callers during incremental typing. */
	public function restoreGenericOwnerAliases(previous:Map<String, String>, retained:Map<String, Bool>):Void
		for (signature => name in previous) if (retained.exists(name)) ownerAliases.set(signature, name);

	/**
	 * The signatures `previous` (a build's `genericOwnerAliases`) names each owner by, by the owner's name: what an owner a kept
	 * unit asked for is restored with (`restoreOwnerAliases`), found alone rather than by walking every alias for each unit.
	 */
	public static function aliasesByOwner(previous:Map<String, String>):Map<String, Array<String>> {
		var byOwner:Map<String, Array<String>> = [];
		for (signature => name in previous) {
			var signatures = byOwner.get(name);
			if (signatures == null) {
				signatures = [];
				byOwner.set(name, signatures);
			}
			signatures.push(signature);
		}
		return byOwner;
	}

	/** Restores the aliases of `owner` that `byOwner` (`aliasesByOwner`) names. */
	public function restoreOwnerAliases(byOwner:Map<String, Array<String>>, owner:String):Void {
		var signatures = byOwner.get(owner);
		if (signatures != null)
			for (signature in signatures)
				ownerAliases.set(signature, owner);
	}

	/**
	 * Record the typer's selected map representation under the source Map type as well as its generic owner; returns the owner, or
	 * null for none. `aliases`, when given, gets each signature the owner is known by from here on (`genericOwner`).
	 */
	public function specializedMapOwner(className:String, key:CompilerType, value:CompilerType,
			?aliases:Array<String>):Null<GenericOwnerRepresentation> {
		var source = compiler.runtime.RuntimeType.mapOwnerKey(key, value, session.relations.isValueClass);
		if (compiler.types.Monomorphs.contains(source) || session.monomorphs.mentionsOpen(source))
			return resolveMapOwner(className, key, value, source, aliases);
		// As in kept(), a recording unit needs every declaration read from the same recorder.
		var reads = session.declarations.reads,
			recorder = reads != null && reads.recording ? reads : null,
			known = mapOwners.get(source);
		if (known != null && known.owner.origin == className && (recorder == null || recorder == known.recorder)) {
			if (recorder != null)
				recorder.replay(known.facts, 0, known.facts.length);
			for (name in known.aliases)
				alias(name, known.owner.name, aliases);
			return requeue(known.owner);
		}
		var names:Array<String> = [];
		if (recorder != null)
			recorder.collect();
		var owner = try resolveMapOwner(className, key, value, source, names) catch (error:haxe.Exception) {
			if (recorder != null)
				recorder.collected();
			throw error;
		}
		var facts = recorder == null ? [] : recorder.collected();
		if (owner != null) {
			mapOwners.set(source, {owner: owner, aliases: names, recorder: recorder, facts: facts});
			if (aliases != null)
				for (name in names)
					aliases.push(name);
		}
		return owner;
	}

	function resolveMapOwner(className:String, key:CompilerType, value:CompilerType, source:CompilerType,
			aliases:Null<Array<String>>):Null<GenericOwnerRepresentation> {
		var type = className == StdlibNames.HASH_MAP ? hashMapType(key, value)
			: TInstance(NominalKind.Class, DeclarationId.of(className), [key, value]);
		var owner = genericOwner(type, aliases);
		if (owner != null)
			alias(SemanticSignature.type(source), owner.name, aliases);
		return owner;
	}

	public function containsTypeParameter(type:CompilerType,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool
		return switch type {
			case TTypeParameter(_, _): true;
			case TInstance(_, _, arguments): anyTypeParameter(arguments, explored);
			case TAbstract(_, arguments, representation): anyTypeParameter(arguments, explored)
				|| containsTypeParameter(representation, explored);
			case TNullable(inner), TArray(inner), TIterator(inner): containsTypeParameter(inner, explored);
			case TMap(key, value): containsTypeParameter(key, explored) || containsTypeParameter(value, explored);
			case TKeyPath(root, value, _): containsTypeParameter(root, explored)
				|| containsTypeParameter(value, explored);
			case TFunction(arguments, result, _): anyTypeParameter(arguments, explored)
				|| containsTypeParameter(result, explored);
			case TAnonymous(_, fields):
				var found = false;
				if (explored.indexOf(fields) < 0) {
					explored.push(fields);
					for (field in fields)
						if (containsTypeParameter(field.type, explored)) found = true;
				}
				found;
			default: false;
		};

	/**
	 * Whether `type` is a generic class's instance in its own type parameters (`Box<T>` in `Box`'s body): its storage is each
	 * representation's, so it has no physical type of its own, and the elaboration pass gives it the representation's.
	 */
	function isOwnInstance(type:CompilerType):Bool
		return switch type {
			case TInstance(Class, name, arguments) if (arguments.length > 0):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null || declaration.typeParameters.length != arguments.length) false;
				else {
					var own = true;
					for (index in 0...arguments.length)
						switch arguments[index] {
							case TTypeParameter(owner, parameter) if (owner == name
								&& parameter == declaration.typeParameters[index]):
							default: own = false;
						}
					own;
				}
			default: false;
		};

	/** Whether `type` mentions a type parameter; `containsTypeParameter` without allocating where no structure is met. */
	public static function mentionsTypeParameter(type:CompilerType):Bool
		return switch type {
			case TTypeParameter(_, _): true;
			case TInt, TInt64, TBool, TFloat, TString, TBytes, THlBytes, TDynamic, TNull, TVoid, TNever: false;
			case TInstance(_, _, arguments): anyMentions(arguments);
			case TAbstract(_, arguments, representation): anyMentions(arguments)
				|| mentionsTypeParameter(representation);
			case TNullable(inner), TArray(inner), TIterator(inner): mentionsTypeParameter(inner);
			case TMap(key, value): mentionsTypeParameter(key) || mentionsTypeParameter(value);
			case TKeyPath(root, value, _): mentionsTypeParameter(root) || mentionsTypeParameter(value);
			case TFunction(arguments, result, _): anyMentions(arguments) || mentionsTypeParameter(result);
			case TAnonymous(_, _): structureMentions(type, []);
			default: false;
		};

	static function anyMentions(types:Array<CompilerType>):Bool {
		for (type in types)
			if (mentionsTypeParameter(type))
				return true;
		return false;
	}

	static function structureMentions(type:CompilerType,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool
		return switch type {
			case TTypeParameter(_, _): true;
			case TInstance(_, _, arguments): anyStructureMentions(arguments, explored);
			case TAbstract(_, arguments, representation): anyStructureMentions(arguments, explored)
				|| structureMentions(representation, explored);
			case TNullable(inner), TArray(inner), TIterator(inner): structureMentions(inner, explored);
			case TMap(key, value): structureMentions(key, explored) || structureMentions(value, explored);
			case TKeyPath(root, value, _): structureMentions(root, explored) || structureMentions(value, explored);
			case TFunction(arguments, result, _): anyStructureMentions(arguments, explored)
				|| structureMentions(result, explored);
			case TAnonymous(_, fields):
				var found = false;
				if (explored.indexOf(fields) < 0) {
					explored.push(fields);
					for (field in fields)
						if (structureMentions(field.type, explored)) found = true;
				}
				found;
			default: false;
		};

	static function anyStructureMentions(types:Array<CompilerType>,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool {
		for (type in types)
			if (structureMentions(type, explored))
				return true;
		return false;
	}

	function anyTypeParameter(types:Array<CompilerType>,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool {
		for (type in types)
			if (containsTypeParameter(type, explored)) return true;
		return false;
	}

	/**
	 * Whether an instance member's declared type holds `parameter` inside a structure (`iterator():Iterator<T>`, `var entry:{key:T}`).
	 * A structure is a class of its own per field set, so the record a shared body makes (`{key:Dynamic}`) is not the one a caller at
	 * `T = String` reads (`{key:String}`): until a structure is a view of its record (`docs/design/STRUCTURE_VALUES.md`), such an
	 * owner is specialized, as one holding a generic enum is.
	 */
	function ownerNestsInStructure(owner:AstClass, parameter:String):Bool
		return kept(signatureUses, "structure:" + owner.name + ":" + parameter,
			() -> signatureHolds(owner, parameter, type -> structureHolds(type, owner.name, parameter, []))
			|| inferredMemberNestsInStructure(owner, parameter));

	/**
	 * Checks unannotated instance fields and methods of `owner` whose inferred type constructs a structure
	 * holding `parameter`, recording body/initializer reads so warm rebuilds invalidate if they change.
	 */
	function inferredMemberNestsInStructure(owner:AstClass, parameter:String):Bool {
		var paramFields:Map<String, Bool> = [];
		for (field in owner.fields)
			if (!field.isStatic && field.type != null && containsSyntaxParameter(field.type, parameter))
				paramFields.set(field.name, true);
		for (field in owner.fields) {
			var initializer = field.initializer;
			if (!field.isStatic && (field.type == null || field.type.match(InferredType))
				&& initializer != null) {
				session.readMember(compiler.semantic.DeclarationFacts.FactAspect.Initializer, owner.name, field.name);
				if (new ParameterStructureUsage(parameter, paramFields).usesExpression(initializer))
					return true;
			}
		}
		for (method in owner.methods) {
			if (method.isStatic || (method.typeParameters != null && method.typeParameters.indexOf(parameter) >= 0))
				continue;
			if (method.result != null && !method.result.match(InferredType))
				continue;
			if (method.body == null)
				continue;
			var fullName = owner.name + "." + method.name;
			session.readSignature(fullName);
			session.readBody(fullName);
			if (new ParameterStructureUsage(parameter, paramFields).usesMethod(method))
				return true;
		}
		return false;
	}

	/**
	 * Whether an instance member's declared type is a map whose values are `parameter` (`var entries:Map<String, T>`). A map holds a
	 * native abstract as the handle itself where its value type says so, and a boxed value where its value type is Dynamic, so a
	 * shared body's map of `Dynamic` cannot read such entries: an owner whose argument is a handle is specialized for it.
	 */
	function ownerHoldsInMap(owner:AstClass, parameter:String):Bool
		return ownerSignaturesHold(owner, parameter, "map", type -> mapValueHolds(type, owner.name, parameter, []));

	/** Whether a value of `type` is a runtime handle a map stores unboxed: a native abstract. */
	function heldAsHandle(type:CompilerType):Bool
		return switch type {
			case TNativeAbstract(_): true;
			case TAbstract(_, _, representation), TNullable(representation): heldAsHandle(representation);
			default: false;
		};

	/**
	 * Whether `holds` is true of an annotated instance member's type of `owner` (a field's, or a method's argument or result), with
	 * the owner's type parameters as themselves; answered once per question (`kind`), owner and parameter.
	 */
	function ownerSignaturesHold(owner:AstClass, parameter:String, kind:String, holds:CompilerType->Bool):Bool
		return kept(signatureUses, kind + ":" + owner.name + ":" + parameter,
			() -> signatureHolds(owner, parameter, holds));

	/** Whether `holds` is true of an annotated instance member's type of `owner`, as `ownerSignaturesHold` asks, each time. */
	function signatureHolds(owner:AstClass, parameter:String, holds:CompilerType->Bool):Bool {
		var own = ownParameters(owner.name, owner.typeParameters), found = false;
		// An unannotated member's type is its body's, which this does not type: such a member is not looked at.
		function check(type:Null<AstType>, span:SourceSpan, parameters:Map<String, CompilerType>):Void
			if (!found && type != null && !type.match(InferredType | ErrorType(_))
				&& holds(semanticType(type, span, parameters)))
				found = true;
		for (field in owner.fields)
			if (!field.isStatic)
				check(field.type, field.span, own);
		for (method in owner.methods) {
			var methodParameters = method.typeParameters ?? [];
			if (method.isStatic || methodParameters.indexOf(parameter) >= 0)
				continue;
			// A generic method's own parameters are themselves in its signature.
			var parameters = own;
			if (methodParameters.length > 0) {
				parameters = [for (name => type in own) name => type];
				for (name in methodParameters)
					parameters.set(name, TTypeParameter(DeclarationId.of(owner.name + "." + method.name), name));
			}
			for (argument in method.arguments)
				check(argument.type, method.span, parameters);
			check(method.result, method.span, parameters);
		}
		return found;
	}

	/** Whether `type` has among its parts a map whose values are the type parameter `parameter` of `owner`, nullable or not. */
	static function mapValueHolds(type:CompilerType, owner:String, parameter:String,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool
		return switch type {
			case TMap(key, value):
				isParameter(value, owner, parameter) || mapValueHolds(key, owner, parameter, explored)
					|| mapValueHolds(value, owner, parameter, explored);
			case TAnonymous(_, fields):
				if (explored.indexOf(fields) >= 0) false;
				else {
					explored.push(fields);
					var found = false;
					for (field in fields)
						if (mapValueHolds(field.type, owner, parameter, explored))
							found = true;
					found;
				}
			case TInstance(_, _, arguments), TAbstract(_, arguments, _):
				var found = false;
				for (argument in arguments)
					if (mapValueHolds(argument, owner, parameter, explored))
						found = true;
				found;
			case TNullable(inner), TArray(inner), TIterator(inner): mapValueHolds(inner, owner, parameter, explored);
			case TFunction(arguments, result, _):
				var found = mapValueHolds(result, owner, parameter, explored);
				for (argument in arguments)
					if (mapValueHolds(argument, owner, parameter, explored))
						found = true;
				found;
			default: false;
		};

	static function isParameter(type:CompilerType, owner:String, parameter:String):Bool
		return switch type {
			case TTypeParameter(declaration, name): declaration.name == owner && name == parameter;
			case TNullable(inner): isParameter(inner, owner, parameter);
			default: false;
		};

	/** Whether `type` has a structure among its parts that mentions the type parameter `parameter` of `owner`. */
	static function structureHolds(type:CompilerType, owner:String, parameter:String,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool
		return switch type {
			case TAnonymous(_, fields):
				if (explored.indexOf(fields) >= 0) false;
				else {
					explored.push(fields);
					var found = false;
					for (field in fields)
						if (mentionsParameter(field.type, owner, parameter, [])
							|| structureHolds(field.type, owner, parameter,
							explored))
							found = true;
					found;
				}
			case TInstance(_, _, arguments),
				TAbstract(_, arguments, _): anyStructureHolds(arguments, owner, parameter, explored);
			case TNullable(inner), TArray(inner), TIterator(inner): structureHolds(inner, owner, parameter, explored);
			case TMap(key, value): structureHolds(key, owner, parameter, explored)
				|| structureHolds(value, owner, parameter, explored);
			case TFunction(arguments, result, _): anyStructureHolds(arguments, owner, parameter, explored)
				|| structureHolds(result, owner, parameter, explored);
			default: false;
		};

	static function anyStructureHolds(types:Array<CompilerType>, owner:String, parameter:String,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool {
		for (type in types)
			if (structureHolds(type, owner, parameter, explored))
				return true;
		return false;
	}

	/** Whether `type` mentions the type parameter `parameter` of `owner`. */
	static function mentionsParameter(type:CompilerType, owner:String, parameter:String,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool
		return switch type {
			case TTypeParameter(declaration, name): declaration.name == owner && name == parameter;
			case TInstance(_, _, arguments): anyMentionsParameter(arguments, owner, parameter, explored);
			case TAbstract(_, arguments, representation): anyMentionsParameter(arguments, owner, parameter, explored)
				|| mentionsParameter(representation, owner, parameter, explored);
			case TNullable(inner), TArray(inner),
				TIterator(inner): mentionsParameter(inner, owner, parameter, explored);
			case TMap(key, value): mentionsParameter(key, owner, parameter, explored)
				|| mentionsParameter(value, owner, parameter, explored);
			case TFunction(arguments, result, _): anyMentionsParameter(arguments, owner, parameter, explored)
				|| mentionsParameter(result, owner, parameter, explored);
			case TAnonymous(_, fields):
				if (explored.indexOf(fields) >= 0) false;
				else {
					explored.push(fields);
					var found = false;
					for (field in fields)
						if (mentionsParameter(field.type, owner, parameter, explored))
							found = true;
					found;
				}
			default: false;
		};

	static function anyMentionsParameter(types:Array<CompilerType>, owner:String, parameter:String,
			explored:Array<Array<compiler.types.Type.AnonymousField>>):Bool {
		for (type in types)
			if (mentionsParameter(type, owner, parameter, explored))
				return true;
		return false;
	}

	/**
	 * A boxed generic enum needs its concrete descriptor throughout an owner's ABI. Asked at every use of the owner's
	 * specialization, it is worked out once per build, and each unit that asks reads the methods that decided it.
	 */
	function ownerUsesGenericEnum(owner:AstClass, parameter:String):Bool
		return kept(ownerEnumUses, owner.name + ":" + parameter, () -> {
			var walk = new EnumUseWalk();
			var found = ownerWalksToGenericEnum(owner, parameter, walk);
			readMethods(walk.methods);
			found;
		});

	/** Records that the unit being typed read the signature and body of each of `methods`. */
	function readMethods(methods:Array<String>):Void
		for (method in methods) {
			session.readSignature(method);
			session.readBody(method);
		}

	function ownerWalksToGenericEnum(owner:AstClass, parameter:String, walk:EnumUseWalk):Bool {
		var key = owner.name + ":" + parameter, seen = walk.seen;
		if (seen.indexOf(key) >= 0) return false;
		seen.push(key);
		var found = owner.base != null && enumContainsParameter(owner.base, parameter, walk);
		for (contract in owner.interfaces) if (enumContainsParameter(contract, parameter, walk)) found = true;
		for (field in owner.fields) if (!field.isStatic && field.type != null
			&& enumContainsParameter(field.type, parameter, walk)) found = true;
		for (method in owner.methods) {
			if (method.isStatic || method.typeParameters != null
				&& method.typeParameters.indexOf(parameter) >= 0) continue;
			// The method's signature and body decide it.
			walk.methods.push(owner.name + "." + method.name);
			for (argument in method.arguments) if (enumContainsParameter(argument.type, parameter, walk)) found = true;
			if (enumContainsParameter(method.result, parameter, walk)) found = true;
			if (!found && new ParameterEnumUsage(this, parameter, walk).uses(method)) found = true;
		}
		seen.pop();
		return found;
	}

	function enumContainsParameter(type:AstType, parameter:String, walk:EnumUseWalk):Bool return switch type {
		case AppliedType(name, arguments):
			var found = false, alias = session.declarations.aliases.get(name), owner = session.classDecls.get(name);
			if (session.hasEnum(name)) for (argument in arguments) if (containsSyntaxParameter(argument,
				parameter)) found = true;
			if (alias != null) {
				var key = "alias:" + name;
				if (walk.seen.indexOf(key) < 0) {
					walk.seen.push(key);
					for (index in 0...arguments.length)
						if (index < alias.typeParameters.length && containsSyntaxParameter(arguments[index], parameter)
							&& enumContainsParameter(alias.type, alias.typeParameters[index], walk)) found = true;
					walk.seen.pop();
				}
			}
			if (owner != null) for (index in 0...arguments.length)
				if (index < owner.typeParameters.length && containsSyntaxParameter(arguments[index], parameter)
				&& ownerWalksToGenericEnum(owner, owner.typeParameters[index], walk)) found = true;
			for (argument in arguments) if (enumContainsParameter(argument, parameter, walk)) found = true;
			found;
		case ArrayType(element), NullableType(element): enumContainsParameter(element, parameter, walk);
		case MapType(key, value): enumContainsParameter(key, parameter, walk)
			|| enumContainsParameter(value, parameter, walk);
		case FunctionType(arguments, result, _):
			var found = enumContainsParameter(result, parameter, walk);
			for (argument in arguments) if (enumContainsParameter(argument, parameter, walk)) found = true;
			found;
		case AnonymousType(fields):
			var found = false;
			for (field in fields) if (enumContainsParameter(field.type, parameter, walk)) found = true;
			found;
		default: false;
	};

	public static function containsSyntaxParameter(type:AstType, parameter:String):Bool return switch type {
		case NamedType(name): name == parameter;
		case AppliedType(_, arguments):
			var found = false;
			for (argument in arguments) if (containsSyntaxParameter(argument, parameter)) found = true;
			found;
		case ArrayType(element), NullableType(element): containsSyntaxParameter(element, parameter);
		case MapType(key, value): containsSyntaxParameter(key, parameter) || containsSyntaxParameter(value, parameter);
		case FunctionType(arguments, result, _):
			var found = containsSyntaxParameter(result, parameter);
			for (argument in arguments) if (containsSyntaxParameter(argument, parameter)) found = true;
			found;
		case AnonymousType(fields):
			var found = false;
			for (field in fields) if (containsSyntaxParameter(field.type, parameter)) found = true;
			found;
		default: false;
	};

	/** Reference containers already own their element representation; they do not put it in this owner. */
	function ownerContainsValue(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation), TNullable(representation): ownerContainsValue(representation);
			case TInstance(NominalKind.Class, _, _): session.relations.isValueClass(type);
			case TInstance(NominalKind.Enum, _, _), TInstance(NominalKind.NativeValue, _, _), TNativeScalar(_),
				THlBytes: true;
			default: false;
		};

	/** Value types need their exact storage and calling convention, including managed structs without a native layout. */
	function requiresLayoutSpecialization(type:CompilerType):Bool
		return NativeLayout.containsNativeLayoutType(type) || containsExactValueLayout(type, null);

	function containsExactValueLayout(type:CompilerType,
			explored:Null<Array<Array<compiler.types.Type.AnonymousField>>>):Bool
		return switch type {
			case THlBytes: true; // A raw pointer is a scalar carrier, not a shared managed reference.
			case TInstance(NominalKind.Class, name,
				_) if (session.hasNativeLayoutById(name.symbol) || session.relations.isValueClass(type)): true;
			case TInstance(NominalKind.Enum, _, _): true;
			case TAbstract(_, _, representation), TNullable(representation), TArray(representation),
				TIterator(representation):
				containsExactValueLayout(representation, explored);
			case TMap(key, value): containsExactValueLayout(key, explored) || containsExactValueLayout(value, explored);
			case TKeyPath(_, _, _): true;
			case TFunction(arguments, result, _):
				var found = containsExactValueLayout(result, explored);
				for (argument in arguments)
					if (containsExactValueLayout(argument, explored))
						found = true;
				found;
			case TAnonymous(_, fields):
				var walked = explored == null ? [] : explored, found = false;
				if (walked.indexOf(fields) < 0) {
					walked.push(fields);
					for (field in fields)
						if (containsExactValueLayout(field.type, walked))
							found = true;
				}
				found;
			case _: false;
		};

	/**
	 * Resolve and adapt one generic call across its shared-body ABI boundary. `receiver` is the underlying type of the abstract
	 * whose instance method `fn` is (`GenericSpecializationPolicy.decide`). `owner` is the generic class whose instance method `fn`
	 * is, as its body takes it (`ownerLayout`): the body is typed and named for the owner's parameters as that gives them, before
	 * its own. `localRepresentation` gives the types the calling body stands for, where the elaboration pass makes the call.
	 */
	public function resolveGenericCall(fn:AstFunction, semanticSubstitutions:Map<String, CompilerType>,
			arguments:Array<TypedExpression>,
			argumentTypesOf:GenericArgumentTypesResolver, localRepresentation:Null<CompilerType->CompilerType>,
			?receiver:AstType, ?owner:CompilerType):GenericCallRepresentationResult {
		// A generic call the elaboration pass makes uses the types its body is represented with (`localRepresentation`).
		var physicalSubstitutions = localRepresentation == null ? copyMap(semanticSubstitutions)
			: [for (parameter => type in semanticSubstitutions) parameter => localRepresentation(type)],
			ownerParameters:Array<String> = [],
			ownerArguments:Array<CompilerType> = [];
		switch owner {
			case TInstance(Class, name, values):
				ownerParameters = session.classDecls.required(name.name).typeParameters;
				ownerArguments = localRepresentation == null
					? values : [for (value in values) localRepresentation(value)];
				for (index in 0...ownerParameters.length)
					physicalSubstitutions.set(ownerParameters[index], ownerArguments[index]);
			default:
		}
		var own = genericFunction(fn, physicalSubstitutions, receiver),
			representation:GenericRepresentationResult = {
				substitutions: own.substitutions,
				policies: [for (_ in ownerParameters) "owner"].concat(own.policies)
			},
			argumentTypes = argumentTypesOf(fn, representation.substitutions),
			result:TypeRepresentationResult = {
				semantic: session.declarations.types.resultType(fn, semanticSubstitutions),
				physical: session.declarations.types.resultType(fn, representation.substitutions)
			};
		return {
			representation: representation,
			argumentTypes: argumentTypes,
			arguments: adaptArguments(arguments, argumentTypes),
			result: result,
			typeArguments: ownerArguments.concat([
				for (parameter in functionTypeParameters(fn))
					requiredMapValue(representation.substitutions, parameter)
			])
		};
	}

	/**
	 * The generic class `owner` of an instance method called on `receiver`, as the method's body takes it: with its parameters as the
	 * owner's layout holds them, Dynamic in an erased owner and a specialization's own in a specialized one, as its other members
	 * take them. Null when `owner` is no generic class.
	 */
	public function ownerLayout(receiver:CompilerType, owner:String):Null<CompilerType> {
		var declaration = session.classDecls.get(owner);
		if (declaration == null || declaration.typeParameters.length == 0)
			return null;
		var physical = methodSubstitutions(receiver, owner).physical;
		return TInstance(Class, DeclarationId.of(owner), [
			for (parameter in declaration.typeParameters)
				physical.get(parameter) ?? TDynamic
		]);
	}

	static function erasedTypeParameters(parameters:Array<String>):Map<String, CompilerType> {
		if (parameters.length == 0)
			return DeclarationIndex.NO_SUBSTITUTIONS;
		var result:Map<String, CompilerType> = [];
		for (parameter in parameters)
			result.set(parameter, TDynamic);
		return result;
	}

	/** Substitutions used by a shared body owned by a generic class/interface. */
	public function erasedNominalSubstitutions(owner:String):Map<String, CompilerType> {
		var classDecl = session.classDecls.get(owner);
		if (classDecl != null)
			return erasedTypeParameters(classDecl.typeParameters);
		var interfaceDecl = session.interfaceDecls.get(owner);
		if (interfaceDecl != null)
			return erasedTypeParameters(interfaceDecl.typeParameters);
		return DeclarationIndex.NO_SUBSTITUTIONS;
	}

	function requiredConversions():ConversionResolver {
		var resolver = conversions;
		if (resolver == null)
			throw new InternalError("A function value is adapted before the body typer's conversions are bound");
		return resolver;
	}

	/** Apply the ABI cast required to cross from a physical to semantic type. */
	public function boundaryCast(value:TypedExpression, target:CompilerType, ?owner:CompilerType):TypedExpression {
		if (TypeRelations.equals(value.type, target))
			return value;
		// Between a type parameter and its physical type, the cast is the representation's: the elaboration pass makes it.
		if (mentionsTypeParameter(value.type) || mentionsTypeParameter(target))
			return new TypedExpression(TParameterConversion(value, Boundary), target, value.span,
				value.stableFlowValue);
		rejectMapStorageChange(value, target, owner);
		if (ConversionResolver.functionSignaturesDiffer(value.type, target))
			return requiredConversions().adaptFunction(value, target, value.span, false);
		var rebuilt = requiredConversions().enumSpecializationConversion(value, target, value.span);
		if (rebuilt != null)
			return rebuilt;
		return new TypedExpression(TAbiCast(value), target, value.span, value.stableFlowValue);
	}

	/** Columnar version of `boundaryCast`. */
	public function boundaryCastId(b:TypedBodyBuilder, valueId:TypedExprId, target:CompilerType,
			?owner:CompilerType):TypedExprId {
		var actual = b.exprTypeAt(valueId);
		if (TypeRelations.equals(actual, target))
			return valueId;
		var span = b.exprSpanAt(valueId);
		if (mentionsTypeParameter(actual) || mentionsTypeParameter(target))
			return b.emitParameterConversionId(valueId, Boundary, target, span, b.exprStableFlowAt(valueId));
		rejectMapStorageChangeId(b, valueId, target, owner);
		if (ConversionResolver.functionSignaturesDiffer(actual, target))
			return requiredConversions().adaptFunctionId(b, valueId, target, span, false);
		var rebuilt = requiredConversions().enumSpecializationConversionId(b, valueId, target, span);
		if (rebuilt != TypedExprId.NONE)
			return rebuilt;
		return b.emitAbiCastId(valueId, target, span, b.exprStableFlowAt(valueId));
	}

	function rejectMapStorageChangeId(b:TypedBodyBuilder, valueId:TypedExprId, target:CompilerType,
			owner:Null<CompilerType>):Void {
		if (isNullMapValueId(b, valueId)) return;
		var actual = b.exprTypeAt(valueId);
		if (hasMapStorageChange(mapBoundaryType(actual), mapBoundaryType(target), [])) {
			var context = owner == null ? "Generic map boundary" : 'Type "${SemanticSignature.display(owner)}"';
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$context: scalar map values in unspecialized generic owners are not supported yet at a storage-changing boundary (${SemanticSignature.display(actual)} to ${SemanticSignature.display(target)})',
				b.exprSpanAt(valueId)));
		}
	}

	static function isNullMapValueId(b:TypedBodyBuilder, valueId:TypedExprId):Bool
		return switch b.exprKindAt(valueId) {
			case KNullLiteral: true;
			case KAbiCast: isNullMapValueId(b, b.exprArg0At(valueId));
			default: false;
		};

	/** a2 removes this diagnostic when erased map ABI crossings retain their storage kind. */
	function rejectMapStorageChange(value:TypedExpression, target:CompilerType, owner:Null<CompilerType>):Void {
		if (isNullMapValue(value)) return;
		if (hasMapStorageChange(mapBoundaryType(value.type), mapBoundaryType(target), [])) {
			var context = owner == null ? "Generic map boundary" : 'Type "${SemanticSignature.display(owner)}"';
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'$context: scalar map values in unspecialized generic owners are not supported yet at a storage-changing boundary (${SemanticSignature.display(value.type)} to ${SemanticSignature.display(target)})',
				value.span));
		}
	}

	/**
	 * What a map of `key` to `value` is stored as, to compare two maps' storage: the `HashMap` it is an instance of, spelled from
	 * its arguments, which never spell an open literal structure (a value that is not stored as itself is `Dynamic`); an
	 * `ObjectMap` specialization's name; else null.
	 */
	function mapStorageName(key:CompilerType, value:CompilerType):Null<String>
		return switch session.mapOwner(key, value) {
			case StdlibNames.HASH_MAP: SemanticSignature.type(hashMapType(key, value));
			case StdlibNames.OBJECT_MAP: ownerAliases.get(SemanticSignature.type(TMap(key, value)));
			default: null;
		};

	/** The `HashMap` a map of `key` to `value` is an instance of: of the key it hashes and of the value type it stores. */
	function hashMapType(key:CompilerType, value:CompilerType):CompilerType
		return TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.HASH_MAP), [
			session.specializedMapKey(key),
			session.mapStoredValue(value)
		]);

	static function mapBoundaryType(type:CompilerType):CompilerType
		return switch type {
			case TNullable(value), TAbstract(_, _, value): mapBoundaryType(value);
			default: type;
		};

	static function isNullMapValue(value:TypedExpression):Bool
		return switch value.expression {
			case TNullLiteral: true;
			case TAbiCast(inner): isNullMapValue(inner);
			default: false;
		};

	function hasMapStorageChange(actual:CompilerType, physical:CompilerType,
			seen:Array<ScalarMapRecordPair>):Bool {
		return switch actual {
			case TAbstract(_, _, representation):
				hasMapStorageChange(representation, switch physical {
					case TAbstract(_, _, value): value;
					default: physical;
				}, seen);
			case TMap(key, value): switch physical {
					case TMap(erasedKey, erasedValue):
						var storage = mapStorageName(key, value),
							erasedStorage = mapStorageName(erasedKey, erasedValue);
						(storage != null && erasedStorage != null && storage != erasedStorage)
							|| hasMapStorageChange(key, erasedKey, seen)
							|| hasMapStorageChange(value, erasedValue, seen);
					default: false;
				};
			case TNullable(value), TArray(value), TIterator(value): switch physical {
					case TNullable(erasedValue), TArray(erasedValue),
						TIterator(erasedValue): hasMapStorageChange(value, erasedValue, seen);
					default: false;
				};
			case TInstance(_, _, values): switch physical {
					case TInstance(_, _, erasedValues): scalarMapArguments(values, erasedValues, seen);
					default: false;
				};
			case TFunction(values, result, _): switch physical {
					case TFunction(erasedValues, erasedResult, _): scalarMapArguments(values, erasedValues, seen)
						|| hasMapStorageChange(result, erasedResult, seen);
					default: false;
				};
			case TKeyPath(root, value, _): switch physical {
					case TKeyPath(erasedRoot, erasedValue, _): hasMapStorageChange(root, erasedRoot, seen)
						|| hasMapStorageChange(value, erasedValue, seen);
					default: false;
				};
			case TAnonymous(_, fields): switch physical {
					case TAnonymous(_, erasedFields) if (fields.length == erasedFields.length):
						var active = false;
						for (pair in seen) if (pair.semantic == fields && pair.physical == erasedFields) active = true;
						if (active) false else {
							seen.push({semantic: fields, physical: erasedFields});
							var found = false;
							for (index in 0...fields.length) if (hasMapStorageChange(fields[index].type,
								erasedFields[index].type, seen)) found = true;
							seen.pop();
							found;
						}
					default: false;
				};
			default: false;
		};
	}

	function scalarMapArguments(actual:Array<CompilerType>, physical:Array<CompilerType>,
			seen:Array<ScalarMapRecordPair>):Bool {
		if (actual.length != physical.length) return false;
		for (index in 0...actual.length) if (hasMapStorageChange(actual[index], physical[index], seen)) return true;
		return false;
	}

	/** Resolve a class/interface field with both semantic and physical types. */
	/**
	 * The read of the field `name` of a value of `receiver`, typed `representation.physical`, as its semantic type: `boundaryCast`,
	 * and where that makes a cast from an erased owner's storage, the cast says which declared type it stands for
	 * (`TypedExpression.parameterSource`: the field's type in its class's own parameters, and the receiver's substitutions).
	 */
	public function memberFieldBoundary(value:TypedExpression, representation:TypeRepresentationResult,
			receiver:CompilerType, name:String):TypedExpression {
		var made = boundaryCast(value, representation.semantic);
		if (made == value)
			return made;
		var owner = fieldOwner(receiver, name);
		if (owner == null)
			return made;
		var declaration = session.classDecls.required(owner);
		for (field in declaration.fields)
			if (field.name == name && !field.isStatic)
				return withMemberSource(made, session.declarations.types.fieldType(owner, field,
					ownParameters(owner, declaration.typeParameters)), receiver, owner);
		return made;
	}

	/**
	 * The result of a call of `method`, declared by `owner`, on a value of `receiver`, typed `representation.physical`, as its
	 * semantic type: `boundaryCast`, and where that makes a cast from an erased owner's result, the cast says which declared type
	 * it stands for, as `memberFieldBoundary` does for a field.
	 */
	public function memberResultBoundary(call:TypedExpression, representation:TypeRepresentationResult,
			receiver:CompilerType, owner:String, method:AstFunction):TypedExpression {
		var made = boundaryCast(call, representation.semantic);
		if (made == call)
			return made;
		var declaration = session.classDecls.get(owner);
		if (declaration == null)
			return made;
		return withMemberSource(made, session.declarations.types.resultType(method,
			ownParameters(owner, declaration.typeParameters)), receiver, owner);
	}

	/**
	 * `made` with its declared type `declared` as its parameter source, when that mentions a type parameter of `owner`; proven
	 * (`TypedParameterSource.proven`) when `owner` is `@:generic`, whose specialization for the receiver is either the argument's
	 * own, which makes no cast, or the shared one, which only holds the argument's values.
	 */
	function withMemberSource(made:TypedExpression, declared:CompilerType, receiver:CompilerType,
			owner:String):TypedExpression {
		if (!mentionsTypeParameter(declared))
			return made;
		var declaration = session.classDecls.get(owner);
		return new TypedExpression(made.expression, made.type, made.span, made.stableFlowValue, made.mapKeySource,
			made.storageType, made.semanticReference, {
				source: declared,
				target: made.type,
				substitutions: nominalSubstitutions(projectNominal(receiver, owner)),
				proven: declaration != null && GenericSpecializationPolicy.isGeneric(declaration)
			}, made.nonNullCast);
	}

	/** Columnar version of `memberFieldBoundary`. */
	public function memberFieldBoundaryId(b:TypedBodyBuilder, valueId:TypedExprId,
			representation:TypeRepresentationResult, receiver:CompilerType, name:String):TypedExprId {
		var madeId = boundaryCastId(b, valueId, representation.semantic);
		if (madeId == valueId)
			return madeId;
		var owner = fieldOwner(receiver, name);
		if (owner == null)
			return madeId;
		var declaration = session.classDecls.required(owner);
		for (field in declaration.fields)
			if (field.name == name && !field.isStatic)
				return attachMemberSourceId(b, madeId, session.declarations.types.fieldType(owner, field,
					ownParameters(owner, declaration.typeParameters)), receiver, owner);
		return madeId;
	}

	/** Columnar version of `memberResultBoundary`. */
	public function memberResultBoundaryId(b:TypedBodyBuilder, callId:TypedExprId,
			representation:TypeRepresentationResult, receiver:CompilerType, owner:String,
			method:AstFunction):TypedExprId {
		var madeId = boundaryCastId(b, callId, representation.semantic);
		if (madeId == callId)
			return madeId;
		var declaration = session.classDecls.get(owner);
		if (declaration == null)
			return madeId;
		return attachMemberSourceId(b, madeId, session.declarations.types.resultType(method,
			ownParameters(owner, declaration.typeParameters)), receiver, owner);
	}

	function attachMemberSourceId(b:TypedBodyBuilder, madeId:TypedExprId, declared:CompilerType,
			receiver:CompilerType, owner:String):TypedExprId {
		if (!mentionsTypeParameter(declared))
			return madeId;
		var declaration = session.classDecls.get(owner);
		b.attachExprExtra(madeId, TypedExprId.NONE, null, null, {
			source: declared,
			target: b.exprTypeAt(madeId),
			substitutions: nominalSubstitutions(projectNominal(receiver, owner)),
			proven: declaration != null && GenericSpecializationPolicy.isGeneric(declaration)
		});
		return madeId;
	}

	/** Each of `parameters` of `owner` as itself. */
	static function ownParameters(owner:String, parameters:Array<String>):Map<String, CompilerType>
		return [for (parameter in parameters) parameter => CompilerTypes.typeParameter(DeclarationId.of(owner),
			parameter)];

	/** The class that declares the instance field `name` of `receiver`: its class, or the nearest base that has it. */
	function fieldOwner(receiver:CompilerType, name:String):Null<String> {
		var current = receiver;
		while (true) {
			var className = switch current {
				case TInstance(Class, className, _): className;
				default: return null;
			};
			var declaration = session.classDecls.getById(className.symbol);
			if (declaration == null)
				return null;
			for (field in declaration.fields)
				if (field.name == name && !field.isStatic)
					return className.name;
			if (declaration.base == null)
				return null;
			current = session.declarations.resolve(declaration.base, declaration.span, nominalSubstitutions(current));
		}
	}

	public function resolveField(type:CompilerType, name:String, span:SourceSpan):TypeRepresentationResult {
		var semantic = fieldType(type, name, span),
			physical = physicalFieldType(type, name, span);
		return {semantic: semantic, physical: physical};
	}

	/** Physical storage type for an enum constructor payload. */
	public function enumStorageType(typeParameters:Array<String>, parameter:AstEnumParameter,
			instance:CompilerType):CompilerType
		return session.enumRepresentations.storage(typeParameters, parameter, instance);

	/** Resolve an abstract's underlying representation without losing identity. */
	public function abstractUnderlying(type:CompilerType):CompilerType
		return switch type {
			case TAbstract(_, _, representation): representation;
			default: type;
		};

	public function nominalSubstitutions(type:CompilerType):Map<String, CompilerType>
		return session.declarations.inheritance.substitutions(type);

	public function methodSubstitutions(receiver:CompilerType, owner:String):{
		semantic:Map<String, CompilerType>,
		physical:Map<String, CompilerType>
	} {
		var projected = projectNominal(receiver, owner),
			semantic = nominalSubstitutions(projected),
			specialization = representedOwner(projected),
			typedInterface = switch projected {
				case TInstance(Interface, _, arguments) if (arguments.length > 0): true;
				default: false;
			},
				physical = specialization != null ? copyMap(specialization.substitutions)
				: typedInterface || isOwnInstance(projected)
				? (semantic == DeclarationIndex.NO_SUBSTITUTIONS ? semantic : copyMap(semantic))
				: isGenericNominal(projected) ? erasedNominalSubstitutions(owner) : semantic;
		return {semantic: semantic, physical: physical};
	}

	public function isGenericNominal(type:CompilerType):Bool
		return switch type {
			case TInstance(Class, _, arguments), TInstance(Interface, _, arguments): arguments.length > 0;
			default: false;
		};

	function adaptArguments(arguments:Array<TypedExpression>, expected:Array<CompilerType>,
			?owner:CompilerType):Array<TypedExpression> {
		return [
			for (index in 0...arguments.length)
				boundaryCast(arguments[index], expected[index], owner)
		];
	}

	function enumInstance(type:Null<CompilerType>):Null<CompilerType>
		return switch type {
			case TInstance(Enum, _, _): type;
			case TNullable(inner), TAbstract(_, _, inner): enumInstance(inner);
			default: null;
		};

	function resolve(type:AstType, span:SourceSpan,
			substitutions:{
				semantic:Map<String, CompilerType>,
				physical:Map<String, CompilerType>
			}):TypeRepresentationResult
		return {
			semantic: semanticType(type, span, substitutions.semantic),
			physical: physicalType(type, span, substitutions.physical)
		};

	function resolveArgument(argument:AstArgument,
			substitutions:{
				semantic:Map<String, CompilerType>,
				physical:Map<String, CompilerType>
			}):TypeRepresentationResult {
		var result = resolve(argument.type, argument.span, substitutions);
		var alreadyNullable = switch result.semantic {
			case TNullable(_): true;
			default: false;
		};
		if (AstPredicates.isNullableArgument(argument) && !alreadyNullable) {
			result = {
				semantic: CompilerTypes.nullable(result.semantic),
				physical: CompilerTypes.nullable(result.physical)
			};
		}
		return result;
	}

	function fieldType(type:CompilerType, name:String, span:SourceSpan):CompilerType {
		var platformField = PlatformAbi.field(type, name);
		if (platformField != null)
			return platformField.type;
		switch type {
			case TAnonymous(structure, fields):
				for (field in fields)
					if (field.name == name) {
						// A field typed through a literal's open structure keeps its type from now on (`MonomorphFrames.gain`).
						session.monomorphs.noteFieldUse(structure, name);
						return field.type;
					}
				throw new CompileError(new Diagnostic(DiagnosticCode.NAME_OR_MEMBER, 'Unknown anonymous field "$name"',
					span));
			case TInstance(Class, className, _):
				var declaration = session.classDecls.getById(className.symbol);
				if (declaration != null) {
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic)
							return session.declarations.types.fieldType(className.name, field,
								nominalSubstitutions(type));
					var leftOut = session.declarations.leftOutDeclaration(className.name, name);
					if (leftOut != null)
						throw new CompileError(new Diagnostic(DiagnosticCode.NAME_OR_MEMBER,
							compiler.semantic.TargetOnly.unavailable(leftOut), span));
					if (declaration.base != null)
						return fieldType(session.declarations.resolve(declaration.base, declaration.span,
							nominalSubstitutions(type)), name, span);
				}
				throw new CompileError(new Diagnostic(DiagnosticCode.NAME_OR_MEMBER, 'Unknown field "$className.$name"',
					span));
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.NAME_OR_MEMBER, 'Field "$name" requires an object',
					span));
		}
	}

	function physicalFieldType(type:CompilerType, name:String, span:SourceSpan):CompilerType
		return switch type {
			// A class's value in its own type parameters stores as each representation of them does: the elaboration pass makes it.
			case TInstance(Class, _, _) if (isOwnInstance(type)): fieldType(type, name, span);
			case TInstance(Class, className, _):
				var declaration = session.classDecls.getById(className.symbol);
				if (declaration == null) fieldType(type, name, span);
				else {
					var specialization = declaration.typeParameters.length == 0 ? null : representedOwner(type),
						substitutions = specialization != null ? specialization.substitutions
							: erasedTypeParameters(declaration.typeParameters),
						result:Null<CompilerType> = null;
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic)
							result = session.declarations.types.fieldType(className.name, field, substitutions);
					if (result != null) result;
					else if (declaration.base != null) physicalFieldType(session.declarations.resolve(declaration.base,
						declaration.span, substitutions), name, span);
					else fieldType(type, name, span);
				}
			default:
				fieldType(type, name, span);
		};

	/**
	 * Whether `type` is the receiver of the body being typed and an instance of a `@:generic` class in nothing but `Dynamic`: the
	 * class's own body, typed with its parameters erased, which is lowered as the class itself. Its fields store, and its methods
	 * take and return, what the class declares, erased, as in the specialization for `Dynamic`, which only code that names that
	 * type asks for: a member the class's own body reads or calls does not make it. Nothing in the IR of that body names the
	 * specialization, so a build that keeps the body would not ask for it again.
	 */
	function isErasedGenericReceiver(type:CompilerType):Bool {
		switch type {
			case TInstance(Class, name, arguments):
				var declaration = session.classDecls.getById(name.symbol);
				if (declaration == null || !GenericSpecializationPolicy.isGeneric(declaration))
					return false;
				for (argument in arguments)
					if (!argument.match(TDynamic))
						return false;
			default:
				return false;
		}
		var receiver = session.currentContext.receiver;
		return receiver != null && TypeRelations.equals(receiver, type);
	}

	function projectNominal(type:CompilerType, target:String):CompilerType {
		var projected = session.declarations.inheritance.project(type, target);
		return projected == null ? type : projected;
	}

	static function functionTypeParameters(fn:AstFunction):Array<String>
		return fn.typeParameters == null ? [] : fn.typeParameters;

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
}
