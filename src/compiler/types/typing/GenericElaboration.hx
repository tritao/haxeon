package compiler.types.typing;

import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.ParameterConversionKind;
import compiler.types.TypedAst.ParameterDecision;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedTypeMap;

/**
 * The elaboration pass of docs/design/GENERIC_TYPING_ONCE.md, stage 2: a body typed with its own type parameters made into the
 * code of one representation of them. Each type parameter is replaced by what the representation substitutes for it, and each
 * conversion the typer recorded where a type parameter meets another type (`TParameterConversion`) is made as typing the body
 * with the substituted types makes it, carrying the conversion it stands for (`TypedExpression.parameterSource`).
 *
 * It runs in the typing context of the function it makes, so what a conversion asks for (a helper, an adapter) is named and
 * recorded as typing that function would. A body is typed once, under its declaration's name (`GenericBody`): a function of
 * another name made from it gets its names (`BodyRename`), and its decisions are made in its own contexts. A generic class's
 * erased methods, each owner specialization's and each specialization of a generic function, abstract member or enum method
 * are made by it (ADR 0032).
 */
@:nullSafety(Strict)
class GenericElaboration extends TypedTypeMap {
	final owners:Array<String>;
	final substitutions:Map<String, CompilerType>;
	final typer:BodyTyping;

	/** The names the body's typing gave after its declaration, given after the function made; null where that is the same. */
	var rename:Null<BodyRename> = null;

	/** The context a decision the body's typing left (`ParameterDecision.context`) is made in; null for its own. */
	var contexts:Null<TypingContext->TypingContext> = null;

	/**
	 * The elaboration of the type parameters of `owners` (a class, or a function and its owner) as `substitutions` gives them, by
	 * name; `typer` makes each conversion and operation for the substituted types, as typing them does.
	 */
	public function new(owners:Array<String>, substitutions:Map<String, CompilerType>, typer:BodyTyping) {
		this.owners = owners;
		this.substitutions = substitutions;
		this.typer = typer;
		super(type -> substitute(type, owners, substitutions));
	}

	/**
	 * Makes the function `rename.to` of a body typed as `rename.from`: its names are renamed, and each decision is made in the
	 * context `contexts` gives for the one the body's typing left it in.
	 */
	public function forFunction(rename:Null<BodyRename>, @:escaping contexts:TypingContext->TypingContext):Void {
		this.rename = rename;
		this.contexts = contexts;
	}

	override public function name(value:String):String {
		var renamed = rename;
		return renamed == null ? value : renamed.name(value);
	}

	override public function local(value:compiler.types.TypedAst.TypedLocal):compiler.types.TypedAst.TypedLocal {
		var renamed = rename;
		return renamed == null ? value : renamed.local(value);
	}

	override function isStructuralMap():Bool
		return true;

	override public function expression(item:TypedExpression):TypedExpression
		return switch item.expression {
			case TParameterConversion(value, conversionKind): conversion(item, expression(value), conversionKind);
			case TParameterOperation(GenericCall(call), [view]):
				var substituted = call.mapTypes(type),
					arguments = switch view.expression {
						case TCall(_, values): values;
						default: throw new compiler.core.InternalError("A generic call's view is not a call");
					};
				// A call that still names a type parameter is an enclosing elaboration's to make (a local generic function's in a
				// generic body).
				mentionsParameter(substituted)
					|| substituted.hasReceiver && TypeRepresentation.mentionsTypeParameter(type(arguments[0].type))
					? new TypedExpression(TParameterOperation(GenericCall(substituted), [expression(view)]),
					type(item.type), item.span)
					: expression(typer.elaborateGenericCall(call, arguments, item.span, type));
			case TCall(name, arguments) if (StringTools.startsWith(name, TypingSession.PARAMETER_NAME_PREFIX)):
				super.expression(withKind(item, TCall(typer.elaborateName(name, type), arguments)));
			case TFunctionRef(name) if (StringTools.startsWith(name, TypingSession.PARAMETER_NAME_PREFIX)):
				super.expression(withKind(item, TFunctionRef(typer.elaborateName(name, type))));
			case TParameterOperation(Represented(decision), [view]):
				var mapped = decision.mapTypes(type);
				// A decision that still depends on a type parameter is an enclosing elaboration's to make.
				Lambda.exists(mapped.types, TypeRepresentation.mentionsTypeParameter)
					? new TypedExpression(TParameterOperation(Represented(mapped), [expression(view)]), type(item.type),
					item.span)
					: expression(typer.elaborateDecision(madeIn(decision),
					ParameterDecision.values(decision.shape, view),
					type));
			case TParameterOperation(operation, arguments):
				typer.elaborateOperation(switch operation {
					case LayoutQuery(kind, queried, field): LayoutQuery(kind, type(queried), field);
					case BytesStruct(name, queried): BytesStruct(name, type(queried));
					default: operation;
				}, [for (argument in arguments) expression(argument)], item.span);
			default: super.expression(item);
		};

	/** `decision`, made in the context of the function this makes (`contexts`). */
	function madeIn(decision:ParameterDecision):ParameterDecision {
		var map = contexts;
		if (map == null)
			return decision;
		var context = map(decision.context);
		return context == decision.context ? decision : new ParameterDecision(decision.types, context, decision.shape,
			decision.make);
	}

	static function withKind(item:TypedExpression, kind:compiler.types.TypedAst.TypedExpressionKind):TypedExpression
		return new TypedExpression(kind, item.type, item.span, item.stableFlowValue, item.mapKeySource,
			item.storageType, item.semanticReference, item.parameterSource, item.nonNullCast);

	function conversion(item:TypedExpression, value:TypedExpression, kind:ParameterConversionKind):TypedExpression {
		var source = switch item.expression {
			case TParameterConversion(original, _): original.type;
			default: item.type;
		};
		var made = switch kind {
			case Coerce: typer.coerce(value, type(item.type), "a generic body's conversion");
			case Boundary: typer.elaborateBoundary(value, type(item.type));
			case Cast: typer.elaborateCast(value, type(item.type), item.span,
				Monomorphs.follow(source).match(TDynamic));
			case Bind: typer.elaborateBinding(value, type(item.type));
		};
		if (made == value)
			return made;
		// The conversion keeps what it made, a cast's null check too (ADR 0041), and gains where it came from.
		return new TypedExpression(made.expression, made.type, made.span, made.stableFlowValue, made.mapKeySource,
			made.storageType, made.semanticReference,
			{source: source, target: item.type, substitutions: substitutions}, made.nonNullCast);
	}

	static function mentionsParameter(call:compiler.types.TypedAst.ParameterGenericCall):Bool {
		for (type in call.substitutions)
			if (TypeRepresentation.mentionsTypeParameter(type))
				return true;
		for (type in call.concrete)
			if (TypeRepresentation.mentionsTypeParameter(type))
				return true;
		return false;
	}

	/** `type` with each type parameter of `owners` replaced by its representation in `substitutions`.
	 * With null owners, inferred declarations substitute by name across owners and leave inference variables intact. */
	public static function substitute(type:CompilerType, owners:Null<Array<String>>,
			substitutions:Map<String, CompilerType>):CompilerType {
		switch type {
			case TInt | TInt64 | TBool | TFloat | TString | TBytes | THlBytes | TDynamic | TNativeAbstract(_)
				| TNativeScalar(_) | TNever | TRange | TVoid | TNull:
				return type;
			case TInstance(_, _, arguments) if (arguments.length == 0):
				return type;
			default:
		}
		var replaced = new ParameterSubstitution(owners, substitutions).withinOrNull(type);
		return replaced == null ? type : replaced;
	}
}

/**
 * One substitution of a body's own type parameters (`GenericElaboration`), through every type that can hold them: a structure's
 * fields too (an `Iterator<T>` is `{hasNext, next():T}`), as the typer resolves the structure at the substituted types. A
 * structure is rebuilt only when a field mentions a substituted parameter; one that contains itself is rebuilt once, its fields
 * reaching the rebuilt structure.
 */
@:nullSafety(Strict)
private class ParameterSubstitution {
	final owners:Null<Array<String>>;
	final substitutions:Map<String, CompilerType>;

	/** The structures being rebuilt, by their fields, with what they are rebuilt as and whether their own fields reached them. */
	var structures:Null<Array<{from:Array<compiler.types.Type.AnonymousField>, to:CompilerType,
		reentered:Bool}>> = null;

	public function new(owners:Null<Array<String>>, substitutions:Map<String, CompilerType>) {
		this.owners = owners;
		this.substitutions = substitutions;
	}

	public function within(type:CompilerType):CompilerType {
		var replaced = withinOrNull(type);
		return replaced == null ? type : replaced;
	}

	public function withinOrNull(type:CompilerType):Null<CompilerType> {
		return switch type {
			case TMonomorph(_) if (owners != null && !compiler.types.Monomorphs.isUnbound(type)):
				within(compiler.types.Monomorphs.follow(type));
			case TTypeParameter(owner, name) if (owners == null || owners.indexOf(owner.name) >= 0):
				substitutions.get(name);
			// `Null<T>` at a nullable `T` is that type, as resolving `Null<Null<Item>>` gives `Null<Item>`.
			case TNullable(element):
				var next = withinOrNull(element);
				next == null ? null : CompilerTypes.nullable(next);
			case TArray(element):
				var next = withinOrNull(element);
				next == null ? null : CompilerTypes.array(next);
			case TIterator(element):
				var next = withinOrNull(element);
				next == null ? null : CompilerTypes.iterator(next);
			case TMap(key, value):
				var nextKey = withinOrNull(key);
				var nextValue = withinOrNull(value);
				nextKey == null && nextValue == null ? null : CompilerTypes.map(nextKey == null ? key : nextKey,
					nextValue == null ? value : nextValue);
			case TKeyPath(root, value, writable):
				var nextRoot = withinOrNull(root);
				var nextValue = withinOrNull(value);
				nextRoot == null && nextValue == null ? null : TKeyPath(nextRoot == null ? root : nextRoot,
					nextValue == null ? value : nextValue, writable);
			case TFunction(arguments, result, flags):
				var nextArgs = eachOrNull(arguments);
				var nextResult = withinOrNull(result);
				nextArgs == null && nextResult == null ? null : CompilerTypes.fn(nextArgs == null
					? arguments : nextArgs, nextResult == null ? result : nextResult, flags);
			case TInstance(kind, name, arguments):
				if (arguments.length == 0)
					null;
				else {
					var nextArgs = eachOrNull(arguments);
					nextArgs == null ? null : CompilerTypes.instance(kind, name, nextArgs);
				}
			case TAbstract(name, arguments, representation):
				var nextArgs = arguments.length == 0 ? null : eachOrNull(arguments);
				var nextRep = withinOrNull(representation);
				nextArgs == null && nextRep == null ? null : CompilerTypes.abstractType(name,
					nextArgs == null ? arguments : nextArgs, nextRep == null ? representation : nextRep);
			case TAnonymous(name, fields):
				structureOrNull(type, name, fields);
			default: null;
		};
	}

	function eachOrNull(types:Array<CompilerType>):Null<Array<CompilerType>> {
		var copied:Null<Array<CompilerType>> = null;
		for (index in 0...types.length) {
			var next = withinOrNull(types[index]);
			if (next != null) {
				if (copied == null)
					copied = types.copy();
				copied[index] = next;
			}
		}
		return copied;
	}

	function structureOrNull(type:CompilerType, name:String,
			fields:Array<compiler.types.Type.AnonymousField>):Null<CompilerType> {
		var active = structures;
		if (active != null)
			for (entry in active)
				if (entry.from == fields) {
					entry.reentered = true;
					return entry.to;
				}
		if (!mentions(type, []))
			return null;
		if (active == null) {
			active = [];
			structures = active;
		}
		var made:Array<compiler.types.Type.AnonymousField> = [];
		var result = TAnonymous(name, made), entry = {from: fields, to: result, reentered: false};
		active.push(entry);
		for (field in fields)
			made.push({
				name: field.name,
				type: within(field.type),
				optional: field.optional,
				isFinal: field.isFinal
			});
		active.remove(entry);
		// A structure named after its fields is named after the substituted ones, as the typer names it at those types; one its own
		// fields reach keeps its name, which they hold.
		return !entry.reentered && compiler.semantic.SemanticSignature.isAnonymousName(name)
			? TAnonymous(compiler.semantic.SemanticSignature.anonymousTypeName(made), made) : result;
	}

	/** Whether `type` mentions a type parameter this substitution replaces; `visiting` holds the structures it is inside. */
	function mentions(type:CompilerType, visiting:Array<Array<compiler.types.Type.AnonymousField>>):Bool {
		return switch type {
			case TTypeParameter(owner, name): (owners == null || owners.indexOf(owner.name) >= 0)
				&& substitutions.exists(name);
			case TNullable(element), TArray(element), TIterator(element): mentions(element, visiting);
			case TMap(key, value), TKeyPath(key, value, _): mentions(key, visiting) || mentions(value, visiting);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					if (mentions(argument, visiting))
						return true;
				mentions(result, visiting);
			case TInstance(_, _, arguments):
				for (argument in arguments)
					if (mentions(argument, visiting))
						return true;
				false;
			case TAbstract(_, arguments, representation):
				for (argument in arguments)
					if (mentions(argument, visiting))
						return true;
				mentions(representation, visiting);
			case TAnonymous(_, fields):
				if (visiting.indexOf(fields) >= 0)
					return false;
				visiting.push(fields);
				var found = false;
				for (field in fields)
					if (mentions(field.type, visiting)) {
						found = true;
						break;
					}
				visiting.pop();
				found;
			default: false;
		};
	}
}
