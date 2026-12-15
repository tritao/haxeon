package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticSignature;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstFunctions;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.calls.DefaultArguments;

/** A lexical generic signature and the closure variants owned by its declaration. */
@:nullSafety(Strict)
class LocalGenericFunction {
	public final signature:AstFunction;
	public final parameters:Array<String>;
	public final owner:String;
	public final enclosing:Map<String, CompilerType>;
	public final own:Map<String, CompilerType>;
	public final erased:Map<String, CompilerType> = [];
	public var semantic(default, null):CompilerType;
	public final physical:CompilerType;
	final physicalResult:CompilerType;
	final variants:Map<String, Int> = [];
	final initializers:Array<TypedStatement> = [];
	var familyBinding:Null<TypedLocal> = null;

	/** Whether the family's variants are pushed (`initialize`): none can be added. */
	var closed = false;
	var compileVariant:Null<(Map<String, CompilerType>, CompilerType, String) -> TypedExpression> = null;

	/**
	 * The statements declaring the family `binding` of the closure variants, first `closure`, the generic one; `compileVariant` types
	 * the variant for a set of type arguments. Its variants are pushed when the declaring body's frame is settled: a use typed
	 * before then, or settled with it, can still ask for one (`value`). A variant asked for after that is not made; the generic one
	 * stands for it.
	 */
	public function initialize(session:TypingSession, binding:TypedLocal, closure:TypedExpression,
			@:escaping compileVariant:(Map<String, CompilerType>, CompilerType,
		String) -> TypedExpression):Array<TypedStatement> {
		this.familyBinding = binding;
		this.compileVariant = compileVariant;
		var span = signature.span, family = new TypedExpression(TLocal(binding), TArray(TDynamic), span);
		initializers.push(push(family, closure));
		var pushes = session.monomorphs.settledValue(TInt, span, () -> {
			closed = true;
			return new TypedExpression(TBlockExpression(initializers, new TypedExpression(TIntLiteral(0), TInt, span)),
				TInt, span);
		});
		return [
			TVar(binding, new TypedExpression(TArrayLiteral([]), TArray(TDynamic), span), span),
			TExpression(pushes, span)
		];
	}

	function push(family:TypedExpression, closure:TypedExpression):TypedStatement {
		var span = family.span;
		return TExpression(new TypedExpression(TArrayPush(family,
			new TypedExpression(TToDynamic(closure), TDynamic, span)), TInt, span), span);
	}

	/** Select the closure after inference fixes its ABI, including types fixed by later statements. */
	public function valueId(session:TypingSession, b:TypedBodyBuilder, familyId:TypedExprId,
			substitutions:Map<String, CompilerType>, type:CompilerType):TypedExprId {
		if (compileVariant == null)
			return session.representation.boundaryCastId(b, calleeId(session, b, familyId, substitutions), type);
		return b.encodeExpr(value(session, b.decodeExpr(familyId), substitutions, type));
	}

	function calleeId(session:TypingSession, b:TypedBodyBuilder, familyId:TypedExprId,
			substitutions:Map<String, CompilerType>):TypedExprId {
		var span = b.exprSpanAt(familyId);
		return b.emitAbiCastId(b.emitIndexIds(familyId, b.emitIntLiteral(0, TInt, span), TDynamic, span), physical,
			span);
	}

	/** Select the closure after inference fixes its ABI, including types fixed by later statements. */
	public function value(session:TypingSession, family:TypedExpression, substitutions:Map<String, CompilerType>,
			type:CompilerType):TypedExpression {
		if (compileVariant == null)
			return session.representation.boundaryCast(callee(session, family, substitutions), type);
		var context = session.currentContext;
		return session.monomorphs.knownValue(type, family.span,
			known -> session.withLexicalContext(context, () -> selected(session, family, substitutions, known)));
	}

	/**
	 * The closure of the family for `substitutions`, as `type`. Where the type arguments name the enclosing body's type parameters,
	 * the variant is the elaboration pass's to select, for each type they stand for.
	 */
	function selected(session:TypingSession, family:TypedExpression, substitutions:Map<String, CompilerType>,
			type:CompilerType):TypedExpression {
		var actuals = [
			for (parameter in parameters)
				session.monomorphs.closeReached(requiredType(substitutions, parameter))
		];
		if (!Lambda.exists(actuals, TypeRepresentation.mentionsTypeParameter))
			return session.representation.boundaryCast(callee(session, family, substitutions), type);
		return session.represent([type].concat(actuals), [family], Converts, type, family.span, (types, values) -> {
			var represented = substitutions.copy();
			for (index in 0...parameters.length)
				represented.set(parameters[index], types[index + 1]);
			return session.representation.boundaryCast(callee(session, values[0], represented), types[0]);
		});
	}

	function callee(session:TypingSession, family:TypedExpression,
			substitutions:Map<String, CompilerType>):TypedExpression {
		var type = physical, index = 0;
		var concrete = substitutions.copy();
		var actuals = [
			for (parameter in parameters)
				session.monomorphs.closeReached(requiredType(concrete, parameter))
		];
		for (index in 0...parameters.length)
			concrete.set(parameters[index], actuals[index]);
		var compile = compileVariant, binding = familyBinding;
		var known = compile != null && binding != null;
		for (actual in actuals)
			if (Monomorphs.containsUnbound(actual) || session.representation.containsTypeParameter(actual, []))
				known = false;
		if (known && compile != null && binding != null) {
			type = instantiate(concrete, session.relations);
			if (Lambda.exists(actuals, actual -> !actual.match(TDynamic))) {
				var key = variantKey(actuals);
				var existing = variants.get(key);
				if (existing == null && closed)
					// The family's variants are pushed: the generic closure stands for this one.
					type = physical;
				else if (existing == null) {
					index = initializers.length;
					variants.set(key, index);
					// Reserve the slot before typing the body so recursive calls find the same variant.
					initializers.push(TExpression(new TypedExpression(TIntLiteral(0), TInt, signature.span),
						signature.span));
					var local = new TypedExpression(TLocal(binding), TArray(TDynamic), signature.span);
					initializers[index] = push(local, compile(concrete, type, key));
				} else
					index = existing;
			}
		}
		var span = family.span;
		return new TypedExpression(TAbiCast(new TypedExpression(TIndex(family,
			new TypedExpression(TIntLiteral(index), TInt, span)), TDynamic, span)), type, span);
	}

	static function variantKey(actuals:Array<CompilerType>):String
		return SemanticSignature.type(TFunction(actuals, TVoid, []));

	public function new(session:TypingSession, signature:AstFunction, owner:String) {
		this.signature = signature;
		this.owner = owner;
		parameters = BodyTyper.functionTypeParameters(signature);
		enclosing = [for (name => type in session.currentContext.typeSubstitutions)
			if (parameters.indexOf(name) == -1) name => type];
		own = enclosing.copy();
		for (parameter in parameters) {
			own.set(parameter, TTypeParameter(DeclarationId.of(owner), parameter));
			erased.set(parameter, TDynamic);
		}
		session.declarations.indexLocalTypeParameters(owner, own, signature.typeConstraints ?? []);
		var arguments = [for (argument in signature.arguments)
			AstFunctions.isInferred(argument.type)
			? variable(session, 'the type of parameter "${argument.name}"', argument.span)
			: session.declarations.resolve(Parser.localParameterType(argument), argument.span, own)];
		var inferred = AstFunctions.isInferred(signature.result);
		var result = inferred ? variable(session, 'the result of "${signature.name}"', signature.span)
			: session.declarations.resolve(signature.result, signature.span, own);
		var flags = ArgumentFlags.ofArguments(signature.arguments);
		semantic = TFunction(arguments, result, flags);
		physicalResult = inferred ? variable(session, 'the closure result of "${signature.name}"', signature.span)
			: eraseType(result, owner, erased);
		physical = TFunction([for (index in 0...arguments.length)
			eraseType(DefaultArguments.dispatchType(signature.arguments[index], arguments[index], session.relations),
				owner, erased)],
			physicalResult, flags);
	}

	public function finish(result:CompilerType, elaboration:GenericElaboration):Void {
		if (AstFunctions.isInferred(signature.result))
			Monomorphs.close(physicalResult, elaboration.type(result));
		semantic = Monomorphs.resolve(semantic);
	}

	public function instantiate(substitutions:Map<String, CompilerType>,
			relations:TypeRelations):CompilerType
		return switch GenericElaboration.substitute(semantic, [owner], substitutions) {
			case TFunction(arguments, result, flags):
				TFunction([for (index in 0...arguments.length)
					DefaultArguments.dispatchType(signature.arguments[index], arguments[index], relations)], result,
					flags);
			default:
				throw new InternalError("Generic local without a function type");
		};

	static function eraseType(type:CompilerType, owner:String, erased:Map<String, CompilerType>):CompilerType
		return GenericElaboration.substitute(type, [owner], erased);

	static function requiredType(map:Map<String, CompilerType>, name:String):CompilerType {
		var value = map.get(name);
		if (value == null)
			throw new InternalError('Missing type parameter "$name"');
		return value;
	}

	public static function variable(session:TypingSession, origin:String, span:SourceSpan):CompilerType
		return session.monomorphs.create(origin, span) ?? TDynamic;
}
