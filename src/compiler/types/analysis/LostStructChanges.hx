package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchArm;
import compiler.types.TypedAst.TypedSwitchArrayPattern;
import compiler.types.TypedAst.TypedSwitchPredicate;

/**
 * Changes made to a struct local that nothing sees (W1004): a write into a struct local's own storage (a field, a
 * property through its setter, or a struct field held inline in it) that no read of the local can follow. A struct is a value: binding, passing and storing
 * one copy it, so `var s = node.style; s.width = 10;` changes only `s`, as does writing `s` after handing it to a node, or
 * writing a parameter, which is the caller's copy. With no read of `s` after the write, the write does nothing: a mistake
 * or dead code either way, so the warning is on by default.
 *
 * It is a backward liveness analysis of the function's locals over its structured control flow: branches join, loops
 * iterate to a fixed point with their `break` and `continue` targets, a statement in a `try` may continue in any of its
 * catches, and `return` and `throw` leave. A use of the local anywhere other than as the base of a write into its storage
 * reads it: passing, returning, storing, comparing, a method called on it, a field read, a write through a field holding
 * a reference. It is conservative where precision would cost more than it finds: whole locals rather than their fields,
 * a block inside an expression only read, and a local a lambda captures or a `defer` reads is not analyzed.
 */
@:nullSafety(Strict)
class LostStructChanges {
	final relations:TypeRelations;

	/** The locals analyzed: struct locals and parameters that no lambda captures and no `defer` reads. */
	final candidates:Map<TypedLocal, Bool> = [];

	/** Locals that must not be analyzed: captured, or read in a `defer`. */
	final excluded:Map<TypedLocal, Bool> = [];

	/** Per write, by its span's start: whether the last pass found it read afterwards, with the local and span. */
	final writes:Map<Int, {local:TypedLocal, span:SourceSpan, live:Bool}> = [];

	/** The innermost loops, for `break` and `continue`: what is live after the loop and at its next iteration. */
	final loops:Array<{exit:Live, next:Live}> = [];

	/** What is live where a statement in the enclosing `try` bodies throws: their catches' entries. */
	var throwing:Live = new Live();

	/** Reads found by the current `reads` walk. */
	var found:Live = new Live();

	function new(relations:TypeRelations)
		this.relations = relations;

	/** Reports the lost changes in a function body with `arguments`. */
	public static function check(statements:Array<TypedStatement>, arguments:Array<TypedArgument>,
			relations:TypeRelations, warn:Diagnostic->Void):Void {
		if (!hasStructWrite(statements))
			return;
		var analysis = new LostStructChanges(relations);
		for (argument in arguments)
			analysis.consider(argument.local, argument.type);
		analysis.declarations(statements);
		for (local in analysis.excluded.keys())
			analysis.candidates.remove(local);
		if (!analysis.candidates.iterator().hasNext())
			return;
		analysis.block(statements, new Live());
		var lost = [for (write in analysis.writes) if (!write.live) write];
		lost.sort((a, b) -> a.span.start - b.span.start);
		for (write in lost) {
			var shown = displayName(write.local);
			warn(new Diagnostic(DiagnosticCode.LOST_STRUCT_CHANGE,
				'This changes "$shown", a struct value of its own, and nothing reads "$shown" afterwards, so the change is lost; '
				+ 'change the value where it is kept, or assign "$shown" back to it',
				write.span, Warning, []));
		}
	}

	/** A local's name as written: `sourceName`, or the suffix after `:` of a binding id `$l<number>:<name>`. */
	static function displayName(local:TypedLocal):String {
		if (local.sourceName != null)
			return local.sourceName;
		return compiler.ir.gen.DebugNames.stripLocalPrefix(local.text);
	}

	function consider(local:TypedLocal, type:CompilerType):Void
		if (local != TypedLocal.RECEIVER && relations.isValueClass(type))
			candidates.set(local, true);

	/** Zero-allocation columnar entry point: skips >95% of functions via flat scan without decoding. */
	public static function checkBody(body:compiler.types.TypedBody, arguments:Array<TypedArgument>,
			relations:TypeRelations, warn:Diagnostic->Void):Void {
		if (!hasStructWriteInBody(body, arguments, relations))
			return;
		check(body.decode(), arguments, relations, warn);
	}

	static function hasStructWriteInBody(body:compiler.types.TypedBody, arguments:Array<TypedArgument>,
			relations:TypeRelations):Bool {
		// First check if any local/argument in the body is even a value class (zero-alloc flat check).
		var hasValueLocal = false;
		for (arg in arguments)
			if (arg.local != TypedLocal.RECEIVER && relations.isValueClass(arg.type)) {
				hasValueLocal = true;
				break;
			}
		var sCount = body.stmtCount();
		if (!hasValueLocal) {
			for (i in 0...sCount) {
				var kind = body.stmtKindAt(i);
				if (kind == SVar) {
					var local = body.locals[body.stmtArg0At(i)];
					if (local != TypedLocal.RECEIVER
						&& relations.isValueClass(body.types[body.exprTypeAt(body.stmtArg1At(i))])) {
						hasValueLocal = true;
						break;
					}
				} else if (kind == SDeclare) {
					var local = body.locals[body.stmtArg0At(i)];
					if (local != TypedLocal.RECEIVER && relations.isValueClass(body.types[body.stmtArg1At(i)])) {
						hasValueLocal = true;
						break;
					}
				}
			}
			if (!hasValueLocal)
				return false;
		}
		for (i in 0...sCount) {
			switch body.stmtKindAt(i) {
				case SFieldAssign:
					if (baseLocalInBody(body, body.stmtArg0At(i)) != null)
						return true;
				case SExpression:
					var exprId = body.stmtArg0At(i);
					switch body.exprKindAt(exprId) {
						case KPostfixField:
							if (baseLocalInBody(body, body.exprArg0At(exprId)) != null)
								return true;
						case KMethodCall:
							if (isSetter(body.strings[body.exprArg1At(exprId)])
								&& baseLocalInBody(body, body.exprArg0At(exprId)) != null)
								return true;
						default:
					}
				default:
			}
		}
		return false;
	}

	static function baseLocalInBody(body:compiler.types.TypedBody,
			id:compiler.types.TypedBody.TypedExprId):Null<TypedLocal> {
		var cur = id;
		while (true) {
			switch body.exprKindAt(cur) {
				case KLocal: return body.locals[body.exprArg0At(cur)];
				case KField: cur = body.exprArg0At(cur);
				default: return null;
			}
		}
	}

	/** Whether any statement writes a field of a local: the cheap test that skips almost every function. */
	static function hasStructWrite(list:Array<TypedStatement>):Bool {
		for (item in list) {
			var writes = switch item {
				case TFieldAssign(object, _, _, _):
					baseLocal(object) != null;
				case TExpression(value, _):
					switch value.expression {
						case TPostfixField(object, _, _): baseLocal(object) != null;
						case TMethodCall(object, functionName, _) if (isSetter(functionName)): baseLocal(object)
							!= null;
						default: false;
					}
				case TDefer(body, _, _):
					hasStructWrite(body);
				case TTry(body, catches, _):
					var any = hasStructWrite(body);
					for (caught in catches)
						if (hasStructWrite(caught.statements))
							any = true;
					any;
				case TIf(_, thenBranch, elseBranch, _):
					hasStructWrite(thenBranch) || hasStructWrite(elseBranch);
				case TWhile(_, body, _), TDoWhile(body, _, _), TForIn(_, _, _, body, _):
					hasStructWrite(body);
				case TSwitch(_, cases, defaultBranch, _, _):
					var any = hasStructWrite(defaultBranch);
					for (switchCase in cases)
						if (hasStructWrite(switchCase.statements))
							any = true;
					any;
				default:
					false;
			}
			if (writes)
				return true;
		}
		return false;
	}

	/** Whether `functionName` is a property's setter, which Haxe names `set_<property>`: a call of it writes the property. */
	static function isSetter(functionName:String):Bool
		return StringTools.startsWith(functionName.substr(functionName.lastIndexOf(".") + 1), "set_");

	/** The local at the base of a chain of field accesses, or null. */
	static function baseLocal(place:TypedExpression):Null<TypedLocal>
		return switch place.expression {
			case TLocal(local): local;
			case TField(object, _): baseLocal(object);
			default: null;
		};

	/** Finds the struct locals, and the locals to leave alone: captured by a lambda, or read in a `defer`. */
	function declarations(list:Array<TypedStatement>):Void
		for (item in list)
			switch item {
				case TVar(local, initializer, _):
					consider(local, initializer.type);
					reads(initializer);
				case TDeclare(local, type, _):
					consider(local, type);
				case TDefer(body, _, _):
					var saved = found;
					found = new Live();
					nestedStatements(body);
					for (local in found.locals())
						excluded.set(local, true);
					found = saved;
				case TTry(body, catches, _):
					declarations(body);
					for (caught in catches)
						declarations(caught.statements);
				case TIf(condition, thenBranch, elseBranch, _):
					reads(condition);
					declarations(thenBranch);
					declarations(elseBranch);
				case TWhile(condition, body, _), TDoWhile(body, condition, _):
					reads(condition);
					declarations(body);
				case TForIn(_, _, iterable, body, _):
					reads(iterable);
					declarations(body);
				case TSwitch(subject, cases, defaultBranch, _, _):
					reads(subject);
					for (switchCase in cases)
						declarations(switchCase.statements);
					declarations(defaultBranch);
				default:
					// The other statements' expressions are walked for their captures (`capture`), which exclude.
					var saved = found;
					found = new Live();
					nestedStatements([item]);
					found = saved;
			}

	/** What is live before `list`, given what is live after it. */
	function block(list:Array<TypedStatement>, after:Live):Live {
		var live = after;
		var index = list.length;
		while (index > 0) {
			index--;
			live = statement(list[index], live);
			if (!throwing.isEmpty())
				live = live.union(throwing);
		}
		return live;
	}

	function statement(item:TypedStatement, after:Live):Live
		return switch item {
			case TDeclare(local, _, _):
				after.without(local);
			case TVar(local, value, _), TAssign(local, value, _):
				after.without(local).union(reads(value));
			case TCapturedAssign(_, value, _), TStaticFieldAssign(_, _, value, _):
				after.union(reads(value));
			case TFieldAssign(object, _, value, span):
				var target = storageOf(object);
				if (target != null) {
					wrote(target, span, after.has(target));
					after.union(reads(value));
				} else
					after.union(reads(object)).union(reads(value));
			case TIndexAssign(array, index, value, _):
				after.union(reads(array)).union(reads(index)).union(reads(value));
			case TMapAssign(target, key, value, _):
				after.union(reads(target)).union(reads(key)).union(reads(value));
			case TReturn(value, _), TThrow(value, _):
				reads(value);
			case TReturnVoid(_):
				new Live();
			case TBreak(_):
				loops.length == 0 ? after : loops[loops.length - 1].exit;
			case TContinue(_):
				loops.length == 0 ? after : loops[loops.length - 1].next;
			case TIncrement(_, _, _, _), TCapturedIncrement(_, _, _, _):
				after;
			case TDefer(_, _, _):
				// What it reads is not analyzed (`declarations`), and its writes are not judged.
				after;
			case TTry(body, catches, _):
				var entries = new Live();
				for (caught in catches)
					entries = entries.union(block(caught.statements, after));
				var outer = throwing;
				throwing = outer.union(entries);
				var live = block(body, after).union(entries);
				throwing = outer;
				live;
			case TIf(condition, thenBranch, elseBranch, _):
				reads(condition).union(block(thenBranch, after)).union(block(elseBranch, after));
			case TWhile(condition, body, _):
				// Before the condition: the condition's reads, what follows the loop, and what the body needs.
				var head = reads(condition).union(after);
				while (true) {
					loops.push({exit: after, next: head});
					var next = reads(condition).union(after).union(block(body, head));
					loops.pop();
					if (next.equals(head))
						break;
					head = next;
				}
				head;
			case TDoWhile(body, condition, _):
				// After the body: the condition, then either the loop again or what follows it.
				var entry = new Live();
				while (true) {
					var check = reads(condition).union(after).union(entry);
					loops.push({exit: after, next: check});
					var next = block(body, check);
					loops.pop();
					if (next.equals(entry))
						break;
					entry = next;
				}
				entry;
			case TForIn(keyLocal, valueLocal, iterable, body, _):
				var head = after;
				while (true) {
					loops.push({exit: after, next: head});
					var next = after.union(block(body, head));
					loops.pop();
					if (keyLocal != null)
						next = next.without(keyLocal);
					if (valueLocal != null)
						next = next.without(valueLocal);
					if (next.equals(head))
						break;
					head = next;
				}
				reads(iterable).union(head);
			case TSwitch(subject, cases, defaultBranch, hasDefault, _):
				var live = reads(subject);
				for (switchCase in cases) {
					for (arm in switchCase.arms)
						live = live.union(armReads(arm));
					live = live.union(block(switchCase.statements, after));
				}
				live.union(hasDefault ? block(defaultBranch, after) : after);
			case TExpression(value, span):
				switch value.expression {
					// `s.x++` as a statement reads `s.x` only to write it back.
					case TPostfixField(object, _, _):
						var target = storageOf(object);
						if (target != null) {
							wrote(target, span, after.has(target));
							after.with(target);
						} else
							after.union(reads(value));
					// `s.x = v` through x's setter: a write, after the value's reads (`s.x += v` reads `s.x` in it).
					case TMethodCall(object, functionName, arguments) if (isSetter(functionName)):
						var target = storageOf(object);
						if (target != null) {
							var live = after;
							wrote(target, span, after.has(target));
							for (argument in arguments)
								live = live.union(reads(argument));
							live;
						} else
							after.union(reads(value));
					default:
						after.union(reads(value));
				}
		};

	/** The analyzed local whose own storage `place` is (the local, or a struct field held inline in it), or null. */
	function storageOf(place:TypedExpression):Null<TypedLocal>
		return switch place.expression {
			case TLocal(local) if (candidates.exists(local)): local;
			case TField(object, _) if (relations.isValueClass(place.type)): storageOf(object);
			default: null;
		};

	/** Records a write and whether something reads its local afterwards; a loop's last pass, with its final sets, decides. */
	function wrote(local:TypedLocal, span:SourceSpan, live:Bool):Void
		writes.set(span.start, {local: local, span: span, live: live});

	// What an expression reads: every local it names, in any position, and every local its lambdas capture.

	function reads(item:TypedExpression):Live {
		var saved = found;
		found = new Live();
		expression(item);
		var result = found;
		found = saved;
		return result;
	}

	function armReads(arm:TypedSwitchArm):Live {
		var saved = found;
		found = new Live();
		switchArm(arm);
		var result = found;
		found = saved;
		return result;
	}

	inline function read(local:TypedLocal):Void
		found.add(local);

	function optional(item:Null<TypedExpression>):Void
		if (item != null)
			expression(item);

	function expressions(list:Array<TypedExpression>):Void
		for (item in list)
			expression(item);

	function capture(item:TypedCapture):Void {
		read(item.local);
		excluded.set(item.local, true);
		switch item.source {
			case CaptureLocal(local), CaptureCellLocal(local, _):
				read(local);
				excluded.set(local, true);
			case CaptureExpression(value):
				expression(value);
			default:
		}
	}

	function switchArm(arm:TypedSwitchArm):Void {
		expression(arm.value);
		arrayPattern(arm.arrayPattern);
		optional(arm.guard);
		predicates(arm.predicates);
	}

	function arrayPattern(pattern:Null<TypedSwitchArrayPattern>):Void
		if (pattern != null)
			for (element in pattern.elements) {
				optional(element.value);
				predicates(element.predicates);
			}

	function predicates(list:Array<TypedSwitchPredicate>):Void
		for (predicate in list)
			optional(predicate.value);

	/** Every local a statement nested in an expression names counts as read there. */
	function nestedStatements(list:Array<TypedStatement>):Void
		for (item in list)
			switch item {
				case TDeclare(_, _, _), TReturnVoid(_), TBreak(_), TContinue(_), TIncrement(_, _, _, _),
					TCapturedIncrement(_, _, _, _):
				case TVar(_, value, _), TAssign(_, value, _), TCapturedAssign(_, value, _),
					TStaticFieldAssign(_, _, value, _), TReturn(value, _), TThrow(value, _), TExpression(value, _):
					expression(value);
				case TFieldAssign(object, _, value, _):
					expression(object);
					expression(value);
				case TIndexAssign(array, index, value, _):
					expression(array);
					expression(index);
					expression(value);
				case TMapAssign(target, key, value, _):
					expression(target);
					expression(key);
					expression(value);
				case TDefer(body, _, _):
					nestedStatements(body);
				case TTry(body, catches, _):
					nestedStatements(body);
					for (caught in catches)
						nestedStatements(caught.statements);
				case TIf(condition, thenBranch, elseBranch, _):
					expression(condition);
					nestedStatements(thenBranch);
					nestedStatements(elseBranch);
				case TWhile(condition, body, _), TDoWhile(body, condition, _):
					expression(condition);
					nestedStatements(body);
				case TForIn(_, _, iterable, body, _):
					expression(iterable);
					nestedStatements(body);
				case TSwitch(subject, cases, defaultBranch, _, _):
					expression(subject);
					for (switchCase in cases) {
						for (arm in switchCase.arms)
							switchArm(arm);
						nestedStatements(switchCase.statements);
					}
					nestedStatements(defaultBranch);
			}

	function expression(item:TypedExpression):Void {
		var mapKeySource = item.mapKeySource;
		if (mapKeySource != null)
			expression(mapKeySource);
		switch item.expression {
			case TLocal(local):
				read(local);
			case TIntLiteral(_), TInt64Literal(_, _), TFloatLiteral(_), TStringLiteral(_), TRuntimeDataAddress(_),
				TBoolLiteral(_),
				TEnumLiteral(_, _), TNullLiteral, TUnreachable, TBreakExpression, TContinueExpression, TVoidLiteral,
				TCaptured(_), TClassRef(_), TStaticField(_, _), TFunctionRef(_), TPostfixLocal(_, _),
				TPostfixCaptured(_, _), TPostfixStaticField(_, _, _), TNewMap(_, _):
			case TEnumConstruct(_, _, arguments), TParameterOperation(_, arguments), TCall(_, arguments),
				TCNativeCall(_, arguments), TNew(_, arguments, _), TSuperCall(_, arguments), TArrayLiteral(arguments),
				TTuple(arguments):
				expressions(arguments);
			case TEnumIndex(value), TEnumField(value, _, _), TNullableWrap(value), TCopy(value, _), TIntToFloat(value),
				TIntToInt64(value), TFloatToInt(value), TToDynamic(value), TTypeTest(value, _, _),
				TMethodRef(value, _, _),
				TNegate(value),
				TNot(value), TThrowExpression(value), TNoReturn(value), TCast(value), TParameterConversion(value, _),
				TAbiCast(value), TToInterface(value, _), TNewArray(_, value), TField(value, _),
				TPostfixField(value, _, _),
				TArrayLength(value), TStringLength(value), TStringFromCharCode(value), TArrayPop(value),
				TEnumDynamicBox(value, _), TEnumDynamicView(value, _):
				expression(value);
			case TLambda(_, _, captures):
				for (item in captures)
					capture(item);
			case TAdd(left, right), TSub(left, right), TMul(left, right), TDiv(left, right), TMod(left, right),
				TBitAnd(left, right), TBitXor(left, right), TBitOr(left, right), TShiftLeft(left, right),
				TShiftRight(left, right), TUnsignedShiftRight(left, right), TLess(left, right), TLessEqual(left, right),
				TEqual(left, right), TAnd(left, right), TOr(left, right), TRange(left, right), TIndex(left, right),
				TPostfixIndex(left, right, _), TMapGet(left, right), TStringIndexOf(left, right),
				TStringCharAt(left, right), TStringCharCodeAt(left, right), TArrayPush(left, right),
				TArrayUnshift(left, right), TArraySort(left, right):
				expression(left);
				expression(right);
			case TConditional(condition, whenTrue, whenFalse):
				expression(condition);
				expression(whenTrue);
				expression(whenFalse);
			case TBlockExpression(body, result):
				nestedStatements(body);
				expression(result);
			case TSwitchExpression(subject, cases, defaultExpression):
				expression(subject);
				for (switchCase in cases) {
					for (arm in switchCase.arms)
						switchArm(arm);
					expression(switchCase.result);
				}
				optional(defaultExpression);
			case TObjectLiteral(_, fields, _):
				for (field in fields)
					expression(field.value);
			case TMapLiteral(entries):
				for (entry in entries) {
					expression(entry.key);
					expression(entry.value);
				}
			case TArrayComprehension(_, _, iterable, condition, value, _):
				expression(iterable);
				optional(condition);
				expression(value);
			case TMapComprehension(_, _, iterable, condition, key, value):
				expression(iterable);
				optional(condition);
				expression(key);
				expression(value);
			case TCollectionCall(receiver, _, arguments), TMethodCall(receiver, _, arguments):
				expression(receiver);
				expressions(arguments);
			case TClosureCall(callee, arguments):
				expression(callee);
				expressions(arguments);
			case TStringSubstring(value, start, end):
				expression(value);
				expression(start);
				optional(end);
		}
	}
}

/** A set of locals, live at a point of a function. Small: a function has few struct locals. */
@:nullSafety(Strict)
private class Live {
	final items:Array<TypedLocal>;

	public function new(?items:Array<TypedLocal>)
		this.items = items ?? [];

	public function isEmpty():Bool
		return items.length == 0;

	public function has(local:TypedLocal):Bool
		return items.indexOf(local) >= 0;

	public function add(local:TypedLocal):Void
		if (items.indexOf(local) < 0)
			items.push(local);

	public function locals():Array<TypedLocal>
		return items;

	public function with(local:TypedLocal):Live {
		if (has(local))
			return this;
		var result = items.copy();
		result.push(local);
		return new Live(result);
	}

	public function without(local:TypedLocal):Live {
		var index = items.indexOf(local);
		if (index < 0)
			return this;
		var result = items.copy();
		result.splice(index, 1);
		return new Live(result);
	}

	public function union(other:Live):Live {
		if (other.items.length == 0)
			return this;
		var result:Null<Array<TypedLocal>> = null;
		for (local in other.items)
			if (items.indexOf(local) < 0) {
				if (result == null)
					result = items.copy();
				result.push(local);
			}
		return result == null ? this : new Live(result);
	}

	public function equals(other:Live):Bool {
		if (items.length != other.items.length)
			return false;
		for (local in items)
			if (other.items.indexOf(local) < 0)
				return false;
		return true;
	}
}
