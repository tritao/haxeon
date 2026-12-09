package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstChildren;

/** Why a name is bound. Only a `Local` can be initialized with a value of its own. */
enum BindingKind {
	Parameter;
	Local;
	Loop;
	Catch;
	Pattern;
	Comprehension;
}

/**
 * Walks a function body the way the typer scopes it and tells its subclass which declaration each name refers to.
 *
 * Analyses that look at source before typing must not decide by bare name: the same name can be declared again in a
 * sibling block, or shadowed by a loop, catch, lambda or pattern variable. Here every declaration has an identity, a number
 * the typer's own scopes reproduce: where its name is written, or a temporary's own (`TemporaryLocal.declaration`), which is
 * negative. Every use is resolved to the innermost declaration visible at that point. Subclasses override the hooks and, to look at a construct in
 * context, `expression` and `statement`, calling the inherited version to keep walking.
 */
class BindingWalker implements AstChildVisitor {
	/**
	 * The visible bindings, innermost last: a name and the declaration it refers to. A scope is the height the stack had when
	 * it was entered, so entering and leaving one allocates nothing.
	 */
	final bindingNames:Array<String> = [];

	final bindingDeclarations:Array<Int> = [];
	var lambdaDepth:Int = 0;

	/** How many `try` bodies of the innermost function or lambda enclose the walk; a lambda starts again from 0. */
	var tryDepth:Int = 0;

	/** The local inline functions declared so far and the calls of them being walked; null until one is declared. */
	var inlining:Null<InlineCalls> = null;

	/**
	 * The declarations of local inline functions walked as ordinary local functions (`closureInline`), which their calls reach
	 * through a closure; null for none.
	 */
	var closureInlines:Null<Map<Int, Bool>> = null;

	/** What `resolve` and the hooks give for a name that is no local: no declaration has it. */
	public static inline final NONE = -0x7FFFFFFF - 1;

	/** The receiver's (`this`), which nothing declares in a body. */
	public static inline final RECEIVER = NONE + 2;

	function new() {}

	/** A parameter's identity: where its name is written, or its temporary's, in a function the typer built. */
	public static inline function parameterIdentity(argument:AstArgument):Int
		return argument.local != null ? argument.local.declaration : argument.span.start;

	/** `map.field` style names refer to the local before the first dot. */
	public static function rootOf(name:String):String {
		var dot = name.indexOf(".");
		return dot < 0 ? name : name.substring(0, dot);
	}

	/** Whether the walk is inside a lambda body, which may run at any time. */
	function insideLambda():Bool
		return lambdaDepth > 0;

	/**
	 * The declaration a name refers to here, or null when it names something else (a field, function or type). A dotted name
	 * refers to the binding of its root, which is matched in place rather than cut out.
	 */
	function resolve(name:String):Int {
		var dot = name.indexOf("."),
			rootLength = dot < 0 ? name.length : dot,
			index = bindingNames.length,
			calls = inlining,
			hides = calls != null && calls.hidden.length > 0;
		while (index > 0) {
			index--;
			if (hides && calls != null)
				index = calls.visibleAtOrBelow(index);
			if (index >= 0 && isRoot(bindingNames[index], name, rootLength)) {
				if (hides && calls != null)
					checkShadowed(calls, index, name, rootLength);
				resolvedIndex = index;
				return bindingDeclarations[index];
			}
		}
		resolvedIndex = -1;
		return NONE;
	}

	/**
	 * A lambda captures a local by its name, so one that reads a name of an inline function's body, at a call in it, and the
	 * local of that name visible at the call cannot capture both. The body found the binding at `found`; when another of the
	 * name is visible at the call and the call is in a lambda its function's declaration is not, each function being walked
	 * is reported to `closureInline`.
	 */
	function checkShadowed(calls:InlineCalls, found:Int, name:String, rootLength:Int):Void {
		var index = bindingNames.length;
		while (index > found + 1) {
			index--;
			if (isRoot(bindingNames[index], name, rootLength)) {
				for (declaration in calls.expanding) {
					var called = calls.functions.get(declaration);
					if (called != null && lambdaDepth > called.lambdaDepth)
						closureInline(declaration);
				}
				return;
			}
		}
	}

	/** Reports a local inline function whose calls cannot all be walked in place (`checkShadowed`). */
	function closureInline(declaration:Int):Void {}

	/**
	 * Walks the body of the inline function `declaration` names, if it is one, where it is called with `values`: its parameters
	 * are locals initialized with them, as the typer declares them (`LocalInlineFunctions.call`), and its names are the ones it
	 * saw where it was declared. A call from its own body is not walked again; the typer rejects it.
	 */
	function inlineCall(declaration:Int, values:Array<AstExpression>):Void {
		var calls = inlining;
		if (calls == null)
			return;
		var called = calls.functions.get(declaration);
		if (called == null || calls.expanding.indexOf(declaration) >= 0)
			return;
		calls.expanding.push(declaration);
		var scope = enterScope();
		calls.hidden.push(called.height);
		calls.hidden.push(scope);
		for (index in 0...called.arguments.length) {
			var argument = called.arguments[index];
			declare(argument.name, argument.span, Local, argument.type, values[index]);
		}
		for (statement in called.body)
			this.statement(statement);
		calls.hidden.resize(calls.hidden.length - 2);
		leaveScope(scope);
		calls.expanding.pop();
	}

	/** Where in the visible bindings the last `resolve` found its name, or -1; a hook reads it for the name it was given. */
	var resolvedIndex = -1;

	static function isRoot(candidate:String, name:String, rootLength:Int):Bool {
		if (candidate.length != rootLength)
			return false;
		if (rootLength == name.length)
			return candidate == name;
		for (index in 0...rootLength)
			if (StringTools.fastCodeAt(candidate, index) != StringTools.fastCodeAt(name, index))
				return false;
		return true;
	}

	/**
	 * Declares `name` at `span`, whose start is its identity: where the declaration's name is written, or a wildcard's own
	 * span. `nameSpan` is where its name is written, when the syntax says.
	 */
	inline function declare(name:String, span:SourceSpan, kind:BindingKind, ?type:AstType, ?initializer:AstExpression,
			?nameSpan:SourceSpan):Int
		return declareAs(name, span.start, kind, type, initializer, nameSpan);

	/** Declares a temporary, by its own identity. */
	inline function declareTemporary(local:compiler.syntax.Ast.TemporaryLocal, kind:BindingKind, ?type:AstType,
			?initializer:AstExpression):Int
		return declareAs(local.name, local.declaration, kind, type, initializer, null);

	function declareAs(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>,
			nameSpan:Null<SourceSpan>):Int {
		bindingNames.push(name);
		bindingDeclarations.push(declaration);
		declared(name, declaration, kind, type, initializer, nameSpan);
		return declaration;
	}

	/** Where a loop or comprehension that names a value declares it: the parser records it with the value's name. */
	public static function valuePosition(valueSpan:Null<SourceSpan>, span:SourceSpan):SourceSpan {
		if (valueSpan == null)
			throw new compiler.core.InternalError("A value binding has no position", span);
		return valueSpan;
	}

	/** Makes a name visible as the given declaration without reporting a declaration, for a scope entered from outside. */
	function bind(name:String, declaration:Int):Void {
		bindingNames.push(name);
		bindingDeclarations.push(declaration);
	}

	/** Enters a scope; pass the result to `leaveScope`. */
	inline function enterScope():Int
		return bindingNames.length;

	function leaveScope(height:Int):Void {
		bindingNames.truncate(height);
		bindingDeclarations.truncate(height);
	}

	/** A child expression found by `AstChildren.visit`. */
	public function visitChild(child:AstExpression):Void
		expression(child);

	// Hooks.

	function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {}

	/** A bare read of a name, resolved to its declaration, or null when it is not a local. */
	function used(name:String, declaration:Int, span:SourceSpan):Void {}

	/** An assignment or increment of a name (or of a field of it). */
	function written(name:String, declaration:Int, span:SourceSpan):Void {}

	/** A call of a plain name, which is a local when it resolves to one. */
	function callee(name:String, declaration:Int, span:SourceSpan):Void
		used(name, declaration, span);

	/**
	 * A call of `local.method(...)` that the parser spelled as one dotted name, `name`, whose method follows the dot at `dot`.
	 * The method is cut out only by the hooks that read it.
	 */
	function memberCall(local:String, declaration:Int, name:String, dot:Int, span:SourceSpan):Void
		used(local, declaration, span);

	/** An expression that is the target of a collection operation: a call receiver, an index, or a loop's iterable. */
	function receiver(target:AstExpression, operation:String):Void
		expression(target);

	// Walking.

	/** Walks a function: its parameters are declared first, and the body shares their scope. */
	function walkFunction(arguments:Array<AstArgument>, body:Array<AstStatement>):Void {
		for (argument in arguments)
			declareAs(argument.name, parameterIdentity(argument), Parameter, argument.type, null, argument.nameSpan);
		for (argument in arguments)
			if (argument.defaultValue != null)
				expression(argument.defaultValue);
		for (statement in body)
			this.statement(statement);
	}

	function statements(list:Array<AstStatement>):Void {
		var scope = enterScope();
		for (entry in list)
			statement(entry);
		leaveScope(scope);
	}

	function statement(value:AstStatement):Void {
		switch value {
			case AnnotatedStatement(_, inner, _):
				statement(inner);
			case VarDeclaration(name, type, initializer, _, nameSpan):
				switch initializer {
					case Lambda(arguments, body, _, _, true) if (LocalInlineFunctions.expands(initializer)
						&& (closureInlines == null || !closureInlines.exists(nameSpan.start))):
						// Its body is walked at each call instead.
						var declaration = declare(name, nameSpan, Local, type, initializer, nameSpan);
						if (inlining == null)
							inlining = new InlineCalls();
						inlining.functions.set(declaration, {
							arguments: arguments,
							body: body,
							height: bindingNames.length,
							lambdaDepth: lambdaDepth
						});
					case Lambda(_, _, _, _, _, true):
						// A named local function can call itself, so its name is visible in its own body.
						declare(name, nameSpan, Local, type, initializer, nameSpan);
						expression(initializer);
					default:
						expression(initializer);
						declare(name, nameSpan, Local, type, initializer, nameSpan);
				}
			case ScopedDeclaration(name, type, initializer, _, nameSpan):
				expression(initializer);
				declare(name, nameSpan, Local, type, initializer, nameSpan);
			case UninitializedDeclaration(name, type, _, nameSpan):
				declare(name, nameSpan, Local, type, null, nameSpan);
			// A temporary the typer introduced is a local under its name, as the typer types it.
			case TemporaryDeclaration(local, type, initializer, _):
				expression(initializer);
				declareTemporary(local, Local, type, initializer);
			case TemporaryAssignment(local, expression, span):
				this.expression(expression);
				written(local.name, resolve(local.name), span);
			case DeclaredAssignment(name, _, expression, span):
				this.expression(expression);
				written(name, resolve(name), span);
			case Assignment(name, expression, span):
				this.expression(expression);
				written(name, resolve(name), span);
			case Increment(name, _, span):
				written(name, resolve(name), span);
			case IndexAssignment(target, position, expression, _):
				receiver(target, "set");
				this.expression(position);
				this.expression(expression);
			case If(test, yes, no, _):
				expression(test);
				statements(yes);
				statements(no);
			case While(test, body, _):
				expression(test);
				statements(body);
			case DoWhile(body, test, _):
				// The condition is typed in the body's scope, so it sees what the body declares.
				var scope = enterScope();
				for (entry in body)
					statement(entry);
				expression(test);
				leaveScope(scope);
			case ForIn(name, valueName, iterable, body, span, keySpan, valueSpan):
				receiver(iterable, "iterator");
				var scope = enterScope();
				declare(name, keySpan, Loop, null, null, keySpan);
				if (valueName != null) {
					var at = valuePosition(valueSpan, span);
					declare(valueName, at, Loop, null, null, at);
				}
				for (entry in body)
					statement(entry);
				leaveScope(scope);
			case Try(tryBranch, catches, _):
				tryDepth++;
				statements(tryBranch);
				tryDepth--;
				for (caught in catches) {
					var scope = enterScope();
					declare(caught.name, caught.nameSpan, Catch, null, null, caught.nameSpan);
					for (entry in caught.statements)
						statement(entry);
					leaveScope(scope);
				}
			case Defer(body, _):
				statements(body);
			case Switch(subject, cases, defaultBranch, _, _):
				expression(subject);
				// The first pattern declares the case's names; the others bind the same names to its locals (`SwitchCaseTyper`).
				for (entry in cases) {
					var scope = enterScope();
					bindCasePatterns(entry.patterns, entry.span);
					if (entry.guard != null)
						expression(entry.guard);
					for (inner in entry.statements)
						statement(inner);
					leaveScope(scope);
				}
				statements(defaultBranch);
			default:
				AstChildren.visitStatement(value, this);
		}
	}

	function expression(value:AstExpression):Void
		descend(value);

	/** Walks the parts of an expression. Subclasses call this to continue after looking at one themselves. */
	function descend(value:AstExpression):Void {
		switch value {
			case Variable(name, span):
				used(name, resolve(name), span);
			case TemporaryVariable(local, span):
				used(local.name, resolve(local.name), span);
			case DeclaredVariable(name, _, span):
				used(name, resolve(name), span);
			case Call(name, arguments, span):
				var dot = name.indexOf("."), called = NONE;
				if (dot > 0) {
					// A local's root is its binding's name, already made.
					var declaration = resolve(name);
					memberCall(declaration == NONE ? name.substring(0, dot) : bindingNames[resolvedIndex], declaration,
						name, dot, span);
				} else {
					called = resolve(name);
					callee(name, called, span);
				}
				for (argument in arguments)
					expression(argument);
				if (called != NONE && inlining != null)
					inlineCall(called, arguments);
			case MethodCall(target, name, arguments, _):
				receiver(target, name);
				for (argument in arguments)
					expression(argument);
			case Extractor(read, inner, extractorSpan):
				// In a `.match` pattern, walked as an expression since it binds no names; `_` is the value being matched.
				extracted(read, extractorSpan);
				expression(inner);
			case Index(target, position, _):
				receiver(target, "get");
				expression(position);
			case PostfixIncrement(target, _, span):
				switch target {
					case Variable(name, _): written(name, resolve(name), span);
					default:
				}
				expression(target);
			case Lambda(arguments, body, _, _):
				lambdaDepth++;
				var scope = enterScope(), outerTryDepth = tryDepth;
				tryDepth = 0;
				walkFunction(arguments, body);
				tryDepth = outerTryDepth;
				leaveScope(scope);
				lambdaDepth--;
			case BlockExpression(body, result, _):
				var scope = enterScope();
				for (entry in body)
					statement(entry);
				expression(result);
				leaveScope(scope);
			case AssignmentValue(store, _):
				statement(store);
			case SwitchExpression(subject, cases, fallback, _):
				expression(subject);
				for (arm in cases) {
					var scope = enterScope();
					bindCasePatterns(arm.patterns, arm.span);
					if (arm.guard != null)
						expression(arm.guard);
					expression(arm.result);
					leaveScope(scope);
				}
				if (fallback != null)
					expression(fallback);
			case ArrayComprehension(keyName, valueName, iterable, test, result, _, span, keySpan, valueSpan):
				receiver(iterable, "iterator");
				var scope = enterScope();
				declare(keyName, keySpan, Comprehension, null, null, keySpan);
				if (valueName != null) {
					var at = valuePosition(valueSpan, span);
					declare(valueName, at, Comprehension, null, null, at);
				}
				if (test != null)
					expression(test);
				expression(result);
				leaveScope(scope);
			case MapComprehension(keyName, valueName, iterable, test, key, result, span, keySpan, valueSpan):
				receiver(iterable, "iterator");
				var scope = enterScope();
				declare(keyName, keySpan, Comprehension, null, null, keySpan);
				if (valueName != null) {
					var at = valuePosition(valueSpan, span);
					declare(valueName, at, Comprehension, null, null, at);
				}
				if (test != null)
					expression(test);
				expression(key);
				expression(result);
				leaveScope(scope);
			default:
				AstChildren.visit(value, this);
		}
	}

	/**
	 * The patterns of one case: the first declares the names the guard and body read; each other pattern is walked in a scope of
	 * its own, since its names are the first's locals once typed (`SwitchCaseTyper`).
	 */
	function bindCasePatterns(patterns:Array<AstExpression>, span:SourceSpan):Void
		for (index in 0...patterns.length)
			if (index == 0)
				bindPattern(patterns[0], span);
			else {
				var scope = enterScope();
				bindPattern(patterns[index], span);
				leaveScope(scope);
			}

	/** An extractor's expression, which reads the value being matched as `_` (`ExtractorPatterns`), declared at the extractor. */
	function extracted(value:AstExpression, span:SourceSpan):Void {
		var scope = enterScope();
		declare("_", span, Pattern);
		expression(value);
		leaveScope(scope);
	}

	/** Every name in a case pattern may bind a variable; naming too many is the safe error. */
	function bindPattern(pattern:AstExpression, span:SourceSpan):Void {
		switch pattern {
			case Variable(name, variableSpan, reference):
				var capture = compiler.syntax.AstPredicates.patternCaptureName(name, reference);
				if (capture != null)
					declare(capture, variableSpan, Pattern, null, null, variableSpan);
			case TemporaryVariable(local, _):
				declareTemporary(local, Pattern);
			case Capture(name, inner, captureSpan):
				declare(name, captureSpan, Pattern, null, null, captureSpan);
				bindPattern(inner, span);
			case Extractor(expression, inner, extractorSpan):
				extracted(expression, extractorSpan);
				bindPattern(inner, span);
			case Call(_, arguments, _), ArrayLiteral(arguments, _):
				for (argument in arguments)
					bindPattern(argument, span);
			case ObjectLiteral(fields, _):
				for (field in fields)
					bindPattern(field.value, span);
			case Or(left, right, _):
				bindPattern(left, span);
				bindPattern(right, span);
			default:
		}
	}
}

/** What `BindingWalker` keeps about local inline functions (`LocalInlineFunctions`), in a body that declares one. */
private class InlineCalls {
	/**
	 * The functions declared so far, by declaration: their parameters and body, which each call walks where it is, how many
	 * bindings were visible at the declaration, which are all the body sees, and how many lambdas enclose it.
	 */
	public final functions:Map<Int, {
		arguments:Array<AstArgument>,
		body:Array<AstStatement>,
		height:Int,
		lambdaDepth:Int
	}> = [];

	/** The declarations of the functions whose bodies are being walked at a call, innermost last. */
	public final expanding:Array<Int> = [];

	/**
	 * Pairs `[start, end)` of visible bindings a body walked at a call does not see: those declared after its function and before
	 * the call.
	 */
	public final hidden:Array<Int> = [];

	public function new() {}

	/** The highest binding at or below `index` that is not hidden, or -1. */
	public function visibleAtOrBelow(index:Int):Int {
		var pair = hidden.length;
		while (pair > 0 && index >= 0) {
			pair -= 2;
			if (index >= hidden[pair] && index < hidden[pair + 1]) {
				index = hidden[pair] - 1;
				pair = hidden.length;
			}
		}
		return index;
	}
}
