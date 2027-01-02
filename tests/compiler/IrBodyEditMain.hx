import compiler.core.HostGc;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBody.IrBodyTrial;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import std.Exception;

/**
 * Unit tests for `IrBodyEdit` unified edit-ownership invariants:
 * 1. Claiming a frozen sole-owner body in place and discarding -> re-frozen & exact-packed (even after slab growth).
 * 2. Claiming an unfrozen sole-owner body in place and discarding -> remains unfrozen & valid.
 * 3. Thawing a frozen shared/non-sole-owner body and discarding -> recycled cleanly (lender count restored, original
 *    untouched & still frozen).
 * 4. Copy-on-edit (`openCopy`) on frozen and unfrozen bodies, lazy open (`openLazy`), and `adopt` replacement cleanup.
 * 5. Publishing a mutated body (claimed in place & thawed copy; `publish(false)`, `publish(false, null, true)`,
 *    `publish(true, builder)`, and `take()`; memoized & non-memoized).
 * 6. Exception and early-return safety via `IrBodyEdit.withEditable`.
 */
class IrBodyEditMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function buildFunction(name:String, freeze:Bool):IrFunction {
		var b = new IrBuilder();
		var arg = b.argument("x", I32);
		var sum = b.add(arg, b.constInt(1));
		b.returnValue(sum);
		var fn = b.finish(name, I32, Ordinary);
		if (freeze)
			fn.freezeBody();
		return fn;
	}

	/** Appends `count` dead `ConstInt` rows before the block 0 terminator so the edit slab grows and needs compaction. */
	static function appendDeadConsts(body:IrBody, count:Int):Void {
		var lastRow = body.lastRow(0);
		var pos = body.position(lastRow);
		for (i in 0...count) {
			var tmp = body.newValue("", body.typeId(I32));
			body.beginRow();
			var row = body.endRow(IrOpcode.ConstInt, tmp, i, pos);
			body.linkBefore(0, lastRow, row);
		}
	}

	/** Appends a dead `ConstInt` row and then removes it so the body has unlinked garbage rows (`!compactedInPlace`). */
	static function appendAndUnlinkGarbage(body:IrBody):Void {
		var lastRow = body.lastRow(0);
		var pos = body.position(lastRow);
		var tmp = body.newValue("", body.typeId(I32));
		body.beginRow();
		var row = body.endRow(IrOpcode.ConstInt, tmp, 42, pos);
		body.linkBefore(0, lastRow, row);
		body.removeRow(0, row);
	}

	static function testClaimFrozenAndDiscard():Void {
		var fn = buildFunction("claim_frozen_discard", true);
		var body = fn.encodedBody();
		var builder = new IrBodyBuilder();
		expect(body.frozen && !body.hasRoom(), "initial frozen body must be frozen and packed");

		// Claim in place without editing, then discard.
		var edit = IrBodyEdit.openClaim(body, builder);
		expect(edit.isOpen(), "openClaim handle should be open");
		expect(edit.current() == body, "sole-owner frozen body should be claimed in place");
		expect(!body.frozen, "claimed body should be unfrozen while open");
		expect(!edit.hasEdits(), "unmodified claimed body should report !hasEdits()");

		edit.discard();
		expect(!edit.isOpen(), "discarded handle should be closed");
		expect(body.frozen, "discarded claimed body must be re-frozen");
		expect(!body.hasRoom(), "discarded claimed body must be exact-packed");

		// Second discard is a safe no-op.
		edit.discard();
		expect(body.frozen && !body.hasRoom(), "double discard must preserve frozen/packed state");

		// Claim in place, grow slab inside a trial, roll back, then discard -> must exact-pack and re-freeze.
		var edit2 = IrBodyEdit.openClaim(body, builder);
		var claimed = edit2.acquire(builder);
		expect(claimed == body && !body.frozen, "re-claimed body should be editable in place");

		var trial = new IrBodyTrial();
		claimed.beginTrial(trial);
		appendDeadConsts(claimed, 16);
		expect(claimed.hasRoom(), "trial appends should grow the edit slab");
		claimed.rollback();
		expect(!edit2.hasEdits(), "rollback should restore edit count");
		expect(claimed.hasRoom(), "rollback leaves grown edit slab until discard/freeze");

		edit2.discard();
		expect(body.frozen, "rolled-back claimed body must be re-frozen on discard");
		expect(!body.hasRoom(), "rolled-back claimed body must be repacked to exact size on discard");
		expect(!body.edited, "rolled-back claimed body must not be marked edited");
	}

	static function testClaimFallbackWhenLent():Void {
		var fn = buildFunction("claim_lent_fallback", true);
		var body = fn.encodedBody();
		var builder = new IrBodyBuilder();

		// Another live thaw holds a lend on `body`, so `claim()` must decline and fall back to thawing a copy.
		var externalEdit = IrBodyEdit.openCopy(body, builder);
		expect(body.hasLends(), "external thaw should register a lend");

		var edit = IrBodyEdit.openClaim(body, builder);
		var acquired = edit.acquire(builder);
		expect(acquired != body, "claim must fall back to thawing a copy while original has lends");
		expect(body.frozen, "original body must stay frozen when claim falls back");

		edit.discard();
		expect(acquired.released, "fallback thawed copy must be recycled on discard");
		expect(body.hasLends(), "external thaw's lend must remain intact");

		externalEdit.discard();
		expect(!body.hasLends(), "recycling external thaw should clear remaining lend");
	}

	static function testClaimUnfrozenAndDiscard():Void {
		var fn = buildFunction("claim_unfrozen_discard", false);
		var body = fn.encodedBody();
		var builder = new IrBodyBuilder();
		expect(!body.frozen, "initial body should be unfrozen");

		var edit = IrBodyEdit.openClaim(body, builder);
		expect(edit.current() == body, "unfrozen body should be edited in place");
		expect(!body.frozen, "unfrozen body stays unfrozen while open");

		edit.discard();
		expect(!edit.isOpen(), "handle should be closed after discard");
		expect(!body.frozen, "unfrozen original body must stay unfrozen after discard");
		expect(!body.released, "unfrozen original body must stay valid (not released) after discard");
		expect(body.layoutDifference() == null, "unfrozen original body layout must remain valid");
	}

	static function testThawFrozenSharedAndDiscard():Void {
		var fn = buildFunction("thaw_shared_discard", true);
		var body = fn.encodedBody();
		var builder = new IrBodyBuilder();
		var originalRows = body.rowLimit();
		expect(body.frozen && !body.hasLends(), "original body must start frozen with no lends");

		// Non-sole-owner open on a frozen body thaws a copy sharing columns.
		var edit = IrBodyEdit.open(body, builder, false, false);
		var thawed = edit.acquire(builder);
		expect(thawed != body, "non-sole-owner frozen body must thaw a copy");
		expect(body.hasLends(), "unmodified thaw must share columns with original");

		edit.discard();
		expect(thawed.released, "discarded thawed copy must be recycled");
		expect(!body.hasLends(), "recycling thawed copy must restore lender count to zero");
		expect(body.frozen && !body.hasRoom(), "original body must stay frozen and packed");

		// Thaw, mutate (unsharing and growing its own slab), then discard -> recycled cleanly, original untouched.
		var edit2 = IrBodyEdit.open(body, builder, false, false);
		var thawed2 = edit2.acquire(builder);
		appendDeadConsts(thawed2, 12);
		expect(edit2.hasEdits(), "mutated thaw must report hasEdits()");
		expect(!body.hasLends(), "unsharing on first edit should release lend on original");

		edit2.discard();
		expect(thawed2.released, "mutated discarded copy must be recycled");
		expect(body.frozen && !body.hasRoom(), "original body must stay frozen and packed");
		expect(body.rowLimit() == originalRows, "original body must be untouched after thawed edit discard");
	}

	static function testOpenCopyAndLazyAndAdopt():Void {
		var builder = new IrBodyBuilder();

		// openCopy on an unfrozen body must still copy and leave original untouched.
		var unfrozenFn = buildFunction("open_copy_unfrozen", false);
		var unfrozen = unfrozenFn.encodedBody();
		var originalRows = unfrozen.rowLimit();
		var copyEdit = IrBodyEdit.openCopy(unfrozen, builder);
		var copy = copyEdit.acquire(builder);
		expect(copy != unfrozen, "openCopy on unfrozen body must allocate a copy");
		appendDeadConsts(copy, 4);
		copyEdit.discard();
		expect(copy.released, "discarded copy must be recycled");
		expect(!unfrozen.frozen && unfrozen.rowLimit() == originalRows, "unfrozen original must remain untouched");

		// openLazy does not claim or thaw until acquire() is called.
		var frozenFn = buildFunction("open_lazy_unused", true);
		var frozen = frozenFn.encodedBody();
		var lazy = IrBodyEdit.openLazy(frozen, true, false);
		expect(!lazy.isOpen(), "openLazy must not acquire eagerly");
		expect(lazy.current() == frozen && frozen.frozen, "openLazy must leave frozen body untouched before acquire");
		lazy.discard();
		expect(frozen.frozen && !frozen.hasLends(), "discarding unused openLazy must be a no-op");

		// openLazy acquires once and returns the same body on subsequent acquire().
		var lazy2 = IrBodyEdit.openLazy(frozen, false, false);
		var first = lazy2.acquire(builder);
		var second = lazy2.acquire(builder);
		expect(first == second && first != frozen, "openLazy acquire must be idempotent");
		expect(frozen.hasLends(), "lazy thaw should hold a lend until adopt/discard");

		// adopt() replaces active body with a new copy and recycles the superseded thaw.
		var replacement = IrBodyEdit.acquireBody(first, builder, false, true);
		appendDeadConsts(replacement, 2);
		lazy2.adopt(replacement);
		expect(first.released, "adopt must recycle superseded thawed body");
		expect(!frozen.hasLends(), "recycling superseded thaw must clear original's lend");
		expect(lazy2.current() == replacement && lazy2.hasEdits(), "adopt must track replacement and mark hasEdits()");
		var taken = lazy2.take();
		expect(taken == replacement && !lazy2.isOpen(), "take must transfer replacement and close handle");
		lazy2.discard();
		expect(!taken.released, "discard after take must be a no-op");
		taken.recycle();
	}

	static function testPublishModes():Void {
		var builder = new IrBodyBuilder();

		// 1. Claimed-in-place non-memoized publish (retained = false, exact = false).
		var fn1 = buildFunction("publish_claim_unpacked", true);
		var body1 = fn1.encodedBody();
		var edit1 = IrBodyEdit.openClaim(body1, builder);
		appendDeadConsts(edit1.acquire(builder), 3);
		var pub1 = edit1.publish(false);
		expect(pub1 == body1 && pub1.frozen, "non-memoized claimed publish should freeze in place");
		expect(!edit1.isOpen(), "publish must close handle");
		edit1.discard();
		expect(pub1.frozen && !pub1.released, "discard after publish must be a no-op");

		// 2. Claimed-in-place exact-packed publish (retained = false, exact = true).
		var fn2 = buildFunction("publish_claim_exact", true);
		var body2 = fn2.encodedBody();
		var edit2 = IrBodyEdit.openClaim(body2, builder);
		appendDeadConsts(edit2.acquire(builder), 12);
		var pub2 = edit2.publish(false, null, true);
		expect(pub2 == body2 && pub2.frozen && !pub2.hasRoom(), "exact claimed publish must freeze and exact-pack");

		// 3. Thawed copy non-memoized publish (retained = false).
		var fn3 = buildFunction("publish_thaw_non_memo", true);
		var orig3 = fn3.encodedBody();
		var edit3 = IrBodyEdit.open(orig3, builder, false, false);
		var thawed3 = edit3.acquire(builder);
		appendDeadConsts(thawed3, 4);
		var pub3 = edit3.publish(false);
		expect(pub3 == thawed3 && pub3.frozen, "non-memoized thawed publish should freeze thawed copy");
		expect(orig3.frozen && !orig3.hasLends(), "original must remain frozen with no lends");

		// 4. Thawed copy memoized/retained publish (retained = true, builder) with unlinked garbage -> compacts into
		//    a new frozen exact-packed body and recycles the superseded thawed working copy!
		var fn4 = buildFunction("publish_thaw_memoized", true);
		var orig4 = fn4.encodedBody();
		var edit4 = IrBodyEdit.open(orig4, builder, false, false);
		var thawed4 = edit4.acquire(builder);
		appendAndUnlinkGarbage(thawed4);
		var pub4 = edit4.publish(true, builder);
		expect(pub4 != thawed4 && pub4 != orig4, "memoized publish with garbage rows should compact to a fresh body");
		expect(pub4.frozen && !pub4.hasRoom() && !pub4.edited,
			"compacted published body must be frozen, packed, clean");
		expect(thawed4.released, "superseded thawed working copy must be recycled after compacted publish");
		expect(orig4.frozen && !orig4.hasLends(), "original must stay frozen with no lends");

		// 5. Claimed-in-place memoized/retained publish (retained = true, builder) with unlinked garbage -> compacts to
		//    fresh body and leaves original re-frozen & exact-packed (never unfrozen).
		var fn5 = buildFunction("publish_claim_memoized", true);
		var orig5 = fn5.encodedBody();
		var edit5 = IrBodyEdit.openClaim(orig5, builder);
		appendAndUnlinkGarbage(edit5.acquire(builder));
		var pub5 = edit5.publish(true, builder);
		expect(pub5 != orig5 && pub5.frozen && !pub5.hasRoom(), "compacted publish must be frozen and packed");
		expect(orig5.frozen && !orig5.hasRoom(), "claimed original must not be left unfrozen after compacted publish");

		// 6. Unfrozen take() publish (for stages whose runner freezes later).
		var fn6 = buildFunction("publish_take", true);
		var orig6 = fn6.encodedBody();
		var edit6 = IrBodyEdit.open(orig6, builder, false, false);
		var thawed6 = edit6.acquire(builder);
		appendDeadConsts(thawed6, 2);
		var taken6 = edit6.take();
		expect(taken6 == thawed6 && !taken6.frozen && !edit6.isOpen(),
			"take must hand off unfrozen body and close handle");
		edit6.discard();
		expect(!taken6.released, "discard after take must not recycle handed-off body");
		taken6.recycle();
	}

	static function testWithEditableExceptionAndEarlyReturnSafety():Void {
		var builder = new IrBodyBuilder();

		// 1. Exception thrown while editing a claimed frozen sole-owner body -> re-frozen & exact-packed before rethrow.
		var fn1 = buildFunction("with_editable_claim_throw", true);
		var body1 = fn1.encodedBody();
		var caught1 = false;
		try {
			IrBodyEdit.withEditable(body1, builder, true, false, edited -> {
				expect(edited == body1 && !body1.frozen, "withEditable should claim sole-owner body in place");
				var trial = new IrBodyTrial();
				edited.beginTrial(trial);
				appendDeadConsts(edited, 16);
				edited.rollback();
				throw new Exception("simulated pass failure (claim)");
			});
		} catch (error:Exception) {
			caught1 = error.message == "simulated pass failure (claim)";
		}
		expect(caught1, "withEditable must propagate exception from claimed edit");
		expect(body1.frozen && !body1.hasRoom(), "claimed body must be re-frozen & exact-packed after exception");

		// 2. Exception thrown while editing a thawed frozen shared body -> copy recycled, lender count restored.
		var fn2 = buildFunction("with_editable_thaw_throw", true);
		var body2 = fn2.encodedBody();
		var capturedThaw:Null<IrBody> = null;
		var caught2 = false;
		try {
			IrBodyEdit.withEditable(body2, builder, false, false, edited -> {
				capturedThaw = edited;
				expect(edited != body2 && body2.hasLends(), "withEditable should thaw shared body");
				throw new Exception("simulated pass failure (thaw)");
			});
		} catch (error:Exception) {
			caught2 = error.message == "simulated pass failure (thaw)";
		}
		expect(caught2, "withEditable must propagate exception from thawed edit");
		expect(capturedThaw != null && capturedThaw.released, "thawed copy must be recycled after exception");
		expect(body2.frozen && !body2.hasLends() && !body2.hasRoom(),
			"original body must stay frozen, packed, and have zero lends after exception");

		// 3. Early-return abort (`return false`) on both claimed and thawed bodies.
		var fn3 = buildFunction("with_editable_early_abort", true);
		var body3 = fn3.encodedBody();
		var abortedClaim = IrBodyEdit.withEditable(body3, builder, true, false, edited -> {
			expect(edited == body3 && !body3.frozen, "should claim in place");
			return false;
		});
		expect(abortedClaim == null, "aborted withEditable must return null");
		expect(body3.frozen && !body3.hasRoom(), "aborted claimed body must be re-frozen & exact-packed");

		var abortedThawRef:Null<IrBody> = null;
		var abortedThaw = IrBodyEdit.withEditable(body3, builder, false, false, edited -> {
			abortedThawRef = edited;
			return false;
		});
		expect(abortedThaw == null, "aborted thawed withEditable must return null");
		expect(abortedThawRef != null && abortedThawRef.released, "aborted thawed copy must be recycled");
		expect(body3.frozen && !body3.hasLends(), "original body must remain frozen with no lends after abort");

		// 4. Normal success (`return true`) both frozen (retained) and unfrozen.
		var fn4 = buildFunction("with_editable_success", true);
		var body4 = fn4.encodedBody();
		var published = IrBodyEdit.withEditable(body4, builder, false, false, edited -> {
			appendAndUnlinkGarbage(edited);
			return true;
		}, true, true);
		expect(published != null && published != body4 && published.frozen && !published.hasRoom(),
			"withEditable(freeze=true, retained=true) must publish a frozen compacted body");
		expect(body4.frozen && !body4.hasLends(), "original body must remain frozen with no lends after publish");
	}

	static function testTryClaimAndDiscard():Void {
		var builder = new IrBodyBuilder();

		// Non-sole-owner tryClaim returns null without unfreezing or thawing.
		var fn1 = buildFunction("try_claim_not_sole", true);
		var body1 = fn1.encodedBody();
		expect(IrBodyEdit.tryClaim(body1, false) == null, "tryClaim(soleOwner=false) must return null");
		expect(body1.frozen && !body1.hasLends(), "tryClaim(false) must leave frozen body untouched");

		// Sole-owner tryClaim succeeds in place; no-op discard re-freezes & exact-packs (IrSharedRuntimeCalls pattern).
		var wasFrozen1 = body1.frozen;
		var claimed1 = IrBodyEdit.tryClaim(body1, true);
		expect(claimed1 == body1 && !body1.frozen, "tryClaim(soleOwner=true) should claim frozen body in place");
		IrBodyEdit.discardBody(body1, wasFrozen1, claimed1);
		expect(body1.frozen && !body1.hasRoom(), "discardBody must re-freeze and exact-pack an unused tryClaim");

		// Sole-owner tryClaim declines when another copy holds a lend, without unfreezing or allocating a thaw.
		var lendEdit = IrBodyEdit.openCopy(body1, builder);
		expect(body1.hasLends(), "openCopy should register a lend");
		expect(IrBodyEdit.tryClaim(body1, true) == null, "tryClaim must decline while original has lends");
		expect(body1.frozen, "declined tryClaim must keep original frozen");
		lendEdit.discard();
		expect(!body1.hasLends(), "discarding lendEdit must clear lend");

		// Sole-owner tryClaim on an unfrozen body leaves it unfrozen and valid on discard.
		var fn2 = buildFunction("try_claim_unfrozen", false);
		var body2 = fn2.encodedBody();
		var wasFrozen2 = body2.frozen;
		var claimed2 = IrBodyEdit.tryClaim(body2, true);
		expect(claimed2 == body2 && !body2.frozen, "tryClaim on unfrozen body should edit in place");
		IrBodyEdit.discardBody(body2, wasFrozen2, claimed2);
		expect(!body2.frozen && !body2.released, "discardBody must leave unfrozen body unfrozen and valid");
	}

	static function testSpeculativeCopyAbortAndLazyNoOp():Void {
		var builder = new IrBodyBuilder();

		// Speculative openCopy abort (WasmScalarAbi splitIslandJoins pattern): thawed copy recycled, zero lends left.
		var fn1 = buildFunction("speculative_copy_abort", true);
		var body1 = fn1.encodedBody();
		var specEdit = IrBodyEdit.openCopy(body1, builder);
		var spec = specEdit.acquire(builder);
		expect(spec != body1 && body1.hasLends(), "speculative openCopy must share columns before edits");
		expect(!specEdit.hasEdits(), "unmutated speculative copy must report !hasEdits()");
		specEdit.discard();
		expect(spec.released && !body1.hasLends() && body1.frozen,
			"discarding aborted speculative copy must recycle copy and restore zero lends");

		// Lazy mid-loop acquire (IrClassTypeTests pattern): openLazy stays closed on non-matching scan, opens once on match.
		var fn2 = buildFunction("lazy_mid_loop", true);
		var body2 = fn2.encodedBody();
		var lazyNoMatch = IrBodyEdit.openLazy(body2);
		expect(!lazyNoMatch.isOpen() && !lazyNoMatch.hasEdits(), "unused lazy edit must stay closed");
		lazyNoMatch.discard();
		expect(body2.frozen && !body2.hasLends(), "unused lazy edit must leave frozen body untouched");

		var lazyMatch = IrBodyEdit.openLazy(body2);
		var acquired = lazyMatch.acquire(builder);
		expect(lazyMatch.isOpen() && acquired != body2 && body2.hasLends(),
			"first acquire on frozen body must thaw a copy");
		expect(lazyMatch.acquire(builder) == acquired, "subsequent acquire must return the same body");
		expect(!lazyMatch.hasEdits(), "acquired but unedited body must report !hasEdits()");
		lazyMatch.discard();
		expect(acquired.released && !body2.hasLends(), "discarding unedited lazy thaw must recycle and clear lends");
	}

	static function testZeroHeapAllocations():Void {
		var builder = new IrBodyBuilder();
		var unfrozen = buildFunction("zero_alloc_unfrozen", false).encodedBody();
		var frozen = buildFunction("zero_alloc_frozen", true).encodedBody();

		// Warm up once before sampling.
		var warm = IrBodyEdit.open(unfrozen, builder);
		warm.discard();
		var warmClaim = IrBodyEdit.openClaim(frozen, builder);
		warmClaim.discard();

		var beforeBytes = HostGc.allocatedBytes();
		var beforeCount = HostGc.allocations();
		for (_ in 0...256) {
			var edit = IrBodyEdit.open(unfrozen, builder);
			var b = edit.acquire(builder);
			if (b != unfrozen || edit.hasEdits())
				throw "unexpected state in open/discard loop";
			edit.discard();

			var lazy = IrBodyEdit.openLazy(frozen, true, false);
			if (lazy.isOpen() || lazy.current() != frozen)
				throw "unexpected state in openLazy/discard loop";
			lazy.discard();

			var claimEdit = IrBodyEdit.openClaim(frozen, builder);
			var claimed = claimEdit.acquire(builder);
			if (claimed != frozen || claimEdit.hasEdits())
				throw "unexpected state in openClaim/discard loop";
			claimEdit.discard();

			var tc = IrBodyEdit.tryClaim(frozen, true);
			if (tc != frozen)
				throw "unexpected null from tryClaim";
			IrBodyEdit.discardBody(frozen, true, tc);
		}
		var deltaBytes = HostGc.allocatedBytes() - beforeBytes;
		var deltaCount = HostGc.allocations() - beforeCount;
		expect(deltaBytes == 0 && deltaCount == 0,
			'IrBodyEdit value-struct operations must allocate 0 heap bytes/objects, allocated $deltaBytes bytes ($deltaCount objects)');
	}

	static function main():Void {
		testClaimFrozenAndDiscard();
		testClaimFallbackWhenLent();
		testClaimUnfrozenAndDiscard();
		testThawFrozenSharedAndDiscard();
		testOpenCopyAndLazyAndAdopt();
		testPublishModes();
		testWithEditableExceptionAndEarlyReturnSafety();
		testTryClaimAndDiscard();
		testSpeculativeCopyAbortAndLazyNoOp();
		testZeroHeapAllocations();
		println("PASS: IrBodyEdit unified edit-ownership invariants");
	}
}
