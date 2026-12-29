package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.AsyncPlan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchArm;
import compiler.types.TypedAst.TypedSwitchCase;

/** An owner a cleanup of an `async` body ends when it runs: `rest` is the path to it from `local`, `.field` for each field. */
typedef EndedOwner = {
	final local:TypedLocal;
	final rest:String;
	final method:String;
}

/** What a body knows of the views in it at one point. Joined, it is what may hold on some way there. */
private class ViewFacts {
	/** For each view local, the owners its value may read from, as paths (`BorrowedViewFlow.pathOf`). */
	public final origins:Map<TypedLocal, Array<String>> = [];

	/** The view locals whose memory may have ended, with what ended it: a call such as `arena.reset()`, or `AWAIT`. */
	public final ended:Map<TypedLocal, String> = [];

	/** The locals that hold what a path names. */
	public final aliases:Map<TypedLocal, String> = [];

	/** For each local of an `async` body that may hold a depth of its cleanups, the owners that those registered since end. */
	public final cleanups:Map<TypedLocal, Array<EndedOwner>> = [];

	public function new() {}

	public function copy():ViewFacts {
		var result = new ViewFacts();
		result.join(this);
		for (local => path in aliases)
			result.aliases.set(local, path);
		return result;
	}

	/** Adds what holds in `other`, and says whether that changed anything. */
	public function join(other:ViewFacts):Bool {
		var changed = false;
		for (local => paths in other.origins) {
			var known = origins.get(local);
			if (known == null) {
				origins.set(local, paths.copy());
				changed = true;
			} else
				for (path in paths)
					if (known.indexOf(path) < 0) {
						known.push(path);
						changed = true;
					}
		}
		for (local => by in other.ended)
			if (!ended.exists(local)) {
				ended.set(local, by);
				changed = true;
			}
		for (local => owners in other.cleanups) {
			var known = cleanups.get(local);
			if (known == null) {
				cleanups.set(local, owners.copy());
				changed = true;
			} else
				for (owner in owners)
					if (known.indexOf(owner) < 0) {
						known.push(owner);
						changed = true;
					}
		}
		// A local is an alias only where it is one on every way.
		for (local in [for (local in aliases.keys()) local])
			if (other.aliases.get(local) != aliases.get(local)) {
				aliases.remove(local);
				changed = true;
			}
		return changed;
	}
}

/** Facts gathered over several ways to one point: null until one reaches it. */
private class Meeting {
	public var facts:Null<ViewFacts> = null;

	public function new() {}

	public function add(from:Null<ViewFacts>):Bool {
		if (from == null)
			return false;
		var known = facts;
		if (known != null)
			return known.join(from);
		facts = from.copy();
		return true;
	}
}

/** A loop being walked: where `break` and `continue` go, and how many blocks are around it. */
private typedef ViewLoop = {
	final exit:Meeting;
	final next:Meeting;
	final depth:Int;
}

/**
 * Follows the views of one body in the order it runs, and fails (`E1037`) where one is read after the memory it reads may have
 * ended: after its owner's `dispose()`, `reset()` or `trim()`, or a write to the `BytesBuffer` it reads, called there or by a `defer`,
 * and after an `await`, over which the function's locals are kept in memory (docs/design/BORROWED_VIEWS.md, section 3).
 *
 * An `async` body is met as its lowering leaves it (`AsyncLowerer`): the states of a `switch`, with each local in a one-element
 * array (`TypedLocal.asyncSlot`), which is read here as the local it stands for.
 */
class BorrowedViewFlow {
	/** What ended a view that an `await` did. */
	static inline final AWAIT = "await";

	final views:BorrowedViews;

	/** The variables the body captures, by the name it reads each by. */
	final captured:Map<String, TypedLocal>;

	/** The states of the body, when it is an `async` body's step. */
	final plan:Null<AsyncPlan>;

	/** Each local that begins a path, by the number the path has for it. */
	final roots:Array<TypedLocal> = [];

	final numbers:Map<TypedLocal, Int> = [];

	/** What holds here, or null where control does not come. */
	var facts:Null<ViewFacts> = new ViewFacts();

	/** The `defer` bodies registered so far in each block around the statement. */
	final blocks:Array<Array<Array<TypedStatement>>> = [];

	final loops:Array<ViewLoop> = [];

	/** What holds where a statement in the `try` bodies around it throws. */
	final handlers:Array<Meeting> = [];

	/** What each state of the `async` body begins with, and what holds where it throws. */
	final states:Array<Meeting> = [];

	final thrown:Array<Meeting> = [];

	/** The states to walk again, as more reaches them than when they were walked. */
	final changed:Array<Bool> = [];

	/** The owners the body ends, for `endedBy`. */
	final endings:Array<EndedOwner> = [];

	function new(views:BorrowedViews, captured:Map<String, TypedLocal>, plan:Null<AsyncPlan>) {
		this.views = views;
		this.captured = captured;
		this.plan = plan;
		if (plan != null)
			for (_ in plan.states) {
				states.push(new Meeting());
				thrown.push(new Meeting());
				changed.push(false);
			}
	}

	/** Checks `body`, whose arguments and captures that are views are `given`. */
	public static function check(views:BorrowedViews, body:Array<TypedStatement>, given:Array<TypedLocal>,
			captured:Map<String, TypedLocal>, plan:Null<AsyncPlan>):Void {
		var flow = new BorrowedViewFlow(views, captured, plan);
		do {
			var begun = new ViewFacts();
			for (local in given)
				begun.origins.set(local, []);
			flow.facts = begun;
			flow.block(body);
			// An exception handler comes after the states in the code, and jumps back to them.
		} while (flow.changed.indexOf(true) >= 0);
	}

	/** The owners that `body`, a cleanup of an `async` body, ends. */
	public static function endedBy(views:BorrowedViews, body:Array<TypedStatement>,
			captured:Map<String, TypedLocal>):Array<EndedOwner> {
		var flow = new BorrowedViewFlow(views, captured, null);
		flow.block(body);
		return flow.endings;
	}

	// Paths.

	/** The variable `value` reads: a local, a capture, or an `async` body's local in its slot. */
	function variable(value:TypedExpression):Null<TypedLocal>
		return switch value.expression {
			case TLocal(local): local.asyncSlot == null ? local : null;
			case TCaptured(name):
				var local = captured.get(name);
				local == null || local.asyncSlot != null ? null : local;
			case TIndex(array, _): slot(array);
			default: null;
		};

	/** The slot `value` is, itself and not what it holds. */
	function slot(value:TypedExpression):Null<TypedLocal>
		return views.asyncSlot(value, captured);

	function rootPath(local:TypedLocal):String {
		var known = facts, alias = known == null ? null : known.aliases.get(local);
		return alias ?? ownPath(local);
	}

	function ownPath(local:TypedLocal):String {
		var number = numbers.get(local);
		if (number == null) {
			number = roots.length;
			roots.push(local);
			numbers.set(local, number);
		}
		return Std.string(number);
	}

	/** Names the object `value` reads: a local's number, or a static field, and `.field` for each field from there. Null for others. */
	function pathOf(value:TypedExpression):Null<String> {
		var local = variable(value);
		if (local != null)
			return views.isView(value.type) ? null : rootPath(local);
		return switch value.expression {
			case TStaticField(owner, field): staticPath(owner, field);
			case TField(object, field): member(object, field);
			case TMethodCall(object, name, arguments) if (arguments.length == 0
				&& StringTools.startsWith(bareName(name), "get_")):
				member(object, bareName(name).removePrefix("get_"));
			case TNullableWrap(inner), TCast(inner), TAbiCast(inner), TToInterface(inner, _),
				TParameterConversion(inner, _):
				pathOf(inner);
			case TBlockExpression(_, result): pathOf(result);
			default: null;
		};
	}

	/** A static field as the root of a path, in which a dot begins a field. */
	static function staticPath(owner:String, field:String):String
		return StringTools.replace(owner, ".", "/") + ":" + field;

	/** A method's name without its class's. */
	static inline function bareName(method:String):String
		return compiler.core.QualifiedName.last(method);

	function member(object:TypedExpression, field:String):Null<String> {
		var path = pathOf(object);
		return path == null ? null : '$path.$field';
	}

	/** `path` as the source has it. */
	function display(path:String):String {
		var dot = path.find("."),
			root = dot == null ? path : path.slice(path.startIndex(), dot),
			rest = dot == null ? "" : path.slice(dot),
			field = root.splitOnce(":");
		if (field != null) {
			var owner = StringTools.replace(field.before, "/", "."), name = field.after + rest;
			// A module's variables are fields of a class the compiler makes.
			return owner.contains("$fields") ? name : '$owner.$name';
		}
		var number = Std.parseInt(root);
		return (number == null ? root : nameOf(roots[number])) + rest;
	}

	static function nameOf(local:TypedLocal):String {
		var slot = local.asyncSlot;
		return slot == null ? LostStructChanges.displayName(local) : slot.name;
	}

	/** Whether what `path` names is `owner` or reached through it. */
	static inline function within(path:String, owner:String):Bool
		return path == owner || StringTools.startsWith(path, owner + ".");

	/** The owners the view `value` may read from: every object its operands name, as what makes a view may read any of them. */
	function originsOf(value:TypedExpression):Array<String> {
		var found:Array<String> = [], known = facts;
		if (known == null)
			return found;
		var held = known.origins;
		function add(path:String):Void
			if (found.indexOf(path) < 0)
				found.push(path);
		var visit:(TypedExpression) -> Void = _ -> {};
		visit = inner -> switch Monomorphs.follow(inner.type) {
			case TInt | TInt64 | TFloat | TBool | TString | TNativeScalar(_):
			default:
				var local = variable(inner), path = pathOf(inner);
				if (local != null && views.isView(inner.type))
					for (origin in held.get(local) ?? [])
						add(origin);
				else if (path != null)
					add(path);
				if (local == null)
					switch inner.expression {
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
						// The object itself is named, and not each it is reached through.
						case _ if (path != null):
						default: TypedChildren.ofExpression(inner.expression, visit, _ -> {});
					}
		};
		visit(value);
		return found;
	}

	// Events.

	/** What an exception from here on may find. */
	function mayThrow():Void
		for (handler in handlers)
			handler.add(facts);

	/** `local` is given `value`, or something unknown for null. */
	function assign(local:Null<TypedLocal>, value:Null<TypedExpression>):Void {
		var known = facts;
		if (local == null || known == null)
			return;
		var isView = value != null && views.isView(value.type) && !isNull(value),
			origins = isView && value != null ? originsOf(value) : null,
			alias = isView || value == null ? null : pathOf(value);
		replaced(ownPath(local));
		known.ended.remove(local);
		known.origins.remove(local);
		known.aliases.remove(local);
		if (origins != null)
			known.origins.set(local, origins);
		if (alias != null && !within(alias, ownPath(local))) {
			var number = Std.parseInt(alias),
				source = number == null || alias != Std.string(number) ? null : roots[number];
			// The lowering of an `async` body puts a value in a slot from a temporary, which then is the other name of the local.
			if (local.asyncSlot != null && source != null && source.asyncSlot == null
				&& StringTools.startsWith(nameOf(source), AsyncPlan.PREFIX))
				known.aliases.set(source, ownPath(local));
			else
				known.aliases.set(local, alias);
		}
		// It may be the depth of the cleanups, from where on they are counted.
		if (local.asyncSlot != null && value != null && Monomorphs.follow(value.type).match(TInt))
			known.cleanups.set(local, []);
		mayThrow();
	}

	/** Whether `value` is `null`, which reads no memory whatever type it is given, or a local that holds it. */
	function isNull(value:TypedExpression):Bool {
		var local = variable(value), known = facts;
		if (local != null)
			return known != null && !known.origins.exists(local);
		return switch value.expression {
			case TNullLiteral: true;
			case TNullableWrap(inner), TCopy(inner, _), TCast(inner), TAbiCast(inner), TParameterConversion(inner, _):
				isNull(inner);
			default: false;
		};
	}

	/** `path` names another object from here on: nothing says any more what becomes of the one views read. */
	function replaced(path:String):Void {
		var known = facts;
		if (known == null)
			return;
		for (local => origins in known.origins)
			if (Lambda.exists(origins, origin -> within(origin, path)))
				known.origins.set(local, origins.filter(origin -> !within(origin, path)));
		for (local in [for (local => alias in known.aliases) if (within(alias, path)) local])
			known.aliases.remove(local);
	}

	/** The call of `name`, a method with its class's name before it, on `owner`: it ends the views of its memory if it is one that does. */
	function called(owner:TypedExpression, name:String):Void {
		var method = bareName(name);
		if (method != "dispose" && method != "reset" && method != "trim" && !changesBuffer(name, method))
			return;
		var path = pathOf(owner);
		if (path != null)
			ends(path, method);
	}

	/**
	 * Whether `name` is a method of `BytesBuffer` that changes its bytes, or may move them to larger storage: a view made before reads
	 * the storage of then. `writeTo` writes them elsewhere, and leaves them as they are.
	 */
	static function changesBuffer(name:String, method:String):Bool
		return StringTools.startsWith(name, StdlibNames.BYTES_BUFFER + ".") && method != "writeTo"
			&& (method == "ensure" || method == "reserve" || StringTools.startsWith(method, "write")
			|| StringTools.startsWith(method, "add") || StringTools.startsWith(method, "patch"));

	function ends(path:String, method:String):Void {
		var known = facts;
		if (known == null)
			return;
		var dot = path.find("."), number = Std.parseInt(dot == null ? path : path.slice(path.startIndex(), dot));
		if (number != null && !path.contains(":"))
			endings.push({local: roots[number], rest: dot == null ? "" : path.slice(dot), method: method});
		var by = '${display(path)}.$method()';
		for (local => origins in known.origins)
			if (Lambda.exists(origins, origin -> within(origin, path)))
				known.ended.set(local, by);
		mayThrow();
	}

	/** Control comes back from an `await`. */
	function resumed():Void {
		var known = facts;
		if (known != null)
			for (local in known.origins.keys())
				known.ended.set(local, AWAIT);
	}

	function use(local:TypedLocal, type:CompilerType, span:SourceSpan):Void {
		var known = facts, by = known == null ? null : known.ended.get(local);
		if (by == AWAIT)
			fail(type, "is used after an `await`, over which a borrowed view cannot be held: "
				+ "finish with it before, or make it again after", span);
		if (by != null)
			fail(type,
				'is used after "$by", which ends the memory it reads: make the view again, or copy what is needed first',
				span);
	}

	/** Fails when what is done by `leave` ends what the view `value` reads. */
	function survives(value:TypedExpression, how:String, leave:() -> Void):Void {
		var known = facts;
		if (known == null || !views.isView(value.type)) {
			leave();
			return;
		}
		var held = new TypedLocal("$view");
		known.origins.set(held, originsOf(value));
		leave();
		var left = facts;
		if (left == null)
			return;
		var by = left.ended.get(held);
		if (by != null)
			fail(value.type, '$how the `defer` that calls "$by", which ends the memory it reads: copy what is needed',
				value.span);
		left.origins.remove(held);
	}

	static function fail(type:CompilerType, how:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.BORROWED_VIEW_ESCAPE,
			'"${compiler.semantic.SemanticSignature.display(type)}" $how', span));

	// Control flow.

	function block(items:Array<TypedStatement>):Void {
		blocks.push([]);
		for (item in items)
			statement(item);
		runDefers(blocks.length - 1);
		blocks.pop();
	}

	/** Runs what the blocks from `depth` in registered, as leaving them does. */
	function runDefers(depth:Int):Void {
		var index = blocks.length;
		while (--index >= depth) {
			var bodies = blocks[index], position = bodies.length;
			while (--position >= 0 && facts != null)
				block(bodies[position]);
		}
	}

	/** Walks each of `ways` from here, then goes on with what holds after any. */
	function branch(ways:Array<() -> Void>):Void {
		var entry = facts, after = new Meeting();
		if (entry == null)
			return;
		for (way in ways) {
			facts = entry.copy();
			way();
			after.add(facts);
		}
		facts = after.facts;
	}

	/** Walks a loop until no round learns more. `round` walks one, and gives what holds where the loop's condition ends it. */
	function loop(round:(ViewLoop) -> Null<ViewFacts>):Void {
		var head = new Meeting();
		head.add(facts);
		if (head.facts == null)
			return;
		while (true) {
			var walked:ViewLoop = {exit: new Meeting(), next: new Meeting(), depth: blocks.length}, begun = head.facts;
			facts = begun == null ? null : begun.copy();
			loops.push(walked);
			walked.exit.add(round(walked));
			loops.pop();
			if (!head.add(facts)) {
				facts = walked.exit.facts;
				return;
			}
		}
	}

	/** What holds where a loop's `condition`, just walked, is false. */
	function whenFalse(condition:TypedExpression):Null<ViewFacts> {
		var known = facts;
		return known == null || condition.expression.match(TBoolLiteral(true)) ? null : known.copy();
	}

	/** Where the body of a loop ends, `continue` goes on. */
	function nextRound(walked:ViewLoop):Void {
		walked.next.add(facts);
		facts = walked.next.facts;
	}

	function jump(leaves:Bool):Void {
		if (loops.length > 0) {
			var target = loops[loops.length - 1];
			runDefers(target.depth);
			(leaves ? target.exit : target.next).add(facts);
		}
		facts = null;
	}

	function throws():Void {
		mayThrow();
		// A `defer` may end what a handler reads.
		runDefers(0);
		facts = null;
	}

	function statement(item:TypedStatement):Void {
		if (facts == null)
			return;
		switch item {
			case TDeclare(local, _, _):
				assign(local, null);
			case TVar(local, value, _), TAssign(local, value, _):
				expression(value);
				if (local.asyncSlot == null)
					assign(local, value);
			case TCapturedAssign(name, value, _):
				expression(value);
				assign(captured.get(name), value);
			case TFieldAssign(object, AsyncPlan.STATE, value, _) if (isTask(object)):
				switch value.expression {
					case TIntLiteral(state):
						if (states[state].add(facts))
							changed[state] = true;
					default:
				}
			case TFieldAssign(object, name, value, _):
				expression(object);
				expression(value);
				var holder = variable(object), known = facts, path = pathOf(object);
				if (holder != null && known != null && views.isView(object.type)) {
					var origins = known.origins.get(holder) ?? [];
					known.origins.set(holder, origins.concat(originsOf(value)));
				} else if (path != null)
					replaced('$path.$name');
			case TStaticFieldAssign(owner, field, value, _):
				expression(value);
				replaced(staticPath(owner, field));
			case TIndexAssign(array, _, value, _) if (slot(array) != null):
				expression(value);
				assign(slot(array), value);
			case TReturn(value, _):
				expression(value);
				survives(value, "is returned past", () -> runDefers(0));
				facts = null;
			case TReturnVoid(_):
				runDefers(0);
				facts = null;
			case TThrow(value, _):
				expression(value);
				throws();
			case TBreak(_):
				jump(true);
			case TContinue(_):
				jump(false);
			case TDefer(body, _, _):
				blocks[blocks.length - 1].push(body);
			case TTry(tryBranch, catches, _):
				var handler = new Meeting(), after = new Meeting();
				handler.add(facts);
				handlers.push(handler);
				block(tryBranch);
				handlers.pop();
				after.add(facts);
				for (caught in catches) {
					var begun = handler.facts;
					facts = begun == null ? null : begun.copy();
					assign(caught.local, null);
					block(caught.statements);
					after.add(facts);
				}
				facts = after.facts;
			case TIf(condition, thenBranch, elseBranch, _):
				expression(condition);
				branch([() -> block(thenBranch), () -> block(elseBranch)]);
			case TWhile(condition, body, _):
				loop(walked -> {
					expression(condition);
					var left = whenFalse(condition);
					block(body);
					nextRound(walked);
					return left;
				});
			case TDoWhile(body, condition, _):
				loop(walked -> {
					block(body);
					nextRound(walked);
					expression(condition);
					return whenFalse(condition);
				});
			case TForIn(key, value, iterable, body, _):
				expression(iterable);
				loop(walked -> {
					var known = facts, left = known == null ? null : known.copy();
					assign(key, null);
					assign(value, null);
					block(body);
					nextRound(walked);
					return left;
				});
			case TSwitch(subject, cases, _, _, _) if (isState(subject)):
				dispatch(cases);
			case TSwitch(subject, cases, defaultBranch, hasDefault, _):
				expression(subject);
				var ways = [for (switchCase in cases)
					() -> {
						arms(switchCase.arms, subject);
						block(switchCase.statements);
					}];
				// A switch over an enum or a `Bool` without a default covers every value (E1021).
				if (hasDefault || !Monomorphs.follow(subject.type).match(TBool | TInstance(NominalKind.Enum, _, _)))
					ways.push(() -> if (hasDefault) block(defaultBranch));
				branch(ways);
			default:
				TypedChildren.ofStatement(item, expression, block);
		}
	}

	function arms(arms:Array<TypedSwitchArm>, subject:TypedExpression):Void
		for (arm in arms) {
			if (arm.subjectBinding != null)
				assign(arm.subjectBinding, subject);
			for (binding in arm.bindings)
				assign(binding.local, null);
			if (arm.guard != null)
				expression(arm.guard);
		}

	/** Whether `subject` is the number of the state an `async` body is in. */
	function isState(subject:TypedExpression):Bool
		return switch subject.expression {
			case TField(object, AsyncPlan.STATE): isTask(object);
			default: false;
		};

	/** Whether `value` is the task that runs the `async` body. */
	function isTask(value:TypedExpression):Bool
		return plan != null && switch value.expression {
			case TLocal(local): nameOf(local) == AsyncPlan.TASK;
			default: false;
		};

	/**
	 * Walks the states of an `async` body from what the jumps to each bring, until none brings more. The `switch` without the
	 * first state is the one that sends an exception on, from the state that threw it.
	 */
	function dispatch(cases:Array<TypedSwitchCase>):Void {
		var body = plan;
		if (body == null)
			return;
		var entry = facts,
			numbered = [for (switchCase in cases)
				switch switchCase.arms[0].value.expression {
					case TIntLiteral(state): state;
					default: -1;
				}];
		if (numbered.indexOf(0) < 0) {
			for (index in 0...cases.length)
				if (numbered[index] >= 0) {
					var begun = thrown[numbered[index]].facts;
					facts = begun == null ? null : begun.copy();
					block(cases[index].statements);
				}
			facts = entry;
			return;
		}
		if (states[0].facts == null)
			changed[0] = states[0].add(entry);
		while (changed.indexOf(true) >= 0)
			for (index in 0...cases.length) {
				var state = numbered[index];
				if (state < 0 || !changed[state])
					continue;
				changed[state] = false;
				var begun = states[state].facts;
				facts = begun == null ? null : begun.copy();
				if (body.states[state].resumes)
					resumed();
				thrown[state].add(facts);
				handlers.push(thrown[state]);
				block(cases[index].statements);
				handlers.pop();
			}
		facts = entry;
	}

	function expression(value:TypedExpression):Void {
		if (facts == null)
			return;
		var read = variable(value);
		if (read != null) {
			if (views.isView(value.type))
				use(read, value.type, value.span);
			return;
		}
		switch value.expression {
			case TLambda(_, _, captures):
				for (capture in captures) {
					var type = views.captureView(capture);
					if (type != null)
						use(capture.local, type, value.span);
				}
			case TConditional(condition, whenTrue, whenFalse):
				expression(condition);
				branch([() -> expression(whenTrue), () -> expression(whenFalse)]);
			case TAnd(left, right):
				shortCircuit(left, right);
			case TOr(left, right):
				shortCircuit(left, right);
			case TSwitchExpression(subject, cases, defaultExpression):
				expression(subject);
				var ways = [for (switchCase in cases)
					() -> {
						arms(switchCase.arms, subject);
						expression(switchCase.result);
					}];
				if (defaultExpression != null)
					ways.push(() -> expression(defaultExpression));
				branch(ways);
			case TBlockExpression(statements, result):
				blocks.push([]);
				for (item in statements)
					statement(item);
				expression(result);
				survives(result, "is the result of a block, past", () -> runDefers(blocks.length - 1));
				blocks.pop();
			case TArrayComprehension(key, item, iterable, condition, element, _):
				comprehension(key, item, iterable, condition, () -> expression(element));
			case TMapComprehension(key, item, iterable, condition, entryKey, entryValue):
				comprehension(key, item, iterable, condition, () -> {
					expression(entryKey);
					expression(entryValue);
				});
			case TThrowExpression(inner):
				expression(inner);
				throws();
			case TBreakExpression:
				jump(true);
			case TContinueExpression:
				jump(false);
			case TNoReturn(inner):
				expression(inner);
				throws();
			case TArrayPush(array, item):
				pushed(array, item);
			case TCollectionCall(array, "push", [item]):
				pushed(array, item);
			case TMethodCall(object, name, arguments) if (isTask(object)):
				TypedChildren.ofExpression(value.expression, expression, block);
				toTask(bareName(name), arguments);
			case TCall(name, arguments) if (arguments.length > 1 && isTask(arguments[0])):
				TypedChildren.ofExpression(value.expression, expression, block);
				toTask(bareName(name), arguments.slice(1));
			case TMethodCall(object, name, _):
				TypedChildren.ofExpression(value.expression, expression, block);
				called(object, name);
			case TCall(name, arguments) if (arguments.length > 0):
				TypedChildren.ofExpression(value.expression, expression, block);
				called(arguments[0], name);
			default:
				TypedChildren.ofExpression(value.expression, expression, block);
		}
	}

	function shortCircuit(left:TypedExpression, right:TypedExpression):Void {
		expression(left);
		branch([() -> expression(right), () -> {}]);
	}

	function pushed(array:TypedExpression, item:TypedExpression):Void {
		expression(array);
		expression(item);
		var local = slot(array);
		if (local != null)
			assign(local, item);
	}

	function comprehension(key:Null<TypedLocal>, item:Null<TypedLocal>, iterable:TypedExpression,
			condition:Null<TypedExpression>, @:escaping element:() -> Void):Void {
		expression(iterable);
		loop(walked -> {
			var known = facts, left = known == null ? null : known.copy();
			assign(key, null);
			assign(item, null);
			if (condition != null)
				expression(condition);
			branch([element, () -> {}]);
			nextRound(walked);
			return left;
		});
	}

	/** The body calls the `method` of its task. */
	function toTask(method:String, arguments:Array<TypedExpression>):Void
		if (method == AsyncPlan.DEFERS)
			registered(arguments[0]);
		else if (method == AsyncPlan.UNWIND)
			unwound(arguments[0]);

	/** The `async` body registers `cleanup`, the closure of a `defer` or a `scoped var`. */
	function registered(cleanup:TypedExpression):Void {
		var known = facts;
		if (known == null)
			return;
		switch cleanup.expression {
			case TLambda(name, _, _):
				for (owner in views.cleanupEnds(name))
					for (owners in known.cleanups)
						if (owners.indexOf(owner) < 0)
							owners.push(owner);
			default:
		}
	}

	/** The `async` body runs the cleanups registered since `depth` was taken. */
	function unwound(depth:TypedExpression):Void {
		var known = facts, from = variable(depth);
		if (known == null || from == null)
			return;
		for (owner in (known.cleanups.get(from) ?? []).copy())
			ends(rootPath(owner.local) + owner.rest, owner.method);
	}
}
