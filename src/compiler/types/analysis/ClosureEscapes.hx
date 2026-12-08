package compiler.types.analysis;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedStatement;

/** Where a closure that should not outlive a call is kept, and how. */
typedef ClosureEscape = {
	final how:String;
	final span:SourceSpan;
}

/**
 * A parameter `ClosureEscapes` checks: its local's id, its name as written, and where it is declared. `contract` names the
 * method it stands for when only that method forbids keeping it, its own package letting it escape by default
 * (`DeclarationIndex.contractBorrowed`).
 */
typedef CheckedParameter = {
	final id:String;
	final name:String;
	final span:SourceSpan;
	final ?contract:String;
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
class ClosureEscapes {
	final tracked:Map<String, Bool>;
	final borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>;
	final lambdaKeeps:Map<String, Map<String, ClosureEscape>>;
	final found:Map<String, ClosureEscape> = [];

	function new(tracked:Map<String, Bool>, borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>,
			lambdaKeeps:Map<String, Map<String, ClosureEscape>>) {
		this.tracked = tracked;
		this.borrowed = borrowed;
		this.lambdaKeeps = lambdaKeeps;
	}

	/**
	 * Whether a parameter of type `type` declared with `flag` (`FunctionTypes`) may not be kept: a function type, neither
	 * nullable, optional nor `@:escaping`.
	 */
	public static function isBorrowedParameter(type:CompilerType, flag:Int):Bool
		return (flag & (FunctionTypes.OPTIONAL | FunctionTypes.ESCAPING)) == 0
			&& Monomorphs.follow(type).match(TFunction(_, _, _));

	/**
	 * The first use that keeps each of the `tracked` names in `statements`, by name: a local (`TLocal`) or a capture
	 * (`TCaptured`) of that name. A name the body does not keep is absent.
	 */
	public static function uses(statements:Array<TypedStatement>, tracked:Map<String, Bool>,
			borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>,
			lambdaKeeps:Map<String, Map<String, ClosureEscape>>):Map<String, ClosureEscape> {
		var locals = localFunctions(statements);
		if (!locals.iterator().hasNext()) {
			var analysis = new ClosureEscapes(tracked, borrowed, lambdaKeeps);
			analysis.statements(statements);
			return analysis.found;
		}
		// A local function the body only calls (`function step() ...; step()`) outlives the call no more than an argument passed
		// to a parameter that does not keep it, so its lambda is borrowed too. Whether it is only called is found with every local
		// function assumed so, dropping each that is kept until none is: a function that calls itself, or two that call each
		// other, are only called if nothing else keeps them.
		var assumed = new haxe.ds.ObjectMap<TypedExpression, Bool>(), all = tracked.copy();
		for (value in borrowed.keys())
			assumed.set(value, true);
		for (name => lambdas in locals) {
			for (lambda in lambdas)
				assumed.set(lambda, true);
			all.set(name, true);
		}
		while (true) {
			var analysis = new ClosureEscapes(all, assumed, lambdaKeeps), dropped = false;
			analysis.statements(statements);
			for (name => lambdas in locals)
				if (analysis.found.exists(name))
					for (lambda in lambdas)
						if (assumed.remove(lambda))
							dropped = true;
			if (!dropped) {
				var found:Map<String, ClosureEscape> = [];
				for (name => escape in analysis.found)
					if (tracked.exists(name))
						found.set(name, escape);
				return found;
			}
		}
	}

	/**
	 * The local functions a body declares, by name, with the lambdas bound to each: where it is declared, or assigned after,
	 * as a function that calls itself is.
	 */
	static function localFunctions(statements:Array<TypedStatement>):Map<String, Array<TypedExpression>> {
		var locals:Map<String, Array<TypedExpression>> = [];
		declaredIn(statements, locals);
		return locals;
	}

	static function declaredIn(items:Array<TypedStatement>, locals:Map<String, Array<TypedExpression>>):Void
		for (item in items)
			switch item {
				case TVar(local, value, _),
					TAssign(local, value, _) if (core(value).expression.match(TLambda(_, _, _))):
					declareLambda(local.text, value, locals);
				case TCapturedAssign(name, value, _) if (core(value).expression.match(TLambda(_, _, _))):
					declareLambda(name, value, locals);
				default:
					TypedChildren.ofStatement(item, value -> declaredWithin(value, locals),
						nested -> declaredIn(nested, locals));
			}

	static function declareLambda(name:String, value:TypedExpression, locals:Map<String, Array<TypedExpression>>):Void {
		var lambdas = locals.get(name);
		if (lambdas == null)
			locals.set(name, lambdas = []);
		lambdas.push(core(value));
	}

	static function declaredWithin(value:TypedExpression, locals:Map<String, Array<TypedExpression>>):Void
		TypedChildren.ofExpression(value.expression, inner -> declaredWithin(inner, locals),
			nested -> declaredIn(nested, locals));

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
		var tracked:Map<String, Bool> = [];
		for (parameter in parameters)
			tracked.set(parameter.id, true);
		for (name in captured)
			tracked.set(name, true);
		var keeps:Map<String, ClosureEscape> = [];
		if (!tracked.iterator().hasNext())
			return keeps;
		var found = uses(statements, tracked, borrowed, lambdaKeeps), kept:Array<Diagnostic> = [];
		for (parameter in parameters) {
			var escape = found.get(parameter.id);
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
		for (name in captured) {
			var escape = found.get(name);
			if (escape != null)
				keeps.set(name, escape);
		}
		return keeps;
	}

	/** The argument a call passes, without the conversions coercion wraps around it: what `borrowedArguments` records. */
	public static function core(value:TypedExpression):TypedExpression
		return switch value.expression {
			case TCast(inner), TAbiCast(inner), TNullableWrap(inner), TParameterConversion(inner, _): core(inner);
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

	function keep(name:String, how:String, span:SourceSpan):Void
		if (!found.exists(name))
			found.set(name, {how: how, span: span});

	function trackedName(value:TypedExpression):Null<String>
		return switch core(value).expression {
			case TLocal(local) if (tracked.exists(local.text)): local.text;
			case TCaptured(name) if (tracked.exists(name)): name;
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
			case TLocal(_), TCaptured(_) if (trackedName(value) != null):
				if (!borrowed.exists(value))
					keep(trackedName(value), "is used as a value", value.span);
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
			case TArrayPush(array, item), TArrayUnshift(array, item) if (trackedName(item) != null):
				expression(array);
				keep(trackedName(item), "is stored", item.span);
			case TToDynamic(inner), TToInterface(inner, _) if (trackedName(inner) != null):
				keep(trackedName(inner), "is converted to Dynamic or an interface", inner.span);
			case TLambda(name, _, captures):
				lambda(value, name, captures);
			default:
				TypedChildren.ofExpression(value.expression, expression, statements);
		}

	function lambda(value:TypedExpression, name:String, captures:Array<TypedCapture>):Void
		for (capture in captures) {
			var source = switch capture.source {
				case CaptureLocal(local), CaptureCellLocal(local, _): tracked.exists(local.text) ? local.text : null;
				case CaptureEnvironmentField(binding), CaptureCellEnvironmentField(binding, _):
					tracked.exists(binding) ? binding : null;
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
