package compiler.types.analysis;

import compiler.core.ByteText;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstBodyArgument;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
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
		return compiler.core.QualifiedName.first(name);
	}

	/** Whether the walk is inside a lambda body, which may run at any time. */
	function insideLambda():Bool
		return lambdaDepth > 0;

	/**
	 * The declaration a name refers to here, or null when it names something else (a field, function or type). A dotted name
	 * refers to the binding of its root, which is matched in place rather than cut out.
	 */
	function resolve(name:String):Int {
		var rootLength = rootByteLength(name),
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
					var depth = calls.lambdaDepthOf(declaration);
					if (depth >= 0 && lambdaDepth > depth)
						closureInline(declaration);
				}
				return;
			}
		}
	}

	/** Reports a local inline function whose calls cannot all be walked in place (`checkShadowed`). */
	function closureInline(declaration:Int):Void {}

	/** Called immediately after declaring a parameter of a columnar inline call. */
	function declaredInlineArgument():Void {}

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

	function inlineCallColumnar(declaration:Int, callBody:AstBody, argsStart:Int, argsCount:Int):Void {
		var calls = inlining;
		if (calls == null)
			return;
		var called = calls.columnarFunctions.get(declaration);
		if (called == null || calls.expanding.indexOf(declaration) >= 0)
			return;
		calls.expanding.push(declaration);
		var scope = enterScope();
		calls.hidden.push(called.height);
		calls.hidden.push(scope);
		var fnBody = called.body;
		for (index in 0...called.arguments.length) {
			var argument = called.arguments[index];
			var argSpan = fnBody.extraSpanAt(argument.span);
			var valueId:AstExprId = index < argsCount ? callBody.poolAt(argsStart + index) : AstExprId.NONE;
			declareColumnar(callBody, fnBody.strings[argument.name], argSpan.start, Local,
				fnBody.typeAt(argument.type), valueId, null);
			declaredInlineArgument();
		}
		for (i in 0...called.stmtsCount)
			columnarStatement(fnBody, fnBody.poolAt(called.stmtsStart + i));
		calls.hidden.resize(calls.hidden.length - 2);
		leaveScope(scope);
		calls.expanding.pop();
	}

	/** Where in the visible bindings the last `resolve` found its name, or -1; a hook reads it for the name it was given. */
	var resolvedIndex = -1;

	static function isRoot(candidate:String, name:String, rootLength:Int):Bool {
		return candidate.byteLength() == rootLength && name.startsWith(candidate);
	}

	/** How many bytes of `name` come before its first dot: all of them when it has none. */
	static function rootByteLength(name:String):Int {
		if (!name.contains("."))
			return name.byteLength();
		// A root is a declared name, which is ASCII: its code units are its bytes.
		var length = 0;
		while (ByteText.at(name, length) != ".".code)
			length++;
		return length;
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

	function declaredColumnar(body:AstBody, name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializerId:AstExprId, nameSpan:Null<SourceSpan>):Void
		declared(name, declaration, kind, type, null, nameSpan);

	function declareColumnar(body:AstBody, name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializerId:AstExprId, nameSpan:Null<SourceSpan>):Int {
		bindingNames.push(name);
		bindingDeclarations.push(declaration);
		declaredColumnar(body, name, declaration, kind, type, initializerId, nameSpan);
		return declaration;
	}

	/** Columnar counterpart of `receiver`. */
	function columnarReceiver(body:AstBody, targetId:AstExprId, operation:String):Void
		columnarExpression(body, targetId);

	/** A bare read of a name, resolved to its declaration, or null when it is not a local. */
	function used(name:String, declaration:Int, span:SourceSpan):Void {}

	/** An assignment or increment of a name (or of a field of it). */
	function written(name:String, declaration:Int, span:SourceSpan):Void {}

	/** A call of a plain name, which is a local when it resolves to one. */
	function callee(name:String, declaration:Int, span:SourceSpan):Void
		used(name, declaration, span);

	/**
	 * A call of `local.method(...)` that the parser spelled as one dotted name, `name`, whose method follows the dot at byte `dot`.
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

	/** Walks a function whose body is an `AstBody`, natively without decoding when columnar. */
	function walkFunctionBody(arguments:Array<AstArgument>, body:AstBody):Void {
		for (argument in arguments)
			declareColumnar(body, argument.name, parameterIdentity(argument), Parameter, argument.type, AstExprId.NONE,
				argument.nameSpan);
		for (argument in arguments)
			if (argument.defaultValue != null)
				expression(argument.defaultValue);
		for (i in 0...body.rootCount)
			columnarStatement(body, body.poolAt(body.rootStart + i));
	}

	function columnarStatements(body:AstBody, start:Int, count:Int):Void {
		var scope = enterScope();
		for (i in 0...count)
			columnarStatement(body, body.poolAt(start + i));
		leaveScope(scope);
	}

	function columnarStatement(body:AstBody, id:AstStmtId):Void {
		switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				columnarStatement(body, body.stmtArg1At(id));
			case SVarDeclaration:
				var name = body.strings[body.stmtArg0At(id)];
				var initId:AstExprId = body.stmtArg1At(id);
				var arg2 = body.stmtArg2At(id);
				var declaredType:Null<AstType> = arg2 >= 0 ? null : body.typeAt(body.poolAt(~arg2));
				var nameSpan = arg2 >= 0 ? body.extraSpanAt(arg2) : body.extraSpanAt(body.poolAt(~arg2 + 1));
				var handled = false;
				if (body.exprKindAt(initId) == KLambda) {
					var coldData = body.cold;
					var lam = (coldData != null
						&& coldData.lambdas != null) ? coldData.lambdas[body.exprArg0At(initId)] : null;
					if (lam != null && lam.isInline == 2
						&& (closureInlines == null || !closureInlines.exists(nameSpan.start))
						&& LocalInlineFunctions.expandsBody(body, initId)) {
						var declaration = declareColumnar(body, name, nameSpan.start, Local, declaredType, initId,
							nameSpan);
						var lamStart = body.exprArg1At(initId), lamCount = body.exprAuxAt(initId);
						if (inlining == null)
							inlining = new InlineCalls();
						inlining.columnarFunctions.set(declaration, {
							body: body,
							arguments: lam.arguments,
							stmtsStart: lamStart,
							stmtsCount: lamCount,
							height: bindingNames.length,
							lambdaDepth: lambdaDepth
						});
						// Resolve references in the body at declaration too so uncalled inline functions can be type-checked.
						var inlineScope = enterScope();
						for (argument in lam.arguments) {
							var argSpan = body.extraSpanAt(argument.span);
							declareColumnar(body, body.strings[argument.name], argSpan.start, Local,
								body.typeAt(argument.type), AstExprId.NONE, argSpan);
						}
						columnarStatements(body, lamStart, lamCount);
						leaveScope(inlineScope);
						handled = true;
					} else if (lam != null && lam.isNamed == 2) {
						declareColumnar(body, name, nameSpan.start, Local, declaredType, initId, nameSpan);
						columnarExpression(body, initId);
						handled = true;
					}
				}
				if (!handled) {
					columnarExpression(body, initId);
					declareColumnar(body, name, nameSpan.start, Local, declaredType, initId, nameSpan);
				}
			case SScopedDeclaration:
				var name = body.strings[body.stmtArg0At(id)];
				var initId:AstExprId = body.stmtArg1At(id);
				var arg2 = body.stmtArg2At(id);
				var declaredType:Null<AstType> = arg2 >= 0 ? null : body.typeAt(body.poolAt(~arg2));
				var nameSpan = arg2 >= 0 ? body.extraSpanAt(arg2) : body.extraSpanAt(body.poolAt(~arg2 + 1));
				columnarExpression(body, initId);
				declareColumnar(body, name, nameSpan.start, Local, declaredType, initId, nameSpan);
			case SUninitializedDeclaration:
				var name = body.strings[body.stmtArg0At(id)];
				var nameSpan = body.extraSpanAt(body.stmtArg2At(id));
				declareColumnar(body, name, nameSpan.start, Local, body.typeAt(body.stmtArg1At(id)), AstExprId.NONE,
					nameSpan);
			case STemporaryDeclaration:
				var local = body.decodeTemporaryAt(body.stmtArg0At(id));
				var initId:AstExprId = body.stmtArg1At(id);
				var typeId = body.stmtArg2At(id);
				columnarExpression(body, initId);
				declareColumnar(body, local.name, local.declaration, Local, typeId < 0 ? null : body.typeAt(typeId),
					initId, null);
			case STemporaryAssignment:
				var local = body.decodeTemporaryAt(body.stmtArg0At(id));
				columnarExpression(body, body.stmtArg1At(id));
				written(local.name, resolve(local.name), body.stmtSpanAt(id));
			case SDeclaredAssignment:
				var name = body.strings[body.stmtArg0At(id)];
				columnarExpression(body, body.stmtArg2At(id));
				written(name, resolve(name), body.stmtSpanAt(id));
			case SAssignment:
				var name = body.strings[body.stmtArg0At(id)];
				columnarExpression(body, body.stmtArg1At(id));
				written(name, resolve(name), body.stmtSpanAt(id));
			case SIncrement:
				var name = body.strings[body.stmtArg0At(id)];
				written(name, resolve(name), body.stmtSpanAt(id));
			case SIndexAssignment:
				columnarReceiver(body, body.stmtArg0At(id), "set");
				columnarExpression(body, body.stmtArg1At(id));
				columnarExpression(body, body.stmtArg2At(id));
			case SFieldAssignment:
				columnarExpression(body, body.stmtArg0At(id));
				columnarExpression(body, body.stmtArg2At(id));
			case SReturn | SThrow | SExpression:
				columnarExpression(body, body.stmtArg0At(id));
			case SIf:
				columnarExpression(body, body.stmtArg0At(id));
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					columnarStatements(body, body.stmtArg1At(id), arg2);
				} else {
					var meta = body.stmtArg1At(id);
					columnarStatements(body, body.poolAt(meta), body.poolAt(meta + 1));
					columnarStatements(body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				}
			case SWhile:
				columnarExpression(body, body.stmtArg0At(id));
				columnarStatements(body, body.stmtArg1At(id), body.stmtArg2At(id));
			case SDoWhile:
				var scope = enterScope();
				var start = body.stmtArg1At(id), count = body.stmtArg2At(id);
				for (i in 0...count)
					columnarStatement(body, body.poolAt(start + i));
				columnarExpression(body, body.stmtArg0At(id));
				leaveScope(scope);
			case SForIn:
				columnarReceiver(body, body.stmtArg0At(id), "iterator");
				var scope = enterScope();
				var meta = body.stmtArg1At(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valNameId = body.poolAt(meta + 1);
				var keySpan = body.extraSpanAt(body.poolAt(meta + 2));
				var valSpanId = body.poolAt(meta + 3);
				declareColumnar(body, keyName, keySpan.start, Loop, null, AstExprId.NONE, keySpan);
				if (valNameId >= 0) {
					var at = valuePosition(valSpanId < 0 ? null : body.extraSpanAt(valSpanId), body.stmtSpanAt(id));
					declareColumnar(body, body.strings[valNameId], at.start, Loop, null, AstExprId.NONE, at);
				}
				var bStart = body.poolAt(meta + 4), bCount = body.poolAt(meta + 5);
				for (i in 0...bCount)
					columnarStatement(body, body.poolAt(bStart + i));
				leaveScope(scope);
			case STry:
				tryDepth++;
				columnarStatements(body, body.stmtArg0At(id), body.stmtArg1At(id));
				tryDepth--;
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							var scope = enterScope();
							var nameSpan = body.extraSpanAt(c.nameSpan);
							declareColumnar(body, body.strings[c.name], nameSpan.start, Catch, null, AstExprId.NONE,
								nameSpan);
							for (j in 0...c.stmtsCount)
								columnarStatement(body, body.poolAt(c.stmtsStart + j));
							leaveScope(scope);
						}
				}
			case SDefer:
				columnarStatements(body, body.stmtArg0At(id), body.stmtArg1At(id));
			case SSwitch:
				columnarExpression(body, body.stmtArg0At(id));
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						var scope = enterScope();
						bindColumnarCasePatterns(body, sc.patternsStart, sc.patternsCount, body.extraSpanAt(sc.span));
						if (sc.guardExpr != AstExprId.NONE)
							columnarExpression(body, sc.guardExpr);
						for (j in 0...sc.stmtsCount)
							columnarStatement(body, body.poolAt(sc.stmtsStart + j));
						leaveScope(scope);
					}
				columnarStatements(body, body.poolAt(meta + 2), body.poolAt(meta + 3));
			case SErrorStatement | SReturnVoid | SBreak | SContinue:
		}
	}

	function columnarExpression(body:AstBody, id:AstExprId):Void
		descendColumnar(body, id);

	function descendColumnar(body:AstBody, id:AstExprId):Void {
		switch body.exprKindAt(id) {
			case KAnnotatedExpression:
				columnarExpression(body, body.exprArg1At(id));
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KQuantityLiteral
				| KStringLiteral | KBoolLiteral
				| KNullLiteral | KUnreachable | KEmptyExpression | KErrorExpression | KBreakExpression
				| KContinueExpression | KNativeLayoutQuery | KKeyPathLiteral | KNewMap | KDefaultArgument:
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				used(name, resolve(name), body.exprSpanAt(id));
			case KTemporaryVariable:
				var local = body.decodeTemporaryAt(body.exprArg0At(id));
				used(local.name, resolve(local.name), body.exprSpanAt(id));
			case KDeclaredVariable:
				var name = body.strings[body.exprArg0At(id)];
				used(name, resolve(name), body.exprSpanAt(id));
			case KCall:
				var name = body.strings[body.exprArg0At(id)];
				var span = body.exprSpanAt(id);
				var dot = rootByteLength(name), called = NONE;
				if (dot > 0 && dot < name.byteLength()) {
					var declaration = resolve(name);
					memberCall(declaration == NONE
						? compiler.core.QualifiedName.first(name) : bindingNames[resolvedIndex], declaration,
						name, dot, span);
				} else {
					called = resolve(name);
					callee(name, called, span);
				}
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i));
				if (called != NONE && inlining != null && inlining.columnarFunctions.exists(called))
					inlineCallColumnar(called, body, start, count);
			case KMethodCall:
				columnarReceiver(body, body.exprArg0At(id), body.strings[body.exprArg1At(id)]);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var start = body.poolAt(meta), count = body.poolAt(meta + 1);
					for (i in 0...count)
						columnarExpression(body, body.poolAt(start + i));
				}
			case KExtractor:
				extractedColumnar(body, body.exprArg0At(id), body.exprSpanAt(id));
				columnarExpression(body, body.exprArg1At(id));
			case KIndex:
				columnarReceiver(body, body.exprArg0At(id), "get");
				columnarExpression(body, body.exprArg1At(id));
			case KPostfixIncrement:
				var targetId:AstExprId = body.exprArg0At(id);
				if (body.exprKindAt(targetId) == KVariable) {
					var name = body.strings[body.exprArg0At(targetId)];
					written(name, resolve(name), body.exprSpanAt(id));
				}
				columnarExpression(body, targetId);
			case KLambda:
				lambdaDepth++;
				var scope = enterScope(), outerTryDepth = tryDepth;
				tryDepth = 0;
				var coldData = body.cold;
				var lam = coldData != null && coldData.lambdas != null ? coldData.lambdas[body.exprArg0At(id)] : null;
				if (lam != null) {
					for (arg in lam.arguments) {
						var argSpan = body.extraSpanAt(arg.span);
						var declId = arg.local != null ? arg.local.declaration : argSpan.start;
						var nameSpan = arg.nameSpan < 0 ? null : body.extraSpanAt(arg.nameSpan);
						declareColumnar(body, body.strings[arg.name], declId, Parameter, body.typeAt(arg.type),
							AstExprId.NONE, nameSpan);
					}
					for (arg in lam.arguments)
						if (arg.defaultValue != AstExprId.NONE)
							columnarExpression(body, arg.defaultValue);
				}
				var bStart = body.exprArg1At(id), bCount = body.exprAuxAt(id);
				for (i in 0...bCount)
					columnarStatement(body, body.poolAt(bStart + i));
				tryDepth = outerTryDepth;
				leaveScope(scope);
				lambdaDepth--;
			case KBlockExpression:
				var scope = enterScope();
				var bStart = body.exprArg0At(id), bCount = body.exprArg1At(id);
				for (i in 0...bCount)
					columnarStatement(body, body.poolAt(bStart + i));
				columnarExpression(body, body.exprAuxAt(id));
				leaveScope(scope);
			case KAssignmentValue:
				columnarStatement(body, body.exprArg0At(id));
			case KSwitchExpression:
				columnarExpression(body, body.exprArg0At(id));
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							var scope = enterScope();
							bindColumnarCasePatterns(body, sc.patternsStart, sc.patternsCount,
								body.extraSpanAt(sc.span));
							if (sc.guardExpr != AstExprId.NONE)
								columnarExpression(body, sc.guardExpr);
							columnarExpression(body, sc.resultExpr);
							leaveScope(scope);
						}
				}
				var def:AstExprId = body.exprArg1At(id);
				if (def != AstExprId.NONE)
					columnarExpression(body, def);
			case KArrayComprehension:
				columnarReceiver(body, body.exprArg0At(id), "iterator");
				var scope = enterScope();
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valNameId = body.poolAt(meta + 1);
				var condId:AstExprId = body.poolAt(meta + 2);
				var keySpan = body.extraSpanAt(body.poolAt(meta + 4));
				var valSpanId = body.poolAt(meta + 5);
				declareColumnar(body, keyName, keySpan.start, Comprehension, null, AstExprId.NONE, keySpan);
				if (valNameId >= 0) {
					var at = valuePosition(valSpanId < 0 ? null : body.extraSpanAt(valSpanId), body.exprSpanAt(id));
					declareColumnar(body, body.strings[valNameId], at.start, Comprehension, null, AstExprId.NONE, at);
				}
				if (condId != AstExprId.NONE)
					columnarExpression(body, condId);
				columnarExpression(body, body.exprArg1At(id));
				leaveScope(scope);
			case KMapComprehension:
				columnarReceiver(body, body.exprArg0At(id), "iterator");
				var scope = enterScope();
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valNameId = body.poolAt(meta + 1);
				var condId:AstExprId = body.poolAt(meta + 2);
				var keySpan = body.extraSpanAt(body.poolAt(meta + 4));
				var valSpanId = body.poolAt(meta + 5);
				declareColumnar(body, keyName, keySpan.start, Comprehension, null, AstExprId.NONE, keySpan);
				if (valNameId >= 0) {
					var at = valuePosition(valSpanId < 0 ? null : body.extraSpanAt(valSpanId), body.exprSpanAt(id));
					declareColumnar(body, body.strings[valNameId], at.start, Comprehension, null, AstExprId.NONE, at);
				}
				if (condId != AstExprId.NONE)
					columnarExpression(body, condId);
				columnarExpression(body, body.exprArg1At(id));
				columnarExpression(body, body.poolAt(meta + 3));
				leaveScope(scope);
			case KMember | KNegate | KNot | KPropagate | KAwait | KThrowExpression | KCast | KCheckType | KIsType
				| KSafeCast
				| KTextOf
				| KGenericCall | KSpread:
				columnarExpression(body, body.exprArg0At(id));
			case KNewArray | KCapture | KNamedArgument:
				columnarExpression(body, body.exprArg1At(id));
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KRange:
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
			case KConditional:
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				columnarExpression(body, body.exprAuxAt(id));
			case KNew:
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i));
			case KNewGeneric:
				var meta = body.exprArg1At(id);
				var start = body.poolAt(meta + 2), count = body.poolAt(meta + 3);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i));
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i));
			case KClosureCall:
				columnarExpression(body, body.exprArg0At(id));
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i));
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i * 3 + 1));
			case KObjectInitializer | KRecordUpdate:
				columnarExpression(body, body.exprArg0At(id));
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					columnarExpression(body, body.poolAt(start + i * 3 + 1));
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					columnarExpression(body, body.poolAt(start + i * 3));
					columnarExpression(body, body.poolAt(start + i * 3 + 1));
				}
		}
	}

	function bindColumnarCasePatterns(body:AstBody, start:Int, count:Int, span:SourceSpan):Void
		for (index in 0...count)
			if (index == 0)
				bindColumnarPattern(body, body.poolAt(start), span);
			else {
				var scope = enterScope();
				bindColumnarPattern(body, body.poolAt(start + index), span);
				leaveScope(scope);
			}

	function extractedColumnar(body:AstBody, valueId:AstExprId, span:SourceSpan):Void {
		var scope = enterScope();
		declareColumnar(body, "_", span.start, Pattern, null, AstExprId.NONE, null);
		columnarExpression(body, valueId);
		leaveScope(scope);
	}

	function bindColumnarPattern(body:AstBody, patternId:AstExprId, span:SourceSpan):Void {
		switch body.exprKindAt(patternId) {
			case KVariable:
				var name = body.strings[body.exprArg0At(patternId)];
				var capture = compiler.syntax.AstPredicates.patternCaptureName(name,
					body.decodeReference(body.exprArg1At(patternId)));
				if (capture != null) {
					var variableSpan = body.exprSpanAt(patternId);
					declareColumnar(body, capture, variableSpan.start, Pattern, null, AstExprId.NONE, variableSpan);
				}
			case KTemporaryVariable:
				var local = body.decodeTemporaryAt(body.exprArg0At(patternId));
				declareColumnar(body, local.name, local.declaration, Pattern, null, AstExprId.NONE, null);
			case KCapture:
				var captureSpan = body.exprSpanAt(patternId);
				declareColumnar(body, body.strings[body.exprArg0At(patternId)], captureSpan.start, Pattern, null,
					AstExprId.NONE, captureSpan);
				bindColumnarPattern(body, body.exprArg1At(patternId), span);
			case KExtractor:
				extractedColumnar(body, body.exprArg0At(patternId), body.exprSpanAt(patternId));
				bindColumnarPattern(body, body.exprArg1At(patternId), span);
			case KIsType:
				bindColumnarPattern(body, body.exprArg0At(patternId), span);
			case KCall:
				var start = body.exprArg1At(patternId), aux = body.exprAuxAt(patternId);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					bindColumnarPattern(body, body.poolAt(start + i), span);
			case KArrayLiteral:
				var start = body.exprArg0At(patternId), count = body.exprArg1At(patternId);
				for (i in 0...count)
					bindColumnarPattern(body, body.poolAt(start + i), span);
			case KObjectLiteral:
				var start = body.exprArg0At(patternId), count = body.exprArg1At(patternId);
				for (i in 0...count)
					bindColumnarPattern(body, body.poolAt(start + i * 3 + 1), span);
			case KOr:
				bindColumnarPattern(body, body.exprArg0At(patternId), span);
				bindColumnarPattern(body, body.exprArg1At(patternId), span);
			default:
		}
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
						// Resolve references in the body at declaration too so uncalled inline functions can be type-checked.
						var inlineScope = enterScope();
						for (argument in arguments)
							declare(argument.name, argument.span, Local, argument.type, null, argument.span);
						statements(body);
						leaveScope(inlineScope);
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
				var dot = rootByteLength(name), called = NONE;
				if (dot > 0 && dot < name.byteLength()) {
					// A local's root is its binding's name, already made.
					var declaration = resolve(name);
					memberCall(declaration == NONE
						? compiler.core.QualifiedName.first(name) : bindingNames[resolvedIndex], declaration,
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
			case IsType(binding, _, _):
				bindPattern(binding, span);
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

	/** Columnar equivalent of `functions`, used when walking an `AstBody` directly. */
	public final columnarFunctions:Map<Int, {
		body:AstBody,
		arguments:Array<AstBodyArgument>,
		stmtsStart:Int,
		stmtsCount:Int,
		height:Int,
		lambdaDepth:Int
	}> = [];

	public function lambdaDepthOf(declaration:Int):Int {
		var fn = functions.get(declaration);
		if (fn != null)
			return fn.lambdaDepth;
		var col = columnarFunctions.get(declaration);
		return col != null ? col.lambdaDepth : -1;
	}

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
