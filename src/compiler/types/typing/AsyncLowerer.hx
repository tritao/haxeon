package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstSwitchCase;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.Ast.TemporaryNumbers;
import compiler.syntax.AsyncPlan;
import compiler.syntax.AsyncPlan.AsyncSlot;
import compiler.syntax.AsyncPlan.AsyncState;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/**
 * Target-agnostic stackless state-machine lowerer for `async` functions and lambdas (ADR 0045).
 *
 * Rewrites an `async` body into an ordinary synchronous function body returning `std.async.Future<T>`
 * via `std.async.Promise<T>`, a local `__step()` trampoline loop over an integer `__state`, cooperative
 * cancellation forwarding through `promise.setControls`, and lifted 1-element array slots for locals and
 * awaited values that live across suspension points. Zero backend changes are required.
 *
 * What the body throws, before or after it waited, settles its future as `Failed`. An awaited future that failed throws its
 * exception in the state that resumes, which has the handler of the state that waited.
 */
class AsyncLowerer {
	/** The state of a body that has ended. */
	static inline final SETTLED = -1;

	final span:SourceSpan;
	final isVoid:Bool;
	final isInferredValue:Bool;
	final temporaries:TemporaryNumbers;

	final promiseLocal:TemporaryLocal;
	final syncOutcomeLocal:TemporaryLocal;
	final doneLocal:TemporaryLocal;
	final resultSlotLocal:TemporaryLocal;
	final ensurePromiseFnLocal:TemporaryLocal;
	final settleFnLocal:TemporaryLocal;
	final cancelPromiseFnLocal:TemporaryLocal;
	final stopPromiseFnLocal:TemporaryLocal;
	final failPromiseFnLocal:TemporaryLocal;
	final stateLocal:TemporaryLocal;
	final cancelledLocal:TemporaryLocal;
	final cancelActiveLocal:TemporaryLocal;
	final runningLocal:TemporaryLocal;
	final pendingLocal:TemporaryLocal;
	final stepLocal:TemporaryLocal;
	final cleanupsLocal:TemporaryLocal;
	final unwindLocal:TemporaryLocal;
	final caughtExLocal:TemporaryLocal;
	final usesCleanups:Bool;

	final hoistedDecls:Array<AstStatement> = [];
	final states:Array<Array<AstStatement>> = [];
	final stateHandlers:Array<Int> = [];
	final stateHandlerDepths:Array<Null<TemporaryLocal>> = [];
	var activeHandlerState:Int = -1;
	var activeHandlerDepth:Null<TemporaryLocal> = null;
	var currentState:Int = 0;
	var nextId:Int = 0;

	/** What the typer carries from state to state (`AsyncFacts`). */
	final plan = new AsyncPlan();

	/** The states in the order their bodies were made: but for loops and handlers, a state follows every state that jumps to it. */
	final order:Array<Int> = [0];

	/** Every write of a slot by the states, in the order their bodies were made (`writtenSince`). */
	final slotWrites:Array<AsyncSlot> = [];

	function new(span:SourceSpan, isVoid:Bool, isInferredValue:Bool, usesCleanups:Bool,
			temporaries:TemporaryNumbers) {
		this.span = span;
		this.isVoid = isVoid;
		this.isInferredValue = isInferredValue;
		this.usesCleanups = usesCleanups;
		this.temporaries = temporaries;
		this.promiseLocal = temporaries.make("__async_promise");
		this.syncOutcomeLocal = temporaries.make("__async_syncOutcome");
		this.doneLocal = temporaries.make("__async_done");
		this.resultSlotLocal = temporaries.make("__async_resultSlot");
		this.ensurePromiseFnLocal = temporaries.make("__async_ensurePromiseFn");
		this.settleFnLocal = temporaries.make("__async_settleFn");
		this.cancelPromiseFnLocal = temporaries.make("__async_cancelPromiseFn");
		this.stopPromiseFnLocal = temporaries.make("__async_stopPromiseFn");
		this.failPromiseFnLocal = temporaries.make("__async_failPromiseFn");
		this.stateLocal = temporaries.make(AsyncPlan.STATE);
		this.cancelledLocal = temporaries.make("__async_cancelled");
		this.cancelActiveLocal = temporaries.make("__async_cancelActive");
		this.runningLocal = temporaries.make("__async_running");
		this.pendingLocal = temporaries.make("__async_pending");
		this.stepLocal = temporaries.make("__async_step");
		this.cleanupsLocal = temporaries.make(AsyncPlan.CLEANUPS);
		this.unwindLocal = temporaries.make(AsyncPlan.UNWIND);
		this.caughtExLocal = temporaries.make("__async_ex");
		this.states.push([]);
		this.plan.states.push(new AsyncState());
		this.stateLocal.asyncPlan = plan;
		this.stateHandlers.push(-1);
		this.stateHandlerDepths.push(null);
		this.currentState = 0;
	}

	/**
	 * Lowers `statements` (the body of an `async` function or lambda) into synchronous statements returning
	 * `std.async.Future<T>`.
	 *
	 * - Functions with no `await` expressions take a direct synchronous fast-path (no state machine, no `Promise`).
	 * - Functions with `await` expressions lazily allocate `std.async.Promise<T>` only on the first genuinely
	 *   pending `await`, returning `Future.resolved` / `Future.fromOutcome` / `Future.failed` / `Future.cancelled` /
	 *   `Future.stopped` directly when completing synchronously.
	 */
	public static function lower(statements:Array<AstStatement>, span:SourceSpan, isVoid:Bool,
			isInferredValue:Bool, temporaries:TemporaryNumbers):Array<AstStatement> {
		if (!containsAwaitStmts(statements)) {
			var lowerer = new AsyncLowerer(span, isVoid, isInferredValue, false, temporaries);
			return lowerer.buildSyncOnly(statements);
		}
		var usesCleanups = containsCleanupStmts(statements);
		var lowerer = new AsyncLowerer(span, isVoid, isInferredValue, usesCleanups, temporaries);
		return lowerer.build(statements);
	}

	/** The type of the slot that holds an inferred result, of type `value`, as `storeResultStmt` keeps it. */
	public static function resultSlotType(value:CompilerType):CompilerType
		return TArray(TInstance(NominalKind.Enum, DeclarationId.of(StdlibNames.OUTCOME), [value]));

	/**
	 * Whether a body whose result nothing declares answers no value, so that its future is a `Future<Void>`: as in a body that
	 * is not async, one with no value to return does, and one with a `return;`. So does one whose end is reached without a
	 * value, unless a `return` written in it has one.
	 */
	public static function answersNothing(statements:Array<AstStatement>):Bool
		return anyReturn(statements, stmt -> stmt.match(ReturnVoid(_)))
			|| !anyReturn(statements, stmt -> stmt.match(Return(_, _)))
			|| (completesNormally(statements) && !anyReturn(statements, isWrittenReturn));

	/** Whether `stmt` is a `return expr;` of the program's, not one the parser made (`isImplicitReturn`). */
	static function isWrittenReturn(stmt:AstStatement):Bool
		return switch stmt {
			case Return(expression, s): !isImplicitReturn(expression, s);
			default: false;
		};

	/**
	 * Whether control can come to the end of `statements`. A loop on a literal `true` is taken not to end, even with a
	 * `break`.
	 */
	static function completesNormally(statements:Array<AstStatement>):Bool
		return statements.length == 0 || switch statements[statements.length - 1] {
			case Return(_, _), ReturnVoid(_), Throw(_, _), While(BoolLiteral(true, _), _, _), ErrorStatement(_): false;
			case AnnotatedStatement(_, inner, _): completesNormally([inner]);
			case If(_, thenBranch, elseBranch, _): completesNormally(thenBranch) || completesNormally(elseBranch);
			case Switch(_, cases, defaultBranch, hasDefault, _):
				for (c in cases)
					if (completesNormally(c.statements))
						return true;
				hasDefault && completesNormally(defaultBranch);
			case Try(tryBranch, catches, _):
				for (c in catches)
					if (completesNormally(c.statements))
						return true;
				completesNormally(tryBranch);
			default: true;
		};

	/** Whether `test` holds for a statement of `statements`, or within one, outside nested lambdas. */
	static function anyReturn(statements:Array<AstStatement>, test:AstStatement->Bool):Bool {
		for (stmt in statements)
			if (test(stmt) || anyReturnWithin(stmt, test))
				return true;
		return false;
	}

	static function anyReturnWithin(stmt:AstStatement, test:AstStatement->Bool):Bool
		return switch stmt {
			case AnnotatedStatement(_, inner, _): anyReturn([inner], test);
			case If(_, thenBranch, elseBranch, _): anyReturn(thenBranch, test) || anyReturn(elseBranch, test);
			case While(_, body, _), DoWhile(body, _, _), ForIn(_, _, _, body, _, _, _), Defer(body, _):
				anyReturn(body, test);
			case Switch(_, cases, defaultBranch, _, _):
				for (c in cases)
					if (anyReturn(c.statements, test))
						return true;
				anyReturn(defaultBranch, test);
			case Try(tryBranch, catches, _):
				for (c in catches)
					if (anyReturn(c.statements, test))
						return true;
				anyReturn(tryBranch, test);
			default: false;
		};

	function genSpan(tag:String, ?base:SourceSpan):SourceSpan {
		var s = base == null ? span : base;
		return SourceSpan.generatedIn(s.file, s.start, s.end, 'async:$tag:${nextId++}');
	}

	inline function newState():Int {
		var id = states.length;
		states.push([]);
		plan.states.push(new AsyncState());
		stateHandlers.push(activeHandlerState);
		stateHandlerDepths.push(activeHandlerDepth);
		return id;
	}

	/** The statements that follow are those of state `id`, which begins here. */
	function enterState(id:Int):Void {
		currentState = id;
		order.push(id);
	}

	/** Records that a state writes `slot`, or with `byClosure` a closure, which may run at any call. */
	function slotWritten(slot:TemporaryLocal, byClosure:Bool):Void {
		var written = slot.asyncSlot;
		if (written == null)
			return;
		slotWrites.push(written);
		if (byClosure)
			written.closureWritten = true;
	}

	/** Control comes back to state `id` after the slot writes made since `mark` (a length of `slotWrites`). */
	function writtenSince(id:Int, mark:Int):Void
		plan.states[id].rewritten = slotWrites.slice(mark);

	/** What `rewrite` makes of the loop at `s`, which stays a loop within a state. */
	function rewriteLoop<T>(s:SourceSpan, rewrite:() -> T):T {
		var mark = slotWrites.length, loop = rewrite();
		plan.recordLoop(s.start, slotWrites.slice(mark));
		return loop;
	}

	inline function emit(stmt:AstStatement):Void
		states[currentState].push(stmt);

	function stateTerminated():Bool {
		var body = states[currentState];
		if (body.length == 0)
			return false;
		return switch body[body.length - 1] {
			case Return(_, _) | ReturnVoid(_) | Break(_) | Continue(_) | Throw(_, _): true;
			default: false;
		};
	}

	function emitJump(targetState:Int, s:SourceSpan):Void {
		if (stateTerminated())
			return;
		emit(TemporaryAssignment(stateLocal, IntegerLiteral(targetState, s), s));
		emit(Continue(s));
	}

	function emitStoreSlot(slot:TemporaryLocal, value:AstExpression, s:SourceSpan, ?type:AstType):Void {
		var tmp = temporaries.make('__async_tmp_${nextId++}');
		var declType:Null<AstType> = (type == null || type.match(InferredType)) ? null : type;
		emit(TemporaryDeclaration(tmp, declType, value, s));
		emit(storeSlotStmt(slot, TemporaryVariable(tmp, s), s));
	}

	function storeSlotStmt(slot:TemporaryLocal, value:AstExpression, s:SourceSpan,
			byClosure:Bool = false):AstStatement {
		slotWritten(slot, byClosure);
		var slotVar = TemporaryVariable(slot, s);
		var isEmpty = Equal(Member(slotVar, "length", s), IntegerLiteral(0, s), s);
		var pushStmt = Expression(MethodCall(slotVar, "push", [value], s), s);
		var setStmt = IndexAssignment(slotVar, IntegerLiteral(0, s), value, s);
		return If(isEmpty, [pushStmt], [setStmt], s);
	}

	static inline function readSlot(slot:TemporaryLocal, s:SourceSpan):AstExpression
		return Index(TemporaryVariable(slot, s), IntegerLiteral(0, s), s);

	/**
	 * Resolves a possibly dotted name like `"p.a.b"` when its root `"p"` is a lifted local in `env`,
	 * returning `{owner: AstExpression, tail: String}` for the final member/method or `null` if not lifted.
	 */
	static function resolveLiftedDotted(name:String, env:Map<String, TemporaryLocal>,
			s:SourceSpan):Null<{
				owner:AstExpression,
				tail:String
			}> {
		var dot = name.indexOf(".");
		if (dot <= 0)
			return null;
		var slot = env.get(name.substr(0, dot));
		if (slot == null)
			return null;
		var parts = name.substr(dot + 1).split(".");
		var cur:AstExpression = readSlot(slot, s);
		for (i in 0...parts.length - 1)
			cur = Member(cur, parts[i], s);
		return {owner: cur, tail: parts[parts.length - 1]};
	}

	function allocSlot(prefix:String, elementType:Null<AstType>, s:SourceSpan):TemporaryLocal {
		var slot = temporaries.make('__async_${prefix}_${nextId++}');
		slot.asyncSlot = new AsyncSlot(plan, prefix);
		var arrayType:Null<AstType> = (elementType == null || elementType.match(InferredType)) ? null
			: ArrayType(elementType);
		hoistedDecls.push(TemporaryDeclaration(slot, arrayType, ArrayLiteral([], s), s));
		return slot;
	}

	function emitUnwindCall(depthExpr:AstExpression, suppress:Bool, s:SourceSpan):AstStatement {
		return Expression(ClosureCall(TemporaryVariable(unwindLocal, s), [depthExpr, BoolLiteral(suppress, s)], s), s);
	}

	function emitUnwindToZero(suppress:Bool, s:SourceSpan, out:Array<AstStatement>):Void {
		if (usesCleanups)
			out.push(emitUnwindCall(IntegerLiteral(0, s), suppress, s));
	}

	function emitUnwindToSlot(depthSlot:Null<TemporaryLocal>, suppress:Bool, s:SourceSpan,
			out:Array<AstStatement>):Void {
		if (usesCleanups && depthSlot != null)
			out.push(emitUnwindCall(readSlot(depthSlot, s), suppress, s));
	}

	function emitSaveDepth(prefix:String, s:SourceSpan):TemporaryLocal {
		var depthSlot = allocSlot(prefix, IntType, s);
		emitStoreSlot(depthSlot, Member(TemporaryVariable(cleanupsLocal, s), "length", s), s);
		return depthSlot;
	}

	function emitPushCleanup(fnBody:Array<AstStatement>, tag:String, s:SourceSpan, out:Array<AstStatement>):Void {
		var cSpan = genSpan(tag, s);
		var cb = Lambda([], fnBody, 'async_${tag}_${nextId++}', cSpan);
		out.push(Expression(MethodCall(TemporaryVariable(cleanupsLocal, s), "push", [cb], s), s));
	}

	function emitScopedCleanupPush(slot:TemporaryLocal, s:SourceSpan, out:Array<AstStatement>):Void {
		var dSpan = genSpan("scopedDisp", s);
		var dispCheck = temporaries.make('__async_disp_${nextId++}');
		var dispBody:Array<AstStatement> = [
			TemporaryDeclaration(dispCheck, NullableType(NamedType(StdlibNames.DISPOSABLE)), readSlot(slot, dSpan),
				dSpan),
			If(NotEqual(TemporaryVariable(dispCheck, dSpan), NullLiteral(dSpan), dSpan), [
				Expression(MethodCall(TemporaryVariable(dispCheck, dSpan), "dispose", [], dSpan), dSpan)
			], [], dSpan)
		];
		emitPushCleanup(dispBody, "scoped", s, out);
	}

	function emitRethrowException(exVar:AstExpression, s:SourceSpan):AstStatement {
		return AnnotatedStatement(NullSafetyOff, Throw(MethodCall(exVar, "unwrap", [], s), s), s);
	}

	function buildUnwindLambda(s:SourceSpan):AstExpression {
		var uSpan = genSpan("unwind", s);
		var targetLocal = temporaries.make('__async_target_${nextId++}');
		var suppressLocal = temporaries.make('__async_suppress_${nextId++}');
		var errLocal = temporaries.make('__async_uerr_${nextId++}');
		var fnLocal = temporaries.make('__async_ufn_${nextId++}');
		var ceName = '__async_uce_${nextId++}';
		var rethrowLocal = temporaries.make('__async_urethrow_${nextId++}');
		var exType = NamedType(StdlibNames.EXCEPTION);

		var loopBody:Array<AstStatement> = [
			TemporaryDeclaration(fnLocal, null,
				MethodCall(TemporaryVariable(cleanupsLocal, uSpan), "pop", [], uSpan), uSpan),
			If(NotEqual(TemporaryVariable(fnLocal, uSpan), NullLiteral(uSpan), uSpan), [
				Try([Expression(ClosureCall(TemporaryVariable(fnLocal, uSpan), [], uSpan), uSpan)], [
					{
						name: ceName,
						nameSpan: uSpan,
						type: exType,
						statements: [
							If(And(Not(TemporaryVariable(suppressLocal, uSpan), uSpan),
								Equal(TemporaryVariable(errLocal, uSpan), NullLiteral(uSpan), uSpan), uSpan), [
									TemporaryAssignment(errLocal, Variable(ceName, uSpan, AstReference.BARE), uSpan)
								], [], uSpan)
						],
						span: uSpan
					}
				], uSpan)
			], [], uSpan)
		];

		var body:Array<AstStatement> = [
			TemporaryDeclaration(errLocal, NullableType(exType), NullLiteral(uSpan), uSpan),
			While(Greater(Member(TemporaryVariable(cleanupsLocal, uSpan), "length", uSpan),
				TemporaryVariable(targetLocal, uSpan), uSpan), loopBody, uSpan),
			If(NotEqual(TemporaryVariable(errLocal, uSpan), NullLiteral(uSpan), uSpan), [
				TemporaryDeclaration(rethrowLocal, exType, TemporaryVariable(errLocal, uSpan), uSpan),
				emitRethrowException(TemporaryVariable(rethrowLocal, uSpan), uSpan)
			], [], uSpan)
		];

		var targetArg:AstArgument = {
			name: targetLocal.name,
			type: IntType,
			span: uSpan,
			nameSpan: uSpan,
			optional: false,
			local: targetLocal
		};
		var suppressArg:AstArgument = {
			name: suppressLocal.name,
			type: BoolType,
			span: uSpan,
			nameSpan: uSpan,
			optional: false,
			local: suppressLocal
		};
		return Lambda([targetArg, suppressArg], body, 'async_unwind_${nextId++}', uSpan);
	}

	function emitPromiseInit(s:SourceSpan):AstExpression {
		return isVoid
			? NewGeneric(StdlibNames.PROMISE, [VoidType], [], s)
			: New(StdlibNames.PROMISE, [], s);
	}

	function buildCancelCallback(base:SourceSpan):AstExpression {
		var cancelSpan = genSpan("setControls", base);
		var cancelFnLocal = temporaries.make('__async_cancelFn_${nextId++}');
		return Lambda([], [
			TemporaryAssignment(cancelledLocal, BoolLiteral(true, cancelSpan), cancelSpan),
			TemporaryDeclaration(cancelFnLocal, null, TemporaryVariable(cancelActiveLocal, cancelSpan), cancelSpan),
			If(NotEqual(TemporaryVariable(cancelFnLocal, cancelSpan), NullLiteral(cancelSpan), cancelSpan), [
				TemporaryAssignment(cancelActiveLocal, NullLiteral(cancelSpan), cancelSpan),
				Expression(ClosureCall(TemporaryVariable(cancelFnLocal, cancelSpan), [], cancelSpan), cancelSpan)
			], [], cancelSpan)
		], 'async_cancel_${nextId++}', cancelSpan);
	}

	function emitEnsurePromiseStmts(s:SourceSpan, out:Array<AstStatement>):Void {
		if (isInferredValue) {
			out.push(Expression(ClosureCall(TemporaryVariable(ensurePromiseFnLocal, s), [], s), s));
		} else {
			var pSpan = genSpan("ensurePromise", s);
			var pLocal = temporaries.make('__async_p_${nextId++}');
			out.push(If(Equal(TemporaryVariable(promiseLocal, pSpan), NullLiteral(pSpan), pSpan), [
				TemporaryAssignment(promiseLocal, emitPromiseInit(pSpan), pSpan),
				TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, pSpan), pSpan),
				If(NotEqual(TemporaryVariable(pLocal, pSpan), NullLiteral(pSpan), pSpan), [
					Expression(MethodCall(TemporaryVariable(pLocal, pSpan), "setControls", [buildCancelCallback(pSpan)],
						pSpan), pSpan)
				], [], pSpan)
			], [], pSpan));
		}
	}

	/** Runs every cleanup before the future is cancelled or stopped. What one throws fails the future instead. */
	function emitUnwindOrFail(resetRunning:Bool, s:SourceSpan):AstStatement {
		var name = '__async_unwound_${nextId++}';
		var catchBody:Array<AstStatement> = [];
		if (resetRunning)
			catchBody.push(TemporaryAssignment(runningLocal, BoolLiteral(false, s), s));
		emitFailStmts(Variable(name, s, AstReference.BARE), s, catchBody);
		return Try([emitUnwindCall(IntegerLiteral(0, s), false, s)], [
			{
				name: name,
				nameSpan: s,
				type: NamedType(StdlibNames.EXCEPTION),
				statements: catchBody,
				span: s
			}
		], s);
	}

	/**
	 * Fails the promise with `error`, or where nothing waited yet leaves it in `caughtExLocal`, for the function to return a
	 * failed future (`build`).
	 */
	function emitFailStmts(error:AstExpression, s:SourceSpan, out:Array<AstStatement>):Void {
		out.push(TemporaryAssignment(caughtExLocal, error, s));
		if (isInferredValue)
			out.push(Expression(ClosureCall(TemporaryVariable(failPromiseFnLocal, s), [], s), s));
		else
			emitFailPromiseStmts(s, out);
	}

	function emitFailPromiseStmts(s:SourceSpan, out:Array<AstStatement>):Void {
		var pLocal = temporaries.make('__async_p_${nextId++}');
		var eLocal = temporaries.make('__async_e_${nextId++}');
		out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
		out.push(TemporaryDeclaration(eLocal, null, TemporaryVariable(caughtExLocal, s), s));
		out.push(If(And(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s),
			NotEqual(TemporaryVariable(eLocal, s), NullLiteral(s), s), s), [
				Expression(MethodCall(TemporaryVariable(pLocal, s), "fail", [TemporaryVariable(eLocal, s)], s), s)
			], [], s));
	}

	/** The state is over, so that what an observer of the future throws as it settles is not the body's to handle. */
	function emitSettled(s:SourceSpan, out:Array<AstStatement>):Void
		out.push(TemporaryAssignment(stateLocal, IntegerLiteral(SETTLED, s), s));

	function emitCancelWithCleanupStmts(resetRunning:Bool, s:SourceSpan):Array<AstStatement> {
		var out:Array<AstStatement> = [];
		if (usesCleanups) {
			out.push(emitUnwindOrFail(resetRunning, s));
		}
		if (resetRunning)
			out.push(TemporaryAssignment(runningLocal, BoolLiteral(false, s), s));
		emitCancelPromiseStmts(s, out);
		return out;
	}

	function emitStopWithCleanupStmts(resetRunning:Bool, s:SourceSpan):Array<AstStatement> {
		var out:Array<AstStatement> = [];
		if (usesCleanups) {
			out.push(emitUnwindOrFail(resetRunning, s));
		}
		if (resetRunning)
			out.push(TemporaryAssignment(runningLocal, BoolLiteral(false, s), s));
		emitStopPromiseStmts(s, out);
		return out;
	}

	function emitCompleteVoidStmts(s:SourceSpan, out:Array<AstStatement>):Void {
		emitUnwindToZero(false, s, out);
		emitSettled(s, out);
		out.push(TemporaryAssignment(runningLocal, BoolLiteral(false, s), s));
		out.push(TemporaryAssignment(doneLocal, IntegerLiteral(1, s), s));
		var pLocal = temporaries.make('__async_p_${nextId++}');
		out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
		out.push(If(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s), [
			Expression(MethodCall(TemporaryVariable(pLocal, s), "complete", [], s), s)
		], [], s));
		out.push(ReturnVoid(s));
	}

	static function copyEnv(env:Map<String, TemporaryLocal>):Map<String, TemporaryLocal> {
		var copy:Map<String, TemporaryLocal> = [];
		for (k => v in env)
			copy.set(k, v);
		return copy;
	}

	function emitCancelPromiseStmts(s:SourceSpan, out:Array<AstStatement>):Void {
		if (isInferredValue) {
			out.push(TemporaryAssignment(doneLocal, IntegerLiteral(2, s), s));
			out.push(Expression(ClosureCall(TemporaryVariable(cancelPromiseFnLocal, s), [], s), s));
		} else if (isVoid) {
			out.push(TemporaryAssignment(doneLocal, IntegerLiteral(2, s), s));
			var pLocal = temporaries.make('__async_p_${nextId++}');
			out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
			out.push(If(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s), [
				Expression(MethodCall(TemporaryVariable(pLocal, s), "cancel", [], s), s)
			], [], s));
		} else {
			var cancelledExpr = Variable(StdlibNames.OUTCOME + ".Cancelled", s);
			out.push(TemporaryAssignment(syncOutcomeLocal, cancelledExpr, s));
			var pLocal = temporaries.make('__async_p_${nextId++}');
			out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
			out.push(If(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s), [
				Expression(MethodCall(TemporaryVariable(pLocal, s), "cancel", [], s), s)
			], [], s));
		}
	}

	function emitStopPromiseStmts(s:SourceSpan, out:Array<AstStatement>):Void {
		var stoppedExpr = Variable(StdlibNames.OUTCOME + ".Stopped", s);
		if (isInferredValue) {
			out.push(TemporaryAssignment(doneLocal, IntegerLiteral(3, s), s));
			out.push(Expression(ClosureCall(TemporaryVariable(stopPromiseFnLocal, s), [], s), s));
		} else if (isVoid) {
			out.push(TemporaryAssignment(doneLocal, IntegerLiteral(3, s), s));
			var pLocal = temporaries.make('__async_p_${nextId++}');
			out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
			out.push(If(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s), [
				Expression(MethodCall(TemporaryVariable(pLocal, s), "resolve", [stoppedExpr], s), s)
			], [], s));
		} else {
			out.push(TemporaryAssignment(syncOutcomeLocal, stoppedExpr, s));
			var pLocal = temporaries.make('__async_p_${nextId++}');
			out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
			out.push(If(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s), [
				Expression(MethodCall(TemporaryVariable(pLocal, s), "resolve", [stoppedExpr], s), s)
			], [], s));
		}
	}

	/**
	 * Whether the parser made this return of the last expression of an arrow function, rather than the program. Where the
	 * result is `Future<Void>`, that expression is a statement.
	 */
	static function isImplicitReturn(expression:AstExpression, s:SourceSpan):Bool
		return Parser.expressionSpan(expression).start == s.start;

	static function requireImplicitReturn(expression:AstExpression, s:SourceSpan):Void {
		if (!isImplicitReturn(expression, s))
			throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				'An `async` function that returns `std.async.Future<Void>` cannot return a value', s));
	}

	/**
	 * Keeps the value of an inferred result. The slot holds outcomes rather than values: what `valExpr` is comes out only as
	 * it is typed, and where it is Void there is no value to hold (docs/design/ERROR_MODEL.md, "`Void` is the unit type").
	 */
	function storeResultStmt(valExpr:AstExpression, s:SourceSpan):AstStatement
		return Expression(MethodCall(TemporaryVariable(resultSlotLocal, s), "push",
			[Call(StdlibNames.OUTCOME + ".Success", [valExpr], s)], s), s);

	/** The outcome `storeResultStmt` kept last: a cleanup that throws can leave one before it. */
	function storedResult(s:SourceSpan):AstExpression {
		var slot = TemporaryVariable(resultSlotLocal, s);
		return Index(slot, Sub(Member(slot, "length", s), IntegerLiteral(1, s), s), s);
	}

	/** Completes with the inferred result already kept by `storeResultStmt`. */
	function emitCompleteStoredStmts(s:SourceSpan, out:Array<AstStatement>):Void {
		emitUnwindToZero(false, s, out);
		emitSettled(s, out);
		out.push(TemporaryAssignment(runningLocal, BoolLiteral(false, s), s));
		out.push(TemporaryAssignment(doneLocal, IntegerLiteral(1, s), s));
		out.push(Expression(ClosureCall(TemporaryVariable(settleFnLocal, s), [], s), s));
		out.push(ReturnVoid(s));
	}

	/**
	 * The statements that return `expression`, the last of an arrow function, with a branch of its own for each value it
	 * chooses between. No slot then has to hold what the branches await, which may be Void.
	 */
	static function implicitReturns(expression:AstExpression):Array<AstStatement> {
		var s = Parser.expressionSpan(expression);
		return switch expression {
			case BlockExpression(statements, result, _): statements.concat(implicitReturns(result));
			case Conditional(cond, whenTrue, whenFalse, _):
				[If(cond, implicitReturns(whenTrue), implicitReturns(whenFalse), s)];
			case SwitchExpression(subject, cases, defaultResult, _):
				[Switch(subject, [
					for (c in cases) {
						patterns: c.patterns,
						guard: c.guard,
						statements: implicitReturns(c.result),
						span: c.span
					}
				], defaultResult == null ? [] : implicitReturns(defaultResult), defaultResult != null, s)];
			default: [Return(expression, s)];
		};
	}

	/** Whether `expression` awaits in a value it chooses, so that `implicitReturns` has to return each on its own. */
	static function choosesAwait(expression:AstExpression):Bool
		return switch expression {
			case Conditional(_, whenTrue, whenFalse, _): containsAwaitExpr(whenTrue) || containsAwaitExpr(whenFalse);
			case SwitchExpression(_, cases, defaultResult, _):
				if (defaultResult != null && containsAwaitExpr(defaultResult))
					return true;
				for (c in cases)
					if (containsAwaitExpr(c.result))
						return true;
				false;
			default: false;
		};

	function emitCompleteValueStmts(valExpr:AstExpression, s:SourceSpan, out:Array<AstStatement>):Void {
		if (isInferredValue) {
			out.push(storeResultStmt(valExpr, s));
			emitCompleteStoredStmts(s, out);
			return;
		} else {
			out.push(TemporaryAssignment(syncOutcomeLocal,
				Call(StdlibNames.OUTCOME + ".Success", [valExpr], s), s));
			emitUnwindToZero(false, s, out);
			emitSettled(s, out);
			out.push(TemporaryAssignment(runningLocal, BoolLiteral(false, s), s));
			var pLocal = temporaries.make('__async_p_${nextId++}');
			var oLocal = temporaries.make('__async_o_${nextId++}');
			out.push(TemporaryDeclaration(pLocal, null, TemporaryVariable(promiseLocal, s), s));
			out.push(If(NotEqual(TemporaryVariable(pLocal, s), NullLiteral(s), s), [
				TemporaryDeclaration(oLocal, null, TemporaryVariable(syncOutcomeLocal, s), s),
				If(NotEqual(TemporaryVariable(oLocal, s), NullLiteral(s), s), [
					Expression(MethodCall(TemporaryVariable(pLocal, s), "resolve", [TemporaryVariable(oLocal, s)], s),
						s)
				], [], s)
			], [], s));
		}
		out.push(ReturnVoid(s));
	}

	function lowerPropagateExpr(valExpr:AstExpression, s:SourceSpan):AstExpression {
		var pSpan = genSpan("propagate", s);
		var okName = '__async_ok_${nextId++}';
		var errName = '__async_err_${nextId++}';
		var errStmts:Array<AstStatement> = [];
		emitCompleteValueStmts(Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
			AstReference.BARE),
			pSpan, errStmts);
		return SwitchExpression(valExpr, [
			{
				patterns: [
					Call(StdlibNames.RESULT + ".Ok", [Variable(okName, pSpan, AstReference.BARE)], pSpan,
						AstReference.BARE)
				],
				guard: null,
				result: Variable(okName, pSpan, AstReference.BARE),
				span: pSpan
			},
			{
				patterns: [
					Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
						AstReference.BARE)
				],
				guard: null,
				result: BlockExpression(errStmts, NullLiteral(pSpan), pSpan),
				span: pSpan
			}
		], null, pSpan);
	}

	function emitPropagateStmt(valExpr:AstExpression, s:SourceSpan, out:Array<AstStatement>):Void {
		var pSpan = genSpan("propagateStmt", s);
		var errName = '__async_err_${nextId++}';
		var errStmts:Array<AstStatement> = [];
		emitCompleteValueStmts(Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
			AstReference.BARE),
			pSpan, errStmts);
		out.push(Switch(valExpr, [
			{
				patterns: [
					Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
						AstReference.BARE)
				],
				guard: null,
				statements: errStmts,
				span: pSpan
			}
		], [], true, pSpan));
	}

	function build(statements:Array<AstStatement>):Array<AstStatement> {
		var s = genSpan("root");
		var env:Map<String, TemporaryLocal> = [];
		lowerStatements(statements, env, -1, -1, null, null);

		// Finish the final fallthrough state.
		if (!stateTerminated()) {
			if (isVoid) {
				emitCompleteVoidStmts(s, states[currentState]);
			} else {
				emit(Break(s));
			}
		}

		// Build switch (__state) cases.
		var switchCases:Array<AstSwitchCase> = [];
		if (order.length != states.length)
			throw new InternalError("A state of an async body has no statements of its own, or two sets");
		// In the order they were made, which is the order the typer carries facts from one to the next in (`AsyncFacts`).
		for (i in order) {
			var body = states[i];
			if (body.length == 0)
				body.push(Break(s));
			switchCases.push({
				patterns: [IntegerLiteral(i, s)],
				guard: null,
				statements: body,
				span: s
			});
		}

		var dispatchStmt:AstStatement = Switch(TemporaryVariable(stateLocal, s), switchCases, [Break(s)], true, s);
		var exSpan = genSpan("dispatchCatch", s);
		var caughtName = '__async_caught_${nextId++}';
		var caughtVar = Variable(caughtName, exSpan, AstReference.BARE);
		var unhandledStmts:Array<AstStatement> = [
			If(Equal(TemporaryVariable(stateLocal, exSpan), IntegerLiteral(SETTLED, exSpan), exSpan),
				[emitRethrowException(caughtVar, exSpan)], [], exSpan)
		];
		emitUnwindToZero(true, exSpan, unhandledStmts);
		emitSettled(exSpan, unhandledStmts);
		unhandledStmts.push(TemporaryAssignment(runningLocal, BoolLiteral(false, exSpan), exSpan));
		emitFailStmts(caughtVar, exSpan, unhandledStmts);
		unhandledStmts.push(ReturnVoid(exSpan));

		var handlerCases:Array<AstSwitchCase> = [];
		for (i in 0...stateHandlers.length) {
			var handler = stateHandlers[i];
			if (handler >= 0) {
				var hStmts:Array<AstStatement> = [];
				emitUnwindToSlot(stateHandlerDepths[i], true, exSpan, hStmts);
				hStmts.push(TemporaryAssignment(caughtExLocal, caughtVar, exSpan));
				hStmts.push(TemporaryAssignment(stateLocal, IntegerLiteral(handler, exSpan), exSpan));
				hStmts.push(Continue(exSpan));
				handlerCases.push({
					patterns: [IntegerLiteral(i, exSpan)],
					guard: null,
					statements: hStmts,
					span: exSpan
				});
			}
		}
		var catchBody:Array<AstStatement> = handlerCases.length > 0
			? [Switch(TemporaryVariable(stateLocal, exSpan), handlerCases, unhandledStmts, true, exSpan)]
			: unhandledStmts;
		dispatchStmt = Try([dispatchStmt], [
			{
				name: caughtName,
				nameSpan: exSpan,
				type: NamedType(StdlibNames.EXCEPTION),
				statements: catchBody,
				span: exSpan
			}
		], exSpan);

		var cancelEarlyStmts = emitCancelWithCleanupStmts(true, s);
		cancelEarlyStmts.push(ReturnVoid(s));
		var innerLoopBody:Array<AstStatement> = [
			If(TemporaryVariable(cancelledLocal, s), cancelEarlyStmts, [], s),
			dispatchStmt
		];

		var outerLoopBody:Array<AstStatement> = [
			TemporaryAssignment(pendingLocal, BoolLiteral(false, s), s),
			While(BoolLiteral(true, s), innerLoopBody, s),
			If(Not(TemporaryVariable(pendingLocal, s), s), [
				TemporaryAssignment(runningLocal, BoolLiteral(false, s), s),
				ReturnVoid(s)
			], [], s)
		];

		var stepBody:Array<AstStatement> = [
			If(TemporaryVariable(runningLocal, s), [
				TemporaryAssignment(pendingLocal, BoolLiteral(true, s), s),
				ReturnVoid(s)
			], [], s),
			TemporaryAssignment(runningLocal, BoolLiteral(true, s), s),
			While(BoolLiteral(true, s), outerLoopBody, s)
		];

		var voidFnType = FunctionType([], VoidType, []);
		var dummyStepSpan = genSpan("stepDummy");
		var stepSpan = genSpan("step");

		var out:Array<AstStatement> = [];
		if (isInferredValue) {
			var resSlotSpan = genSpan("resultSlot");
			out.push(TemporaryDeclaration(resultSlotLocal, null, ArrayLiteral([], resSlotSpan), resSlotSpan));
			out.push(TemporaryDeclaration(doneLocal, IntType, IntegerLiteral(0, s), s));
			out.push(TemporaryDeclaration(ensurePromiseFnLocal, voidFnType,
				Lambda([], [], 'async_ensurep_init_${nextId++}', genSpan("ensurePInit")), s));
			out.push(TemporaryDeclaration(settleFnLocal, voidFnType,
				Lambda([], [], 'async_settle_init_${nextId++}', genSpan("settleInit")), s));
			out.push(TemporaryDeclaration(cancelPromiseFnLocal, voidFnType,
				Lambda([], [], 'async_cancelp_init_${nextId++}', genSpan("cancelPInit")), s));
			out.push(TemporaryDeclaration(stopPromiseFnLocal, voidFnType,
				Lambda([], [], 'async_stopp_init_${nextId++}', genSpan("stopPInit")), s));
			out.push(TemporaryDeclaration(failPromiseFnLocal, voidFnType,
				Lambda([], [], 'async_failp_init_${nextId++}', genSpan("failPInit")), s));
		} else {
			var pSpan = genSpan("promise", s);
			var pDummy = temporaries.make('__async_pSeed_${nextId++}');
			out.push(TemporaryDeclaration(promiseLocal, null, NullLiteral(pSpan), pSpan));
			var seedBody:Array<AstStatement> = [
				TemporaryDeclaration(pDummy, null, emitPromiseInit(pSpan), pSpan),
				TemporaryAssignment(promiseLocal, TemporaryVariable(pDummy, pSpan), pSpan)
			];
			if (isVoid) {
				out.push(TemporaryDeclaration(doneLocal, IntType, IntegerLiteral(0, s), s));
			} else {
				var oSpan = genSpan("syncOutcome", s);
				out.push(TemporaryDeclaration(syncOutcomeLocal, null, NullLiteral(oSpan), oSpan));
				seedBody.push(TemporaryAssignment(syncOutcomeLocal,
					Member(Member(TemporaryVariable(pDummy, oSpan), "future", oSpan), "outcome", oSpan), oSpan));
			}
			out.push(If(BoolLiteral(false, pSpan), seedBody, [], pSpan));
		}

		out.push(TemporaryDeclaration(stateLocal, IntType, IntegerLiteral(0, s), s));
		out.push(TemporaryDeclaration(cancelledLocal, BoolType, BoolLiteral(false, s), s));
		out.push(TemporaryDeclaration(cancelActiveLocal, NullableType(voidFnType), NullLiteral(s), s));
		out.push(TemporaryDeclaration(runningLocal, BoolType, BoolLiteral(false, s), s));
		out.push(TemporaryDeclaration(pendingLocal, BoolType, BoolLiteral(false, s), s));
		if (usesCleanups) {
			out.push(TemporaryDeclaration(cleanupsLocal, ArrayType(voidFnType), ArrayLiteral([], s), s));
			out.push(TemporaryDeclaration(unwindLocal, FunctionType([IntType, BoolType], VoidType, []),
				buildUnwindLambda(s), s));
		}
		out.push(TemporaryDeclaration(caughtExLocal, NullableType(NamedType(StdlibNames.EXCEPTION)), NullLiteral(s),
			s));

		for (decl in hoistedDecls)
			out.push(decl);

		out.push(TemporaryDeclaration(stepLocal, voidFnType,
			Lambda([], [], 'async_step_init_${nextId++}', dummyStepSpan), s));
		out.push(TemporaryAssignment(stepLocal,
			Lambda([], stepBody, 'async_step_${nextId++}', stepSpan), s));

		if (isInferredValue) {
			// Now `__step` has been typed and bound `resultSlotLocal`'s element type monomorph to concrete `T`.
			var pSpan = genSpan("promise", s);
			var pDummy = temporaries.make('__async_pSeed_${nextId++}');
			out.push(TemporaryDeclaration(promiseLocal, null, NullLiteral(pSpan), pSpan));
			out.push(If(BoolLiteral(false, pSpan), [
				TemporaryDeclaration(pDummy, null, emitPromiseInit(pSpan), pSpan),
				TemporaryAssignment(promiseLocal, TemporaryVariable(pDummy, pSpan), pSpan)
			], [], pSpan));
			var ensureSpan = genSpan("ensureP");
			var ensurePLocal = temporaries.make('__async_ep_${nextId++}');
			out.push(TemporaryAssignment(ensurePromiseFnLocal, Lambda([], [
				If(Equal(TemporaryVariable(promiseLocal, ensureSpan), NullLiteral(ensureSpan), ensureSpan), [
					TemporaryAssignment(promiseLocal, emitPromiseInit(ensureSpan), ensureSpan),
					TemporaryDeclaration(ensurePLocal, null, TemporaryVariable(promiseLocal, ensureSpan), ensureSpan),
					If(NotEqual(TemporaryVariable(ensurePLocal, ensureSpan), NullLiteral(ensureSpan), ensureSpan), [
						Expression(MethodCall(TemporaryVariable(ensurePLocal, ensureSpan), "setControls",
							[buildCancelCallback(ensureSpan)], ensureSpan), ensureSpan)
					], [], ensureSpan)
				], [], ensureSpan)
			], 'async_ensurep_${nextId++}', ensureSpan), ensureSpan));
			var settleSpan = genSpan("settle");
			var settlePLocal = temporaries.make('__async_sp_${nextId++}');
			out.push(TemporaryAssignment(settleFnLocal, Lambda([], [
				TemporaryDeclaration(settlePLocal, null, TemporaryVariable(promiseLocal, settleSpan), settleSpan),
				If(NotEqual(TemporaryVariable(settlePLocal, settleSpan), NullLiteral(settleSpan), settleSpan), [
					Expression(MethodCall(TemporaryVariable(settlePLocal, settleSpan), "resolve",
						[storedResult(settleSpan)], settleSpan), settleSpan)
				], [], settleSpan)
			], 'async_settle_${nextId++}', settleSpan), settleSpan));
			var cancelPSpan = genSpan("cancelP");
			var cancelPLocal = temporaries.make('__async_cp_${nextId++}');
			out.push(TemporaryAssignment(cancelPromiseFnLocal, Lambda([], [
				TemporaryDeclaration(cancelPLocal, null, TemporaryVariable(promiseLocal, cancelPSpan), cancelPSpan),
				If(NotEqual(TemporaryVariable(cancelPLocal, cancelPSpan), NullLiteral(cancelPSpan), cancelPSpan), [
					Expression(MethodCall(TemporaryVariable(cancelPLocal, cancelPSpan), "cancel", [], cancelPSpan),
						cancelPSpan)
				], [], cancelPSpan)
			], 'async_cancelp_${nextId++}', cancelPSpan), cancelPSpan));
			var stopPSpan = genSpan("stopP");
			var stopPLocal = temporaries.make('__async_stp_${nextId++}');
			var stoppedExpr = Variable(StdlibNames.OUTCOME + ".Stopped", stopPSpan);
			out.push(TemporaryAssignment(stopPromiseFnLocal, Lambda([], [
				TemporaryDeclaration(stopPLocal, null, TemporaryVariable(promiseLocal, stopPSpan), stopPSpan),
				If(NotEqual(TemporaryVariable(stopPLocal, stopPSpan), NullLiteral(stopPSpan), stopPSpan), [
					Expression(MethodCall(TemporaryVariable(stopPLocal, stopPSpan), "resolve", [stoppedExpr],
						stopPSpan), stopPSpan)
				], [], stopPSpan)
			], 'async_stopp_${nextId++}', stopPSpan), stopPSpan));
			var failPSpan = genSpan("failP");
			var failBody:Array<AstStatement> = [];
			emitFailPromiseStmts(failPSpan, failBody);
			out.push(TemporaryAssignment(failPromiseFnLocal,
				Lambda([], failBody, 'async_failp_${nextId++}', failPSpan), failPSpan));
		}

		out.push(Expression(ClosureCall(TemporaryVariable(stepLocal, s), [], s), s));
		var finalPLocal = temporaries.make('__async_fp_${nextId++}');
		out.push(TemporaryDeclaration(finalPLocal, null, TemporaryVariable(promiseLocal, s), s));
		out.push(If(NotEqual(TemporaryVariable(finalPLocal, s), NullLiteral(s), s), [
			Return(Member(TemporaryVariable(finalPLocal, s), "future", s), s)
		], [], s));
		var finalELocal = temporaries.make('__async_fe_${nextId++}');
		out.push(TemporaryDeclaration(finalELocal, null, TemporaryVariable(caughtExLocal, s), s));
		out.push(If(NotEqual(TemporaryVariable(finalELocal, s), NullLiteral(s), s), [
			Return(Call(StdlibNames.FUTURE + ".failed", [TemporaryVariable(finalELocal, s)], s), s)
		], [], s));
		if (isInferredValue) {
			out.push(Return(SwitchExpression(TemporaryVariable(doneLocal, s), [
				{
					patterns: [IntegerLiteral(2, s)],
					guard: null,
					result: Call(StdlibNames.FUTURE + ".cancelled", [], s),
					span: s
				},
				{
					patterns: [IntegerLiteral(3, s)],
					guard: null,
					result: Call(StdlibNames.FUTURE + ".stopped", [], s),
					span: s
				}
			], Call(StdlibNames.FUTURE + ".fromOutcome", [storedResult(s)], s), s), s));
		} else if (isVoid) {
			out.push(Return(SwitchExpression(TemporaryVariable(doneLocal, s), [
				{
					patterns: [IntegerLiteral(2, s)],
					guard: null,
					result: Call(StdlibNames.FUTURE + ".cancelled", [], s),
					span: s
				},
				{
					patterns: [IntegerLiteral(3, s)],
					guard: null,
					result: Call(StdlibNames.FUTURE + ".stopped", [], s),
					span: s
				}
			], Call(StdlibNames.FUTURE + ".resolvedVoid", [], s), s), s));
		} else {
			var finalOLocal = temporaries.make('__async_fo_${nextId++}');
			out.push(TemporaryDeclaration(finalOLocal, null, TemporaryVariable(syncOutcomeLocal, s), s));
			out.push(If(NotEqual(TemporaryVariable(finalOLocal, s), NullLiteral(s), s), [
				Return(Call(StdlibNames.FUTURE + ".fromOutcome", [TemporaryVariable(finalOLocal, s)], s), s)
			], [], s));
			out.push(Return(Call(StdlibNames.FUTURE + ".cancelled", [], s), s));
		}
		return out;
	}

	/**
	 * Direct synchronous fast-path for `async` functions/lambdas containing zero `await` expressions.
	 * Preserves native `try`/`catch`, `defer`, `scoped var`, and loops without allocating a `Promise`
	 * or building a state machine.
	 */
	function buildSyncOnly(statements:Array<AstStatement>):Array<AstStatement> {
		var s = genSpan("syncRoot");
		var out = rewriteSyncOnlyStmts(statements);
		if (isVoid) {
			var terminated = false;
			if (out.length > 0) {
				terminated = switch out[out.length - 1] {
					case Return(_, _) | ReturnVoid(_) | Throw(_, _): true;
					default: false;
				};
			}
			if (!terminated)
				out.push(Return(Call(StdlibNames.FUTURE + ".resolvedVoid", [], s), s));
		}
		var caughtName = '__async_caught_${nextId++}';
		return [Try(out, [
			{
				name: caughtName,
				nameSpan: s,
				type: NamedType(StdlibNames.EXCEPTION),
				statements: [
					Return(Call(StdlibNames.FUTURE + ".failed", [Variable(caughtName, s, AstReference.BARE)], s), s)
				],
				span: s
			}
		], s)];
	}

	function rewriteSyncOnlyStmts(statements:Array<AstStatement>):Array<AstStatement> {
		var out:Array<AstStatement> = [];
		for (stmt in statements) {
			switch stmt {
				case Return(expression, s) if (isVoid && isImplicitReturn(expression, s)):
					out.push(Expression(rewriteSyncOnlyExpr(expression), s));
					out.push(Return(Call(StdlibNames.FUTURE + ".resolvedVoid", [], s), s));
				default:
					out.push(rewriteSyncOnlyStmt(stmt));
			}
		}
		return out;
	}

	function rewriteSyncOnlyStmt(stmt:AstStatement):AstStatement {
		return switch stmt {
			case AnnotatedStatement(metadata, inner, s):
				AnnotatedStatement(metadata, rewriteSyncOnlyStmt(inner), s);
			case VarDeclaration(name, type, initializer, s, nameSpan, isFinal):
				VarDeclaration(name, type, rewriteSyncOnlyExpr(initializer), s, nameSpan, isFinal);
			case ScopedDeclaration(name, type, initializer, s, nameSpan):
				ScopedDeclaration(name, type, rewriteSyncOnlyExpr(initializer), s, nameSpan);
			case TemporaryDeclaration(local, type, initializer, s):
				TemporaryDeclaration(local, type, rewriteSyncOnlyExpr(initializer), s);
			case TemporaryAssignment(local, expression, s):
				TemporaryAssignment(local, rewriteSyncOnlyExpr(expression), s);
			case DeclaredAssignment(name, declaration, expression, s):
				DeclaredAssignment(name, declaration, rewriteSyncOnlyExpr(expression), s);
			case Assignment(name, expression, s, compound, reference):
				Assignment(name, rewriteSyncOnlyExpr(expression), s, compound, reference);
			case IndexAssignment(array, idx, expression, s):
				IndexAssignment(rewriteSyncOnlyExpr(array), rewriteSyncOnlyExpr(idx), rewriteSyncOnlyExpr(expression),
					s);
			case FieldAssignment(object, field, expression, s):
				FieldAssignment(rewriteSyncOnlyExpr(object), field, rewriteSyncOnlyExpr(expression), s);
			case Return(expression, s):
				Return(Call(StdlibNames.FUTURE + ".resolved", [rewriteSyncOnlyExpr(expression)], s), s);
			case ReturnVoid(s):
				Return(Call(StdlibNames.FUTURE + ".resolvedVoid", [], s), s);
			case Throw(expression, s):
				Throw(rewriteSyncOnlyExpr(expression), s);
			case Defer(body, s):
				Defer(rewriteSyncOnlyStmts(body), s);
			case Try(tryBranch, catches, s):
				Try(rewriteSyncOnlyStmts(tryBranch), [
					for (c in catches) {
						name: c.name,
						nameSpan: c.nameSpan,
						type: c.type,
						statements: rewriteSyncOnlyStmts(c.statements),
						span: c.span
					}
				], s);
			case If(cond, thenBranch, elseBranch, s):
				If(rewriteSyncOnlyExpr(cond), rewriteSyncOnlyStmts(thenBranch), rewriteSyncOnlyStmts(elseBranch), s);
			case While(cond, body, s):
				While(rewriteSyncOnlyExpr(cond), rewriteSyncOnlyStmts(body), s);
			case DoWhile(body, cond, s):
				DoWhile(rewriteSyncOnlyStmts(body), rewriteSyncOnlyExpr(cond), s);
			case ForIn(keyName, valueName, iterable, body, s, keySpan, valueSpan):
				ForIn(keyName, valueName, rewriteSyncOnlyExpr(iterable), rewriteSyncOnlyStmts(body), s, keySpan,
					valueSpan);
			case Switch(expression, cases, defaultBranch, hasDefault, s):
				Switch(rewriteSyncOnlyExpr(expression), [
					for (c in cases) {
						patterns: c.patterns,
						guard: c.guard == null ? null : rewriteSyncOnlyExpr(c.guard),
						statements: rewriteSyncOnlyStmts(c.statements),
						span: c.span
					}
				], rewriteSyncOnlyStmts(defaultBranch), hasDefault, s);
			case Expression(Propagate(inner, propSpan), _):
				var pSpan = genSpan("syncPropagateStmt", propSpan);
				var errName = '__async_err_${nextId++}';
				var errExpr = Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
					AstReference.BARE);
				Switch(rewriteSyncOnlyExpr(inner), [
					{
						patterns: [
							Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
								AstReference.BARE)
						],
						guard: null,
						statements: [Return(Call(StdlibNames.FUTURE + ".resolved", [errExpr], pSpan), pSpan)],
						span: pSpan
					}
				], [], true, pSpan);
			case Expression(expression, s):
				Expression(rewriteSyncOnlyExpr(expression), s);
			case UninitializedDeclaration(_, _, _, _) | Break(_) | Continue(_) | Increment(_, _, _, _)
				| ErrorStatement(_):
				stmt;
		};
	}

	function rewriteSyncOnlyExpr(expr:AstExpression):AstExpression {
		return switch expr {
			case Lambda(_, _, _, _, _, _, _, _):
				expr;
			case Propagate(value, s):
				var pSpan = genSpan("syncPropagate", s);
				var okName = '__async_ok_${nextId++}';
				var errName = '__async_err_${nextId++}';
				var errExpr = Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
					AstReference.BARE);
				SwitchExpression(rewriteSyncOnlyExpr(value), [
					{
						patterns: [
							Call(StdlibNames.RESULT + ".Ok", [Variable(okName, pSpan, AstReference.BARE)], pSpan,
								AstReference.BARE)
						],
						guard: null,
						result: Variable(okName, pSpan, AstReference.BARE),
						span: pSpan
					},
					{
						patterns: [
							Call(StdlibNames.RESULT + ".Err", [Variable(errName, pSpan, AstReference.BARE)], pSpan,
								AstReference.BARE)
						],
						guard: null,
						result: BlockExpression([
							Return(Call(StdlibNames.FUTURE + ".resolved", [errExpr], pSpan), pSpan)
						], NullLiteral(pSpan), pSpan),
						span: pSpan
					}
				], null, pSpan);
			case AnnotatedExpression(metadata, inner, s):
				AnnotatedExpression(metadata, rewriteSyncOnlyExpr(inner), s);
			case Member(object, name, s):
				Member(rewriteSyncOnlyExpr(object), name, s);
			case Add(l, r, s): Add(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Sub(l, r, s): Sub(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Mul(l, r, s): Mul(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Div(l, r, s): Div(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Mod(l, r, s): Mod(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case BitAnd(l, r, s): BitAnd(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case BitXor(l, r, s): BitXor(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case BitOr(l, r, s): BitOr(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case ShiftLeft(l, r, s): ShiftLeft(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case ShiftRight(l, r, s): ShiftRight(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case UnsignedShiftRight(l, r, s): UnsignedShiftRight(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Less(l, r, s): Less(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case LessEqual(l, r, s): LessEqual(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Greater(l, r, s): Greater(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case GreaterEqual(l, r, s): GreaterEqual(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Equal(l, r, s): Equal(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case NotEqual(l, r, s): NotEqual(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case And(l, r, s): And(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Or(l, r, s): Or(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Index(l, r, s): Index(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Range(l, r, s): Range(rewriteSyncOnlyExpr(l), rewriteSyncOnlyExpr(r), s);
			case Negate(v, s): Negate(rewriteSyncOnlyExpr(v), s);
			case Not(v, s): Not(rewriteSyncOnlyExpr(v), s);
			case TextOf(v, s): TextOf(rewriteSyncOnlyExpr(v), s);
			case ThrowExpression(v, s): ThrowExpression(rewriteSyncOnlyExpr(v), s);
			case Spread(v, s): Spread(rewriteSyncOnlyExpr(v), s);
			case NamedArgument(name, v, s): NamedArgument(name, rewriteSyncOnlyExpr(v), s);
			case Cast(v, target, s): Cast(rewriteSyncOnlyExpr(v), target, s);
			case CheckType(v, type, s): CheckType(rewriteSyncOnlyExpr(v), type, s);
			case IsType(v, type, s): IsType(rewriteSyncOnlyExpr(v), type, s);
			case SafeCast(v, type, s): SafeCast(rewriteSyncOnlyExpr(v), type, s);
			case PostfixIncrement(target, delta, s): PostfixIncrement(rewriteSyncOnlyExpr(target), delta, s);
			case Conditional(c, t, f, s):
				Conditional(rewriteSyncOnlyExpr(c), rewriteSyncOnlyExpr(t), rewriteSyncOnlyExpr(f), s);
			case BlockExpression(stmts, result, s):
				BlockExpression(rewriteSyncOnlyStmts(stmts), rewriteSyncOnlyExpr(result), s);
			case Call(name, arguments, s, reference):
				Call(name, [for (a in arguments) rewriteSyncOnlyExpr(a)], s, reference);
			case ClosureCall(callee, arguments, s):
				ClosureCall(rewriteSyncOnlyExpr(callee), [for (a in arguments) rewriteSyncOnlyExpr(a)], s);
			case MethodCall(object, name, arguments, s):
				MethodCall(rewriteSyncOnlyExpr(object), name, [for (a in arguments) rewriteSyncOnlyExpr(a)], s);
			case GenericCall(innerCall, typeArguments, s):
				GenericCall(rewriteSyncOnlyExpr(innerCall), typeArguments, s);
			case New(typeName, arguments, s):
				New(typeName, [for (a in arguments) rewriteSyncOnlyExpr(a)], s);
			case NewGeneric(typeName, typeArguments, arguments, s):
				NewGeneric(typeName, typeArguments, [for (a in arguments) rewriteSyncOnlyExpr(a)], s);
			case NewArray(element, length, s):
				NewArray(element, rewriteSyncOnlyExpr(length), s);
			case ArrayLiteral(values, s):
				ArrayLiteral([for (v in values) rewriteSyncOnlyExpr(v)], s);
			case ObjectLiteral(fields, s):
				ObjectLiteral([for (f in fields) {name: f.name, value: rewriteSyncOnlyExpr(f.value), span: f.span}], s);
			case ObjectInitializer(target, fields, s, isUpdate):
				ObjectInitializer(rewriteSyncOnlyExpr(target), [
					for (f in fields) {name: f.name, value: rewriteSyncOnlyExpr(f.value), span: f.span}
				], s, isUpdate);
			case MapLiteral(entries, s):
				MapLiteral([
					for (e in entries) {
						key: rewriteSyncOnlyExpr(e.key),
						value: rewriteSyncOnlyExpr(e.value),
						span: e.span
					}
				], s);
			case SwitchExpression(subject, cases, defaultExpr, s):
				SwitchExpression(rewriteSyncOnlyExpr(subject), [
					for (c in cases) {
						patterns: c.patterns,
						guard: c.guard == null ? null : rewriteSyncOnlyExpr(c.guard),
						result: rewriteSyncOnlyExpr(c.result),
						span: c.span
					}
				], defaultExpr == null ? null : rewriteSyncOnlyExpr(defaultExpr), s);
			case ArrayComprehension(keyName, valueName, iterable, cond, value, flattened, s, keySpan, valueSpan):
				ArrayComprehension(keyName, valueName, rewriteSyncOnlyExpr(iterable),
					cond == null ? null : rewriteSyncOnlyExpr(cond), rewriteSyncOnlyExpr(value), flattened, s, keySpan,
					valueSpan);
			case MapComprehension(keyName, valueName, iterable, cond, key, value, s, keySpan, valueSpan):
				MapComprehension(keyName, valueName, rewriteSyncOnlyExpr(iterable),
					cond == null ? null : rewriteSyncOnlyExpr(cond), rewriteSyncOnlyExpr(key),
					rewriteSyncOnlyExpr(value), s, keySpan, valueSpan);
			case AssignmentValue(assignStmt, s):
				AssignmentValue(rewriteSyncOnlyStmt(assignStmt), s);
			default:
				expr;
		};
	}

	function lowerStatements(statements:Array<AstStatement>, env:Map<String, TemporaryLocal>, breakState:Int,
			continueState:Int, breakDepth:Null<TemporaryLocal>, continueDepth:Null<TemporaryLocal>):Void {
		for (stmt in statements)
			lowerStatement(stmt, env, breakState, continueState, breakDepth, continueDepth);
	}

	function lowerScopedBlock(statements:Array<AstStatement>, env:Map<String, TemporaryLocal>, breakState:Int,
			continueState:Int, breakDepth:Null<TemporaryLocal>, continueDepth:Null<TemporaryLocal>,
			s:SourceSpan):Void {
		if (usesCleanups && containsCleanupStmts(statements)) {
			var blockDepth = emitSaveDepth("blk_depth", s);
			lowerStatements(statements, env, breakState, continueState, breakDepth, continueDepth);
			if (!stateTerminated())
				emitUnwindToSlot(blockDepth, false, s, states[currentState]);
		} else {
			lowerStatements(statements, env, breakState, continueState, breakDepth, continueDepth);
		}
	}

	function lowerStatement(stmt:AstStatement, env:Map<String, TemporaryLocal>, breakState:Int,
			continueState:Int, breakDepth:Null<TemporaryLocal>, continueDepth:Null<TemporaryLocal>):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				lowerStatement(inner, env, breakState, continueState, breakDepth, continueDepth);

			case ErrorStatement(s):
				emit(ErrorStatement(s));

			case UninitializedDeclaration(name, type, s, _):
				var slot = allocSlot(name, type, s);
				env.set(name, slot);

			case VarDeclaration(name, type, initializer, s, _):
				switch initializer {
					case Lambda(_, _, _, _, _, true, _, _):
						var slot = allocSlot(name, type, s);
						env.set(name, slot);
						var initExpr = hoistExpr(initializer, env);
						emitStoreSlot(slot, initExpr, s, type);
					default:
						var initExpr = hoistExpr(initializer, env);
						var slot = allocSlot(name, type, s);
						env.set(name, slot);
						emitStoreSlot(slot, initExpr, s, type);
				}

			case ScopedDeclaration(name, type, initializer, s, nameSpan):
				var initExpr = hoistExpr(initializer, env);
				if (usesCleanups) {
					var slot = allocSlot(name, type, s);
					env.set(name, slot);
					emitStoreSlot(slot, initExpr, s, type);
					emitScopedCleanupPush(slot, s, states[currentState]);
				} else {
					emit(ScopedDeclaration(name, type, initExpr, s, nameSpan));
				}

			case TemporaryDeclaration(local, type, initializer, s):
				var initExpr = hoistExpr(initializer, env);
				emit(TemporaryDeclaration(local, type, initExpr, s));

			case TemporaryAssignment(local, expression, s):
				var valExpr = hoistExpr(expression, env);
				emit(TemporaryAssignment(local, valExpr, s));

			case DeclaredAssignment(name, declaration, expression, s):
				var valExpr = hoistExpr(expression, env);
				emit(DeclaredAssignment(name, declaration, valExpr, s));

			case Assignment(name, expression, s, compound, reference):
				var valExpr = hoistExpr(expression, env);
				var slot = env.get(name);
				if (slot != null)
					emitStoreSlot(slot, valExpr, s);
				else {
					var dotted = resolveLiftedDotted(name, env, s);
					if (dotted != null)
						emit(FieldAssignment(dotted.owner, dotted.tail, valExpr, s));
					else
						emit(Assignment(name, valExpr, s, compound, reference));
				}

			case IndexAssignment(array, idx, expression, s):
				var arrExpr = hoistExpr(array, env);
				if (containsAwaitExpr(idx) || containsAwaitExpr(expression)) {
					var arrSlot = allocSlot("arr", null, s);
					emitStoreSlot(arrSlot, arrExpr, s);
					arrExpr = readSlot(arrSlot, s);
				}
				var idxExpr = hoistExpr(idx, env);
				if (containsAwaitExpr(expression)) {
					var idxSlot = allocSlot("idx", null, s);
					emitStoreSlot(idxSlot, idxExpr, s);
					idxExpr = readSlot(idxSlot, s);
				}
				var valExpr = hoistExpr(expression, env);
				emit(IndexAssignment(arrExpr, idxExpr, valExpr, s));

			case FieldAssignment(object, field, expression, s):
				var objExpr = hoistExpr(object, env);
				if (containsAwaitExpr(expression)) {
					var objSlot = allocSlot("obj", null, s);
					emitStoreSlot(objSlot, objExpr, s);
					objExpr = readSlot(objSlot, s);
				}
				var valExpr = hoistExpr(expression, env);
				emit(FieldAssignment(objExpr, field, valExpr, s));

			case Increment(name, delta, s, reference):
				var slot = env.get(name);
				if (slot != null) {
					slotWritten(slot, false);
					var cur = readSlot(slot, s);
					var next = delta >= 0 ? Add(cur, IntegerLiteral(delta, s), s)
						: Sub(cur, IntegerLiteral(-delta, s), s);
					emit(IndexAssignment(TemporaryVariable(slot, s), IntegerLiteral(0, s), next, s));
				} else {
					emit(Increment(name, delta, s, reference));
				}

			case Return(expression, s) if (isImplicitReturn(expression, s) && choosesAwait(expression)):
				lowerStatements(implicitReturns(expression), env, breakState, continueState, breakDepth,
					continueDepth);

			case Return(Await(inner, awaitSpan), s) if (isInferredValue):
				// Kept as it arrives, not read back from a slot, which cannot hold what a `Future<Void>` settles with.
				var futExpr = hoistExpr(inner, env);
				emitAwait(futExpr, (value, at, _) -> storeResultStmt(value, at), awaitSpan);
				emitCompleteStoredStmts(s, states[currentState]);

			case Return(expression, s):
				if (isVoid) {
					switch expression {
						case Await(inner, awaitSpan):
							var futExpr = hoistExpr(inner, env);
							emitAwaitVoid(futExpr, awaitSpan);
							emitCompleteVoidStmts(s, states[currentState]);
							return;
						default:
							requireImplicitReturn(expression, s);
							emit(Expression(hoistExpr(expression, env), s));
							emitCompleteVoidStmts(s, states[currentState]);
							return;
					}
				}
				var valExpr = hoistExpr(expression, env);
				emitCompleteValueStmts(valExpr, s, states[currentState]);

			case ReturnVoid(s):
				emitCompleteVoidStmts(s, states[currentState]);

			case Throw(expression, s):
				var valExpr = hoistExpr(expression, env);
				emit(Throw(valExpr, s));

			case Defer(body, s):
				if (usesCleanups)
					emitPushCleanup(rewriteNestedLambdaStmts(body, copyEnv(env)), "defer", s, states[currentState]);
				else
					emit(Defer(rewriteSyncStmts(body, copyEnv(env), -1, -1, null, null), s));

			case Try(tryBranch, catches, s):
				var needsAsyncTry = containsAwaitStmts(tryBranch) || (usesCleanups && containsCleanupStmts(tryBranch));
				if (!needsAsyncTry) {
					for (c in catches)
						if (containsAwaitStmts(c.statements)) {
							needsAsyncTry = true;
							break;
						}
				}
				if (!needsAsyncTry) {
					emit(Try(rewriteSyncStmts(tryBranch, copyEnv(env), breakState, continueState, breakDepth,
						continueDepth), [for (c in catches) {
							var catchEnv = copyEnv(env);
							catchEnv.remove(c.name);
							{
								name: c.name,
								nameSpan: c.nameSpan,
								type: c.type,
								statements: rewriteSyncBlock(c.statements, catchEnv, breakState, continueState,
									breakDepth, continueDepth, c.span),
								span: c.span
							};
						}], s));
				} else {
					var outerHandler = activeHandlerState;
					var outerDepth = activeHandlerDepth;
					var catchDispatchState = newState();
					var afterState = newState();
					var tryDepth = usesCleanups ? emitSaveDepth("try_depth", s) : null;

					activeHandlerState = catchDispatchState;
					activeHandlerDepth = tryDepth;
					var tryStartState = newState();
					emitJump(tryStartState, s);

					var tryWrites = slotWrites.length;
					enterState(tryStartState);
					lowerStatements(tryBranch, copyEnv(env), breakState, continueState, breakDepth, continueDepth);
					if (!stateTerminated()) {
						emitUnwindToSlot(tryDepth, false, s, states[currentState]);
						emitJump(afterState, s);
					}

					plan.states[catchDispatchState].handles = tryStartState;
					writtenSince(catchDispatchState, tryWrites);

					activeHandlerState = outerHandler;
					activeHandlerDepth = outerDepth;

					var catchTargets:Array<{
						state:Int,
						env:Map<String, TemporaryLocal>,
						statements:Array<AstStatement>,
						span:SourceSpan
					}> = [];
					var dispatchCatches:Array<compiler.syntax.Ast.AstCatch> = [];
					for (c in catches) {
						var catchBodyState = newState();
						var catchEnv = copyEnv(env);
						var dispatchBody:Array<AstStatement> = [];
						if (c.name != "_") {
							var catchSlot = allocSlot(c.name, c.type, c.span);
							catchEnv.set(c.name, catchSlot);
							dispatchBody.push(storeSlotStmt(catchSlot, Variable(c.name, c.span, AstReference.BARE),
								c.span));
						}
						dispatchBody.push(TemporaryAssignment(stateLocal, IntegerLiteral(catchBodyState, c.span),
							c.span));
						dispatchBody.push(Continue(c.span));
						dispatchCatches.push({
							name: c.name,
							nameSpan: c.nameSpan,
							type: c.type,
							statements: dispatchBody,
							span: c.span
						});
						catchTargets.push({
							state: catchBodyState,
							env: catchEnv,
							statements: c.statements,
							span: c.span
						});
					}

					enterState(catchDispatchState);
					var exSpan = genSpan("rethrowDispatch", s);
					var curExLocal = temporaries.make('__async_curEx_${nextId++}');
					emit(TemporaryDeclaration(curExLocal, NullableType(NamedType(StdlibNames.EXCEPTION)),
						TemporaryVariable(caughtExLocal, exSpan), exSpan));
					emit(TemporaryAssignment(caughtExLocal, NullLiteral(exSpan), exSpan));
					emit(Try([
						If(NotEqual(TemporaryVariable(curExLocal, exSpan), NullLiteral(exSpan), exSpan), [
							emitRethrowException(TemporaryVariable(curExLocal, exSpan), exSpan)
						], [], exSpan)
					], dispatchCatches, exSpan));
					emitJump(afterState, exSpan);

					for (target in catchTargets) {
						enterState(target.state);
						lowerScopedBlock(target.statements, target.env, breakState, continueState, breakDepth,
							continueDepth, target.span);
						emitJump(afterState, target.span);
					}

					enterState(afterState);
				}

			case If(cond, thenBranch, elseBranch, s):
				if (!branchesOnAwait(cond) && !containsAwaitStmts(thenBranch) && !containsAwaitStmts(elseBranch)) {
					var condExpr = hoistExpr(cond, env);
					emit(If(condExpr,
						rewriteSyncBlock(thenBranch, copyEnv(env), breakState, continueState, breakDepth,
						continueDepth, s),
						rewriteSyncBlock(elseBranch, copyEnv(env), breakState, continueState, breakDepth,
						continueDepth, s),
						s));
				} else {
					var thenState = newState();
					var afterState = newState();
					var elseState = elseBranch.length > 0 ? newState() : afterState;
					lowerCondition(cond, env, thenState, elseState, s);

					enterState(thenState);
					lowerScopedBlock(thenBranch, copyEnv(env), breakState, continueState, breakDepth, continueDepth, s);
					emitJump(afterState, s);

					if (elseBranch.length > 0) {
						enterState(elseState);
						lowerScopedBlock(elseBranch, copyEnv(env), breakState, continueState, breakDepth,
							continueDepth, s);
						emitJump(afterState, s);
					}

					enterState(afterState);
				}

			case While(cond, body, s):
				if (!containsAwaitExpr(cond) && !containsAwaitStmts(body)) {
					emit(rewriteLoop(s, () -> While(rewriteExpr(cond, env), rewriteSyncLoopBody(body, copyEnv(env), s),
						s)));
				} else {
					var condState = newState();
					var afterState = newState();
					emitJump(condState, s);

					var loopWrites = slotWrites.length;
					enterState(condState);
					if (branchesOnAwait(cond)) {
						var bodyState = newState();
						lowerCondition(cond, env, bodyState, afterState, s);
						enterState(bodyState);
					} else {
						var condExpr = hoistExpr(cond, env);
						emit(If(Not(condExpr, s), [
							TemporaryAssignment(stateLocal, IntegerLiteral(afterState, s), s),
							Continue(s)
						], [], s));
					}
					var loopDepth = (usesCleanups && containsCleanupStmts(body)) ? emitSaveDepth("loop_depth",
						s) : null;
					lowerStatements(body, copyEnv(env), afterState, condState, loopDepth, loopDepth);
					if (!stateTerminated()) {
						emitUnwindToSlot(loopDepth, false, s, states[currentState]);
						emitJump(condState, s);
					}
					writtenSince(condState, loopWrites);

					enterState(afterState);
				}

			case DoWhile(body, cond, s):
				if (!containsAwaitExpr(cond) && !containsAwaitStmts(body)) {
					emit(rewriteLoop(s,
						() -> DoWhile(rewriteSyncLoopBody(body, copyEnv(env), s), rewriteExpr(cond, env),
						s)));
				} else {
					var bodyState = newState();
					var condState = newState();
					var afterState = newState();
					emitJump(bodyState, s);

					var loopWrites = slotWrites.length;
					enterState(bodyState);
					var loopDepth = (usesCleanups && containsCleanupStmts(body)) ? emitSaveDepth("loop_depth",
						s) : null;
					lowerStatements(body, copyEnv(env), afterState, condState, loopDepth, loopDepth);
					if (!stateTerminated()) {
						emitUnwindToSlot(loopDepth, false, s, states[currentState]);
						emitJump(condState, s);
					}

					enterState(condState);
					lowerCondition(cond, env, bodyState, afterState, s);
					writtenSince(bodyState, loopWrites);

					enterState(afterState);
				}

			case ForIn(keyName, valueName, iterable, body, s, keySpan, valueSpan):
				if (!containsAwaitExpr(iterable) && !containsAwaitStmts(body)) {
					var loopEnv = copyEnv(env);
					loopEnv.remove(keyName);
					if (valueName != null)
						loopEnv.remove(valueName);
					emit(rewriteLoop(s, () -> ForIn(keyName, valueName, rewriteExpr(iterable, env),
						rewriteSyncLoopBody(body, loopEnv, s), s, keySpan, valueSpan)));
				} else {
					lowerForIn(keyName, valueName, iterable, body, s, keySpan, valueSpan, env);
				}

			case Break(s):
				if (breakState >= 0) {
					emitUnwindToSlot(breakDepth, false, s, states[currentState]);
					emitJump(breakState, s);
				} else {
					emit(Break(s));
				}

			case Continue(s):
				if (continueState >= 0) {
					emitUnwindToSlot(continueDepth, false, s, states[currentState]);
					emitJump(continueState, s);
				} else {
					emit(Continue(s));
				}

			case Switch(expression, cases, defaultBranch, hasDefault, s):
				var subjExpr = hoistExpr(expression, env);
				var hasAwaitCase = containsAwaitStmts(defaultBranch);
				if (!hasAwaitCase) {
					for (c in cases)
						if (containsAwaitStmts(c.statements)) {
							hasAwaitCase = true;
							break;
						}
				}
				if (!hasAwaitCase) {
					emit(Switch(subjExpr, [for (c in cases) {
						var caseEnv = copyEnv(env);
						removePatternVars(c.patterns, caseEnv);
						{
							patterns: c.patterns,
							guard: c.guard == null ? null : rewriteExpr(c.guard, caseEnv),
							statements: rewriteSyncBlock(c.statements, caseEnv, breakState, continueState,
								breakDepth, continueDepth, c.span),
							span: c.span
						};
					}], rewriteSyncBlock(defaultBranch, copyEnv(env), breakState, continueState, breakDepth,
						continueDepth, s), hasDefault, s));
				} else {
					var afterState = newState();
					var caseTargets:Array<{
						state:Int,
						env:Map<String, TemporaryLocal>,
						statements:Array<AstStatement>,
						span:SourceSpan
					}> = [];
					var dispatchCases:Array<AstSwitchCase> = [];
					for (c in cases) {
						var caseState = newState();
						var caseEnv = copyEnv(env);
						var patVars:Array<String> = [];
						var seenVars:Map<String, Bool> = [];
						for (pat in c.patterns)
							collectPatternVars(pat, patVars, seenVars);
						var guardEnv = copyEnv(env);
						for (pv in patVars)
							guardEnv.remove(pv);
						var dispatchStmts:Array<AstStatement> = [];
						for (pv in patVars) {
							var pSlot = allocSlot(pv, null, c.span);
							caseEnv.set(pv, pSlot);
							dispatchStmts.push(storeSlotStmt(pSlot, Variable(pv, c.span, AstReference.BARE), c.span));
						}
						dispatchStmts.push(TemporaryAssignment(stateLocal, IntegerLiteral(caseState, c.span), c.span));
						dispatchStmts.push(Continue(c.span));
						dispatchCases.push({
							patterns: c.patterns,
							guard: c.guard == null ? null : rewriteExpr(c.guard, guardEnv),
							statements: dispatchStmts,
							span: c.span
						});
						caseTargets.push({
							state: caseState,
							env: caseEnv,
							statements: c.statements,
							span: c.span
						});
					}
					var defState = defaultBranch.length > 0 ? newState() : -1;
					var defJumpTarget = defState >= 0 ? defState : afterState;
					var dispatchDefault:Array<AstStatement> = [
						TemporaryAssignment(stateLocal, IntegerLiteral(defJumpTarget, s), s),
						Continue(s)
					];
					emit(Switch(subjExpr, dispatchCases, dispatchDefault, hasDefault, s));

					for (target in caseTargets) {
						enterState(target.state);
						lowerScopedBlock(target.statements, target.env, breakState, continueState, breakDepth,
							continueDepth, target.span);
						emitJump(afterState, target.span);
					}
					if (defState >= 0) {
						enterState(defState);
						lowerScopedBlock(defaultBranch, copyEnv(env), breakState, continueState, breakDepth,
							continueDepth, s);
						emitJump(afterState, s);
					}
					enterState(afterState);
				}

			case Expression(Await(inner, awaitSpan), _):
				var futExpr = hoistExpr(inner, env);
				emitAwaitVoid(futExpr, awaitSpan);

			case Expression(Propagate(inner, propSpan), _):
				var resExpr = hoistExpr(inner, env);
				emitPropagateStmt(resExpr, propSpan, states[currentState]);

			case Expression(expression, s):
				var expr = hoistExpr(expression, env);
				emit(Expression(expr, s));
		}
	}

	/** Whether `cond` awaits in an operand that an earlier one decides about, so that each operand is a branch (`lowerCondition`). */
	static function branchesOnAwait(cond:AstExpression):Bool
		return switch cond {
			case And(left, right, _), Or(left, right, _): containsAwaitExpr(right) || branchesOnAwait(left);
			case Not(value, _): branchesOnAwait(value);
			default: false;
		};

	/**
	 * Jumps to state `whenTrue` or `whenFalse` by `cond`. An operand of `&&` or `||` that awaits is evaluated in a state of its
	 * own, which the operand before it jumps to, so that it and what follows know what that one proved.
	 */
	function lowerCondition(cond:AstExpression, env:Map<String, TemporaryLocal>, whenTrue:Int, whenFalse:Int,
			s:SourceSpan):Void {
		switch cond {
			case And(left, right, _) if (branchesOnAwait(cond)):
				var rightState = newState();
				lowerCondition(left, env, rightState, whenFalse, s);
				enterState(rightState);
				lowerCondition(right, env, whenTrue, whenFalse, s);
			case Or(left, right, _) if (branchesOnAwait(cond)):
				var rightState = newState();
				lowerCondition(left, env, whenTrue, rightState, s);
				enterState(rightState);
				lowerCondition(right, env, whenTrue, whenFalse, s);
			case Not(value, _) if (branchesOnAwait(value)):
				lowerCondition(value, env, whenFalse, whenTrue, s);
			default:
				emit(If(hoistExpr(cond, env), [
					TemporaryAssignment(stateLocal, IntegerLiteral(whenTrue, s), s),
					Continue(s)
				], [
					TemporaryAssignment(stateLocal, IntegerLiteral(whenFalse, s), s),
					Continue(s)
				], s));
		}
	}

	function lowerForIn(keyName:String, valueName:Null<String>, iterable:AstExpression, body:Array<AstStatement>,
			s:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>, env:Map<String, TemporaryLocal>):Void {
		switch iterable {
			case Range(startExpr, endExpr, rSpan) if (valueName == null):
				var startVal = hoistExpr(startExpr, env);
				if (containsAwaitExpr(endExpr)) {
					var tmpStart = allocSlot("for_start", null, rSpan);
					emitStoreSlot(tmpStart, startVal, rSpan);
					startVal = readSlot(tmpStart, rSpan);
				}
				var endVal = hoistExpr(endExpr, env);
				var idxSlot = allocSlot("for_i", IntType, rSpan);
				var endSlot = allocSlot("for_end", IntType, rSpan);
				emitStoreSlot(idxSlot, startVal, rSpan);
				emitStoreSlot(endSlot, endVal, rSpan);

				var condState = newState();
				var afterState = newState();
				emitJump(condState, s);

				var loopWrites = slotWrites.length;
				enterState(condState);
				emit(If(Not(Less(readSlot(idxSlot, rSpan), readSlot(endSlot, rSpan), rSpan), rSpan), [
					TemporaryAssignment(stateLocal, IntegerLiteral(afterState, s), s),
					Continue(s)
				], [], s));

				var loopEnv = copyEnv(env);
				var keySlot = allocSlot(keyName, IntType, keySpan);
				loopEnv.set(keyName, keySlot);
				emitStoreSlot(keySlot, readSlot(idxSlot, rSpan), keySpan);
				slotWritten(idxSlot, false);
				emit(IndexAssignment(TemporaryVariable(idxSlot, rSpan), IntegerLiteral(0, rSpan),
					Add(readSlot(idxSlot, rSpan), IntegerLiteral(1, rSpan), rSpan), rSpan));

				var loopDepth = (usesCleanups && containsCleanupStmts(body)) ? emitSaveDepth("loop_depth", s) : null;
				lowerStatements(body, loopEnv, afterState, condState, loopDepth, loopDepth);
				if (!stateTerminated()) {
					emitUnwindToSlot(loopDepth, false, s, states[currentState]);
					emitJump(condState, s);
				}
				writtenSince(condState, loopWrites);
				enterState(afterState);

			default:
				var iterVal = hoistExpr(iterable, env);
				var iterSlot = allocSlot("for_it", null, s);
				var iterMethod = valueName != null ? "keyValueIterator" : "iterator";
				emitStoreSlot(iterSlot, MethodCall(iterVal, iterMethod, [], s), s);

				var condState = newState();
				var afterState = newState();
				emitJump(condState, s);

				var loopWrites = slotWrites.length;
				enterState(condState);
				emit(If(Not(MethodCall(readSlot(iterSlot, s), "hasNext", [], s), s), [
					TemporaryAssignment(stateLocal, IntegerLiteral(afterState, s), s),
					Continue(s)
				], [], s));

				var loopEnv = copyEnv(env);
				if (valueName != null) {
					var kvLocal = temporaries.make('__async_kv_${nextId++}');
					emit(TemporaryDeclaration(kvLocal, null, MethodCall(readSlot(iterSlot, s), "next", [], s), s));
					var keySlot = allocSlot(keyName, null, keySpan);
					var valSlot = allocSlot(valueName, null, valueSpan ?? s);
					loopEnv.set(keyName, keySlot);
					loopEnv.set(valueName, valSlot);
					emitStoreSlot(keySlot, Member(TemporaryVariable(kvLocal, s), "key", s), keySpan);
					emitStoreSlot(valSlot, Member(TemporaryVariable(kvLocal, s), "value", s), valueSpan ?? s);
				} else {
					var keySlot = allocSlot(keyName, null, keySpan);
					loopEnv.set(keyName, keySlot);
					emitStoreSlot(keySlot, MethodCall(readSlot(iterSlot, s), "next", [], s), keySpan);
				}

				var loopDepth = (usesCleanups && containsCleanupStmts(body)) ? emitSaveDepth("loop_depth", s) : null;
				lowerStatements(body, loopEnv, afterState, condState, loopDepth, loopDepth);
				if (!stateTerminated()) {
					emitUnwindToSlot(loopDepth, false, s, states[currentState]);
					emitJump(condState, s);
				}
				writtenSince(condState, loopWrites);
				enterState(afterState);
		}
	}

	inline function emitAwaitVoid(futExpr:AstExpression, awaitSpan:SourceSpan):Void
		emitAwait(futExpr, null, awaitSpan);

	/**
	 * Awaits `futExpr` and goes on in a new state. `store` makes the statement that keeps the value, given its expression, its
	 * span and whether a callback runs it; without it the value is dropped.
	 */
	function emitAwait(futExpr:AstExpression, store:Null<(AstExpression, SourceSpan, Bool) -> AstStatement>,
			awaitSpan:SourceSpan):Void {
		var resumeState = newState();
		plan.states[resumeState].resumes = true;
		emitAwaitCore(futExpr, store, resumeState, awaitSpan);
		enterState(resumeState);
		// Thrown here rather than in the callback, which is outside the handlers of the body.
		var failSpan = genSpan("awaitFailed", awaitSpan);
		var failedLocal = temporaries.make('__async_failed_${nextId++}');
		emit(TemporaryDeclaration(failedLocal, null, TemporaryVariable(caughtExLocal, failSpan), failSpan));
		emit(If(NotEqual(TemporaryVariable(failedLocal, failSpan), NullLiteral(failSpan), failSpan), [
			TemporaryAssignment(caughtExLocal, NullLiteral(failSpan), failSpan),
			emitRethrowException(TemporaryVariable(failedLocal, failSpan), failSpan)
		], [], failSpan));
	}

	function emitAwaitValue(futExpr:AstExpression, awaitSpan:SourceSpan):AstExpression {
		var slot = allocSlot("await", null, awaitSpan);
		emitAwait(futExpr, (value, at, byClosure) -> storeSlotStmt(slot, value, at, byClosure), awaitSpan);
		return readSlot(slot, awaitSpan);
	}

	function emitAwaitCore(futExpr:AstExpression, store:Null<(AstExpression, SourceSpan, Bool) -> AstStatement>,
			resumeState:Int, awaitSpan:SourceSpan):Void {
		var id = nextId++;
		var futLocal = temporaries.make('__async_fut_$id');
		var fastOutLocal = temporaries.make('__async_fastOut_$id');
		var fastValName = '__async_fastVal_$id';
		var cancelSpan = genSpan('awaitCancel_$id', awaitSpan);
		var cbSpan = genSpan('awaitCb_$id', awaitSpan);
		var outcomeName = '__async_outcome_$id';
		var valName = '__async_val_$id';

		// Keep the Await wrapper so ExpressionTyper validates that `futExpr` is `std.async.Future<U>`.
		emit(TemporaryDeclaration(futLocal, null, Await(futExpr, awaitSpan), awaitSpan));

		// Synchronous fast-path: if `fut` is already settled, resume inline without allocating a Promise or callbacks.
		emit(TemporaryDeclaration(fastOutLocal, null, Member(TemporaryVariable(futLocal, awaitSpan), "outcome",
			awaitSpan), awaitSpan));

		var fastCancelledStmts:Array<AstStatement> = [
			TemporaryAssignment(stateLocal, IntegerLiteral(SETTLED, awaitSpan), awaitSpan)
		];
		for (st in emitCancelWithCleanupStmts(true, awaitSpan))
			fastCancelledStmts.push(st);
		fastCancelledStmts.push(ReturnVoid(awaitSpan));

		var fastStoppedStmts:Array<AstStatement> = [
			TemporaryAssignment(stateLocal, IntegerLiteral(SETTLED, awaitSpan), awaitSpan)
		];
		for (st in emitStopWithCleanupStmts(true, awaitSpan))
			fastStoppedStmts.push(st);
		fastStoppedStmts.push(ReturnVoid(awaitSpan));

		var fastCancelledCase:AstSwitchCase = {
			patterns: [Variable("Cancelled", awaitSpan, AstReference.BARE)],
			guard: null,
			statements: fastCancelledStmts,
			span: awaitSpan
		};
		var fastStoppedCase:AstSwitchCase = {
			patterns: [Variable("Stopped", awaitSpan, AstReference.BARE)],
			guard: null,
			statements: fastStoppedStmts,
			span: awaitSpan
		};

		var errorName = '__async_error_$id';
		var fastFailedCase:AstSwitchCase = {
			patterns: [
				Call("Failed", [Variable(errorName, awaitSpan, AstReference.BARE)], awaitSpan, AstReference.BARE)
			],
			guard: null,
			statements: [
				Expression(MethodCall(TemporaryVariable(futLocal, awaitSpan), "observe", [], awaitSpan), awaitSpan),
				emitRethrowException(Variable(errorName, awaitSpan, AstReference.BARE), awaitSpan)
			],
			span: awaitSpan
		};

		var fastSwitchStmt:AstStatement;
		if (store != null) {
			var fastSuccessCase:AstSwitchCase = {
				patterns: [
					Call("Success", [Variable(fastValName, awaitSpan, AstReference.BARE)], awaitSpan,
						AstReference.BARE)
				],
				guard: null,
				statements: [
					store(Variable(fastValName, awaitSpan, AstReference.BARE), awaitSpan, false),
					TemporaryAssignment(stateLocal, IntegerLiteral(resumeState, awaitSpan), awaitSpan),
					Continue(awaitSpan)
				],
				span: awaitSpan
			};
			fastSwitchStmt = Switch(TemporaryVariable(fastOutLocal, awaitSpan),
				[fastSuccessCase, fastFailedCase, fastCancelledCase, fastStoppedCase], [], false, awaitSpan);
		} else {
			fastSwitchStmt = Switch(TemporaryVariable(fastOutLocal, awaitSpan),
				[fastFailedCase, fastCancelledCase, fastStoppedCase], [
					TemporaryAssignment(stateLocal, IntegerLiteral(resumeState, awaitSpan), awaitSpan),
					Continue(awaitSpan)
				], true, awaitSpan);
		}

		emit(If(NotEqual(TemporaryVariable(fastOutLocal, awaitSpan), NullLiteral(awaitSpan), awaitSpan),
			[fastSwitchStmt], [], awaitSpan));

		// Pending path: lazily allocate Promise<T> and install cancellation controls on first suspension.
		emitEnsurePromiseStmts(awaitSpan, states[currentState]);
		emit(TemporaryAssignment(cancelActiveLocal, Lambda([], [
			Expression(MethodCall(TemporaryVariable(futLocal, cancelSpan), "cancel", [], cancelSpan), cancelSpan)
		], 'async_cancel_child_$id', cancelSpan), cancelSpan));
		emit(TemporaryAssignment(stateLocal, IntegerLiteral(resumeState, awaitSpan), awaitSpan));

		var outcomeLocal = temporaries.make(outcomeName);
		var outcomeVar = TemporaryVariable(outcomeLocal, cbSpan);
		var cancelledCase:AstSwitchCase = {
			patterns: [Variable("Cancelled", cbSpan, AstReference.BARE)],
			guard: null,
			statements: emitCancelWithCleanupStmts(false, cbSpan),
			span: cbSpan
		};
		var stoppedCase:AstSwitchCase = {
			patterns: [Variable("Stopped", cbSpan, AstReference.BARE)],
			guard: null,
			statements: emitStopWithCleanupStmts(false, cbSpan),
			span: cbSpan
		};

		var failedCase:AstSwitchCase = {
			patterns: [Call("Failed", [Variable(errorName, cbSpan, AstReference.BARE)], cbSpan, AstReference.BARE)],
			guard: null,
			statements: [
				TemporaryAssignment(caughtExLocal, Variable(errorName, cbSpan, AstReference.BARE), cbSpan),
				Expression(ClosureCall(TemporaryVariable(stepLocal, cbSpan), [], cbSpan), cbSpan)
			],
			span: cbSpan
		};

		var switchStmt:AstStatement;
		if (store != null) {
			var successCase:AstSwitchCase = {
				patterns: [Call("Success", [Variable(valName, cbSpan, AstReference.BARE)], cbSpan, AstReference.BARE)],
				guard: null,
				statements: [
					store(Variable(valName, cbSpan, AstReference.BARE), cbSpan, true),
					Expression(ClosureCall(TemporaryVariable(stepLocal, cbSpan), [], cbSpan), cbSpan)
				],
				span: cbSpan
			};
			switchStmt = Switch(outcomeVar, [successCase, failedCase, cancelledCase, stoppedCase], [], false, cbSpan);
		} else {
			// Void/discard mode: use wildcard default so both Outcome<Void> and Outcome<T> match cleanly.
			switchStmt = Switch(outcomeVar, [failedCase, cancelledCase, stoppedCase], [
				Expression(ClosureCall(TemporaryVariable(stepLocal, cbSpan), [], cbSpan), cbSpan)
			], true, cbSpan);
		}

		var outcomeArg:AstArgument = {
			name: outcomeLocal.name,
			type: InferredType,
			span: cbSpan,
			nameSpan: cbSpan,
			optional: false,
			local: outcomeLocal
		};
		var cbLambda = Lambda([outcomeArg], [
			TemporaryAssignment(cancelActiveLocal, NullLiteral(cbSpan), cbSpan),
			switchStmt
		], 'async_cb_$id', cbSpan);

		emit(Expression(MethodCall(TemporaryVariable(futLocal, awaitSpan), "onComplete", [cbLambda], awaitSpan),
			awaitSpan));
		emit(Break(awaitSpan));
	}

	/** Hoists any `await` sub-expressions inside `expr` into preceding states and rewrites lifted locals. */
	function hoistExpr(expr:AstExpression, env:Map<String, TemporaryLocal>):AstExpression {
		if (!containsAwaitExpr(expr))
			return rewriteExpr(expr, env);

		return switch expr {
			case Await(value, s):
				var futExpr = hoistExpr(value, env);
				emitAwaitValue(futExpr, s);

			case AnnotatedExpression(metadata, inner, s):
				AnnotatedExpression(metadata, hoistExpr(inner, env), s);

			case Member(object, name, s):
				Member(hoistExpr(object, env), name, s);

			case Negate(value, s):
				Negate(hoistExpr(value, env), s);

			case Not(value, s):
				Not(hoistExpr(value, env), s);

			case TextOf(value, s):
				TextOf(hoistExpr(value, env), s);

			case Propagate(value, s):
				lowerPropagateExpr(hoistExpr(value, env), s);

			case Cast(value, target, s):
				Cast(hoistExpr(value, env), target, s);

			case CheckType(value, type, s):
				CheckType(hoistExpr(value, env), type, s);

			case IsType(value, type, s):
				IsType(hoistExpr(value, env), type, s);

			case SafeCast(value, type, s):
				SafeCast(hoistExpr(value, env), type, s);

			case ThrowExpression(value, s):
				ThrowExpression(hoistExpr(value, env), s);

			case Spread(value, s):
				Spread(hoistExpr(value, env), s);

			case NamedArgument(name, value, s):
				NamedArgument(name, hoistExpr(value, env), s);

			case Add(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Add(a, b, s));
			case Sub(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Sub(a, b, s));
			case Mul(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Mul(a, b, s));
			case Div(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Div(a, b, s));
			case Mod(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Mod(a, b, s));
			case BitAnd(l, r, s): hoistBinary(l, r, s, env, (a, b) -> BitAnd(a, b, s));
			case BitXor(l, r, s): hoistBinary(l, r, s, env, (a, b) -> BitXor(a, b, s));
			case BitOr(l, r, s): hoistBinary(l, r, s, env, (a, b) -> BitOr(a, b, s));
			case ShiftLeft(l, r, s): hoistBinary(l, r, s, env, (a, b) -> ShiftLeft(a, b, s));
			case ShiftRight(l, r, s): hoistBinary(l, r, s, env, (a, b) -> ShiftRight(a, b, s));
			case UnsignedShiftRight(l, r, s): hoistBinary(l, r, s, env, (a, b) -> UnsignedShiftRight(a, b, s));
			case Less(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Less(a, b, s));
			case LessEqual(l, r, s): hoistBinary(l, r, s, env, (a, b) -> LessEqual(a, b, s));
			case Greater(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Greater(a, b, s));
			case GreaterEqual(l, r, s): hoistBinary(l, r, s, env, (a, b) -> GreaterEqual(a, b, s));
			case Equal(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Equal(a, b, s));
			case NotEqual(l, r, s): hoistBinary(l, r, s, env, (a, b) -> NotEqual(a, b, s));
			case Index(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Index(a, b, s));
			case Range(l, r, s): hoistBinary(l, r, s, env, (a, b) -> Range(a, b, s));

			case And(l, r, s):
				if (!branchesOnAwait(expr)) {
					And(hoistExpr(l, env), rewriteExpr(r, env), s);
				} else {
					var resSlot = allocSlot("and", BoolType, s);
					var rightState = newState();
					var afterState = newState();
					emit(storeSlotStmt(resSlot, BoolLiteral(false, s), s));
					lowerCondition(l, env, rightState, afterState, s);
					enterState(rightState);
					var rVal = hoistExpr(r, env);
					emitStoreSlot(resSlot, rVal, s);
					emitJump(afterState, s);
					enterState(afterState);
					readSlot(resSlot, s);
				}

			case Or(l, r, s):
				if (!branchesOnAwait(expr)) {
					Or(hoistExpr(l, env), rewriteExpr(r, env), s);
				} else {
					var resSlot = allocSlot("or", BoolType, s);
					var rightState = newState();
					var afterState = newState();
					emit(storeSlotStmt(resSlot, BoolLiteral(true, s), s));
					lowerCondition(l, env, afterState, rightState, s);
					enterState(rightState);
					var rVal = hoistExpr(r, env);
					emitStoreSlot(resSlot, rVal, s);
					emitJump(afterState, s);
					enterState(afterState);
					readSlot(resSlot, s);
				}

			case Conditional(cond, whenTrue, whenFalse, s):
				var condVal = hoistExpr(cond, env);
				if (!containsAwaitExpr(whenTrue) && !containsAwaitExpr(whenFalse)) {
					Conditional(condVal, rewriteExpr(whenTrue, env), rewriteExpr(whenFalse, env), s);
				} else {
					var resSlot = allocSlot("cond", null, s);
					var trueState = newState();
					var falseState = newState();
					var afterState = newState();
					emit(If(condVal, [
						TemporaryAssignment(stateLocal, IntegerLiteral(trueState, s), s),
						Continue(s)
					], [
						TemporaryAssignment(stateLocal, IntegerLiteral(falseState, s), s),
						Continue(s)
					], s));
					enterState(trueState);
					emitStoreSlot(resSlot, hoistExpr(whenTrue, env), s);
					emitJump(afterState, s);
					enterState(falseState);
					emitStoreSlot(resSlot, hoistExpr(whenFalse, env), s);
					emitJump(afterState, s);
					enterState(afterState);
					readSlot(resSlot, s);
				}

			case Call(name, arguments, s, reference):
				var hoistedArgs = hoistExprList(arguments, env, s);
				var slot = env.get(name);
				if (slot != null)
					ClosureCall(readSlot(slot, s), hoistedArgs, s);
				else {
					var dotted = resolveLiftedDotted(name, env, s);
					if (dotted != null)
						MethodCall(dotted.owner, dotted.tail, hoistedArgs, s);
					else
						Call(name, hoistedArgs, s, reference);
				}

			case ClosureCall(callee, arguments, s):
				var calleeVal = hoistExpr(callee, env);
				if (anyContainsAwait(arguments)) {
					var calleeSlot = allocSlot("callee", null, s);
					emitStoreSlot(calleeSlot, calleeVal, s);
					calleeVal = readSlot(calleeSlot, s);
				}
				ClosureCall(calleeVal, hoistExprList(arguments, env, s), s);

			case MethodCall(object, name, arguments, s):
				var objVal = hoistExpr(object, env);
				if (anyContainsAwait(arguments)) {
					var objSlot = allocSlot("recv", null, s);
					emitStoreSlot(objSlot, objVal, s);
					objVal = readSlot(objSlot, s);
				}
				MethodCall(objVal, name, hoistExprList(arguments, env, s), s);

			case GenericCall(innerCall, typeArguments, s):
				GenericCall(hoistExpr(innerCall, env), typeArguments, s);

			case New(typeName, arguments, s):
				New(typeName, hoistExprList(arguments, env, s), s);

			case NewGeneric(typeName, typeArguments, arguments, s):
				NewGeneric(typeName, typeArguments, hoistExprList(arguments, env, s), s);

			case NewArray(element, length, s):
				NewArray(element, hoistExpr(length, env), s);

			case ArrayLiteral(values, s):
				ArrayLiteral(hoistExprList(values, env, s), s);

			case ObjectLiteral(fields, s):
				var values = hoistExprList([for (f in fields) f.value], env, s);
				ObjectLiteral([
					for (i in 0...fields.length)
						{name: fields[i].name, value: values[i], span: fields[i].span}
				], s);

			case ObjectInitializer(target, fields, s, isUpdate):
				var targetVal = hoistExpr(target, env);
				var fieldValues = [for (f in fields) f.value];
				if (anyContainsAwait(fieldValues)) {
					var targetSlot = allocSlot("init", null, s);
					// An update copies the record before it evaluates the values, so what is stored over an `await` is the copy.
					emitStoreSlot(targetSlot, isUpdate == true ? ObjectInitializer(targetVal, [], s, true) : targetVal,
						s);
					targetVal = readSlot(targetSlot, s);
				}
				var hoistedFields = hoistExprList(fieldValues, env, s);
				ObjectInitializer(targetVal, [
					for (i in 0...fields.length)
						{name: fields[i].name, value: hoistedFields[i], span: fields[i].span}
				], s, isUpdate);

			case MapLiteral(entries, s):
				var flat:Array<AstExpression> = [];
				for (e in entries) {
					flat.push(e.key);
					flat.push(e.value);
				}
				var hoisted = hoistExprList(flat, env, s);
				MapLiteral([
					for (i in 0...entries.length)
						{key: hoisted[i * 2], value: hoisted[i * 2 + 1], span: entries[i].span}
				], s);

			case BlockExpression(statements, result, _):
				var blockEnv = copyEnv(env);
				lowerStatements(statements, blockEnv, -1, -1, null, null);
				hoistExpr(result, blockEnv);

			default:
				rewriteExpr(expr, env);
		};
	}

	function hoistBinary(left:AstExpression, right:AstExpression, s:SourceSpan, env:Map<String, TemporaryLocal>,
			combine:(AstExpression, AstExpression) -> AstExpression):AstExpression {
		var lVal = hoistExpr(left, env);
		if (containsAwaitExpr(right)) {
			var lSlot = allocSlot("lhs", null, s);
			emitStoreSlot(lSlot, lVal, s);
			lVal = readSlot(lSlot, s);
		}
		var rVal = hoistExpr(right, env);
		return combine(lVal, rVal);
	}

	function hoistExprList(exprs:Array<AstExpression>, env:Map<String, TemporaryLocal>,
			s:SourceSpan):Array<AstExpression> {
		var lastAwait = -1;
		for (i in 0...exprs.length)
			if (containsAwaitExpr(exprs[i]))
				lastAwait = i;
		var out:Array<AstExpression> = [];
		for (i in 0...exprs.length) {
			var v = hoistExpr(exprs[i], env);
			if (i < lastAwait) {
				var slot = allocSlot("arg", null, s);
				emitStoreSlot(slot, v, s);
				v = readSlot(slot, s);
			}
			out.push(v);
		}
		return out;
	}

	/** Rewrites a synchronous statement list (no `await`), replacing lifted locals, `return`, and loop jumps. */
	function rewriteSyncStmts(statements:Array<AstStatement>, env:Map<String, TemporaryLocal>, breakState:Int,
			continueState:Int, breakDepth:Null<TemporaryLocal>,
			continueDepth:Null<TemporaryLocal>):Array<AstStatement> {
		var out:Array<AstStatement> = [];
		for (stmt in statements)
			rewriteSyncStmtInto(stmt, env, breakState, continueState, breakDepth, continueDepth, out);
		return out;
	}

	function rewriteSyncBlock(statements:Array<AstStatement>, env:Map<String, TemporaryLocal>, breakState:Int,
			continueState:Int, breakDepth:Null<TemporaryLocal>, continueDepth:Null<TemporaryLocal>,
			s:SourceSpan):Array<AstStatement> {
		if (!usesCleanups || !containsCleanupStmts(statements))
			return rewriteSyncStmts(statements, env, breakState, continueState, breakDepth, continueDepth);
		var out:Array<AstStatement> = [];
		var depthSlot = allocSlot("sblk_depth", IntType, s);
		var tmp = temporaries.make('__async_sdepth_${nextId++}');
		out.push(TemporaryDeclaration(tmp, IntType, Member(TemporaryVariable(cleanupsLocal, s), "length", s), s));
		out.push(storeSlotStmt(depthSlot, TemporaryVariable(tmp, s), s));
		for (stmt in statements)
			rewriteSyncStmtInto(stmt, env, breakState, continueState, breakDepth, continueDepth, out);
		out.push(emitUnwindCall(readSlot(depthSlot, s), false, s));
		return out;
	}

	function rewriteSyncLoopBody(statements:Array<AstStatement>, env:Map<String, TemporaryLocal>,
			s:SourceSpan):Array<AstStatement> {
		if (!usesCleanups || !containsCleanupStmts(statements))
			return rewriteSyncStmts(statements, env, -1, -1, null, null);
		var out:Array<AstStatement> = [];
		var depthSlot = allocSlot("sloop_depth", IntType, s);
		var tmp = temporaries.make('__async_sldepth_${nextId++}');
		out.push(TemporaryDeclaration(tmp, IntType, Member(TemporaryVariable(cleanupsLocal, s), "length", s), s));
		out.push(storeSlotStmt(depthSlot, TemporaryVariable(tmp, s), s));
		for (stmt in statements)
			rewriteSyncStmtInto(stmt, env, -1, -1, depthSlot, depthSlot, out);
		out.push(emitUnwindCall(readSlot(depthSlot, s), false, s));
		return out;
	}

	function rewriteSyncStmtInto(stmt:AstStatement, env:Map<String, TemporaryLocal>, breakState:Int,
			continueState:Int, breakDepth:Null<TemporaryLocal>, continueDepth:Null<TemporaryLocal>,
			out:Array<AstStatement>):Void {
		switch stmt {
			case AnnotatedStatement(metadata, inner, s):
				var innerOut:Array<AstStatement> = [];
				rewriteSyncStmtInto(inner, env, breakState, continueState, breakDepth, continueDepth, innerOut);
				if (innerOut.length == 1)
					out.push(AnnotatedStatement(metadata, innerOut[0], s));
				else
					for (st in innerOut)
						out.push(AnnotatedStatement(metadata, st, s));

			case UninitializedDeclaration(name, type, s, nameSpan):
				env.remove(name);
				out.push(UninitializedDeclaration(name, type, s, nameSpan));

			case VarDeclaration(name, type, initializer, s, nameSpan, isFinal):
				var initExpr = rewriteExpr(initializer, env);
				env.remove(name);
				out.push(VarDeclaration(name, type, initExpr, s, nameSpan, isFinal));

			case ScopedDeclaration(name, type, initializer, s, nameSpan):
				var initExpr = rewriteExpr(initializer, env);
				if (usesCleanups) {
					var slot = allocSlot(name, type, s);
					env.set(name, slot);
					var tmp = temporaries.make('__async_tmp_${nextId++}');
					var declType:Null<AstType> = (type == null || type.match(InferredType)) ? null : type;
					out.push(TemporaryDeclaration(tmp, declType, initExpr, s));
					out.push(storeSlotStmt(slot, TemporaryVariable(tmp, s), s));
					emitScopedCleanupPush(slot, s, out);
				} else {
					env.remove(name);
					out.push(ScopedDeclaration(name, type, initExpr, s, nameSpan));
				}

			case TemporaryDeclaration(local, type, initializer, s):
				out.push(TemporaryDeclaration(local, type, rewriteExpr(initializer, env), s));

			case TemporaryAssignment(local, expression, s):
				out.push(TemporaryAssignment(local, rewriteExpr(expression, env), s));

			case DeclaredAssignment(name, declaration, expression, s):
				out.push(DeclaredAssignment(name, declaration, rewriteExpr(expression, env), s));

			case Assignment(name, expression, s, compound, reference):
				var valExpr = rewriteExpr(expression, env);
				var slot = env.get(name);
				if (slot != null) {
					var tmp = temporaries.make('__async_tmp_${nextId++}');
					out.push(TemporaryDeclaration(tmp, null, valExpr, s));
					out.push(storeSlotStmt(slot, TemporaryVariable(tmp, s), s));
				} else {
					var dotted = resolveLiftedDotted(name, env, s);
					if (dotted != null)
						out.push(FieldAssignment(dotted.owner, dotted.tail, valExpr, s));
					else
						out.push(Assignment(name, valExpr, s, compound, reference));
				}

			case IndexAssignment(array, idx, expression, s):
				out.push(IndexAssignment(rewriteExpr(array, env), rewriteExpr(idx, env),
					rewriteExpr(expression, env), s));

			case FieldAssignment(object, field, expression, s):
				out.push(FieldAssignment(rewriteExpr(object, env), field, rewriteExpr(expression, env), s));

			case Increment(name, delta, s, reference):
				var slot = env.get(name);
				if (slot != null) {
					slotWritten(slot, false);
					var cur = readSlot(slot, s);
					var next = delta >= 0 ? Add(cur, IntegerLiteral(delta, s), s)
						: Sub(cur, IntegerLiteral(-delta, s), s);
					out.push(IndexAssignment(TemporaryVariable(slot, s), IntegerLiteral(0, s), next, s));
				} else {
					out.push(Increment(name, delta, s, reference));
				}

			case Return(expression, s):
				if (isVoid) {
					requireImplicitReturn(expression, s);
					out.push(Expression(rewriteExpr(expression, env), s));
					emitCompleteVoidStmts(s, out);
				} else
					emitCompleteValueStmts(rewriteExpr(expression, env), s, out);

			case ReturnVoid(s):
				emitCompleteVoidStmts(s, out);

			case Throw(expression, s):
				out.push(Throw(rewriteExpr(expression, env), s));

			case Defer(body, s):
				if (usesCleanups)
					emitPushCleanup(rewriteNestedLambdaStmts(body, copyEnv(env)), "defer", s, out);
				else
					out.push(Defer(rewriteSyncStmts(body, copyEnv(env), -1, -1, null, null), s));

			case Try(tryBranch, catches, s):
				out.push(Try(rewriteSyncBlock(tryBranch, copyEnv(env), breakState, continueState, breakDepth,
					continueDepth, s), [for (c in catches) {
						var catchEnv = copyEnv(env);
						catchEnv.remove(c.name);
						{
							name: c.name,
							nameSpan: c.nameSpan,
							type: c.type,
							statements: rewriteSyncBlock(c.statements, catchEnv, breakState, continueState,
								breakDepth,
								continueDepth, c.span),
							span: c.span
						};
					}], s));

			case If(cond, thenBranch, elseBranch, s):
				out.push(If(rewriteExpr(cond, env),
					rewriteSyncBlock(thenBranch, copyEnv(env), breakState, continueState, breakDepth, continueDepth, s),
					rewriteSyncBlock(elseBranch, copyEnv(env), breakState, continueState, breakDepth, continueDepth, s),
					s));

			case While(cond, body, s):
				out.push(rewriteLoop(s, () -> While(rewriteExpr(cond, env), rewriteSyncLoopBody(body, copyEnv(env), s),
					s)));

			case DoWhile(body, cond, s):
				out.push(rewriteLoop(s,
					() -> DoWhile(rewriteSyncLoopBody(body, copyEnv(env), s), rewriteExpr(cond, env),
					s)));

			case ForIn(keyName, valueName, iterable, body, s, keySpan, valueSpan):
				var loopEnv = copyEnv(env);
				loopEnv.remove(keyName);
				if (valueName != null)
					loopEnv.remove(valueName);
				out.push(rewriteLoop(s, () -> ForIn(keyName, valueName, rewriteExpr(iterable, env),
					rewriteSyncLoopBody(body, loopEnv, s), s, keySpan, valueSpan)));

			case Break(s):
				emitUnwindToSlot(breakDepth, false, s, out);
				if (breakState >= 0) {
					out.push(TemporaryAssignment(stateLocal, IntegerLiteral(breakState, s), s));
					out.push(Continue(s));
				} else {
					out.push(Break(s));
				}

			case Continue(s):
				emitUnwindToSlot(continueDepth, false, s, out);
				if (continueState >= 0) {
					out.push(TemporaryAssignment(stateLocal, IntegerLiteral(continueState, s), s));
					out.push(Continue(s));
				} else {
					out.push(Continue(s));
				}

			case Switch(expression, cases, defaultBranch, hasDefault, s):
				out.push(Switch(rewriteExpr(expression, env), [for (c in cases) {
					var caseEnv = copyEnv(env);
					removePatternVars(c.patterns, caseEnv);
					{
						patterns: c.patterns,
						guard: c.guard == null ? null : rewriteExpr(c.guard, caseEnv),
						statements: rewriteSyncBlock(c.statements, caseEnv, breakState, continueState, breakDepth,
							continueDepth, c.span),
						span: c.span
					};
				}], rewriteSyncBlock(defaultBranch, copyEnv(env), breakState, continueState, breakDepth, continueDepth,
					s), hasDefault, s));

			case Expression(Propagate(inner, propSpan), _):
				emitPropagateStmt(rewriteExpr(inner, env), propSpan, out);

			case Expression(expression, s):
				out.push(Expression(rewriteExpr(expression, env), s));

			case ErrorStatement(s):
				out.push(ErrorStatement(s));
		}
	}

	/** Rewrites references to lifted outer locals inside `expr` (without hoisting `await`). */
	function rewriteExpr(expr:AstExpression, env:Map<String, TemporaryLocal>,
			inNestedLambda:Bool = false):AstExpression {
		if (inNestedLambda && compiler.core.Maps.isEmpty(env))
			return expr;
		return switch expr {
			case Variable(name, s, _):
				var slot = env.get(name);
				if (slot != null)
					readSlot(slot, s);
				else {
					var dotted = resolveLiftedDotted(name, env, s);
					dotted != null ? Member(dotted.owner, dotted.tail, s) : expr;
				}

			case AnnotatedExpression(metadata, inner, s):
				AnnotatedExpression(metadata, rewriteExpr(inner, env, inNestedLambda), s);

			case Member(object, name, s):
				Member(rewriteExpr(object, env, inNestedLambda), name, s);

			case Add(l, r, s): Add(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Sub(l, r, s): Sub(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Mul(l, r, s): Mul(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Div(l, r, s): Div(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Mod(l, r, s): Mod(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case BitAnd(l, r, s): BitAnd(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case BitXor(l, r, s): BitXor(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case BitOr(l, r, s): BitOr(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case ShiftLeft(l, r, s):
				ShiftLeft(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case ShiftRight(l, r, s):
				ShiftRight(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case UnsignedShiftRight(l, r, s):
				UnsignedShiftRight(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Less(l, r, s): Less(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case LessEqual(l, r, s):
				LessEqual(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Greater(l, r, s):
				Greater(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case GreaterEqual(l, r, s):
				GreaterEqual(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Equal(l, r, s): Equal(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case NotEqual(l, r, s):
				NotEqual(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case And(l, r, s): And(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Or(l, r, s): Or(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Index(l, r, s): Index(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);
			case Range(l, r, s): Range(rewriteExpr(l, env, inNestedLambda), rewriteExpr(r, env, inNestedLambda), s);

			case Negate(v, s): Negate(rewriteExpr(v, env, inNestedLambda), s);
			case Not(v, s): Not(rewriteExpr(v, env, inNestedLambda), s);
			case TextOf(v, s): TextOf(rewriteExpr(v, env, inNestedLambda), s);
			case Propagate(v, s):
				var inner = rewriteExpr(v, env, inNestedLambda);
				inNestedLambda ? Propagate(inner, s) : lowerPropagateExpr(inner, s);
			case Await(v, s): Await(rewriteExpr(v, env, inNestedLambda), s);
			case ThrowExpression(v, s): ThrowExpression(rewriteExpr(v, env, inNestedLambda), s);
			case Spread(v, s): Spread(rewriteExpr(v, env, inNestedLambda), s);
			case NamedArgument(name, v, s): NamedArgument(name, rewriteExpr(v, env, inNestedLambda), s);
			case Cast(v, target, s): Cast(rewriteExpr(v, env, inNestedLambda), target, s);
			case CheckType(v, type, s): CheckType(rewriteExpr(v, env, inNestedLambda), type, s);
			case IsType(v, type, s): IsType(rewriteExpr(v, env, inNestedLambda), type, s);
			case SafeCast(v, type, s): SafeCast(rewriteExpr(v, env, inNestedLambda), type, s);
			case PostfixIncrement(target, delta, s):
				switch target {
					case Variable(name, _, _):
						var slot = env.get(name);
						if (slot != null)
							slotWritten(slot, inNestedLambda);
					default:
				}
				PostfixIncrement(rewriteExpr(target, env, inNestedLambda), delta, s);

			case Conditional(c, t, f, s):
				Conditional(rewriteExpr(c, env, inNestedLambda), rewriteExpr(t, env, inNestedLambda),
					rewriteExpr(f, env, inNestedLambda), s);

			case BlockExpression(stmts, result, s):
				var blockEnv = copyEnv(env);
				var rewrittenStmts = inNestedLambda ? rewriteNestedLambdaStmts(stmts, blockEnv)
					: rewriteSyncBlock(stmts, blockEnv, -1, -1, null, null, s);
				BlockExpression(rewrittenStmts, rewriteExpr(result, blockEnv, inNestedLambda), s);

			case Call(name, arguments, s, reference):
				var rewrittenArgs = [for (a in arguments) rewriteExpr(a, env, inNestedLambda)];
				var slot = env.get(name);
				if (slot != null)
					ClosureCall(readSlot(slot, s), rewrittenArgs, s);
				else {
					var dotted = resolveLiftedDotted(name, env, s);
					if (dotted != null)
						MethodCall(dotted.owner, dotted.tail, rewrittenArgs, s);
					else
						Call(name, rewrittenArgs, s, reference);
				}

			case ClosureCall(callee, arguments, s):
				ClosureCall(rewriteExpr(callee, env, inNestedLambda),
					[for (a in arguments) rewriteExpr(a, env, inNestedLambda)], s);

			case MethodCall(object, name, arguments, s):
				MethodCall(rewriteExpr(object, env, inNestedLambda), name,
					[for (a in arguments) rewriteExpr(a, env, inNestedLambda)], s);

			case GenericCall(innerCall, typeArguments, s):
				GenericCall(rewriteExpr(innerCall, env, inNestedLambda), typeArguments, s);

			case New(typeName, arguments, s):
				New(typeName, [for (a in arguments) rewriteExpr(a, env, inNestedLambda)], s);

			case NewGeneric(typeName, typeArguments, arguments, s):
				NewGeneric(typeName, typeArguments, [for (a in arguments) rewriteExpr(a, env, inNestedLambda)], s);

			case NewArray(element, length, s):
				NewArray(element, rewriteExpr(length, env, inNestedLambda), s);

			case ArrayLiteral(values, s):
				ArrayLiteral([for (v in values) rewriteExpr(v, env, inNestedLambda)], s);

			case ObjectLiteral(fields, s):
				ObjectLiteral([
					for (f in fields) {name: f.name, value: rewriteExpr(f.value, env, inNestedLambda), span: f.span}
				], s);

			case ObjectInitializer(target, fields, s, isUpdate):
				ObjectInitializer(rewriteExpr(target, env, inNestedLambda), [
					for (f in fields) {name: f.name, value: rewriteExpr(f.value, env, inNestedLambda), span: f.span}
				], s, isUpdate);

			case MapLiteral(entries, s):
				MapLiteral([
					for (e in entries) {
						key: rewriteExpr(e.key, env, inNestedLambda),
						value: rewriteExpr(e.value, env, inNestedLambda),
						span: e.span
					}
				], s);

			case SwitchExpression(subject, cases, defaultExpr, s):
				SwitchExpression(rewriteExpr(subject, env, inNestedLambda), [for (c in cases) {
					var caseEnv = copyEnv(env);
					removePatternVars(c.patterns, caseEnv);
					{
						patterns: c.patterns,
						guard: c.guard == null ? null : rewriteExpr(c.guard, caseEnv, inNestedLambda),
						result: rewriteExpr(c.result, caseEnv, inNestedLambda),
						span: c.span
					};
				}], defaultExpr == null ? null : rewriteExpr(defaultExpr, env, inNestedLambda), s);

			case ArrayComprehension(keyName, valueName, iterable, cond, value, flattened, s, keySpan, valueSpan):
				var compEnv = copyEnv(env);
				compEnv.remove(keyName);
				if (valueName != null)
					compEnv.remove(valueName);
				rewriteLoop(s, () -> ArrayComprehension(keyName, valueName, rewriteExpr(iterable, env, inNestedLambda),
					cond == null ? null : rewriteExpr(cond, compEnv, inNestedLambda),
					rewriteExpr(value, compEnv, inNestedLambda), flattened, s, keySpan, valueSpan));

			case MapComprehension(keyName, valueName, iterable, cond, key, value, s, keySpan, valueSpan):
				var compEnv = copyEnv(env);
				compEnv.remove(keyName);
				if (valueName != null)
					compEnv.remove(valueName);
				rewriteLoop(s, () -> MapComprehension(keyName, valueName, rewriteExpr(iterable, env, inNestedLambda),
					cond == null ? null : rewriteExpr(cond, compEnv, inNestedLambda),
					rewriteExpr(key, compEnv, inNestedLambda), rewriteExpr(value, compEnv, inNestedLambda), s, keySpan,
					valueSpan));

			case AssignmentValue(assignStmt, s):
				var rewritten:Array<AstStatement> = [];
				if (inNestedLambda) {
					var nested = rewriteNestedLambdaStmts([assignStmt], env);
					nested.length == 1 ? AssignmentValue(nested[0], s) : expr;
				} else {
					rewriteSyncStmtInto(assignStmt, env, -1, -1, null, null, rewritten);
					rewritten.length == 1 ? AssignmentValue(rewritten[0], s) : expr;
				}

			case Lambda(arguments, statements, identity, s, isInline, isNamed, generic, isAsync):
				// Do NOT rewrite Return/ReturnVoid/Break/Continue/Propagate inside a nested lambda!
				// Only rewrite free variable references to outer lifted locals, shadowing lambda params/locals.
				var lamEnv = copyEnv(env);
				for (arg in arguments)
					lamEnv.remove(arg.name);
				Lambda(arguments, rewriteNestedLambdaStmts(statements, lamEnv), identity, s, isInline, isNamed, generic,
					isAsync);

			default:
				expr;
		};
	}

	/** Rewrites only free outer lifted-local references inside a nested lambda (leaving returns/loops intact). */
	function rewriteNestedLambdaStmts(statements:Array<AstStatement>,
			env:Map<String, TemporaryLocal>):Array<AstStatement> {
		if (compiler.core.Maps.isEmpty(env))
			return statements;
		var out:Array<AstStatement> = [];
		for (stmt in statements)
			switch stmt {
				case AnnotatedStatement(metadata, inner, s):
					var innerOut = rewriteNestedLambdaStmts([inner], env);
					for (st in innerOut)
						out.push(AnnotatedStatement(metadata, st, s));
				case UninitializedDeclaration(name, type, s, nameSpan):
					env.remove(name);
					out.push(UninitializedDeclaration(name, type, s, nameSpan));
				case VarDeclaration(name, type, initializer, s, nameSpan, isFinal):
					var initExpr = rewriteExpr(initializer, env, true);
					env.remove(name);
					out.push(VarDeclaration(name, type, initExpr, s, nameSpan, isFinal));
				case ScopedDeclaration(name, type, initializer, s, nameSpan):
					var initExpr = rewriteExpr(initializer, env, true);
					env.remove(name);
					out.push(ScopedDeclaration(name, type, initExpr, s, nameSpan));
				case TemporaryDeclaration(local, type, initializer, s):
					out.push(TemporaryDeclaration(local, type, rewriteExpr(initializer, env, true), s));
				case TemporaryAssignment(local, expression, s):
					out.push(TemporaryAssignment(local, rewriteExpr(expression, env, true), s));
				case DeclaredAssignment(name, declaration, expression, s):
					out.push(DeclaredAssignment(name, declaration, rewriteExpr(expression, env, true), s));
				case Assignment(name, expression, s, compound, reference):
					var valExpr = rewriteExpr(expression, env, true);
					var slot = env.get(name);
					if (slot != null) {
						var tmp = temporaries.make('__async_tmp_${nextId++}');
						out.push(TemporaryDeclaration(tmp, null, valExpr, s));
						out.push(storeSlotStmt(slot, TemporaryVariable(tmp, s), s, true));
					} else {
						var dotted = resolveLiftedDotted(name, env, s);
						if (dotted != null)
							out.push(FieldAssignment(dotted.owner, dotted.tail, valExpr, s));
						else
							out.push(Assignment(name, valExpr, s, compound, reference));
					}
				case IndexAssignment(array, idx, expression, s):
					out.push(IndexAssignment(rewriteExpr(array, env, true), rewriteExpr(idx, env, true),
						rewriteExpr(expression, env, true), s));
				case FieldAssignment(object, field, expression, s):
					out.push(FieldAssignment(rewriteExpr(object, env, true), field, rewriteExpr(expression, env, true),
						s));
				case Increment(name, delta, s, reference):
					var slot = env.get(name);
					if (slot != null) {
						slotWritten(slot, true);
						var cur = readSlot(slot, s);
						var next = delta >= 0 ? Add(cur, IntegerLiteral(delta, s), s)
							: Sub(cur, IntegerLiteral(-delta, s), s);
						out.push(IndexAssignment(TemporaryVariable(slot, s), IntegerLiteral(0, s), next, s));
					} else {
						out.push(Increment(name, delta, s, reference));
					}
				case Return(expression, s):
					out.push(Return(rewriteExpr(expression, env, true), s));
				case ReturnVoid(s):
					out.push(ReturnVoid(s));
				case Throw(expression, s):
					out.push(Throw(rewriteExpr(expression, env, true), s));
				case Defer(body, s):
					out.push(Defer(rewriteNestedLambdaStmts(body, copyEnv(env)), s));
				case Try(tryBranch, catches, s):
					out.push(Try(rewriteNestedLambdaStmts(tryBranch, copyEnv(env)), [for (c in catches) {
						var cEnv = copyEnv(env);
						cEnv.remove(c.name);
						{
							name: c.name,
							nameSpan: c.nameSpan,
							type: c.type,
							statements: rewriteNestedLambdaStmts(c.statements, cEnv),
							span: c.span
						};
					}], s));
				case If(cond, t, f, s):
					out.push(If(rewriteExpr(cond, env, true), rewriteNestedLambdaStmts(t, copyEnv(env)),
						rewriteNestedLambdaStmts(f, copyEnv(env)), s));
				case While(cond, body, s):
					out.push(rewriteLoop(s, () -> While(rewriteExpr(cond, env, true),
						rewriteNestedLambdaStmts(body, copyEnv(env)), s)));
				case DoWhile(body, cond, s):
					out.push(rewriteLoop(s, () -> DoWhile(rewriteNestedLambdaStmts(body, copyEnv(env)),
						rewriteExpr(cond, env, true), s)));
				case ForIn(k, v, iter, body, s, kSpan, vSpan):
					var lEnv = copyEnv(env);
					lEnv.remove(k);
					if (v != null)
						lEnv.remove(v);
					out.push(rewriteLoop(s, () -> ForIn(k, v, rewriteExpr(iter, env, true),
						rewriteNestedLambdaStmts(body, lEnv), s, kSpan, vSpan)));
				case Switch(expr, cases, def, hasDef, s):
					out.push(Switch(rewriteExpr(expr, env, true), [for (c in cases) {
						var caseEnv = copyEnv(env);
						removePatternVars(c.patterns, caseEnv);
						{
							patterns: c.patterns,
							guard: c.guard == null ? null : rewriteExpr(c.guard, caseEnv, true),
							statements: rewriteNestedLambdaStmts(c.statements, caseEnv),
							span: c.span
						};
					}], rewriteNestedLambdaStmts(def, copyEnv(env)), hasDef, s));
				case Expression(e, s):
					out.push(Expression(rewriteExpr(e, env, true), s));
				case Break(_) | Continue(_) | ErrorStatement(_):
					out.push(stmt);
			}
		return out;
	}

	static function collectPatternVars(pattern:AstExpression, out:Array<String>, seen:Map<String, Bool>):Void {
		switch pattern {
			case Variable(name, _, _):
				if (name != "_" && name.length > 0 && name.indexOf(".") < 0) {
					var c = name.charCodeAt(0);
					if (c != null && ((c >= "a".code && c <= "z".code) || c == "_".code)) {
						if (!seen.exists(name)) {
							seen.set(name, true);
							out.push(name);
						}
					}
				}
			case Capture(name, inner, _):
				if (name != "_" && !seen.exists(name)) {
					seen.set(name, true);
					out.push(name);
				}
				collectPatternVars(inner, out, seen);
			case Call(_, args, _, _) | ArrayLiteral(args, _):
				for (a in args)
					collectPatternVars(a, out, seen);
			case ObjectLiteral(fields, _):
				for (f in fields)
					collectPatternVars(f.value, out, seen);
			case Or(l, r, _):
				collectPatternVars(l, out, seen);
				collectPatternVars(r, out, seen);
			case Extractor(_, pat, _), IsType(pat, _, _):
				collectPatternVars(pat, out, seen);
			default:
		}
	}

	static function removePatternVars(patterns:Array<AstExpression>, env:Map<String, TemporaryLocal>):Void {
		var vars:Array<String> = [];
		var seen:Map<String, Bool> = [];
		for (p in patterns)
			collectPatternVars(p, vars, seen);
		for (v in vars)
			env.remove(v);
	}

	static function containsCleanupStmts(statements:Array<AstStatement>):Bool {
		for (stmt in statements)
			if (containsCleanupStmt(stmt))
				return true;
		return false;
	}

	static function containsCleanupStmt(stmt:AstStatement):Bool {
		return switch stmt {
			case Defer(_, _) | ScopedDeclaration(_, _, _, _, _): true;
			case AnnotatedStatement(_, inner, _): containsCleanupStmt(inner);
			case If(_, t, f, _): containsCleanupStmts(t) || containsCleanupStmts(f);
			case While(_, b, _), DoWhile(b, _, _), ForIn(_, _, _, b, _, _, _): containsCleanupStmts(b);
			case Switch(_, cases, def, _, _):
				if (containsCleanupStmts(def))
					return true;
				for (c in cases)
					if (containsCleanupStmts(c.statements))
						return true;
				false;
			case Try(t, catches, _):
				if (containsCleanupStmts(t))
					return true;
				for (c in catches)
					if (containsCleanupStmts(c.statements))
						return true;
				false;
			default: false;
		};
	}

	static function containsAwaitStmts(statements:Array<AstStatement>):Bool {
		for (stmt in statements)
			if (containsAwaitStmt(stmt))
				return true;
		return false;
	}

	static function containsAwaitStmt(stmt:AstStatement):Bool {
		return switch stmt {
			case AnnotatedStatement(_, inner, _): containsAwaitStmt(inner);
			case VarDeclaration(_, _, e, _, _), ScopedDeclaration(_, _, e, _, _),
				TemporaryDeclaration(_, _, e, _), TemporaryAssignment(_, e, _),
				DeclaredAssignment(_, _, e, _), Assignment(_, e, _, _, _),
				Return(e, _), Throw(e, _), Expression(e, _):
				containsAwaitExpr(e);
			case IndexAssignment(a, i, e, _):
				containsAwaitExpr(a) || containsAwaitExpr(i) || containsAwaitExpr(e);
			case FieldAssignment(o, _, e, _):
				containsAwaitExpr(o) || containsAwaitExpr(e);
			case If(c, t, f, _):
				containsAwaitExpr(c) || containsAwaitStmts(t) || containsAwaitStmts(f);
			case While(c, b, _), DoWhile(b, c, _):
				containsAwaitExpr(c) || containsAwaitStmts(b);
			case ForIn(_, _, iter, b, _, _, _):
				containsAwaitExpr(iter) || containsAwaitStmts(b);
			case Switch(e, cases, def, _, _):
				if (containsAwaitExpr(e) || containsAwaitStmts(def))
					return true;
				for (c in cases)
					if ((c.guard != null && containsAwaitExpr(c.guard)) || containsAwaitStmts(c.statements))
						return true;
				false;
			case Try(t, catches, _):
				if (containsAwaitStmts(t))
					return true;
				for (c in catches)
					if (containsAwaitStmts(c.statements))
						return true;
				false;
			case Defer(b, _):
				containsAwaitStmts(b);
			case UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_) | Increment(_, _, _, _)
				| ErrorStatement(_):
				false;
		};
	}

	static function anyContainsAwait(exprs:Array<AstExpression>):Bool {
		for (e in exprs)
			if (containsAwaitExpr(e))
				return true;
		return false;
	}

	static function containsAwaitExpr(expr:AstExpression):Bool {
		return switch expr {
			case Await(_, _): true;
			// Never cross into nested lambdas: their own `await`s belong to them (or error if non-async).
			case Lambda(_, _, _, _, _, _, _, _): false;
			case AnnotatedExpression(_, e, _), Member(e, _, _), Negate(e, _), Not(e, _), TextOf(e, _),
				Propagate(e, _), ThrowExpression(e, _), Spread(e, _), NamedArgument(_, e, _),
				Cast(e, _, _), CheckType(e, _, _), IsType(e, _, _), SafeCast(e, _, _), PostfixIncrement(e, _, _),
				GenericCall(e, _, _), NewArray(_, e, _):
				containsAwaitExpr(e);
			case Add(l, r, _), Sub(l, r, _), Mul(l, r, _), Div(l, r, _), Mod(l, r, _),
				BitAnd(l, r, _), BitXor(l, r, _), BitOr(l, r, _), ShiftLeft(l, r, _),
				ShiftRight(l, r, _), UnsignedShiftRight(l, r, _), Less(l, r, _), LessEqual(l, r, _),
				Greater(l, r, _), GreaterEqual(l, r, _), Equal(l, r, _), NotEqual(l, r, _),
				And(l, r, _), Or(l, r, _), Index(l, r, _), Range(l, r, _):
				containsAwaitExpr(l) || containsAwaitExpr(r);
			case Conditional(c, t, f, _):
				containsAwaitExpr(c) || containsAwaitExpr(t) || containsAwaitExpr(f);
			case BlockExpression(stmts, res, _):
				containsAwaitStmts(stmts) || containsAwaitExpr(res);
			case Call(_, args, _, _), New(_, args, _), NewGeneric(_, _, args, _), ArrayLiteral(args, _):
				anyContainsAwait(args);
			case ClosureCall(callee, args, _), MethodCall(callee, _, args, _):
				containsAwaitExpr(callee) || anyContainsAwait(args);
			case ObjectLiteral(fields, _):
				for (f in fields)
					if (containsAwaitExpr(f.value))
						return true;
				false;
			case ObjectInitializer(target, fields, _):
				if (containsAwaitExpr(target))
					return true;
				for (f in fields)
					if (containsAwaitExpr(f.value))
						return true;
				false;
			case MapLiteral(entries, _):
				for (e in entries)
					if (containsAwaitExpr(e.key) || containsAwaitExpr(e.value))
						return true;
				false;
			case SwitchExpression(subj, cases, def, _):
				if (containsAwaitExpr(subj) || (def != null && containsAwaitExpr(def)))
					return true;
				for (c in cases)
					if ((c.guard != null && containsAwaitExpr(c.guard)) || containsAwaitExpr(c.result))
						return true;
				false;
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				containsAwaitExpr(iter) || (cond != null && containsAwaitExpr(cond)) || containsAwaitExpr(val);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				containsAwaitExpr(iter) || (cond != null && containsAwaitExpr(cond)) || containsAwaitExpr(key)
					|| containsAwaitExpr(val);
			case AssignmentValue(stmt, _):
				containsAwaitStmt(stmt);
			default:
				false;
		};
	}
}
