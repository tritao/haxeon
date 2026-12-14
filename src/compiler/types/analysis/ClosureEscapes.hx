package compiler.types.analysis;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.ArgumentFlags;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;

/** Where a closure that should not outlive a call is kept, and how. */
typedef ClosureEscape = {
	final how:String;
	final span:SourceSpan;
}

/**
 * A parameter `ClosureEscapes` checks: its local, its name as written, and where it is declared. `contract` names the
 * method it stands for when only that method forbids keeping it, its own package letting it escape by default
 * (`DeclarationIndex.contractBorrowed`).
 */
typedef CheckedParameter = {
	final local:TypedLocal;
	final name:String;
	final span:SourceSpan;
	final ?contract:String;
}

/** A function value `ClosureEscapes` follows: a local, or a capture of the lambda the body is, by its environment field. */
enum TrackedValue {
	TrackedLocal(local:TypedLocal);
	TrackedCapture(field:String);
}

/** Something recorded per tracked value: locals by their local, captures by their field. */
@:nullSafety(Strict)
final class Tracked<T> {
	// Most bodies track no capture, and many no local, so each table is made with its first entry.
	var locals:Null<Map<TypedLocal, T>> = null;
	var captures:Null<Map<String, T>> = null;

	public function new() {}

	public function local(local:TypedLocal):Null<T> {
		var table = locals;
		return table == null ? null : table.get(local);
	}

	public function capture(field:String):Null<T> {
		var table = captures;
		return table == null ? null : table.get(field);
	}

	public function hasLocal(local:TypedLocal):Bool {
		var table = locals;
		return table != null && table.exists(local);
	}

	public function hasCapture(field:String):Bool {
		var table = captures;
		return table != null && table.exists(field);
	}

	public function setLocal(local:TypedLocal, item:T):Void {
		var table = locals;
		if (table == null)
			table = locals = [];
		table.set(local, item);
	}

	public function setCapture(field:String, item:T):Void {
		var table = captures;
		if (table == null)
			table = captures = [];
		table.set(field, item);
	}

	public function get(value:TrackedValue):Null<T>
		return switch value {
			case TrackedLocal(local): this.local(local);
			case TrackedCapture(field): capture(field);
		};

	public function set(value:TrackedValue, item:T):Void
		switch value {
			case TrackedLocal(local): setLocal(local, item);
			case TrackedCapture(field): setCapture(field, item);
		}

	public function exists(value:TrackedValue):Bool
		return switch value {
			case TrackedLocal(local): hasLocal(local);
			case TrackedCapture(field): hasCapture(field);
		};

	public function isEmpty():Bool
		return locals == null && captures == null;

	/** The values recorded, locals first. */
	public function keys():Array<TrackedValue> {
		var result:Array<TrackedValue> = [], ownLocals = locals, ownCaptures = captures;
		if (ownLocals != null)
			for (local in ownLocals.keys())
				result.push(TrackedLocal(local));
		if (ownCaptures != null)
			for (field in ownCaptures.keys())
				result.push(TrackedCapture(field));
		return result;
	}
}

/**
 * What a body does with the function values it must not keep (ADR 0015): its function-typed parameters not marked
 * `@:escaping`, or, in a lambda, the variables it captures from such parameters. A body may call such a value, compare it with
 * null, pass it to a parameter that does not keep it either (an argument the typer recorded as borrowed when it resolved the
 * call: `TypingContext.borrowedArguments`), or capture it in a lambda that is itself so passed and does no more with it. Any
 * other use keeps it: storing, returning, throwing, binding it to a local, converting it, passing it where it may be kept,
 * or capturing it in a lambda that may outlive the call.
 *
 * The analysis runs on a body as the typer builds it, before any pass maps it, so the borrowed arguments are the nodes it
 * meets. A lambda's own analysis is summarized for the body that writes it (`TypingContext.lambdaKeeps`): which of its captures
 * it keeps.
 */
@:nullSafety(Strict)
class ClosureEscapes {
	final tracked:Tracked<Bool>;
	final borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>;
	final lambdaKeeps:Map<String, Map<String, ClosureEscape>>;
	final found = new Tracked<ClosureEscape>();

	function new(tracked:Tracked<Bool>, borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>,
			lambdaKeeps:Map<String, Map<String, ClosureEscape>>) {
		this.tracked = tracked;
		this.borrowed = borrowed;
		this.lambdaKeeps = lambdaKeeps;
	}

	/**
	 * Whether a parameter of type `type` declared with `flag` (`ArgumentFlags`) may not be kept: a function type, neither
	 * nullable, optional nor `@:escaping`.
	 */
	public static function isBorrowedParameter(type:CompilerType, flag:Int):Bool
		return (flag & (ArgumentFlags.OPTIONAL | ArgumentFlags.ESCAPING)) == 0
			&& Monomorphs.follow(type).match(TFunction(_, _, _));

	/**
	 * The first use that keeps each of the `tracked` values in `statements`: a local (`TLocal`) or a capture (`TCaptured`). A
	 * value the body does not keep is absent.
	 */
	static function uses(statements:Array<TypedStatement>, tracked:Tracked<Bool>,
			borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>,
			lambdaKeeps:Map<String, Map<String, ClosureEscape>>):Tracked<ClosureEscape> {
		var locals = localFunctions(statements);
		if (locals.isEmpty()) {
			var analysis = new ClosureEscapes(tracked, borrowed, lambdaKeeps);
			analysis.statements(statements);
			return analysis.found;
		}
		// A local function the body only calls (`function step() ...; step()`) outlives the call no more than an argument passed
		// to a parameter that does not keep it, so its lambda is borrowed too. Whether it is only called is found with every local
		// function assumed so, dropping each that is kept until none is: a function that calls itself, or two that call each
		// other, are only called if nothing else keeps them.
		var assumed = new haxe.ds.ObjectMap<TypedExpression, Bool>(),
			all = new Tracked<Bool>(),
			declared = locals.keys();
		for (value in borrowed.keys())
			assumed.set(value, true);
		for (value in tracked.keys())
			all.set(value, true);
		for (value in declared) {
			for (lambda in locals.get(value) ?? [])
				assumed.set(lambda, true);
			all.set(value, true);
		}
		while (true) {
			var analysis = new ClosureEscapes(all, assumed, lambdaKeeps), dropped = false;
			analysis.statements(statements);
			for (value in declared)
				if (analysis.found.exists(value))
					for (lambda in locals.get(value) ?? [])
						if (assumed.remove(lambda))
							dropped = true;
			if (!dropped) {
				var found = new Tracked<ClosureEscape>();
				for (value in analysis.found.keys())
					if (tracked.exists(value)) {
						var escape = analysis.found.get(value);
						if (escape != null)
							found.set(value, escape);
					}
				return found;
			}
		}
	}

	/**
	 * The local functions a body declares, with the lambdas bound to each: where it is declared, or assigned after,
	 * as a function that calls itself is.
	 */
	static function localFunctions(statements:Array<TypedStatement>):Tracked<Array<TypedExpression>> {
		var finder = new LocalFunctionFinder();
		finder.statements(statements);
		return finder.locals;
	}

	/**
	 * Fails (`E1034`) at the first use of each of `parameters` that keeps it, all of them in one error, and returns which of `captured` (a lambda's
	 * captures, by field) the body keeps, for `TypingContext.lambdaKeeps`. `declared` says the parameters are written in a
	 * declaration, where the warning's fix marks them `@:escaping`; a lambda's take that mark from the function type it is
	 * written for.
	 */
	public static function check(statements:Array<TypedStatement>, parameters:Array<CheckedParameter>,
			captured:Array<String>,
			borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>, lambdaKeeps:Map<String, Map<String, ClosureEscape>>,
			declared:Bool):Map<String, ClosureEscape> {
		var tracked = new Tracked<Bool>();
		for (parameter in parameters)
			tracked.setLocal(parameter.local, true);
		for (field in captured)
			tracked.setCapture(field, true);
		var keeps:Map<String, ClosureEscape> = [];
		if (tracked.isEmpty())
			return keeps;
		var found = uses(statements, tracked, borrowed, lambdaKeeps), kept:Array<Diagnostic> = [];
		for (parameter in parameters) {
			var escape = found.local(parameter.local);
			if (escape == null)
				continue;
			var at = new SourceSpan(parameter.span.file, parameter.span.start, parameter.span.start),
				contract = parameter.contract;
			if (contract != null) {
				// Marking it would not help: the method it stands for does not let it keep the argument.
				kept.push(new Diagnostic(DiagnosticCode.ESCAPING_CLOSURE,
					'Closure parameter "${parameter.name}" ${escape.how}, but "$contract", which this method stands for, does not let it keep it',
					escape.span, Error));
				continue;
			}
			kept.push(new Diagnostic(DiagnosticCode.ESCAPING_CLOSURE,
				'Closure parameter "${parameter.name}" ${escape.how}, but it is not marked @:escaping', escape.span,
				Error,
				declared ? [{
					id: "escaping-closure",
					title: 'Mark "${parameter.name}" @:escaping',
					edits: [{span: at, replacement: "@:" + compiler.syntax.AstPredicates.ESCAPING_METADATA + " "}]
				}] : null));
		}
		if (kept.length > 0)
			throw new CompileError(kept[0], kept.slice(1));
		for (field in captured) {
			var escape = found.capture(field);
			if (escape != null)
				keeps.set(field, escape);
		}
		return keeps;
	}

	/** The argument a call passes, without the conversions coercion wraps around it: what `borrowedArguments` records. */
	public static function core(value:TypedExpression):TypedExpression
		return switch value.expression {
			case TCast(inner), TAbiCast(inner), TNullableWrap(inner), TParameterConversion(inner, _),
				TParameterOperation(Represented(_), [inner]): core(inner);
			case TBlockExpression(statements, result):
				var bound = boundValue(statements, result);
				bound == null ? value : core(bound);
			default: value;
		};

	/**
	 * The value a block binds to a temporary and then reads, as a lambda with a declared result is
	 * (`Parser.localFunctionType`); null for any other block.
	 */
	static function boundValue(statements:Array<TypedStatement>, result:TypedExpression):Null<TypedExpression> {
		if (statements.length != 1)
			return null;
		return switch statements[0] {
			case TVar(name, initializer, _):
				switch result.expression {
					case TLocal(local) if (local.text == name.text): initializer;
					default: null;
				}
			default: null;
		};
	}

	function keep(value:TrackedValue, how:String, span:SourceSpan):Void
		if (!found.exists(value))
			found.set(value, {how: how, span: span});

	/** The tracked value `value` reads, or null. */
	function trackedName(value:TypedExpression):Null<TrackedValue>
		return switch core(value).expression {
			case TLocal(local) if (tracked.hasLocal(local)): TrackedLocal(local);
			case TCaptured(field) if (tracked.hasCapture(field)): TrackedCapture(field);
			default: null;
		};

	function statements(items:Array<TypedStatement>):Void
		for (item in items)
			statement(item);

	function statement(item:TypedStatement):Void {
		var kept:Null<{value:TypedExpression, how:String}> = switch item {
			case TVar(_, value, _), TAssign(_, value, _), TCapturedAssign(_, value, _): {
				value: value,
				how: "is bound to a local"
			};
			case TFieldAssign(_, _, value, _), TStaticFieldAssign(_, _, value, _), TIndexAssign(_, _, value, _),
				TMapAssign(_, _, value, _): {value: value, how: "is stored"};
			case TReturn(value, _): {value: value, how: "is returned"};
			case TThrow(value, _): {value: value, how: "is thrown"};
			default: null;
		}
		// A value the typer recorded as borrowed is only called where it is bound: an argument lowered through a temporary.
		if (kept != null && !borrowed.exists(core(kept.value))) {
			var name = trackedName(kept.value);
			if (name != null) {
				keep(name, kept.how, kept.value.span);
				switch item {
					case TFieldAssign(object, _, _, _): expression(object);
					case TIndexAssign(array, index, _, _): expression(array);
						expression(index);
					case TMapAssign(map, key, _, _): expression(map);
						expression(key);
					default:
				}
				return;
			}
		}
		TypedChildren.ofStatement(item, expression, statements);
	}

	function arguments(items:Array<TypedExpression>):Void
		for (item in items) {
			var name = trackedName(item);
			if (name == null)
				expression(item);
			else if (!borrowed.exists(core(item)))
				keep(name, "is passed to a parameter that may keep it", item.span);
		}

	function expression(value:TypedExpression):Void
		switch value.expression {
			case TLocal(_), TCaptured(_):
				var name = trackedName(value);
				if (name != null && !borrowed.exists(value))
					keep(name, "is used as a value", value.span);
			case TClosureCall(callee, items):
				if (trackedName(callee) == null)
					expression(callee);
				arguments(items);
			case TCall(_, items), TCNativeCall(_, items), TSuperCall(_, items), TNew(_, items, _),
				TEnumConstruct(_, _, items):
				arguments(items);
			case TMethodCall(object, _, items), TCollectionCall(object, _, items):
				expression(object);
				arguments(items);
			case TEqual(left, right):
				// A null check reads no more than whether there is a value.
				if (trackedName(left) == null)
					expression(left);
				if (trackedName(right) == null)
					expression(right);
			case TArrayPush(array, item), TArrayUnshift(array, item):
				var name = trackedName(item);
				if (name != null) {
					expression(array);
					keep(name, "is stored", item.span);
				} else
					TypedChildren.ofExpression(value.expression, expression, statements);
			case TToDynamic(inner), TToInterface(inner, _):
				var name = trackedName(inner);
				if (name != null)
					keep(name, "is converted to Dynamic or an interface", inner.span);
				else
					TypedChildren.ofExpression(value.expression, expression, statements);
			case TLambda(name, _, captures):
				lambda(value, name, captures);
			default:
				TypedChildren.ofExpression(value.expression, expression, statements);
		}

	function lambda(value:TypedExpression, name:String, captures:Array<TypedCapture>):Void
		for (capture in captures) {
			var source = switch capture.source {
				case CaptureLocal(local), CaptureCellLocal(local, _):
					tracked.hasLocal(local) ? TrackedLocal(local) : null;
				case CaptureEnvironmentField(field), CaptureCellEnvironmentField(field, _):
					tracked.hasCapture(field) ? TrackedCapture(field) : null;
				case CaptureExpression(inner):
					var inside = trackedName(inner);
					if (inside == null)
						expression(inner);
					inside;
				case CaptureReceiver: null;
			}
			if (source == null)
				continue;
			if (!borrowed.exists(value)) {
				keep(source, "is captured by a closure that may outlive the call", value.span);
				continue;
			}
			var keeps = lambdaKeeps.get(name);
			if (keeps == null)
				keep(source, "is captured by a closure that may keep it", value.span);
			else {
				var inner = keeps.get(capture.field);
				if (inner != null)
					keep(source, "is captured by a closure where it " + inner.how, inner.span);
			}
		}
}

/**
 * Finds the local functions a body declares, with the lambdas bound to each (`ClosureEscapes.localFunctions`). Its visits are
 * bound once, so walking a body makes no closure per node.
 */
@:nullSafety(Strict)
private class LocalFunctionFinder {
	public final locals = new Tracked<Array<TypedExpression>>();

	var visitExpression:TypedExpression->Void = _ -> {};
	var visitStatements:Array<TypedStatement>->Void = _ -> {};

	public function new() {
		visitExpression = expression;
		visitStatements = statements;
	}

	public function statements(items:Array<TypedStatement>):Void
		for (item in items)
			switch item {
				case TVar(local, value, _),
					TAssign(local, value, _) if (ClosureEscapes.core(value).expression.match(TLambda(_, _, _))):
					declareLambda(TrackedLocal(local), value);
				case TCapturedAssign(name, value, _) if (ClosureEscapes.core(value).expression.match(TLambda(_, _, _))):
					declareLambda(TrackedCapture(name), value);
				default:
					TypedChildren.ofStatement(item, visitExpression, visitStatements);
			}

	function expression(value:TypedExpression):Void
		TypedChildren.ofExpression(value.expression, visitExpression, visitStatements);

	function declareLambda(name:TrackedValue, value:TypedExpression):Void {
		var lambdas = locals.get(name);
		if (lambdas == null)
			locals.set(name, lambdas = []);
		lambdas.push(ClosureEscapes.core(value));
	}
}
