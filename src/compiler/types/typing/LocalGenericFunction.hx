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
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.calls.DefaultArguments;

typedef LocalLambdaParts = {
	name:String,
	environment:Null<String>,
	captures:Array<TypedCapture>,
	type:CompilerType,
	span:SourceSpan
}

/** A lexical generic signature and the closure variants owned by its declaration. */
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
	final variantLambdas:Array<Null<LocalLambdaParts>> = [];
	var familyBinding:Null<TypedLocal> = null;

	/** Whether the family's variants are pushed (`initializeId`): none can be added. */
	var closed = false;
	var compileVariant:Null<(Map<String, CompilerType>, CompilerType, String) -> LocalLambdaParts> = null;

	/**
	 * Emits the statements declaring the family `binding` of the closure variants into `b`, first `closure`, the generic one;
	 * `compileVariant` types the variant for a set of type arguments. Its variants are pushed when the declaring body's frame is
	 * settled: a use typed before then, or settled with it, can still ask for one (`valueId`).
	 */
	public function initializeId(session:TypingSession, b:TypedBodyBuilder, binding:TypedLocal,
			closure:LocalLambdaParts,
			@:escaping compileVariant:(Map<String, CompilerType>, CompilerType, String) -> LocalLambdaParts):Void {
		this.familyBinding = binding;
		this.compileVariant = compileVariant;
		var span = signature.span;
		variantLambdas.push(closure);
		var pushesId = session.monomorphs.settledValueId(b, TInt, span, () -> {
			closed = true;
			var snapshot = variantLambdas.copy();
			return tb -> {
				var mark = tb.markStmts();
				for (parts in snapshot) {
					if (parts == null)
						tb.pushStmt(tb.emitExpressionStmtId(tb.emitIntLiteral(0, TInt, span), span));
					else {
						var famId = tb.emitLocal(binding, TArray(TDynamic), span),
							lamId = tb.emitLambda(parts.name, parts.environment, parts.captures, parts.type,
								parts.span),
							pushId = tb.emitExprDirect(KArrayPush, TInt, span, famId,
								tb.emitToDynamicId(lamId, span), 0);
						tb.pushStmt(tb.emitExpressionStmtId(pushId, span));
					}
				}
				return tb.emitBlockSince(mark, tb.emitIntLiteral(0, TInt, span), TInt, span);
			};
		});
		b.pushStmt(b.emitVarId(binding, b.emitArrayLiteralIds(0, 0, TArray(TDynamic), span), span));
		b.pushStmt(b.emitExpressionStmtId(pushesId, span));
	}

	/** Select the closure after inference fixes its ABI, including types fixed by later statements. */
	public function valueId(session:TypingSession, b:TypedBodyBuilder, familyId:TypedExprId,
			substitutions:Map<String, CompilerType>, type:CompilerType):TypedExprId {
		if (compileVariant == null) {
			var span = b.exprSpanAt(familyId);
			return session.representation.boundaryCastId(b,
				b.emitAbiCastId(b.emitIndexIds(familyId, b.emitIntLiteral(0, TInt, span), TDynamic, span), physical,
				span),
				type);
		}
		var familySpan = b.exprSpanAt(familyId),
			familyType = b.exprTypeAt(familyId),
			emitFamily:TypedBodyBuilder->TypedExprId = switch b.exprKindAt(familyId) {
				case KLocal:
					var loc = b.localAt(b.exprArg0At(familyId)),
						stable = b.exprStableFlowAt(familyId);
					tb -> tb.emitLocal(loc, familyType, familySpan, stable);
				case KCaptured:
					var capName = b.stringAt(b.exprArg0At(familyId)),
						stable = b.exprStableFlowAt(familyId),
						storage = b.exprStorageTypeAt(familyId);
					tb -> {
						var id = tb.emitCaptured(capName, familyType, familySpan, stable);
						if (storage != null)
							tb.attachExprExtra(id, TypedExprId.NONE, storage);
						id;
					};
				default:
					throw new InternalError("Expected local or captured family for local generic function");
			};
		var context = session.currentContext;
		return session.monomorphs.knownValueId(b, type, familySpan,
			known -> session.withLexicalContext(context,
			() -> selectedEmitter(session, emitFamily, familySpan, substitutions, known)));
	}

	/**
	 * Resolves the closure of the family for `substitutions`, as `type`, returning an emitter for `TypedBodyBuilder`.
	 * Where the type arguments name the enclosing body's type parameters, the variant is the elaboration pass's to select.
	 */
	function selectedEmitter(session:TypingSession, @:escaping emitFamily:TypedBodyBuilder->TypedExprId,
			span:SourceSpan, substitutions:Map<String, CompilerType>,
			type:CompilerType):TypedBodyBuilder->TypedExprId {
				var actuals = [
					for (parameter in parameters)
						session.monomorphs.closeReached(requiredType(substitutions, parameter))
				];
				if (!Lambda.exists(actuals, TypeRepresentation.mentionsTypeParameter)) {
					var resolved = resolveCallee(session, substitutions);
					return tb -> session.representation.boundaryCastId(tb,
						tb.emitAbiCastId(tb.emitIndexIds(emitFamily(tb), tb.emitIntLiteral(resolved.index, TInt, span),
						TDynamic, span), resolved.type, span),
						type);
				}
				return tb -> session.representId(tb, [type].concat(actuals), [emitFamily(tb)], Converts, type, span,
					(eb, types, valueIds) -> {
						var represented = substitutions.copy();
						for (index in 0...parameters.length)
							represented.set(parameters[index], types[index + 1]);
						var resolved = resolveCallee(session, represented),
							vSpan = eb.exprSpanAt(valueIds[0]);
						return session.representation.boundaryCastId(eb,
							eb.emitAbiCastId(eb.emitIndexIds(valueIds[0],
							eb.emitIntLiteral(resolved.index, TInt, vSpan),
							TDynamic, vSpan), resolved.type, vSpan),
							types[0]);
					});
			}

	function resolveCallee(session:TypingSession,
			substitutions:Map<String, CompilerType>):{
				index:Int,
				type:CompilerType
			} {
		var type = physical, index = 0;
		var concrete = substitutions.copy();
		var actuals = [
			for (parameter in parameters)
				session.monomorphs.closeReached(requiredType(concrete, parameter))
		];
		for (i in 0...parameters.length)
			concrete.set(parameters[i], actuals[i]);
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
					index = variantLambdas.length;
					variants.set(key, index);
					// Reserve the slot before typing the body so recursive calls find the same variant.
					variantLambdas.push(null);
					variantLambdas[index] = compile(concrete, type, key);
				} else
					index = existing;
			}
		}
		return {index: index, type: type};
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
