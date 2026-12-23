package compiler.types.typing.switches;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstObjectField;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstSwitchCase;
import compiler.syntax.Ast.AstSwitchExpressionCase;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.ScopeMetadata;
import compiler.syntax.Ast.TemporaryNumbers;

/**
 * An extractor, `expression => pattern`, and the name that captures the value it reads (`name = expression => pattern`). The
 * locals the rewrite declares for it, `_` and the name, are declared at the spans the resolver gives them (`BindingWalker`):
 * the extractor's and the capture's. A type test, `name is Type`, is one that reads the value itself when it is a `test`.
 */
typedef ExtractorParts = {
	final name:Null<String>;
	final nameSpan:Null<SourceSpan>;
	final expression:AstExpression;
	final pattern:AstExpression;
	final span:SourceSpan;
	final test:Null<AstType>;
}

/**
 * The first step of a switch with extractors: the cases `first` to `end` (exclusive) share one extractor, evaluated once on
 * `extracted` (the subject, or the part of it a nested extractor reads), and match its value against their `inner` patterns. A
 * nested extractor is matched under `outer`, the case's pattern with the extractor replaced by the variable that holds the part.
 */
typedef ExtractorStep = {
	final declarations:Array<AstStatement>;
	final subject:AstExpression;
	final first:Int;
	final end:Int;
	final expression:AstExpression;
	final extracted:AstExpression;
	final outer:Null<AstExpression>;
	final inner:Array<ExtractorParts>;
	final span:SourceSpan;
}

/** Where a part of a case pattern stands: the pattern itself, a constructor's argument or an array's element. */
enum PatternParent {
	Root;
	Payload;
	ArrayElement;
}

/**
 * Haxe's extractor patterns, `case expression => pattern:`, as the nested switches Haxe's matcher makes of them.
 *
 * A whole case: the cases before the first extractor match the subject as they are; that extractor's expression, with `_` the
 * subject, is evaluated once, when no earlier case matched, for it and the extractor cases right after it that share its
 * expression (Haxe evaluates such a shared extractor once), whose patterns match its value; the cases after them match the subject
 * again when none of those did. So `case _.length => 3:` matches an array of three, and `case parse(_) => Some(value):` binds what
 * `parse` returns.
 *
 * A nested extractor (`case Some(_.length => 3):`, `case [_ * 2 => 4, _]:`, `case {name: _.length => 3}:`) reads the part of the
 * subject it stands for: the case matches the subject with a variable in its place (`Some(part)`), and then the value of the
 * expression, with `_` that part, against the extractor's pattern. Consecutive cases that differ only in that pattern share the
 * evaluation, as Haxe's matcher shares it. When the pattern can fail, the cases after the run match the subject again; when it
 * cannot (`_`, a name), the case covers what its outer pattern covers, as in Haxe. A case with several nested extractors is
 * matched from its last one out, so they are evaluated in source order, each once the ones before it matched.
 *
 * The expression reads the subject as `_`: it is evaluated in a block that declares `_` as the subject, held in a variable when
 * it is not one already (a tuple's elements each in its own). `name = expression => pattern` binds what it reads to `name` in the
 * case's guard and body.
 *
 * A type test, `case name is Type:`, whole or nested, is a step of its own: `if (value is Type)`, with `name` the value as a
 * `Type` in the guard and body, else the cases after it. A null is of no type, so it goes on to those too.
 */
class ExtractorPatterns {
	/** Whether a case of the switch has an extractor or a type test, as the whole case or in its pattern. */
	public static function present(values:Array<AstExpression>):Bool {
		for (value in values)
			if (contains(nestedPatterns(value, Root)))
				return true;
		return false;
	}

	/**
	 * `pattern` with each part a switch of its own matches as the extractor of that part, `_ => part`: a structure pattern below
	 * a constructor or an array (`case Some({name: n}):`, `case [{x: 0}]:`), and an array pattern in an array (`case [[1, x]]:`,
	 * an element of a tuple). That switch has the part as its whole subject, where a structure is a structure switch
	 * (`StructurePatterns`) and an array an array switch. A structure at the root or in a structure's field is the structure
	 * switch's, and an array below a constructor its payload's.
	 */
	static function nestedPatterns(pattern:AstExpression, parent:PatternParent):AstExpression
		return switch pattern {
			case ObjectLiteral(_, span) if (parent != Root):
				Extractor(Variable("_", span), pattern, span);
			case ArrayLiteral(_, span) if (parent == ArrayElement):
				Extractor(Variable("_", span), nestedPatterns(pattern, Root), span);
			// A captured part becomes a named extractor, `name = _ => part`, which binds the part to the name.
			case Capture(name, inner, span):
				Capture(name, nestedPatterns(inner, parent), span);
			case Call(name, arguments, span, reference):
				Call(name, [for (argument in arguments) nestedPatterns(argument, Payload)], span, reference);
			case MethodCall(object, name, arguments, span):
				MethodCall(object, name, [for (argument in arguments) nestedPatterns(argument, Payload)], span);
			case ArrayLiteral(values, span):
				ArrayLiteral([for (value in values) nestedPatterns(value, ArrayElement)], span);
			default: pattern;
		};

	/**
	 * Whether a run that `closing` closes ends on a structure the part itself matches (`case Some({name: n}):`): a structure
	 * matches anything but null, so a part that may be null goes on to the cases after the run, which the closed run leaves to
	 * the outer switch (`NullableOnly`, kept for a part whose type can be null).
	 */
	static function closesOnStructure(step:ExtractorStep, closing:AstExpression):Bool
		return step.outer != null && isIdentity(step.expression) && switch closing {
			case ObjectLiteral(_, _), Capture(_, ObjectLiteral(_, _), _): true;
			default: false;
		};

	/** `_ => pattern`: an extractor that reads the matched value itself. */
	static function isIdentity(expression:AstExpression):Bool
		return expression.match(Variable("_", _));

	/** The spans of the names that extractors (`name = expression => pattern`) and type tests bind, whole or nested. */
	public static function captures(values:Array<AstExpression>):Array<SourceSpan> {
		var found:Array<SourceSpan> = [];
		for (value in values)
			collectCaptures(value, found);
		return found;
	}

	/** The switch statement of `subject` with `cases`, its first run of extractor cases matched as nested switches. */
	public static function rewriteStatement(subject:AstExpression, cases:Array<AstSwitchCase>,
			defaultBranch:Array<AstStatement>, hasDefault:Bool, span:SourceSpan,
			temporaries:TemporaryNumbers):Array<AstStatement> {
		var step = plan(subject, compiler.syntax.SwitchCases.patterns(cases), span, temporaries),
			inner:Array<AstSwitchCase> = [],
			open = true,
			nullable = false,
			test = testCondition(step, cases[step.first].guard);
		for (index in step.first...step.end) {
			var switchCase = cases[index], parts = step.inner[index - step.first];
			inner.push({
				patterns: [parts.pattern],
				guard: bound(parts, step.extracted, switchCase.guard, span),
				statements: parts.name == null ? switchCase.statements : [
					binding(parts, parts.name, step.extracted, span)
				].concat(switchCase.statements),
				span: switchCase.span
			});
			if (parts.test == null && switchCase.guard == null && isIrrefutable(parts.pattern)) {
				open = false;
				nullable = closesOnStructure(step, parts.pattern);
				break;
			}
		}
		var rest = cases.slice(step.end),
			// What runs when the run's patterns did not match: the cases after it, else the default.
			after:Array<AstStatement> = rest.length > 0 ? [
				Switch(step.subject, rest, defaultBranch, hasDefault,
					patternSpan(compiler.syntax.SwitchCases.only(rest[0].patterns)))
			] : defaultBranch,
			hasAfter = rest.length > 0 || hasDefault;
		// Each switch has a span of its own, which names what lowering keeps for it.
		var matched = test != null ? If(test, inner[0].statements, after, step.span)
			: Switch(evaluated(step, span), inner, open ? after : [], open && hasAfter, step.span),
			before = cases.slice(0, step.first),
			statements = step.declarations.copy();
		if (nullable)
			matched = AnnotatedStatement(NullableOnly,
				If(Equal(step.extracted, NullLiteral(span), span), after, [matched], span), span);
		if (step.outer == null)
			statements.push(step.first == 0 ? matched : Switch(step.subject, before, [matched], true, span));
		else {
			var outer:AstSwitchCase = {
				patterns: [step.outer],
				guard: null,
				statements: [matched],
				span: cases[step.first].span
			};
			// A run that can fail matches the cases after it again; one that cannot leaves them to the outer switch.
			statements.push(open ? Switch(step.subject, before.concat([outer]), after, hasAfter,
				span) : Switch(step.subject, before.concat([outer]).concat(rest), defaultBranch, hasDefault, span));
		}
		return statements;
	}

	/** The switch expression of `subject` with `cases`, its first run of extractor cases matched as nested switches. */
	public static function rewriteExpression(subject:AstExpression, cases:Array<AstSwitchExpressionCase>,
			fallback:Null<AstExpression>, span:SourceSpan,
			temporaries:TemporaryNumbers):AstExpression {
		var step = plan(subject, compiler.syntax.SwitchCases.expressionPatterns(cases), span, temporaries),
			inner:Array<AstSwitchExpressionCase> = [],
			open = true,
			nullable = false,
			test = testCondition(step, cases[step.first].guard);
		for (index in step.first...step.end) {
			var switchCase = cases[index], parts = step.inner[index - step.first];
			inner.push({
				patterns: [parts.pattern],
				guard: bound(parts, step.extracted, switchCase.guard, span),
				result: parts.name == null ? switchCase.result : BlockExpression([
					binding(parts, parts.name, step.extracted, span)
				], switchCase.result, span),
				span: switchCase.span
			});
			if (parts.test == null && switchCase.guard == null && isIrrefutable(parts.pattern)) {
				open = false;
				nullable = closesOnStructure(step, parts.pattern);
				break;
			}
		}
		var rest = cases.slice(step.end),
			// What the switch is when the run's patterns did not match: the cases after it, else the default.
			after = rest.length > 0 ? SwitchExpression(step.subject, rest, fallback,
				patternSpan(compiler.syntax.SwitchCases.only(rest[0].patterns))) : fallback;
		// Each switch has a span of its own, which names what lowering keeps for it.
		var matched = test != null ? Conditional(test, inner[0].result, after ?? missingAfterTest(step.span), step.span)
			: SwitchExpression(evaluated(step, span), inner, open ? after : null, step.span),
			before = cases.slice(0, step.first),
			result:AstExpression;
		if (nullable) {
			// What a null no case after the run matches does: the default, else what a root switch does with it.
			var otherwise = fallback ?? ThrowExpression(StructurePatterns.nullAccess(span), span);
			matched = AnnotatedExpression(NullableOnly, Conditional(Equal(step.extracted, NullLiteral(span), span),
				rest.length > 0 ? SwitchExpression(step.subject, rest, otherwise,
				patternSpan(compiler.syntax.SwitchCases.only(rest[0].patterns))) : otherwise,
				matched, span), span);
		}
		if (step.outer == null)
			result = step.first == 0 ? matched : SwitchExpression(step.subject, before, matched, span);
		else {
			var outer:AstSwitchExpressionCase = {
				patterns: [step.outer],
				guard: null,
				result: matched,
				span: cases[step.first].span
			};
			// A run that can fail matches the cases after it again; one that cannot leaves them to the outer switch.
			result = open ? SwitchExpression(step.subject, before.concat([outer]), after,
				span) : SwitchExpression(step.subject, before.concat([outer]).concat(rest), fallback, span);
		}
		return step.declarations.length == 0 ? result : BlockExpression(step.declarations, result, span);
	}

	/** The first run of cases that share an extractor, whole or nested, in a switch over `subject`. */
	static function plan(subject:AstExpression, values:Array<AstExpression>, span:SourceSpan,
			temporaries:TemporaryNumbers):ExtractorStep {
		values = [for (value in values) nestedPatterns(value, Root)];
		rejectTupleExtractors(subject, values);
		var held = hold(subject, span, temporaries), first = -1;
		for (index in 0...values.length)
			if (contains(values[index])) {
				first = index;
				break;
			}
		if (first < 0)
			throw new compiler.core.InternalError("A switch with extractors has no extractor case");
		var whole = extractorOf(values[first]);
		if (whole != null) {
			var source = sourceText(whole.expression), end = first + 1, inner:Array<ExtractorParts> = [whole];
			while (whole.test == null && end < values.length) {
				var next = extractorOf(values[end]);
				if (next == null || next.test != null || sourceText(next.expression) != source)
					break;
				inner.push(next);
				end++;
			}
			return {
				declarations: held.declarations,
				subject: held.value,
				first: first,
				end: end,
				expression: whole.expression,
				extracted: held.value,
				outer: null,
				inner: inner,
				span: patternSpan(values[first])
			};
		}
		var hole = requiredHole(values[first]), key = holeKey(values[first], hole);
		// The part is the compiler's own binding, not a name the pattern writes (`.match` patterns may hold extractors).
		var part = TemporaryVariable(temporaries.make(temporaries.name("__haxeon_part")),
			SourceSpan.generated("extractor part")),
			end = first + 1,
			inner = [hole.parts];
		while (hole.parts.test == null && end < values.length && extractorOf(values[end]) == null) {
			var next = lastHole(values[end]);
			if (next == null || next.parts.test != null || holeKey(values[end], next) != key)
				break;
			inner.push(next.parts);
			end++;
		}
		return {
			declarations: held.declarations,
			subject: held.value,
			first: first,
			end: end,
			expression: hole.parts.expression,
			extracted: part,
			outer: replaceHole(values[first], hole.span, part),
			inner: inner,
			span: hole.span
		};
	}

	/**
	 * In a tuple switch (`switch [a, b]`) `_` would be the tuple, which is no value, so Haxe rejects a whole-case extractor there;
	 * an element's extractor (`case [_.length => 2, _]:`) reads that element.
	 */
	static function rejectTupleExtractors(subject:AstExpression, values:Array<AstExpression>):Void {
		if (TupleSwitch.subjectElements(subject) == null)
			return;
		for (value in values)
			if (extractorOf(value) != null)
				throw new CompileError(new Diagnostic(DiagnosticCode.PATTERN_OR_DEFER,
					"An extractor or type test cannot read a whole tuple, which is no value: match an element (`case [_.length => 2, _]:`)",
					patternSpan(value)));
	}

	/** The subject as a variable: itself when it is a local, else one the rewritten switch declares; a tuple element by element. */
	static function hold(subject:AstExpression, span:SourceSpan, temporaries:TemporaryNumbers):{
		declarations:Array<AstStatement>,
		value:AstExpression
	} {
		var elements = TupleSwitch.subjectElements(subject), name = temporaries.name("__haxeon_extracted");
		if (elements != null) {
			var declarations:Array<AstStatement> = [],
				values:Array<AstExpression> = [];
			for (index in 0...elements.length) {
				var element = holdOne(elements[index], span, name + "_" + index,
					temporaries);
				if (element.declaration != null)
					declarations.push(element.declaration);
				values.push(element.value);
			}
			return {declarations: declarations, value: ArrayLiteral(values, patternSpan(subject))};
		}
		var held = holdOne(subject, span, name, temporaries);
		return {declarations: held.declaration == null ? [] : [held.declaration], value: held.value};
	}

	static function holdOne(value:AstExpression, span:SourceSpan, name:String, temporaries:TemporaryNumbers):{
		declaration:Null<AstStatement>,
		value:AstExpression
	} return switch value {
		case Variable(local, _) if (local != "this" && local != "_"):
			{declaration: null, value: value};
		case TemporaryVariable(_, _), DeclaredVariable(_, _, _):
			{declaration: null, value: value};
		default:
			var held = temporaries.make(name);
			{
				declaration: TemporaryDeclaration(held, null, value, span), value: TemporaryVariable(held, span)
			};
	};

	/** The step's expression with `_` the value it reads: a block that declares `_` for it, at the first extractor's span. */
	static function evaluated(step:ExtractorStep, span:SourceSpan):AstExpression
		return isIdentity(step.expression) ? step.extracted
			: BlockExpression([
				VarDeclaration("_", null, step.extracted, step.inner[0].span, step.inner[0].span)
			], step.expression, span);

	/** A guard that reads the capture: in a block that binds it, as the body is. */
	static function bound(parts:ExtractorParts, value:AstExpression, guard:Null<AstExpression>,
			span:SourceSpan):Null<AstExpression> {
		var name = parts.name;
		return name == null || guard == null ? guard : BlockExpression([binding(parts, name, value, span)], guard,
			span);
	}

	/** The declaration of `name`, which captures the `value` that `parts` reads: a type test's as the type it tested. */
	static function binding(parts:ExtractorParts, name:String, value:AstExpression, span:SourceSpan):AstStatement {
		var nameSpan = parts.nameSpan ?? span, test = parts.test;
		return VarDeclaration(name, null,
			test == null ? value : AnnotatedExpression(Tested, SafeCast(value, test, parts.span), parts.span),
			nameSpan, nameSpan, true);
	}

	/** Whether the value of a type test's step is of its type and passes the case's `guard`; null for an extractor's step. */
	static function testCondition(step:ExtractorStep, guard:Null<AstExpression>):Null<AstExpression> {
		var parts = step.inner[0], test = parts.test;
		if (test == null)
			return null;
		var holds = IsType(step.extracted, test, parts.span),
			passes = bound(parts, step.extracted, guard, parts.span);
		return passes == null ? holds : And(holds, passes, parts.span);
	}

	/** A switch used as a value has one for each value its type tests leave. */
	static function missingAfterTest(span:SourceSpan):AstExpression
		throw new CompileError(new Diagnostic(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
			"Switch is missing cases: a type test matches only the values of its type, so end the switch with `case _:`",
			span));

	static function patternSpan(pattern:AstExpression):SourceSpan
		return compiler.syntax.Parser.expressionSpan(pattern);

	static function sourceText(expression:AstExpression):String {
		var span = compiler.syntax.Parser.expressionSpan(expression);
		return span.file.slice(span.start, span.end);
	}

	/**
	 * An extractor written as `value` itself: its expression and pattern, and the name that captures what it reads. A type test
	 * reads the value as it is, and its name is the one it tests, `name is Type`.
	 */
	static function extractorOf(value:AstExpression):Null<ExtractorParts>
		return switch value {
			case Extractor(expression, pattern, span):
				{
					name: null,
					nameSpan: null,
					expression: expression,
					pattern: pattern,
					span: span,
					test: null
				};
			case Capture(name, Extractor(expression, pattern, span), nameSpan):
				{
					name: name,
					nameSpan: nameSpan,
					expression: expression,
					pattern: pattern,
					span: span,
					test: null
				};
			case IsType(tested, type, span): typeTest(tested, type, span);
			case Capture(name, IsType(tested, type, span), nameSpan):
				var parts = typeTest(tested, type, span);
				if (parts.name != null)
					throw new CompileError(new Diagnostic(DiagnosticCode.PATTERN_OR_DEFER,
						'The type test binds "${parts.name}" already: write `$name is Type`', nameSpan));
				{
					name: name,
					nameSpan: nameSpan,
					expression: parts.expression,
					pattern: parts.pattern,
					span: span,
					test: type
				};
			default: null;
		};

	static function typeTest(tested:AstExpression, type:AstType, span:SourceSpan):ExtractorParts {
		switch tested {
			case Variable(written, nameSpan, reference):
				var name = compiler.syntax.AstPredicates.patternCaptureName(written, reference);
				if (name != null || written == "_")
					return {
						name: name,
						nameSpan: name == null ? null : nameSpan,
						expression: Variable("_", span),
						pattern: Variable("_", span),
						span: span,
						test: type
					};
			default:
		}
		throw new CompileError(new Diagnostic(DiagnosticCode.PATTERN_OR_DEFER,
			"A type test in a case binds a lower-case name or `_` (`case error is Failure:`)", patternSpan(tested)));
	}

	/** Whether `pattern` has an extractor, as itself or in a part it matches. */
	static function contains(pattern:AstExpression):Bool {
		if (extractorOf(pattern) != null)
			return true;
		for (part in parts(pattern))
			if (contains(part))
				return true;
		return false;
	}

	static function collectCaptures(pattern:AstExpression, found:Array<SourceSpan>):Void {
		switch pattern {
			case Capture(_, Extractor(_, inner, _), span):
				found.push(span);
				collectCaptures(inner, found);
			case Extractor(_, inner, _):
				collectCaptures(inner, found);
			case IsType(_, _, _), Capture(_, IsType(_, _, _), _):
				var parts = extractorOf(pattern), nameSpan = parts == null ? null : parts.nameSpan;
				if (nameSpan != null)
					found.push(nameSpan);
			default:
				for (part in parts(pattern))
					collectCaptures(part, found);
		}
	}

	/** The patterns `pattern` matches its parts against: a constructor's arguments, an array's elements, a structure's fields. */
	static function parts(pattern:AstExpression):Array<AstExpression>
		return switch pattern {
			case Call(_, arguments, _), MethodCall(_, _, arguments, _): arguments;
			case ArrayLiteral(values, _): values;
			case ObjectLiteral(fields, _): [for (field in fields) field.value];
			case Capture(_, inner, _): [inner];
			default: [];
		};

	/** The last extractor nested in `pattern` (not `pattern` itself), with the span it covers, or null when it has none. */
	static function lastHole(pattern:AstExpression):Null<{parts:ExtractorParts, span:SourceSpan}> {
		var children = parts(pattern), index = children.length;
		while (index > 0) {
			index--;
			var child = children[index], whole = extractorOf(child);
			if (whole != null)
				return {parts: whole, span: patternSpan(child)};
			var nested = lastHole(child);
			if (nested != null)
				return nested;
		}
		return null;
	}

	static function requiredHole(pattern:AstExpression):{parts:ExtractorParts, span:SourceSpan} {
		var hole = lastHole(pattern);
		if (hole == null)
			throw new compiler.core.InternalError("An extractor case lost its extractor");
		return hole;
	}

	/**
	 * What a nested extractor's case shares with the cases that may share its evaluation: the case's source around it and its
	 * expression. Only its pattern, and the name that captures what it reads, may differ.
	 */
	static function holeKey(pattern:AstExpression, hole:{parts:ExtractorParts, span:SourceSpan}):String {
		var span = patternSpan(pattern), text = span.file;
		return text.slice(span.start, hole.span.start) + "\u0001"
			+ (isIdentity(hole.parts.expression) ? "_" : sourceText(hole.parts.expression)) + "\u0001"
			+ text.slice(hole.span.end, span.end);
	}

	/** `pattern` with the part at `hole` (an extractor, or a capture of one) replaced by `replacement`. */
	static function replaceHole(pattern:AstExpression, hole:SourceSpan, replacement:AstExpression):AstExpression {
		var span = patternSpan(pattern);
		if (span.start == hole.start && span.end == hole.end && extractorOf(pattern) != null)
			return replacement;
		return switch pattern {
			case Call(name, arguments, callSpan, reference):
				Call(name, [for (argument in arguments) replaceHole(argument, hole, replacement)], callSpan, reference);
			case MethodCall(object, name, arguments, callSpan):
				MethodCall(object, name, [for (argument in arguments) replaceHole(argument, hole, replacement)],
					callSpan);
			case ArrayLiteral(values, arraySpan):
				ArrayLiteral([for (value in values) replaceHole(value, hole, replacement)], arraySpan);
			case ObjectLiteral(fields, objectSpan):
				var replaced:Array<AstObjectField> = [for (field in fields)
					{
						name: field.name, value: replaceHole(field.value, hole, replacement), span: field.span
					}];
				ObjectLiteral(replaced, objectSpan);
			case Capture(name, inner, captureSpan):
				Capture(name, replaceHole(inner, hole, replacement), captureSpan);
			default: pattern;
		};
	}

	/** A pattern every value matches: `_` or a lower-case name, after which no further case of the run can match. */
	static function isIrrefutable(pattern:AstExpression):Bool
		return switch pattern {
			// A constructor the resolver qualified (`Direction.Out`) is no capture, whatever its first letter.
			case Variable(name, _, reference):
				name == "_" || compiler.syntax.AstPredicates.patternCaptureName(name, reference) != null;
			// A structure has the fields its type gives it, so one whose fields all match anything matches anything too.
			case ObjectLiteral(fields, _):
				var all = true;
				for (field in fields)
					if (!isIrrefutable(field.value))
						all = false;
				all;
			default: false;
		};
}
