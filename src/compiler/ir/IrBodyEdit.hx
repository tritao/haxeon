package compiler.ir;

import compiler.core.InternalError;
import std.Exception;

/**
 * Unified edit-ownership handle for acquiring, mutating, adopting, publishing, or discarding an editable `IrBody`.
 *
 * Represented as a value `struct` with `inline` methods so local edit sessions scalarize to stack/register locals with
 * zero per-function heap allocation. Passes that already hold an explicit local `IrBody` variable (or pass a lazy
 * acquire callback) can call the `static inline` primitives (`acquireBody`, `discardBody`, `adoptBody`, `publishBody`)
 * directly without creating any wrapper or closure.
 *
 * Ownership contract:
 * - **Sole-owner in-place claim (`soleOwner = true`, `!copyOnEdit`)**: if `original` is frozen and has no active
 *   column lenders or borrowers (`original.claim()` succeeds), edits `original` in place. If discarded without
 *   publishing, re-freezes and exact-packs `original` (`freeze(false, null, true)`) so it is never left unfrozen or
 *   expanded in the live heap. If `original` started unfrozen, edits in place and leaves it valid on discard.
 * - **Copy-on-edit / thaw (`copyOnEdit = true`, or frozen non-sole-owner, or `claim()` declined)**: acquires a copy via
 *   `original.thaw(builder)`. If discarded without publishing, recycles the copy (`recycle()`) so `original`'s lender
 *   count is decremented and any owned edit slab returns to the thread's spare pool.
 * - **Adopt replacement (`adopt(replacement)`)**: when a subpass returns a distinct `IrBody` (e.g., a speculative copy
 *   that succeeded), discards the superseded working body and tracks `replacement` as the active body.
 * - **Publish (`publish(retained, builder, exact)` / `take()`)**: transfers ownership of the edited body to the caller
 *   and closes the handle so subsequent `discard()` is a safe no-op. When `publish(true, builder)` compacts a working
 *   copy into a fresh body, the superseded temporary working body is recycled/restored automatically.
 */
struct IrBodyEdit {
	public final original:IrBody;
	public final originalFrozen:Bool;
	public final soleOwner:Bool;
	public final copyOnEdit:Bool;
	public var body:Null<IrBody>;
	public var beforeEdits:Int;

	public inline function new(original:IrBody, originalFrozen:Bool, soleOwner:Bool, copyOnEdit:Bool,
			body:Null<IrBody>, beforeEdits:Int) {
		this.original = original;
		this.originalFrozen = originalFrozen;
		this.soleOwner = soleOwner;
		this.copyOnEdit = copyOnEdit;
		this.body = body;
		this.beforeEdits = beforeEdits;
	}

	/** Opens a lazy edit session; no claim or thaw occurs until `acquire` is called. */
	public static inline function openLazy(original:IrBody, soleOwner:Bool = false,
			copyOnEdit:Bool = false):IrBodyEdit
		return new IrBodyEdit(original, original.frozen, soleOwner, copyOnEdit, null, 0);

	/** Opens and immediately acquires an editable body (in place if unfrozen or claimed sole owner, else thawed copy). */
	public static inline function open(original:IrBody, ?builder:IrBodyBuilder, soleOwner:Bool = false,
			copyOnEdit:Bool = false):IrBodyEdit {
		var wasFrozen = original.frozen;
		var acquired = acquireBody(original, builder, soleOwner, copyOnEdit);
		return new IrBodyEdit(original, wasFrozen, soleOwner, copyOnEdit, acquired, acquired.edits);
	}

	/** Opens and immediately acquires a thawed copy (never mutates `original` in place). */
	public static inline function openCopy(original:IrBody, ?builder:IrBodyBuilder):IrBodyEdit
		return open(original, builder, false, true);

	/** Opens and immediately acquires an editable body, claiming `original` in place when `soleOwner` is true. */
	public static inline function openClaim(original:IrBody, ?builder:IrBodyBuilder,
			soleOwner:Bool = true):IrBodyEdit
		return open(original, builder, soleOwner, false);

	/**
	 * Acquires an editable `IrBody` for `original`:
	 * - `copyOnEdit`: always returns `original.thaw(builder)`.
	 * - frozen `original`: claims in place if `soleOwner` and `original.claim()` succeeds, else `original.thaw(builder)`.
	 * - unfrozen `original`: edits `original` in place.
	 */
	public static inline function acquireBody(original:IrBody, ?builder:IrBodyBuilder, soleOwner:Bool = false,
			copyOnEdit:Bool = false):IrBody {
		if (copyOnEdit)
			return original.thaw(builder);
		if (original.frozen) {
			if (soleOwner) {
				var claimed = original.claim();
				if (claimed != null)
					return claimed;
			}
			return original.thaw(builder);
		}
		return original;
	}

	/**
	 * Attempts to claim `original` for in-place editing without falling back to a thawed copy: returns `original` when
	 * `soleOwner` is true and `original.claim()` succeeds, else `null`. Callers that do not publish the claimed body
	 * must release it via `discardBody(original, originalFrozen, claimed)`.
	 */
	public static inline function tryClaim(original:IrBody, soleOwner:Bool):Null<IrBody>
		return soleOwner ? original.claim() : null;

	/**
	 * Releases an unpublished acquired body:
	 * - A frozen sole-owner body claimed in place (`acquired == original && originalFrozen`) is re-frozen and packed
	 *   to exact size (`exact = true`) so it is never left unfrozen or expanded in the live heap.
	 * - An unfrozen body edited in place (`acquired == original && !originalFrozen`) is left valid as-is.
	 * - A thawed copy (`acquired != original`) is recycled so `original`'s lender count is decremented and any owned
	 *   edit slab returns to the thread's spare pool.
	 */
	public static function discardBody(original:IrBody, originalFrozen:Bool, acquired:Null<IrBody>):Void {
		if (acquired == null)
			return;
		if (acquired == original) {
			if (originalFrozen && !acquired.frozen)
				acquired.freeze(false, null, true);
		} else
			acquired.recycle();
	}

	/** Replaces `current` with `replacement`, discarding `current` when distinct. */
	public static function adoptBody(original:IrBody, originalFrozen:Bool, current:Null<IrBody>,
			replacement:IrBody):IrBody {
		if (current != null && current != replacement)
			discardBody(original, originalFrozen, current);
		return replacement;
	}

	/**
	 * Freezes and returns `acquired`. When `retained` compaction produces a distinct body (`kept != acquired`), the
	 * superseded working body is recycled/restored automatically via `discardBody`.
	 */
	public static function publishBody(original:IrBody, originalFrozen:Bool, acquired:IrBody,
			retained:Bool = false, ?builder:IrBodyBuilder, exact:Bool = false):IrBody {
		var kept = acquired.freeze(retained, builder, exact);
		if (kept != acquired)
			discardBody(original, originalFrozen, acquired);
		return kept;
	}

	/**
	 * Runs `mutate` on an acquired editable body with exception and abort safety:
	 * - If `mutate` throws, discards the acquired body before rethrowing.
	 * - If `mutate` returns `false`, discards the acquired body and returns `null`.
	 * - If `mutate` returns `true`, returns the edited body (frozen via `publishBody` when `freeze` is true, else
	 *   unfrozen for `IrFunction.ofOwnedBody`).
	 */
	public static inline function withEditable(original:IrBody, ?builder:IrBodyBuilder, soleOwner:Bool,
			copyOnEdit:Bool, mutate:(IrBody) -> Bool, freeze:Bool = false, retained:Bool = false,
			exact:Bool = false):Null<IrBody> {
		var wasFrozen = original.frozen;
		var acquired = acquireBody(original, builder, soleOwner, copyOnEdit);
		var keep = false;
		try {
			keep = mutate(acquired);
		} catch (error:Exception) {
			discardBody(original, wasFrozen, acquired);
			throw error;
		}
		if (!keep) {
			discardBody(original, wasFrozen, acquired);
			return null;
		}
		return freeze ? publishBody(original, wasFrozen, acquired, retained, builder, exact) : acquired;
	}

	/** The current body to read from: the acquired editable body if open, otherwise `original`. */
	public inline function current():IrBody {
		var active = body;
		return active != null ? active : original;
	}

	/** Whether an editable body has been acquired and is still open (not published, taken, or discarded). */
	public inline function isOpen():Bool
		return body != null;

	/** Acquires the editable body on first call (claiming or thawing per policy), or returns the already-acquired one. */
	public inline function acquire(?builder:IrBodyBuilder):IrBody {
		var active = body;
		if (active == null) {
			active = acquireBody(original, builder, soleOwner, copyOnEdit);
			body = active;
			beforeEdits = active.edits;
		}
		return active;
	}

	/** Whether an editable body was acquired and has been mutated (or replaced via `adopt`). */
	public inline function hasEdits():Bool {
		var active = body;
		return active != null && active.edits != beforeEdits;
	}

	/** Replaces the active working body with `replacement`, discarding the superseded body if distinct. */
	public inline function adopt(replacement:IrBody):IrBody {
		var prev = body;
		if (prev != replacement) {
			if (prev != null)
				discardBody(original, originalFrozen, prev);
			body = replacement;
			beforeEdits = -1;
		}
		return replacement;
	}

	/**
	 * Transfers ownership of the acquired body without freezing it (for stages whose runner freezes later),
	 * closing this handle so any subsequent `discard()` is a no-op.
	 */
	public inline function take():IrBody {
		var active = body;
		if (active == null)
			throw new InternalError('IrBodyEdit.take() called with no acquired body for ${original.name}');
		body = null;
		return active;
	}

	/**
	 * Freezes and publishes the acquired body, closing this handle. When `retained` compaction produces a distinct
	 * body, the superseded temporary working body is recycled/restored automatically.
	 */
	public inline function publish(retained:Bool = false, ?builder:IrBodyBuilder, exact:Bool = false):IrBody {
		var active = body;
		if (active == null)
			throw new InternalError('IrBodyEdit.publish() called with no acquired body for ${original.name}');
		body = null;
		return publishBody(original, originalFrozen, active, retained, builder, exact);
	}

	/**
	 * Releases an unpublished acquired body and closes this handle. Safe to call when no body was acquired, or after
	 * `publish()` / `take()` / a prior `discard()`.
	 */
	public inline function discard():Void {
		var active = body;
		if (active != null) {
			body = null;
			discardBody(original, originalFrozen, active);
		}
	}
}
