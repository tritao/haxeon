package compiler.types.analysis;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.ParameterOperation;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.analysis.ClosureEscapes.CheckedParameter;
import compiler.types.analysis.ClosureEscapes.ClosureEscape;
import compiler.types.analysis.ClosureEscapes.Tracked;
import compiler.types.analysis.ClosureEscapes.TrackedValue;

/**
 * What a body does with the spans it only borrows (ADR 0029 decision 8): its `@:scoped` parameters, or, in a lambda, the spans
 * it captures. A scoped span's memory lives only as long as the call that lent it, so the body may read it (`get`, `length`,
 * `at`, `toArray`), slice it, compare it, bind it to a local of its own, pass it to another `@:scoped` parameter (an argument
 * the typer recorded as borrowed: `TypingContext.borrowedArguments`), and capture it in a lambda that is itself only borrowed and
 * keeps nothing. Any other use could keep it past the call: returning, storing or throwing it, assigning it to a variable of an
 * enclosing function, converting it to `Dynamic` or an interface, calling a method on it, passing it where it may be kept, or
 * capturing it in a lambda that may outlive the call.
 *
 * What is scoped flows: a local given a scoped span is scoped wherever it is read, and a call that passes a scoped span to a
 * `@:scoped` parameter and returns a span (`slice`) returns one over the same memory, scoped as long as the argument. The
 * `RawPtr` a span reads from (`base`, `at`) and a span built from it are unchecked, as every `RawPtr` is.
 *
 * As `ClosureEscapes`, it runs on a body as the typer builds it, and a lambda's analysis is summarized for the body that writes
 * it (`TypingContext.lambdaKeeps`): which of its captures it keeps.
 */
class ScopedSpans {
	/** Each tracked value, with the parameter or capture it borrows from, which an error names. */
	final tracked:Tracked<TrackedValue>;

	final borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>;
	final lambdaKeeps:Map<String, Map<String, ClosureEscape>>;
	final isSpan:(CompilerType) -> Bool;
	final found = new Tracked<ClosureEscape>();

	function new(tracked:Tracked<TrackedValue>, borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>,
			lambdaKeeps:Map<String, Map<String, ClosureEscape>>, @:escaping isSpan:(CompilerType) -> Bool) {
		this.tracked = tracked;
		this.borrowed = borrowed;
		this.lambdaKeeps = lambdaKeeps;
		this.isSpan = isSpan;
	}

	/**
	 * Fails (`E1036`) at the first use of each of `parameters` that may keep it, all of them in one error, and returns which of
	 * `captured` (a lambda's span captures, by field) the body keeps, for `TypingContext.lambdaKeeps`. `isSpan` says whether a
	 * type is a span, to know which calls return one.
	 */
	public static function check(statements:Array<TypedStatement>, parameters:Array<CheckedParameter>,
			captured:Array<String>, borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>,
			lambdaKeeps:Map<String, Map<String, ClosureEscape>>,
			@:escaping isSpan:(CompilerType) -> Bool):Map<String, ClosureEscape> {
		var tracked = new Tracked<TrackedValue>();
		for (parameter in parameters)
			tracked.setLocal(parameter.local, TrackedLocal(parameter.local));
		for (field in captured)
			tracked.setCapture(field, TrackedCapture(field));
		var keeps:Map<String, ClosureEscape> = [];
		if (tracked.isEmpty())
			return keeps;
		var analysis = new ScopedSpans(tracked, borrowed, lambdaKeeps, isSpan);
		analysis.bindLocals(statements);
		analysis.statements(statements);
		var kept:Array<Diagnostic> = [];
		for (parameter in parameters) {
			var escape = analysis.found.local(parameter.local);
			if (escape != null)
				kept.push(new Diagnostic(DiagnosticCode.SCOPED_SPAN_ESCAPE,
					'Scoped span "${parameter.name}" ${escape.how}, but it is borrowed only for the call', escape.span,
					Error));
		}
		if (kept.length > 0)
			throw new CompileError(kept[0], kept.slice(1));
		for (field in captured) {
			var escape = analysis.found.capture(field);
			if (escape != null)
				keeps.set(field, escape);
		}
		return keeps;
	}

	/**
	 * Tracks every local the body gives a scoped span, with the value it borrows from, until no more are found: a local assigned
	 * after it is read, or from another such local, is scoped wherever it is read.
	 */
	function bindLocals(items:Array<TypedStatement>):Void {
		do {
			bound = false;
			bindIn(items);
		} while (bound);
	}

	/** Whether the last pass of `bindLocals` tracked another local. */
	var bound = false;

	function bindIn(items:Array<TypedStatement>):Void
		for (item in items) {
			switch item {
				case TVar(local, value, _), TAssign(local, value, _) if (!tracked.hasLocal(local)):
					var origin = source(value);
					if (origin != null) {
						tracked.setLocal(local, origin);
						bound = true;
					}
				default:
			}
			TypedChildren.ofStatement(item, bindWithin, bindIn);
		}

	function bindWithin(value:TypedExpression):Void
		switch value.expression {
			// A lambda's body is a function of its own, checked by itself.
			case TLambda(_, _, _):
			default: TypedChildren.ofExpression(value.expression, bindWithin, bindIn);
		}

	/** The parameter or capture a scoped span `value` borrows from, or null when `value` is not one. */
	function source(value:TypedExpression):Null<TrackedValue> {
		var inner = ClosureEscapes.core(value);
		return switch inner.expression {
			case TLocal(local): tracked.local(local);
			case TCaptured(field): tracked.capture(field);
			case TConditional(_, whenTrue, whenFalse): source(whenTrue) ?? source(whenFalse);
			case TBlockExpression(_, result): source(result);
			case TSwitchExpression(_, cases, fallback):
				var found:Null<TrackedValue> = null;
				for (item in cases)
					if (found == null)
						found = source(item.result);
				found ?? (fallback == null ? null : source(fallback));
			// A span returned by a call that borrows a scoped span may be over the same memory.
			case TCall(_, items), TCNativeCall(_, items), TSuperCall(_, items), TMethodCall(_, _, items),
				TClosureCall(_, items) if (isSpan(inner.type)):
				var found:Null<TrackedValue> = null;
				for (item in items)
					if (found == null && borrowed.exists(ClosureEscapes.core(item)))
						found = source(item);
				found;
			default: null;
		};
	}

	function keep(value:TypedExpression, how:String, span:SourceSpan):Void {
		var origin = source(value);
		if (origin != null && !found.exists(origin))
			found.set(origin, {how: how, span: span});
	}

	/** `value` goes where it may be kept, `how`: kept when it is scoped. Its parts are checked as usual. */
	function sink(value:TypedExpression, how:String):Void {
		keep(value, how, value.span);
		flow(value);
	}

	function statements(items:Array<TypedStatement>):Void
		for (item in items)
			statement(item);

	function statement(item:TypedStatement):Void
		switch item {
			// A local given a scoped span is tracked itself (`bindLocals`), and a value computed only to be dropped keeps nothing.
			case TVar(_, value, _), TAssign(_, value, _), TExpression(value, _):
				flow(value);
			case TCapturedAssign(_, value, _):
				sink(value, "is assigned to a variable of an enclosing function");
			case TFieldAssign(object, _, value, _):
				expression(object);
				sink(value, "is stored");
			case TStaticFieldAssign(_, _, value, _):
				sink(value, "is stored");
			case TIndexAssign(array, index, value, _), TMapAssign(array, index, value, _):
				expression(array);
				expression(index);
				sink(value, "is stored");
			case TReturn(value, _):
				sink(value, "is returned");
			case TThrow(value, _):
				sink(value, "is thrown");
			default:
				TypedChildren.ofStatement(item, expression, statements);
		}

	/** `value` where a scoped span may be: bound to a local, dropped, compared, read from, or passed to a borrowing parameter. */
	function flow(value:TypedExpression):Void
		switch value.expression {
			case TCast(inner), TAbiCast(inner), TNullableWrap(inner), TParameterConversion(inner, _),
				TParameterOperation(Represented(_), [inner]):
				flow(inner);
			case TConditional(condition, whenTrue, whenFalse):
				expression(condition);
				flow(whenTrue);
				flow(whenFalse);
			case TBlockExpression(items, result):
				statements(items);
				flow(result);
			case TSwitchExpression(subject, cases, fallback):
				expression(subject);
				for (item in cases) {
					for (arm in item.arms)
						expression(arm.value);
					flow(item.result);
				}
				if (fallback != null)
					flow(fallback);
			default:
				parts(value);
		}

	/** `value` where a scoped span is not expected: any it is, is used in a way that may keep it. */
	function expression(value:TypedExpression):Void {
		if (source(value) != null) {
			keep(value, "is used as a value", value.span);
			flow(value);
			return;
		}
		parts(value);
	}

	/** The parts of `value`, checked by what each does with a scoped span. */
	function parts(value:TypedExpression):Void
		switch value.expression {
			case TLocal(_), TCaptured(_):
			// A field read takes nothing from the span but the field.
			case TField(object, _):
				flow(object);
			// A span element read (`Span.get`), expanded by the typer.
			case TCall(name,
				items) if (name == compiler.types.typing.calls.RawMemoryCalls.SPAN_ELEMENT && items.length > 0):
				flow(items[0]);
				for (index in 1...items.length)
					expression(items[index]);
			case TParameterOperation(ParameterOperation.SpanElement, items) if (items.length > 0):
				flow(items[0]);
				for (index in 1...items.length)
					expression(items[index]);
			case TCall(_, items), TCNativeCall(_, items), TSuperCall(_, items):
				arguments(items);
			case TMethodCall(object, _, items), TCollectionCall(object, _, items):
				sink(object, "is the receiver of a method that may keep it");
				arguments(items);
			case TClosureCall(callee, items):
				expression(callee);
				arguments(items);
			case TNew(_, items, _), TEnumConstruct(_, _, items), TArrayLiteral(items), TTuple(items):
				for (item in items)
					sink(item, "is stored");
			case TObjectLiteral(_, fields, _):
				for (field in fields)
					sink(field.value, "is stored");
			case TMapLiteral(entries):
				for (entry in entries) {
					sink(entry.key, "is stored");
					sink(entry.value, "is stored");
				}
			case TArrayPush(array, item), TArrayUnshift(array, item):
				expression(array);
				sink(item, "is stored");
			case TToDynamic(inner), TToInterface(inner, _):
				sink(inner, "is converted to Dynamic or an interface");
			case TEqual(left, right):
				// An identity or null comparison reads no more than whether it is that span.
				flow(left);
				flow(right);
			case TLambda(name, _, captures):
				lambda(value, name, captures);
			default:
				TypedChildren.ofExpression(value.expression, expression, statements);
		}

	function arguments(items:Array<TypedExpression>):Void
		for (item in items)
			if (borrowed.exists(ClosureEscapes.core(item)))
				flow(item);
			else
				sink(item, "is passed to a parameter that may keep it");

	function lambda(value:TypedExpression, name:String, captures:Array<TypedCapture>):Void
		for (capture in captures) {
			var origin = switch capture.source {
				case CaptureLocal(local), CaptureCellLocal(local, _): tracked.local(local);
				case CaptureEnvironmentField(field), CaptureCellEnvironmentField(field, _): tracked.capture(field);
				case CaptureExpression(inner):
					var inside = source(inner);
					if (inside == null)
						expression(inner);
					inside;
				case CaptureReceiver, CaptureUnset: null;
			}
			if (origin == null || found.exists(origin))
				continue;
			if (!borrowed.exists(value)) {
				found.set(origin, {how: "is captured by a closure that may outlive the call", span: value.span});
				continue;
			}
			var keeps = lambdaKeeps.get(name);
			var inner = keeps == null ? null : keeps.get(capture.field);
			if (keeps == null)
				found.set(origin, {how: "is captured by a closure that may keep it", span: value.span});
			else if (inner != null)
				found.set(origin, {how: "is captured by a closure where it " + inner.how, span: inner.span});
		}
}
