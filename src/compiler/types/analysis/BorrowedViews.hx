package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstMetadata;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody;

/**
 * Which types are borrowed views (docs/design/BORROWED_VIEWS.md): structs and abstracts declared `@:borrowedView`, whose values
 * reach memory another value owns, and so may live on the stack only. One per typing session, as its answers are remembered.
 *
 * Asking reads no fact: code that has a value of a type has read the type's shape, metadata included, to know how it is held.
 */
class BorrowedViews {
	/** The metadata name, as `@:borrowedView` is parsed. */
	public static inline final METADATA = "borrowedView";

	final declarations:DeclarationIndex;

	/** The answers so far, by the declaration's symbol. */
	final known:SymbolMap<Bool> = new SymbolMap<Bool>();

	public function new(declarations:DeclarationIndex)
		this.declarations = declarations;

	public static function has(metadata:Null<Array<AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == METADATA)
					return true;
		return false;
	}

	/** Whether `type` is a borrowed view, or a nullable one. */
	public function isView(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TInstance(NominalKind.Class, declaration, _): declared(declaration, false);
			case TAbstract(declaration, _, _): declared(declaration, true);
			case TNullable(element): isView(element);
			default: false;
		};

	/**
	 * Whether a value of `type` holds a borrowed view in something else: an array, a map, a structure, an enum's or a class's type
	 * argument. A function type only takes or gives one, so it holds none.
	 */
	public function holdsView(type:CompilerType):Bool
		return holdsWithin(type, null);

	/** Whether `type` is a borrowed view or holds one: what no field, global or enum case may be. */
	public inline function mentionsView(type:CompilerType):Bool
		return isView(type) || holdsView(type);

	function holdsWithin(type:CompilerType, explored:Null<Array<Array<AnonymousField>>>):Bool
		return switch Monomorphs.follow(type) {
			case TNullable(element): holdsWithin(element, explored);
			case TArray(element), TIterator(element): isView(element) || holdsWithin(element, explored);
			case TMap(key, value), TKeyPath(key, value, _):
				isView(key) || isView(value) || holdsWithin(key, explored) || holdsWithin(value, explored);
			case TInstance(_, _, arguments), TAbstract(_, arguments, _):
				var found = false;
				for (argument in arguments)
					if (!found && (isView(argument) || holdsWithin(argument, explored)))
						found = true;
				found;
			case TAnonymous(_, fields):
				// A structure can contain itself: a repeat adds nothing.
				var walked = explored ?? [], found = false;
				if (walked.indexOf(fields) < 0) {
					walked.push(fields);
					for (field in fields)
						if (!found && (isView(field.type) || holdsWithin(field.type, walked)))
							found = true;
				}
				found;
			default: false;
		};

	function declared(declaration:DeclarationId, isAbstract:Bool):Bool {
		var symbol = declaration.symbol, answer = known.get(symbol);
		if (answer != null)
			return answer;
		var metadata:Null<Array<AstMetadata>>;
		// A declaration not known yet is asked for again.
		if (isAbstract) {
			var found = declarations.abstracts.entryById(symbol);
			if (found == null)
				return false;
			metadata = found.metadata;
		} else {
			var found = declarations.classes.entryById(symbol);
			if (found == null)
				return false;
			metadata = found.metadata;
		}
		var result = has(metadata);
		known.set(symbol, result);
		return result;
	}

	/** Fails (`E1037`) for a use of `type`, a view or what holds one, that would keep it: `how` says which. */
	public static function fail(type:CompilerType, how:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.BORROWED_VIEW_ESCAPE,
			'"${compiler.semantic.SemanticSignature.display(type)}" $how: a borrowed view reads memory another value owns, so it stays in locals, arguments and results',
			span));

	/**
	 * Fails (`E1037`) where a function's or a lambda's `body`, as typed, would let a borrowed view outlive the memory it reads: held in
	 * something else, converted to `Dynamic` or an interface, thrown, captured by a closure that is not only borrowed, or returned
	 * or assigned past the `scoped` binding it was made from. `borrowedIds` are the arguments the typer recorded as borrowed.
	 *
	 * A body no type of which is or holds a view, which nearly every body is, is only asked for its types.
	 */
	public function check(body:TypedBody, arguments:Array<TypedArgument>, result:CompilerType,
			borrowedIds:Null<Array<Int>>, span:SourceSpan):Void {
		var found = false;
		for (argument in arguments)
			if (holdsView(argument.type))
				fail(argument.type, "is held by an argument", span);
		if (holdsView(result))
			fail(result, "is held by the result", span);
		for (type in body.types)
			if (mentionsView(type)) {
				found = true;
				break;
			}
		if (!found)
			return;
		var borrowed = new haxe.ds.ObjectMap<TypedExpression, Bool>();
		new BorrowedViewEscapes(this, borrowed).run(borrowedIds == null
			? body.decode() : body.decodeWithBorrowed(borrowedIds, borrowed));
	}
}

/** A `scoped var`: its name, and how many blocks deep it is declared, for what may not outlive it. */
private typedef ScopedOwner = {
	final name:String;
	final depth:Int;
}

/** The walk of one body that uses borrowed views (`BorrowedViews.check`). */
private class BorrowedViewEscapes {
	final views:BorrowedViews;
	final borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>;

	/** The body's scoped bindings. */
	final owners:Map<TypedLocal, ScopedOwner> = [];

	/** The scoped binding each view local reads from, the innermost when there are several. */
	final origins:Map<TypedLocal, ScopedOwner> = [];

	/** How many blocks deep each local is declared. */
	final depths:Map<TypedLocal, Int> = [];

	var depth = 0;

	/** Whether the last pass of `bind` learned of an origin. */
	var bound = false;

	public function new(views:BorrowedViews, borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>) {
		this.views = views;
		this.borrowed = borrowed;
	}

	public function run(statements:Array<TypedStatement>):Void {
		declare(statements);
		if (!compiler.core.Maps.isEmpty(owners))
			do {
				bound = false;
				bind(statements);
			} while (bound);
		block(statements);
	}

	/** Records where each local is declared, and which are scoped: a scoped binding is followed by the cleanup that disposes of it. */
	function declare(items:Array<TypedStatement>):Void {
		depth++;
		for (item in items) {
			switch item {
				case TDeclare(local, _, _), TVar(local, _, _): depths.set(local, depth);
				case TDefer(body, _, true):
					var local = disposed(body);
					if (local != null)
						owners.set(local, {
							name: LostStructChanges.displayName(local),
							depth: depths.get(local) ?? depth
						});
				default:
			}
			TypedChildren.ofStatement(item, declareWithin, declare);
		}
		depth--;
	}

	function declareWithin(value:TypedExpression):Void
		switch value.expression {
			// A lambda's body is a function of its own, checked by itself.
			case TLambda(_, _, _):
			default: TypedChildren.ofExpression(value.expression, declareWithin, declare);
		}

	/** The local a scoped binding's cleanup disposes of. */
	static function disposed(body:Array<TypedStatement>):Null<TypedLocal> {
		var found:Null<TypedLocal> = null,
			expression:(TypedExpression) -> Void = _ -> {},
			statements:(Array<TypedStatement>) -> Void = _ -> {};
		expression = value -> switch value.expression {
			case TLocal(local):
				if (found == null)
					found = local;
			default: TypedChildren.ofExpression(value.expression, expression, statements);
		};
		statements = items -> for (item in items)
			TypedChildren.ofStatement(item, expression, statements);
		statements(body);
		return found;
	}

	/** Gives each local assigned a view the scoped binding the view reads from, until no more are found. */
	function bind(items:Array<TypedStatement>):Void
		for (item in items) {
			switch item {
				case TVar(local, value, _), TAssign(local, value, _) if (views.isView(value.type)):
					var origin = originOf(value), known = origins.get(local);
					if (origin != null && (known == null || known.depth < origin.depth)) {
						origins.set(local, origin);
						bound = true;
					}
				default:
			}
			TypedChildren.ofStatement(item, bindWithin, bind);
		}

	function bindWithin(value:TypedExpression):Void
		switch value.expression {
			case TLambda(_, _, _):
			default: TypedChildren.ofExpression(value.expression, bindWithin, bind);
		}

	/**
	 * The innermost scoped binding the view `value` may read from, or null: what makes a view may read whatever memory its operands
	 * reach, and one with no reference in it, such as a length, reaches none.
	 */
	function originOf(value:TypedExpression):Null<ScopedOwner> {
		var found:Null<ScopedOwner> = null;
		function take(origin:Null<ScopedOwner>):Void {
			var current = found;
			if (origin != null && (current == null || current.depth < origin.depth))
				found = origin;
		}
		var visit:(TypedExpression) -> Void = _ -> {};
		visit = inner -> switch Monomorphs.follow(inner.type) {
			case TInt | TInt64 | TFloat | TBool | TString | TNativeScalar(_):
			default:
				switch inner.expression {
					case TLocal(local):
						take(owners.get(local));
						take(origins.get(local));
					case TConditional(_, whenTrue, whenFalse):
						visit(whenTrue);
						visit(whenFalse);
					case TBlockExpression(statements, result):
						// The temporaries a call is made through are locals the result reads.
						for (statement in statements)
							switch statement {
								case TVar(_, initializer, _): visit(initializer);
								default:
							}
						visit(result);
					case TLambda(_, _, _):
					default: TypedChildren.ofExpression(inner.expression, visit, _ -> {});
				}
		};
		visit(value);
		return found;
	}

	function block(items:Array<TypedStatement>):Void
		for (item in items)
			statement(item);

	function statement(item:TypedStatement):Void {
		switch item {
			case TDeclare(_, type, span) if (views.holdsView(type)):
				BorrowedViews.fail(type, "is stored in a container", span);
			case TThrow(value, _) if (views.isView(value.type)):
				BorrowedViews.fail(value.type, "is thrown", value.span);
			case TReturn(value, _) if (views.isView(value.type)):
				var origin = originOf(value);
				if (origin != null)
					BorrowedViews.fail(value.type, 'is returned past the scoped binding "${origin.name}" it reads',
						value.span);
			case TAssign(local, value, _) if (views.isView(value.type)):
				var origin = originOf(value), declared = depths.get(local);
				// An argument or a loop's local has no declaration here: it outlives any block's binding.
				if (origin != null && (declared == null || declared < origin.depth))
					BorrowedViews.fail(value.type,
						'is assigned to a variable that outlives the scoped binding "${origin.name}" it reads',
						value.span);
			case TCapturedAssign(_, value, _) if (views.isView(value.type)):
				var origin = originOf(value);
				if (origin != null)
					BorrowedViews.fail(value.type,
						'is assigned to a variable that outlives the scoped binding "${origin.name}" it reads',
						value.span);
			default:
		}
		TypedChildren.ofStatement(item, expression, block);
	}

	function expression(value:TypedExpression):Void {
		if (views.holdsView(value.type))
			BorrowedViews.fail(value.type, "is stored in a container", value.span);
		switch value.expression {
			case TToDynamic(inner), TToInterface(inner, _), TEnumDynamicBox(inner, _) if (views.isView(inner.type)):
				BorrowedViews.fail(inner.type, "is converted to Dynamic or an interface", inner.span);
			case TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _) if (views.isView(inner.type) && isDynamic(value.type)):
				BorrowedViews.fail(inner.type, "is converted to Dynamic or an interface", inner.span);
			case TThrowExpression(inner) if (views.isView(inner.type)):
				BorrowedViews.fail(inner.type, "is thrown", inner.span);
			case TBlockExpression(statements, result) if (views.isView(result.type)):
				var origin = originOf(result);
				if (origin != null && declares(statements, origin))
					BorrowedViews.fail(result.type,
						'is the result of a block that ends the scoped binding "${origin.name}" it reads', result.span);
			case TLambda(_, _, captures) if (!borrowed.exists(value)):
				for (capture in captures)
					if (views.isView(capture.type))
						BorrowedViews.fail(capture.type, "is captured by a closure that may outlive it", value.span);
			default:
		}
		TypedChildren.ofExpression(value.expression, expression, block);
	}

	static function isDynamic(type:CompilerType):Bool
		return Monomorphs.follow(type).match(TDynamic | TInstance(NominalKind.Interface, _, _));

	/** Whether `owner` is declared directly in `statements`. */
	function declares(statements:Array<TypedStatement>, owner:ScopedOwner):Bool {
		for (statement in statements)
			switch statement {
				case TVar(local, _, _) if (owners.get(local) == owner):
					return true;
				default:
			}
		return false;
	}
}
