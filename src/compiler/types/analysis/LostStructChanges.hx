package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedBodySwitchArm;
import compiler.types.TypedBody.TypedBodySwitchPredicate;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import haxe.ds.ReadOnlyArray;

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
	final body:TypedBody;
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

	function new(body:TypedBody, relations:TypeRelations) {
		this.body = body;
		this.relations = relations;
	}

	/** Reports the lost changes in a function body with `arguments`. */
	public static function check(statements:Array<TypedStatement>, arguments:Array<TypedArgument>,
			relations:TypeRelations, warn:Diagnostic->Void):Void {
		if (statements.length == 0)
			return;
		var encoded = TypedBody.encode(statements);
		checkBody(encoded, arguments, relations, warn);
		encoded.release();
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
	public static function checkBody(body:TypedBody, arguments:Array<TypedArgument>,
			relations:TypeRelations, warn:Diagnostic->Void):Void {
		if (!hasStructWriteInBody(body, arguments, relations))
			return;
		var analysis = new LostStructChanges(body, relations);
		for (argument in arguments)
			analysis.consider(argument.local, argument.type);
		analysis.declarations(body.rootStart, body.rootCount);
		for (local in analysis.excluded.keys())
			analysis.candidates.remove(local);
		if (!analysis.candidates.iterator().hasNext())
			return;
		analysis.block(body.rootStart, body.rootCount, new Live());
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

	static function hasStructWriteInBody(body:TypedBody, arguments:Array<TypedArgument>,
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
					var exprId:TypedExprId = body.stmtArg0At(i);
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

	static function baseLocalInBody(body:TypedBody, id:TypedExprId):Null<TypedLocal> {
		var cur = id;
		while (true) {
			switch body.exprKindAt(cur) {
				case KLocal: return body.locals[body.exprArg0At(cur)];
				case KField: cur = body.exprArg0At(cur);
				default: return null;
			}
		}
	}

	/** Whether `functionName` is a property's setter, which Haxe names `set_<property>`: a call of it writes the property. */
	static function isSetter(functionName:String):Bool
		return StringTools.startsWith(functionName.substr(functionName.lastIndexOf(".") + 1), "set_");

	/** Finds the struct locals, and the locals to leave alone: captured by a lambda, or read in a `defer`. */
	function declarations(start:Int, count:Int):Void
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SVar:
					var initId:TypedExprId = body.stmtArg1At(id);
					consider(body.locals[body.stmtArg0At(id)], body.types[body.exprTypeAt(initId)]);
					reads(initId);
				case SDeclare:
					consider(body.locals[body.stmtArg0At(id)], body.types[body.stmtArg1At(id)]);
				case SDefer:
					var saved = found;
					found = new Live();
					nestedStatements(body.stmtArg0At(id), body.stmtArg1At(id));
					for (local in found.locals())
						excluded.set(local, true);
					found = saved;
				case STry:
					declarations(body.stmtArg0At(id), body.stmtArg1At(id));
					var meta = body.stmtArg2At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var c = catchTable[cStart + j];
							declarations(c.stmtsStart, c.stmtsCount);
						}
				case SIf:
					reads(body.stmtArg0At(id));
					var meta = body.stmtArg1At(id);
					declarations(body.poolAt(meta), body.poolAt(meta + 1));
					declarations(body.poolAt(meta + 2), body.poolAt(meta + 3));
				case SWhile | SDoWhile:
					reads(body.stmtArg0At(id));
					declarations(body.stmtArg1At(id), body.stmtArg2At(id));
				case SForIn:
					reads(body.stmtArg0At(id));
					var meta = body.stmtArg1At(id);
					declarations(body.poolAt(meta + 2), body.poolAt(meta + 3));
				case SSwitch:
					reads(body.stmtArg0At(id));
					var meta = body.stmtArg1At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchCases;
					if (caseTable != null)
						for (j in 0...cCount) {
							var sc = caseTable[cStart + j];
							declarations(sc.stmtsStart, sc.stmtsCount);
						}
					declarations(body.poolAt(meta + 2), body.poolAt(meta + 3));
				default:
					// The other statements' expressions are walked for their captures (`capture`), which exclude.
					var saved = found;
					found = new Live();
					nestedStatement(id);
					found = saved;
			}
		}

	/** What is live before `start..start+count`, given what is live after it. */
	function block(start:Int, count:Int, after:Live):Live {
		var live = after;
		var index = count;
		while (index > 0) {
			index--;
			live = statement(body.poolAt(start + index), live);
			if (!throwing.isEmpty())
				live = live.union(throwing);
		}
		return live;
	}

	function statement(id:TypedStmtId, after:Live):Live
		return switch body.stmtKindAt(id) {
			case SDeclare:
				after.without(body.locals[body.stmtArg0At(id)]);
			case SVar | SAssign:
				after.without(body.locals[body.stmtArg0At(id)]).union(reads(body.stmtArg1At(id)));
			case SCapturedAssign:
				after.union(reads(body.stmtArg1At(id)));
			case SStaticFieldAssign:
				after.union(reads(body.stmtArg2At(id)));
			case SFieldAssign:
				var objId:TypedExprId = body.stmtArg0At(id);
				var valId:TypedExprId = body.stmtArg2At(id);
				var target = storageOf(objId);
				if (target != null) {
					wrote(target, body.decodeStmtSpan(id), after.has(target));
					after.union(reads(valId));
				} else
					after.union(reads(objId)).union(reads(valId));
			case SIndexAssign | SMapAssign:
				after.union(reads(body.stmtArg0At(id)))
					.union(reads(body.stmtArg1At(id)))
					.union(reads(body.stmtArg2At(id)));
			case SReturn | SThrow:
				reads(body.stmtArg0At(id));
			case SReturnVoid:
				new Live();
			case SBreak:
				loops.length == 0 ? after : loops[loops.length - 1].exit;
			case SContinue:
				loops.length == 0 ? after : loops[loops.length - 1].next;
			case SIncrement | SCapturedIncrement | SDefer:
				// For `defer`: what it reads is not analyzed (`declarations`), and its writes are not judged.
				after;
			case STry:
				var entries = new Live();
				var meta = body.stmtArg2At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var catchTable = coldData == null ? null : coldData.catches;
				if (catchTable != null)
					for (i in 0...cCount) {
						var c = catchTable[cStart + i];
						entries = entries.union(block(c.stmtsStart, c.stmtsCount, after));
					}
				var outer = throwing;
				throwing = outer.union(entries);
				var live = block(body.stmtArg0At(id), body.stmtArg1At(id), after).union(entries);
				throwing = outer;
				live;
			case SIf:
				var meta = body.stmtArg1At(id);
				reads(body.stmtArg0At(id))
					.union(block(body.poolAt(meta), body.poolAt(meta + 1), after))
					.union(block(body.poolAt(meta + 2), body.poolAt(meta + 3), after));
			case SWhile:
				// Before the condition: the condition's reads, what follows the loop, and what the body needs.
				var condId:TypedExprId = body.stmtArg0At(id);
				var bodyStart = body.stmtArg1At(id), bodyCount = body.stmtArg2At(id);
				var head = reads(condId).union(after);
				while (true) {
					loops.push({exit: after, next: head});
					var next = reads(condId).union(after).union(block(bodyStart, bodyCount, head));
					loops.pop();
					if (next.equals(head))
						break;
					head = next;
				}
				head;
			case SDoWhile:
				// After the body: the condition, then either the loop again or what follows it.
				var condId:TypedExprId = body.stmtArg0At(id);
				var bodyStart = body.stmtArg1At(id), bodyCount = body.stmtArg2At(id);
				var entry = new Live();
				while (true) {
					var check = reads(condId).union(after).union(entry);
					loops.push({exit: after, next: check});
					var next = block(bodyStart, bodyCount, check);
					loops.pop();
					if (next.equals(entry))
						break;
					entry = next;
				}
				entry;
			case SForIn:
				var meta = body.stmtArg1At(id);
				var kId = body.poolAt(meta), vId = body.poolAt(meta + 1);
				var keyLocal = kId < 0 ? null : body.locals[kId];
				var valueLocal = vId < 0 ? null : body.locals[vId];
				var bodyStart = body.poolAt(meta + 2), bodyCount = body.poolAt(meta + 3);
				var head = after;
				while (true) {
					loops.push({exit: after, next: head});
					var next = after.union(block(bodyStart, bodyCount, head));
					loops.pop();
					if (keyLocal != null)
						next = next.without(keyLocal);
					if (valueLocal != null)
						next = next.without(valueLocal);
					if (next.equals(head))
						break;
					head = next;
				}
				reads(body.stmtArg0At(id)).union(head);
			case SSwitch:
				var live = reads(body.stmtArg0At(id));
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (armTable != null)
							for (j in 0...sc.armsCount)
								live = live.union(armReads(armTable[sc.armsStart + j]));
						live = live.union(block(sc.stmtsStart, sc.stmtsCount, after));
					}
				live.union(body.stmtArg2At(id) != 0 ? block(body.poolAt(meta + 2), body.poolAt(meta + 3), after) : after);
			case SExpression:
				var valId:TypedExprId = body.stmtArg0At(id);
				switch body.exprKindAt(valId) {
					// `s.x++` as a statement reads `s.x` only to write it back.
					case KPostfixField:
						var target = storageOf(body.exprArg0At(valId));
						if (target != null) {
							wrote(target, body.decodeStmtSpan(id), after.has(target));
							after.with(target);
						} else
							after.union(reads(valId));
					// `s.x = v` through x's setter: a write, after the value's reads (`s.x += v` reads `s.x` in it).
					case KMethodCall if (isSetter(body.strings[body.exprArg1At(valId)])):
						var target = storageOf(body.exprArg0At(valId));
						if (target != null) {
							var live = after;
							wrote(target, body.decodeStmtSpan(id), after.has(target));
							var meta = body.exprAuxAt(valId);
							if (meta >= 0) {
								var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
								for (i in 0...aCount)
									live = live.union(reads(body.poolAt(aStart + i)));
							}
							live;
						} else
							after.union(reads(valId));
					default:
						after.union(reads(valId));
				}
			default:
				after;
		};

	/** The analyzed local whose own storage `id` is (the local, or a struct field held inline in it), or null. */
	function storageOf(id:TypedExprId):Null<TypedLocal>
		return switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				candidates.exists(local) ? local : null;
			case KField if (relations.isValueClass(body.types[body.exprTypeAt(id)])):
				storageOf(body.exprArg0At(id));
			default: null;
		};

	/** Records a write and whether something reads its local afterwards; a loop's last pass, with its final sets, decides. */
	function wrote(local:TypedLocal, span:SourceSpan, live:Bool):Void
		writes.set(span.start, {local: local, span: span, live: live});

	// What an expression reads: every local it names, in any position, and every local its lambdas capture.

	function reads(id:TypedExprId):Live {
		var saved = found;
		found = new Live();
		expression(id);
		var result = found;
		found = saved;
		return result;
	}

	function armReads(arm:TypedBodySwitchArm):Live {
		var saved = found;
		found = new Live();
		switchArm(arm);
		var result = found;
		found = saved;
		return result;
	}

	inline function read(local:TypedLocal):Void
		found.add(local);

	inline function optional(id:TypedExprId):Void
		if (id != TypedExprId.NONE)
			expression(id);

	function capture(item:TypedBodyCapture):Void {
		var local = body.locals[item.local];
		read(local);
		excluded.set(local, true);
		switch item.sourceKind {
			case TypedBodyCapture.SRC_LOCAL | TypedBodyCapture.SRC_CELL_LOCAL:
				var srcLocal = body.locals[item.sourceArg0];
				read(srcLocal);
				excluded.set(srcLocal, true);
			case TypedBodyCapture.SRC_EXPRESSION:
				expression(item.sourceArg0);
			default:
		}
	}

	function switchArm(arm:TypedBodySwitchArm):Void {
		expression(arm.valueExpr);
		if (arm.arrayPattern != null)
			for (element in arm.arrayPattern) {
				optional(element.valueExpr);
				predicates(element.predicates);
			}
		optional(arm.guardExpr);
		predicates(arm.predicates);
	}

	function predicates(list:ReadOnlyArray<TypedBodySwitchPredicate>):Void
		for (predicate in list)
			optional(predicate.valueExpr);

	/** Every local a statement nested in an expression names counts as read there. */
	function nestedStatements(start:Int, count:Int):Void
		for (i in 0...count)
			nestedStatement(body.poolAt(start + i));

	function nestedStatement(id:TypedStmtId):Void {
		if (body.stmtKindAt(id) == SSwitch) {
			expression(body.stmtArg0At(id));
			var meta = body.stmtArg1At(id);
			var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
			var coldData = body.cold;
			var caseTable = coldData == null ? null : coldData.switchCases;
			var armTable = coldData == null ? null : coldData.switchArms;
			if (caseTable != null)
				for (i in 0...cCount) {
					var sc = caseTable[cStart + i];
					if (armTable != null)
						for (j in 0...sc.armsCount)
							switchArm(armTable[sc.armsStart + j]);
					nestedStatements(sc.stmtsStart, sc.stmtsCount);
				}
			nestedStatements(body.poolAt(meta + 2), body.poolAt(meta + 3));
			return;
		}
		body.forEachStmtChild(id, expression, nestedStatements);
	}

	function expression(id:TypedExprId):Void {
		var extraIdx = body.exprExtraAt(id);
		if (extraIdx >= 0) {
			var coldData = body.cold;
			if (coldData != null && coldData.extras != null) {
				var mks = coldData.extras[extraIdx].mapKeySource;
				if (mks != TypedExprId.NONE)
					expression(mks);
			}
		}
		switch body.exprKindAt(id) {
			case KLocal:
				read(body.locals[body.exprArg0At(id)]);
			case KLambda:
				var meta = body.exprAuxAt(id);
				var coldData = body.cold;
				var capTable = coldData == null ? null : coldData.captures;
				if (meta >= 0 && capTable != null) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					for (i in 0...cCount)
						capture(capTable[cStart + i]);
				}
			case KSwitchExpression:
				expression(body.exprArg0At(id));
				var meta = body.exprAuxAt(id);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchExprCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (meta >= 0 && caseTable != null) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (armTable != null)
							for (j in 0...sc.armsCount)
								switchArm(armTable[sc.armsStart + j]);
						expression(sc.resultExpr);
					}
				}
				optional(body.exprArg1At(id));
			default:
				body.forEachExprChild(id, expression, nestedStatements, false);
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
