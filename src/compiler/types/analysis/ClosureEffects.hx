package compiler.types.analysis;

import compiler.types.analysis.Scope.LocalBinding;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;
import compiler.types.analysis.BindingWalker.BindingKind;
import compiler.types.analysis.Scope.LocalFunction;

/**
 * What calling a closure can do to the locals of the function that created it: the outer variables its body
 * assigns, and whether it can run code this analysis cannot see.
 *
 * The typer forgets what it knew about a captured variable that is written somewhere whenever a closure is called,
 * because the call may assign it. When the closure called is known, a literal lambda called in place or a local
 * function that is never reassigned, only the variables its body (and the known local functions it reaches) assign
 * can change, so only those need forgetting. Anything else it might run leaves the effect `unknown`: a call through
 * a value of function type, a method or field call that may hold a closure, or a function-typed local it hands on.
 *
 * Only closures created in this function can assign its locals, so a function-typed parameter adds nothing
 * directly. Impure top-level calls may invoke an escaped closure. Closures that escape through objects are as
 * invisible here as they are to any other call the typer makes.
 */
/** What `ClosureEffects` asks of the typer about the names a walked body uses. */
interface ClosureNames {
	/** The outer local a free name of the walked body refers to at a position, resolved in a scope; null when it names none. */
	function outerLocal(name:String, span:SourceSpan, scope:Scope):Null<LocalBinding>;

	/** Whether a call of the function `name` is known to assign nothing. */
	function isPureCall(name:String):Bool;
}

@:nullSafety(Strict)
class ClosureEffects extends BindingWalker {
	/** Source names of the outer variables the closure may assign. */
	public final writes:Map<String, Bool> = [];

	/** Whether the closure may run something whose writes are not known, so every captured variable must be forgotten. */
	public var unknown(default, null):Bool = false;

	final scope:Scope;
	final visited:Array<LocalFunction>;
	final names:ClosureNames;
	final lambdaDeclarations:Map<Int, Bool> = [];

	/**
	 * `scope` is where the closure's free names resolve: the scope it was created in. `visited` holds the local
	 * functions already analysed, so a recursive one is analysed once.
	 */
	public static function of(arguments:Array<AstArgument>, body:Array<AstStatement>, scope:Scope, names:ClosureNames,
			?visited:Array<LocalFunction>):ClosureEffects {
		var effects = new ClosureEffects(scope, names, visited == null ? [] : visited);
		effects.lambdaDepth = 1;
		effects.walkFunction(arguments, body);
		return effects;
	}

	function new(scope:Scope, names:ClosureNames, visited:Array<LocalFunction>) {
		super();
		this.scope = scope;
		this.names = names;
		this.visited = visited;
	}

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		switch initializer {
			case Lambda(_, _, _, _):
				lambdaDeclarations.set(declaration, true);
			default:
		}
	}

	override function written(name:String, declaration:Int, span:SourceSpan):Void {
		if (declaration == BindingWalker.NONE)
			writes.set(BindingWalker.rootOf(name), true);
		else if (lambdaDeclarations.exists(declaration))
			// A local function assigned a different function value is no longer the lambda it was declared with.
			unknown = true;
	}

	/** A call of a plain name: a local function value, or a top-level function that may invoke an escaped closure. */
	override function callee(name:String, declaration:Int, span:SourceSpan):Void {
		if (declaration != BindingWalker.NONE) {
			// Declared inside the closure: its own lambda body is walked where it is declared, and anything
			// else (a parameter, a local holding a value) may be any function.
			if (!lambdaDeclarations.exists(declaration))
				unknown = true;
			return;
		}
		var outer = names.outerLocal(name, span, scope);
		if (outer != null)
			followLocal(outer);
		else if (!names.isPureCall(name))
			unknown = true;
	}

	/** `local.member(...)` is a method call or a call of a function stored in a field; either may run a closure. */
	override function memberCall(root:String, declaration:Int, name:String, dot:Int, span:SourceSpan):Void {
		if (declaration != BindingWalker.NONE || names.outerLocal(root, span, scope) != null || !names.isPureCall(name))
			unknown = true;
	}

	/** A local function mentioned without being called can still be called by whatever receives it. */
	override function used(name:String, declaration:Int, span:SourceSpan):Void {
		if (declaration != BindingWalker.NONE || name.indexOf(".") >= 0)
			return;
		var outer = names.outerLocal(name, span, scope);
		if (outer == null)
			return;
		var declared = scope.declaredTypeOf(outer);
		if (outer.localFunction != null)
			followLocal(outer);
		else if (holdsFunction(declared))
			unknown = true;
	}

	override function expression(value:AstExpression):Void {
		switch value {
			case MethodCall(_, _, _, _):
				unknown = true;
			case ClosureCall(target, _, _):
				switch target {
					case Lambda(_, _, _, _):
					case Variable(name, span) if (name.indexOf(".") < 0): callee(name, resolve(name), span);
					default: unknown = true;
				}
			default:
		}
		descend(value);
	}

	/** Adds what the known local function `outer` is does, or marks the effect unknown when it is not one. */
	function followLocal(outer:LocalBinding):Void {
		var known = outer.localFunction;
		if (known == null) {
			unknown = true;
			return;
		}
		if (visited.indexOf(known) >= 0)
			return;
		visited.push(known);
		var inner = ClosureEffects.of(known.arguments, known.body, known.declaredIn == null ? scope : known.declaredIn,
			names, visited);
		for (written in inner.writes.keys())
			writes.set(written, true);
		if (inner.unknown)
			unknown = true;
	}

	static function holdsFunction(type:CompilerType):Bool
		return switch type {
			case TFunction(_, _, _): true;
			case TNullable(element), TArray(element): holdsFunction(element);
			case TMap(key, value): holdsFunction(key) || holdsFunction(value);
			default: false;
		};
}
