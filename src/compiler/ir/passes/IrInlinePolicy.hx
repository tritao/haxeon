package compiler.ir.passes;

import compiler.core.SourceAnchor;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.passes.IrInliner.IrInlinedForm;
import compiler.ir.passes.cleanup.IrDeadPureValues;
import compiler.ir.passes.cleanup.IrJumpThreading;
import compiler.ir.passes.cleanup.IrReceiverCheckElision;
import compiler.ir.passes.cleanup.IrTailRecursion;
import compiler.ir.passes.objects.IrAllocationSinking;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrResultAreaPromotion;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.pipeline.TargetProfile.TargetKind;
import std.text.StringBuilder;

/**
 * How much one caller may grow by inlining (docs/design/INLINING_AND_VALUE_TYPES.md, "The caller's budget"). A callee no larger than
 * the call it replaces is always admitted, however large the caller is: leaving it a call would make the caller larger. Others share
 * the room, which follows the caller's own size, so a small cold function does not become many times itself and a large one
 * (a panel's builder) does not grow at all. It reads the caller and the callees alone, so every build decides the same.
 */
@:allow(compiler.ir.passes)
class IrInlineBudget {
	/** The most calls of a caller that may be inlined, not counting those that do not grow it. */
	static inline final MaxInlines = 48;

	/** A caller this large takes no callee that grows it. */
	static inline final MaxInstructions = 3000;

	/** The growth every caller may have; a larger caller may have one instruction for every `GrowthDivisor` of its own. */
	static inline final MinGrowth = 96;

	static inline final GrowthDivisor = 2;

	final room:Int;
	var instructions:Int;
	var growth = 0;
	var loopGrowth = 0;
	var inlines = 0;
	var lastKind = 0;
	var lastSize = 0;
	var loopBlocksChecked = false;
	var loopBlocks:Null<Array<Bool>> = null;

	/** The build is C (`TargetProfile.cInlinesCalls`), whose compiler takes some calls (`IrInliner.leftToC`). */
	final cInlinesCalls:Bool;

	public function new(caller:IrBody, cInlinesCalls:Bool) {
		this.cInlinesCalls = cInlinesCalls;
		instructions = caller.instructionCount();
		var own = Math.trunc(instructions / GrowthDivisor);
		room = own > MinGrowth ? own : MinGrowth;
	}

	/** Whether nothing that grows the caller is admitted any more. */
	public inline function spent():Bool
		return inlines >= MaxInlines || instructions >= MaxInstructions;

	/**
	 * Whether the call at `row` of `body` (in block `blockIndex`) may take `callee`, a form that may be spliced there.
	 * `closure`: the call was one of a closure made in this body; `moves`: its only use, so inlining a lambda there moves its
	 * body rather than copying it. Inlining a known closure or a callee given a fresh
	 * local object or closure removes an allocation or indirect closure call that scalar replacement or devirtualization
	 * then takes apart, so only the absolute limits hold for it and it does not burn the ordinary caller-growth room.
	 * A callee declared `inline` is likewise admitted past `room`, while still charging `growth` so callers with many
	 * `@:inline` expansions do not also pull in unbounded ordinary callees; tiny `inline` leaf accessors remain
	 * eligible past `MaxInlines` while still charging `growth` and respecting `MaxInstructions`. Small callees inside
	 * natural loops get a dedicated `loopGrowth` reserve so earlier cold/hinted inlines do not starve hot loops.
	 */
	public function admits(body:IrBody, blockIndex:Int, row:Int, callee:IrBody, closure:Bool, moves:Bool):Bool {
		// A lambda's only calls are those of its closure, each made direct here.
		if (IrInliner.isLambda(callee)) {
			// Only a lambda that moves gets the room of an `inline` function: a closure called twice, or kept, would copy it.
			if (!moves && !IrInliner.fitsCopied(callee))
				return false;
			closure = true;
		}
		if (cInlinesCalls && !closure && leftToC(body, row, callee))
			return false;
		var size = callee.instructionCount();
		if (replacesCall(body, row, callee, size)) {
			lastKind = 0;
			lastSize = size;
			return true;
		}
		if (instructions >= MaxInstructions)
			return false;
		if (inlines >= MaxInlines) {
			if (isTinyLeafInline(callee, size)) {
				lastKind = 2;
				lastSize = size;
				return true;
			}
			return false;
		}
		if (closure || hasFreshLocalArgument(body, row)) {
			lastKind = 1;
			lastSize = size;
			return true;
		}
		if (callee.inlineHint || growth + size <= room) {
			lastKind = 2;
			lastSize = size;
			return true;
		}
		if (size <= IrInliner.SmallBudget && callee.blockCount() == 1 && loopGrowth + size <= room
			&& isInLoop(body, blockIndex)) {
			lastKind = 3;
			lastSize = size;
			return true;
		}
		return false;
	}

	/** Clears cached loop-block marks after a multi-block callee splits blocks in `body`. */
	public inline function onExpand():Void {
		loopBlocksChecked = false;
		loopBlocks = null;
	}

	/** Lazily marks blocks belonging to a natural loop so only callers hitting `room` pay for loop analysis. */
	function isInLoop(body:IrBody, blockIndex:Int):Bool {
		if (!loopBlocksChecked) {
			loopBlocksChecked = true;
			if (body.blockCount() > 1 && body.mayContain(IrOpcode.Jump)) {
				var scratch = IrPassScratch.worker();
				var graph = scratch.bodyGraph.reset(body);
				var loops = new compiler.ir.analysis.IrLoopForest(body, graph);
				if (loops.count() > 0) {
					var maxId = 0;
					for (b in 0...body.blockCount()) {
						var id = body.blockId(b);
						if (id >= maxId)
							maxId = id + 1;
					}
					var marks = [for (_ in 0...maxId) false];
					for (li in 0...loops.count())
						for (id in graph.order)
							if (loops.contains(li, id) && id < maxId)
								marks[id] = true;
					loopBlocks = marks;
				}
			}
		}
		var marks = loopBlocks;
		if (marks == null)
			return false;
		var id = body.blockId(blockIndex);
		return id >= 0 && id < marks.length && marks[id];
	}

	/**
	 * Whether the call at `row` of `body` to `callee` only saves a call, which the C compiler does itself, recording the inline
	 * frame a debugger shows (ADR 0026, decision 3, and its step 0 measurements). It must be able to, and lose nothing by it:
	 *
	 * - `callee` is in the caller's source file, so in its C file: the C compiler inlines nothing across files;
	 * - it is small and straight-line, which GCC and Clang inline at `-O2` unasked, and was not declared `inline`, which the C
	 *   compiler is not told;
	 * - no later pass can rewrite what inlining it would show it: it makes no object, enum, closure or box, casts nothing and
	 *   calls no method or closure, and is passed no fresh object, enum, closure or box;
	 * - it returns no reference: a call is trusted to give the non-null its declared type says (ADR 0041), where inlining
	 *   shows later passes the value itself, and with it the null checks it needs.
	 *
	 * Arguments that are constants do not count: the C compiler folds them.
	 */
	static function leftToC(body:IrBody, row:Int, callee:IrBody):Bool {
		if (callee.inlineHint || callee.blockCount() != 1 || callee.instructionCount() > IrInliner.CCalleeBudget)
			return false;
		var made = callee.firstRow(0);
		while (made >= 0) {
			switch callee.opcode(made) {
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure, IrOpcode.ToDyn, IrOpcode.ToVirtual, IrOpcode.SafeCast,
					IrOpcode.MethodCall, IrOpcode.CallClosure:
					return false;
				default:
			}
			made = callee.nextRow(made);
		}
		for (index in 0...body.operandCount(row)) {
			var value = body.resolve(body.operand(row, index));
			var def = (value:Int) < body.valueLimit() ? body.definingRow(value) : -1;
			if (def >= 0)
				switch body.opcode(def) {
					case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
						IrOpcode.InstanceClosure, IrOpcode.ToDyn, IrOpcode.ToVirtual:
						return false;
					default:
				}
		}
		if (hasFreshLocalArgument(body, row))
			return false;
		var result = body.output(row);
		if (result.exists() && !isPrimitive(body.valueType(result)))
			return false;
		// The call row and the callee's own return are at their function's source, whatever was inlined into either.
		var from = sourcePath(body, row),
			to = sourcePath(callee, callee.terminatorRow(0));
		return from != null && from == to;
	}

	static function isPrimitive(type:compiler.ir.Ir.IrType):Bool
		return switch type {
			case Void, Bool, I8, U8, I16, U16, U32, U64, I32, I64, F32, F64: true;
			default: false;
		};

	/** The source file of the row, or null for a row of no source. */
	static function sourcePath(body:IrBody, row:Int):Null<String> {
		if (row < 0)
			return null;
		var position = body.position(row);
		return position.located() ? compiler.core.SourceAnchor.at(position.anchor()).path : null;
	}

	static function hasFreshLocalArgument(body:IrBody, row:Int):Bool {
		for (index in 0...body.operandCount(row)) {
			var operand = body.operand(row, index);
			var fresh = IrArgEscapeSummary.freshAllocation(body, operand, IrEscapeSroa.MAX_ARRAY_LEN);
			if (fresh.exists() && IrArgEscapeSummary.staysLocalBut(body, fresh, row))
				return true;
			if (isFreshLocalClosure(body, operand, row))
				return true;
		}
		return false;
	}

	/**
	 * Whether `value` is a closure created in `body` (seen through transparent casts) that stays local to `row`, so inlining
	 * `row` lets the inliner devirtualize its call and drop the closure allocation and any adapter.
	 */
	static function isFreshLocalClosure(body:IrBody, value:IrValueId, row:Int):Bool {
		var current = body.resolve(value);
		while (true) {
			var def = (current:Int) < body.valueLimit() ? body.definingRow(current) : -1;
			if (def < 0)
				return false;
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ExactCast if (body.operandCount(def) == 1):
					current = body.resolve(body.operand(def, 0));
				case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
					return IrArgEscapeSummary.staysLocalBut(body, current, row);
				default:
					return false;
			}
		}
	}

	/**
	 * Whether `callee` is no larger than the call at `row`: a field's getter or setter, a constant, one operation
	 * on the arguments, or a 1-call constant-argument tail wrapper (like `HashMap.set` forwarding to `setEntry(..., true)`).
	 * `ConstVoid` emits zero instructions on every backend and is not counted. Allocations, checked casts, and
	 * non-trivial wrappers are excluded.
	 */
	static function replacesCall(body:IrBody, row:Int, callee:IrBody, size:Int):Bool {
		if (callee.blockCount() != 1)
			return false;
		var operands = body.operandCount(row);
		var limit = operands > 1 ? operands : 1;
		// At most `limit` real ops + 1 ConstVoid, or 1 Call + 2 scalar constants + 1 ConstVoid.
		var maxRows = (limit > 3 ? limit : 3) + 1;
		if (size > maxRows)
			return false;
		var constOps = 0, otherOps = 0, directCalls = 0, indirectCalls = 0;
		var term = callee.terminatorRow(0);
		var made = callee.firstRow(0);
		while (made >= 0 && made != term) {
			switch callee.opcode(made) {
				case IrOpcode.ConstVoid:
				case IrOpcode.ConstBool, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
					IrOpcode.ConstNull:
					constOps++;
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure, IrOpcode.SafeCast, IrOpcode.ToDyn, IrOpcode.ToVirtual,
					IrOpcode.CNativeCall:
					return false;
				case IrOpcode.Call:
					directCalls++;
				case IrOpcode.MethodCall, IrOpcode.CallClosure:
					indirectCalls++;
				default:
					otherOps++;
			}
			made = callee.nextRow(made);
		}
		if (indirectCalls > 0)
			return indirectCalls == 1 && directCalls == 0 && otherOps == 0 && constOps == 0;
		if (directCalls > 0)
			return directCalls == 1 && otherOps == 0 && constOps <= 2;
		return constOps + otherOps <= limit;
	}

	/**
	 * A tiny single-block `inline`-hinted leaf accessor (e.g. `IrBody.output`, `IrBody.aux`, `TypedBody.poolAt`):
	 * zero calls, allocations, or casts, with at most 3 non-constant ops and 3 scalar constants. Still charges
	 * `growth` and respects `MaxInstructions`, so it never unlocks unrelated non-hint callees.
	 */
	static function isTinyLeafInline(callee:IrBody, size:Int):Bool {
		if (!callee.inlineHint || callee.blockCount() != 1 || size > 7)
			return false;
		var constOps = 0, otherOps = 0;
		var term = callee.terminatorRow(0);
		var made = callee.firstRow(0);
		while (made >= 0 && made != term) {
			switch callee.opcode(made) {
				case IrOpcode.ConstVoid:
				case IrOpcode.ConstBool, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
					IrOpcode.ConstNull:
					constOps++;
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure, IrOpcode.SafeCast, IrOpcode.ToDyn, IrOpcode.ToVirtual,
					IrOpcode.Call, IrOpcode.MethodCall, IrOpcode.CallClosure, IrOpcode.CNativeCall:
					return false;
				default:
					otherOps++;
			}
			made = callee.nextRow(made);
		}
		return otherOps <= 3 && constOps <= 3;
	}

	/** Counts the last admitted callee as inlined, before its rows are the caller's. */
	public function take():Void {
		if (lastKind == 0)
			return;
		inlines++;
		instructions += lastSize;
		if (lastKind == 2)
			growth += lastSize;
		else if (lastKind == 3)
			loopGrowth += lastSize;
	}
}

/**
 * Stateless inlining policy, budget, splice rules, closure devirtualization, cleanup, and object/settings description helpers
 * shared by `IrInliner` and `IrInlineWave`.
 */
@:allow(compiler.ir.passes)
class IrInlinePolicy {
	/** Maximum IR instructions of a tiny recursive function eligible for 1-level self-inlining in release mode. */
	public static inline final SelfInlineMaxRows = 36;

	/** Maximum basic blocks of a tiny recursive function eligible for 1-level self-inlining. */
	public static inline final SelfInlineMaxBlocks = 8;

	/** Minimum self-calls required (branching/tree recursion; single-call linear recursion is handled by `IrTailRecursion`). */
	static inline final SelfInlineMinCalls = 2;

	/** Maximum self-calls expanded in one 1-level self-inlining pass. */
	static inline final SelfInlineMaxCalls = 4;

	/** Hard cap on estimated resulting instruction count after 1-level self-inlining. */
	static inline final SelfInlineMaxResultRows = 128;

	static function settingsText(entryPoint:String, profile:TargetProfile, allowInline:Bool,
			loadStoreForwarding:Bool, strengthReduction:Bool, release:Bool = false):String
		return [
			entryPoint,
			"profile=" + profile.key(),
			"inline=" + allowInline,
			"loadstore=" + loadStoreForwarding,
			"strength=" + strengthReduction,
			"release=" + release
		].join(";");

	/**
	 * Whether the inliner reads the same of the classes `now` as of `last`: the same classes in the same order, each described alike
	 * (`describe`), so that every class fact has the value it had. A class that gains a field the description leaves out is alike.
	 */
	static function describedAlike(last:Array<IrObject>, now:Array<IrObject>):Bool {
		if (last.length != now.length)
			return false;
		for (index in 0...now.length) {
			var before = last[index], object = now[index];
			if (before != object
				&& !compiler.ir.Ir.IrObjectTools.sameShape(before, object) && describe(before) != describe(object))
				return false;
		}
		return true;
	}

	/** Include every field storage fact consulted by scalar replacement and load/store forwarding. */
	static function describe(object:IrObject):String {
		var out = new StringBuilder();
		out.append(object.name);
		out.appendChar("<".code);
		out.append('${object.base}');
		out.appendChar(":".code);
		out.append(object.isValue ? "true" : "false");
		out.appendChar(":".code);
		for (index in 0...object.methods.length) {
			if (index > 0)
				out.appendChar(",".code);
			var method = object.methods[index];
			out.append(method.name);
			out.appendChar("=".code);
			out.append('${method.functionName}');
		}
		out.appendChar(":".code);
		var wroteField = false;
		for (field in object.fields) {
			if (object.isValue
				|| field.nativeLayout != null
				|| IrTypeTools.declaresWidth(field.type)
				|| (switch (IrTypeTools.valueType(field.type)) {
					case F32: true;
					default: false;
				})) {
				if (wroteField)
					out.appendChar(",".code);
				wroteField = true;
				out.append(field.name);
				out.appendChar("=".code);
				out.append(IrTypeIdentity.text(field.type));
				var native = field.nativeLayout;
				if (native != null) {
					out.append(":native=");
					out.append('${native.offset}');
					out.appendChar(":".code);
					out.append('${native.size}');
					out.appendChar(":".code);
					out.append('${native.alignment}');
					out.appendChar(":".code);
					out.append('${native.signed}');
					out.appendChar(":".code);
					out.append('${native.inlineRecord}');
				}
			}
		}
		return out.toString();
	}

	/** Cleanup after keeping an inline form. Freezing may have kept the working body itself.
	 * Edit a thaw in that case, and reuse the kept form when cleanup changes nothing. */
	static function cleanUpKept(working:IrBody, scratch:IrPassScratch):Null<IrBody> {
		var edit = IrBodyEdit.open(working, scratch.bodyBuilder);
		cleanUpPasses(edit.acquire(scratch.bodyBuilder), scratch);
		if (edit.hasEdits())
			return edit.publish(true, scratch.bodyBuilder);
		edit.discard();
		return null;
	}

	static function cleanUpPasses(body:IrBody, scratch:IrPassScratch):Void {
		IrJumpThreading.threadConstantBranchesBody(body, scratch);
		IrResultAreaPromotion.runBody(body, scratch);
		IrDeadPureValues.runBody(body, scratch);
		IrReceiverCheckElision.runBody(body, scratch);
		IrJumpThreading.runBody(body, scratch);
	}

	/**
	 * Whether `form` gets the budget of an `inline` function, and may be spliced with its branches: one declared `inline`, and a
	 * lambda, whose only calls are those of its closure made direct in the body that made it, where inlining removes the
	 * closure and its environment (ADR 0028, decision 3).
	 */
	public static inline function hinted(form:IrBody):Bool
		return form.inlineHint || isLambda(form);

	/** Whether `form` is a lambda of the source, or its copy in another call ABI. */
	public static inline function isLambda(form:IrBody):Bool
		return IrFunction.declarationOf(form.kind) == SourceLambda;

	/** Whether a lambda `form` is small enough to copy where its closure stays: as any other function is spliced. */
	public static function fitsCopied(form:IrBody):Bool
		return form.inlineHint
			|| (fitsWithin(form, IrInliner.MaxBlocks, IrInliner.SmallBudget) && isStraightLine(form));

	/** Which calls may splice `form`, an inlined form (`splices`). */
	public static function spliceRuleOf(form:IrBody):Int {
		if (spliceableForm(form))
			return 1;
		var mask = allocationMaskOf(form);
		return mask != 0 ? -mask : 2;
	}

	/** The rule of `splices` for `form`, a finished form. */
	static inline function ruleOfForm(form:IrInlinedForm):Int
		return form.splices ? 1 : form.allocationMask != 0 ? -form.allocationMask : 2;

	/**
	 * A negative rule requires a fresh allocation that will stay local once the call is spliced. Check both
	 * directions: a result used locally by the caller, or an argument used locally by the callee.
	 */
	static function splicesAt(rule:Int, form:Null<IrBody>, body:IrBody, row:Int):Bool {
		if (rule == 1)
			return true;
		if (rule >= 0 || form == null)
			return false;
		var mask = -rule, count = body.operandCount(row);
		if (mask & IrInliner.FreshResult != 0 && body.output(row).exists()
			&& IrArgEscapeSummary.staysLocalBut(body, body.output(row), row))
			return true;
		for (index in 0...(count < IrArgEscapeSummary.MAX_ARGUMENTS ? count : IrArgEscapeSummary.MAX_ARGUMENTS)) {
			if (mask & (1 << index) == 0)
				continue;
			if (form.valueType(form.argument(index)).match(Function(_, _))) {
				if (closureDefinition(body, body.operand(row, index)) >= 0)
					return true;
				continue;
			}
			var allocation = IrArgEscapeSummary.freshAllocation(body, body.operand(row, index),
				IrEscapeSroa.MAX_ARRAY_LEN);
			if (allocation.exists() && passesOnlyFor(body, row, allocation, mask)
				&& IrArgEscapeSummary.fitsUses(form, index, body, allocation)
				&& IrArgEscapeSummary.staysLocalBut(body, allocation, row))
				return true;
		}
		return false;
	}

	/** Whether the call at `row` of `body` passes `allocation` only for parameters of `mask`. */
	static function passesOnlyFor(body:IrBody, row:Int, allocation:IrValueId, mask:Int):Bool {
		for (index in 0...body.operandCount(row)) {
			if (index < IrArgEscapeSummary.MAX_ARGUMENTS && mask & (1 << index) != 0)
				continue;
			var passed = IrArgEscapeSummary.freshAllocation(body, body.operand(row, index), IrEscapeSroa.MAX_ARRAY_LEN);
			if (passed == allocation)
				return false;
		}
		return true;
	}

	/** Whether some call may splice a form of splice rule `rule` (`splices`), so the memo keeps its body. */
	static inline function mayKeepForm(rule:Int):Bool
		return rule == 1 || rule < 0;

	/**
	 * Within the allocation budget, record which arguments stay local (fresh allocations or non-escaping
	 * invoked closure parameters) and whether the only escape of a fresh object is its return. A form declared
	 * `inline` already has its own larger budget.
	 */
	public static function allocationMaskOf(form:IrBody):Int {
		if (hinted(form) || !fitsWithin(form, IrInliner.MaxBlocks, IrInliner.AllocationBudget, true))
			return 0;
		// A form with a `try` region is spliced only for a closure it calls: that removes the closure and its environment, and
		// can remove the region, where the caller would otherwise only gain a handler.
		if (form.mayContain(IrOpcode.BeginTry) || form.mayContain(IrOpcode.Catch))
			return IrArgEscapeSummary.invokedClosureArgMask(form);
		var mask = IrArgEscapeSummary.noEscapeArgMask(form) | IrArgEscapeSummary.invokedClosureArgMask(form);
		return IrArgEscapeSummary.returnsFreshObject(form) ? mask | IrInliner.FreshResult : mask;
	}

	/**
	 * Whether a caller may splice `form`, an inlined form: it fits the budget, and is straight-line or marked inline (HashLink's
	 * JIT keeps registers only inside a basic block, so a branching body costs more spliced in than called).
	 */
	public static function spliceableForm(form:IrBody):Bool
		return fits(form) && (isStraightLine(form) || hinted(form));

	static inline function fits(fn:IrBody):Bool
		return hinted(fn)
			? fitsWithin(fn, IrInliner.HintMaxBlocks, IrInliner.HintBudget, true)
			: fitsWithin(fn, IrInliner.MaxBlocks, IrInliner.SmallBudget);

	/**
	 * The splice rule of `form` (`spliceRuleOf`) when a memo keeps it for its callers, as it keeps a form some call may splice or
	 * one that fits the budget; else 0.
	 */
	static function keptRule(form:IrBody):Int {
		var rule = spliceRuleOf(form);
		return rule != 2 || fits(form) ? rule : 0;
	}

	/**
	 * Whether `fn` has at most `maxBlocks` blocks and `budget` instructions, returns, and, unless `handlers`, has no
	 * exception handler.
	 */
	static function fitsWithin(fn:IrBody, maxBlocks:Int, budget:Int, handlers = false):Bool {
		if (fn.blockCount() > maxBlocks || fn.instructionCount() > budget)
			return false;
		var returns = 0;
		for (block in 0...fn.blockCount()) {
			var row = fn.firstRow(block);
			if (!handlers)
				while (row >= 0) {
					switch fn.opcode(row) {
						case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
							return false;
						default:
					}
					row = fn.nextRow(row);
				}
			var terminator = fn.terminatorRow(block);
			if (terminator < 0) {
				if (fn.firstRow(block) >= 0)
					return false;
			} else if (fn.opcode(terminator) == IrOpcode.Return)
				returns++;
		}
		return returns > 0;
	}

	static function isStraightLine(fn:IrBody):Bool {
		if (fn.blockCount() != 1)
			return false;
		var terminator = fn.terminatorRow(0);
		return terminator >= 0 && fn.opcode(terminator) == IrOpcode.Return;
	}

	/**
	 * The defining `StaticClosure` or `InstanceClosure` row of `CallClosure` at `row` when its callable operand resolves to one
	 * (directly or through a single-write field of a fresh closure/adapter environment), else -1.
	 */
	static inline function closureTarget(body:IrBody, row:Int):Int
		return closureDefinition(body, body.operand(row, 0));

	/**
	 * The defining `StaticClosure` or `InstanceClosure` row of `operand` when it resolves to one (directly or through
	 * a single-write field of a fresh closure/adapter environment), else -1.
	 */
	static function closureDefinition(body:IrBody, operand:IrValueId):Int {
		var closure = body.resolve(operand);
		switch body.valueType(closure) {
			case Function(_, _):
			default:
				return -1;
		}
		var def = (closure:Int) < body.valueLimit() ? body.definingRow(closure) : -1;
		if (def >= 0 && body.opcode(def) == IrOpcode.FieldGet) {
			var holder = body.resolve(body.operand(def, 0)),
				holderDef = (holder:Int) < body.valueLimit() ? body.definingRow(holder) : -1;
			if (holderDef >= 0 && body.opcode(holderDef) == IrOpcode.NewObject) {
				var field = body.aux(def), stored = IrValueId.of(-1), writes = 0, escaped = false;
				var holderBlock = -1, writeBlock = -1, defBlock = -1;
				var holderBeforeWrite = false, writeBeforeDef = false, tryAfterHolder = false;
				var deadClosures:Null<Array<Int>> = null;
				for (i in 0...body.bindingCount())
					if (!body.isInlineBinding(i) && body.resolve(body.bindingValue(i)) == holder) {
						escaped = true;
						break;
					}
				for (block in 0...body.blockCount()) {
					if (escaped)
						break;
					var scan = body.firstRow(block),
						seenHolderInBlock = false,
						seenWriteInBlock = false,
						seenTryAfterHolder = false;
					while (scan >= 0) {
						var op = body.opcode(scan);
						if (scan == holderDef) {
							holderBlock = block;
							seenHolderInBlock = true;
						}
						if (scan == def) {
							defBlock = block;
							if (seenWriteInBlock)
								writeBeforeDef = true;
						}
						if (seenHolderInBlock && !seenWriteInBlock && op == IrOpcode.BeginTry)
							seenTryAfterHolder = true;
						var count = body.operandCount(scan);
						for (index in 0...count) {
							if (body.resolve(body.operand(scan, index)) != holder)
								continue;
							if (op == IrOpcode.FieldGet && index == 0)
								continue;
							if (op == IrOpcode.FieldSet && index == 0) {
								if (body.aux(scan) == field) {
									if (++writes > 1) {
										escaped = true;
										break;
									}
									stored = body.resolve(body.operand(scan, 1));
									writeBlock = block;
									seenWriteInBlock = true;
									holderBeforeWrite = seenHolderInBlock;
									tryAfterHolder = seenTryAfterHolder;
								}
								continue;
							}
							if (op == IrOpcode.InstanceClosure && index == 0) {
								var out = body.output(scan);
								if (out.exists()) {
									var list = deadClosures;
									if (list == null) {
										list = [];
										deadClosures = list;
									}
									list.push((body.resolve(out):Int));
								}
								continue;
							}
							escaped = true;
							break;
						}
						if (escaped)
							break;
						scan = body.nextRow(scan);
					}
				}
				// `BeginTry` ends its block and SSA requires `holderDef` to dominate every use (`def`), so when the single
				// write runs in `holderBlock` after `holderDef` (with no intervening `BeginTry`) it must precede `def` in
				// every other block, and `writeBeforeDef` ensures it precedes `def` when `defBlock == holderBlock`.
				var ordered = holderBlock >= 0 && defBlock >= 0 && writeBlock == holderBlock && holderBeforeWrite
					&& !tryAfterHolder && (defBlock != holderBlock || writeBeforeDef);
				var dc = deadClosures;
				if (!escaped && ordered && writes == 1 && stored.exists() && dc != null) {
					for (i in 0...body.bindingCount()) {
						if (!body.isInlineBinding(i) && dc.indexOf((body.resolve(body.bindingValue(i)):Int)) >= 0) {
							escaped = true;
							break;
						}
					}
					for (block in 0...body.blockCount()) {
						if (escaped)
							break;
						var scan = body.firstRow(block);
						while (scan >= 0) {
							for (index in 0...body.operandCount(scan)) {
								if (dc.indexOf((body.resolve(body.operand(scan, index)):Int)) >= 0) {
									escaped = true;
									break;
								}
							}
							if (escaped)
								break;
							scan = body.nextRow(scan);
						}
					}
				}
				if (!escaped && ordered && writes == 1 && stored.exists())
					def = (stored:Int) < body.valueLimit() ? body.definingRow(stored) : -1;
				else
					def = -1;
			}
		}
		if (def < 0)
			return -1;
		return switch body.opcode(def) {
			case IrOpcode.StaticClosure, IrOpcode.InstanceClosure: def;
			default: -1;
		};
	}

	/**
	 * Whether one operand of `body`, and no variable of its own, is the closure `value`; a comparison with null does not
	 * count, as it folds away (`foldClosureNullTests`).
	 */
	static function usedOnce(body:IrBody, value:IrValueId):Bool {
		if (!value.exists())
			return false;
		var value = body.resolve(value), uses = 0;
		for (index in 0...body.bindingCount())
			if (!body.isInlineBinding(index) && body.resolve(body.bindingValue(index)) == value)
				return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var count = body.operandCount(row);
				for (index in 0...count)
					if (body.resolve(body.operand(row, index)) == value
						&& !(body.opcode(row) == IrOpcode.Equal && count == 2
						&& definingOpcode(body, body.operand(row, 1 - index)) == IrOpcode.ConstNull)
						&& ++uses > 1)
						return false;
				row = body.nextRow(row);
			}
		}
		return uses == 1;
	}

	/** Rewrites `CallClosure` at `row` of `block` whose target is `StaticClosure` or `InstanceClosure` at `def` into a direct `Call`. */
	static function devirtualizeClosureCall(body:IrBody, block:Int, row:Int, def:Int):Int {
		var where = body.position(row), output = body.output(row), count = body.operandCount(row);
		body.beginRow();
		if (body.opcode(def) == IrOpcode.InstanceClosure)
			body.pushOperand(body.resolve(body.operand(def, 0)));
		for (index in 1...count)
			body.pushOperand(body.resolve(body.operand(row, index)));
		var direct = body.endRow(IrOpcode.Call, output, body.aux(def), where);
		body.linkBefore(block, row, direct);
		body.removeRow(block, row);
		return direct;
	}

	/**
	 * Makes a comparison of a closure made in `body` with null false: the null check of a carrier's callback, inlined. It is a
	 * use of the closure that would keep it and its environment until constant folding, which runs after them.
	 */
	static function foldClosureNullTests(body:IrBody):Void {
		if (!body.mayContain(IrOpcode.Equal)
			|| !(body.mayContain(IrOpcode.InstanceClosure) || body.mayContain(IrOpcode.StaticClosure)))
			return;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.Equal && body.operandCount(row) == 2) {
					var left = definingOpcode(body, body.operand(row, 0)),
						right = definingOpcode(body, body.operand(row, 1));
					if (left == IrOpcode.ConstNull && isClosureOpcode(right)
						|| right == IrOpcode.ConstNull && isClosureOpcode(left)) {
						var output = body.output(row), where = body.position(row);
						body.beginRow();
						body.linkBefore(block, row, body.endRow(IrOpcode.ConstBool, output, 0, where));
						body.removeRow(block, row);
					}
				}
				row = next;
			}
		}
	}

	static function definingOpcode(body:IrBody, value:IrValueId):IrOpcode {
		var resolved = body.resolve(value),
			def = (resolved:Int) < body.valueLimit() ? body.definingRow(resolved) : -1;
		return def < 0 ? IrOpcode.Unreachable : body.opcode(def);
	}

	static inline function isClosureOpcode(opcode:IrOpcode):Bool
		return opcode == IrOpcode.InstanceClosure || opcode == IrOpcode.StaticClosure;

	/**
	 * Removes unused `StaticClosure` rows and unused `InstanceClosure` rows whose receiver is a fresh allocation (so removing
	 * them cannot drop a null check), freeing captured closure environments for scalar replacement. Returns whether any
	 * `InstanceClosure` was removed.
	 */
	static function removeDeadClosures(body:IrBody, scratch:IrPassScratch):Bool {
		var used = scratch.marked, removedInstanceClosure = false;
		used.clear();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row))
					used.add(body.operand(row, index));
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			if (!body.isInlineBinding(index))
				used.add(body.bindingValue(index));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), output = body.output(row);
				if (output.exists() && !used.has(output))
					switch body.opcode(row) {
						case IrOpcode.StaticClosure:
							body.removeRow(block, row);
						case IrOpcode.InstanceClosure:
							var receiver = body.operand(row, 0),
								def = (receiver:Int) < body.valueLimit() ? body.definingRow(receiver) : -1;
							if (def >= 0
								&& (body.opcode(def) == IrOpcode.NewObject || body.opcode(def) == IrOpcode.ValueInit)) {
								body.removeRow(block, row);
								removedInstanceClosure = true;
							}
						default:
					}
				row = next;
			}
		}
		return removedInstanceClosure;
	}

	/** Value receivers are non-null values; reference receivers must retain the method call's null check. */
	static function needsReceiverCheckWith(body:IrBody, call:Int, objectTable:IrObjectTable):Bool {
		if (body.opcode(call) != IrOpcode.MethodCall)
			return false;
		return switch body.valueType(body.operand(call, 0)) {
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable.get(name);
				object == null || !object.isValue;
			default: true;
		};
	}

	/** Whether a caller's argument can stand for a callee's parameter: the same type, or an object where its base class is taken. */
	static function bindable(actual:IrType, formal:IrType):Bool
		return IrVerifier.sameType(actual, formal) || switch [actual, formal] {
			case [Obj(_), Obj(_)]: true;
			default: false;
		};

	/**
	 * Performs strictly 1-level self-inlining for tiny branching recursive functions in release mode (e.g. tree builders and
	 * walkers with `>= 2` self-calls that `IrTailRecursion` cannot eliminate). Clones from a pre-expansion snapshot so
	 * self-inlining never cascades to depth 2, and bounds code growth via `SelfInlineMaxRows` / `SelfInlineMaxResultRows`.
	 * Returns `true` if any self-call was expanded.
	 */
	static function selfInlineOnce(body:IrBody, objectTable:IrObjectTable, scratch:IrPassScratch,
			profile:TargetProfile, resolvesSelfMethod:(IrBody, Int) -> Bool):Bool {
		if ((body.nonNullMask & IrBody.NO_INLINE) != 0)
			return false;
		if (!body.mayContain(IrOpcode.Call) && !body.mayContain(IrOpcode.MethodCall))
			return false;
		if (body.mayContain(IrOpcode.BeginTry) || body.mayContain(IrOpcode.EndTry)
			|| body.mayContain(IrOpcode.Catch) || body.mayContain(IrOpcode.Rethrow))
			return false;
		// Leave functions eligible for tail-recursion-to-loop elimination to `IrTailRecursion`:
		// self-inlining before it adds merge Phis that block tail-call recognition.
		if (IrTailRecursion.hasCandidate(body, body.name))
			return false;
		if (body.blockCount() > SelfInlineMaxBlocks)
			return false;
		var rows = body.instructionCount();
		if (rows > SelfInlineMaxRows)
			return false;
		var selfSym = IrSymbol.known(body.name);
		if (selfSym == null)
			return false;
		var selfId = selfSym.id;
		var frameBytesSym = IrSymbol.known(IrHlFrameStorage.FRAME_BYTES);
		var frameBytesId = frameBytesSym != null ? frameBytesSym.id : -1;
		var resultAreaSym = IrSymbol.known(IrHlFrameStorage.RESULT_AREA);
		var resultAreaId = resultAreaSym != null ? resultAreaSym.id : -1;
		var paramCount = body.argumentCount();
		var selfCalls = 0;
		var returns = 0;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator < 0) {
				if (body.firstRow(block) >= 0)
					return false;
			} else if (body.opcode(terminator) == IrOpcode.Return) {
				returns++;
			}
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.Call) {
					var aux = body.aux(row);
					if (aux == frameBytesId || aux == resultAreaId)
						return false;
					if (aux == selfId && isBindableSelfCall(body, row, paramCount))
						selfCalls++;
				} else if (op == IrOpcode.MethodCall) {
					if (resolvesSelfMethod(body, row) && isBindableSelfCall(body, row, paramCount))
						selfCalls++;
				}
				row = body.nextRow(row);
			}
		}
		if (returns == 0 || selfCalls < SelfInlineMinCalls || selfCalls > SelfInlineMaxCalls)
			return false;
		if (rows * (selfCalls + 1) > SelfInlineMaxResultRows)
			return false;

		// Snapshot the pre-self-inline body so every expanded self-call reads the original body and never cascades to depth 2.
		// On Wasm, sink `NewObject` past the self-calls before snapshotting so self-inlining does not split an allocation
		// across expanded blocks (which would block `IrAllocationSinking` and add wasm32 shadow-stack roots and barriers).
		body.sweepAliases();
		if (profile.kind == TargetKind.Wasm && IrAllocationSinking.mayHaveCandidates(body))
			IrAllocationSinking.run(body, () -> body);
		var records = profile.inlineRecords;
		var snapshotEdit = IrBodyEdit.openCopy(body, scratch.bodyBuilder);
		var snapshot = snapshotEdit.acquire();
		var ownRows = body.rowLimit();
		var nextBlock = 0;
		for (b in 0...body.blockCount())
			if (body.blockId(b) >= nextBlock)
				nextBlock = body.blockId(b) + 1;
		var straight = isStraightLine(snapshot);
		var index = 0;
		var expandedAny = false;
		while (index < body.blockCount()) {
			var call = -1;
			var row = body.firstRow(index);
			while (row >= 0) {
				if (row < ownRows) {
					var op = body.opcode(row);
					if ((op == IrOpcode.Call && body.aux(row) == selfId
						&& isBindableSelfCall(body, row, paramCount))
						|| (op == IrOpcode.MethodCall && resolvesSelfMethod(body, row)
						&& isBindableSelfCall(body, row, paramCount))) {
						call = row;
						break;
					}
				}
				row = body.nextRow(row);
			}
			if (call < 0) {
				index++;
				continue;
			}
			var checkReceiver = needsReceiverCheckWith(body, call, objectTable);
			if (straight) {
				scratch.callExpansion.splice(body, index, call, snapshot, checkReceiver, records);
				expandedAny = true;
				continue;
			}
			nextBlock = scratch.callExpansion.expand(body, index, call, snapshot, nextBlock, checkReceiver, records);
			expandedAny = true;
			index++;
		}
		snapshotEdit.discard();
		if (expandedAny)
			body.sweepAliases();
		return expandedAny;
	}

	static function isBindableSelfCall(body:IrBody, row:Int, paramCount:Int):Bool {
		if (body.operandCount(row) != paramCount)
			return false;
		for (index in 0...paramCount)
			if (!bindable(body.valueType(body.operand(row, index)), body.valueType(body.argument(index))))
				return false;
		return true;
	}

}
