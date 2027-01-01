package compiler.backend.hl.incremental;

import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.core.InternalError;
import runtime.ValueText;

/**
 * Relocation of lowered functions: whether a function lowered against one build's tables and function layout holds in another's,
 * without lowering it again. A build keeps every function as the build that lowered it made it and rewrites none (`relocate`): its
 * sections name entries by key, so a function's indices only need to be found in the build's tables, never written back into
 * its code. A tool that shows one function with this build's indices rewrites it (`rewritten`, `HlRelocations.materialize`).
 */
class HlLink {
	/** `relocate`: the function does not hold in this build, and is lowered again. */
	public static inline final STALE = -1;

	/** `relocate`: the function holds, and every index its code uses is the same in this build's tables. */
	public static inline final STAYS = 0;

	/** `relocate`: the function holds, and `remap` gives the indices that are others in this build's tables. */
	public static inline final MOVES = 1;

	/**
	 * Resolves every request of `lowered` against `answers` in deterministic order without building `remap`: returns
	 * `STALE` on the first non-relocatable mismatch, `STAYS` when every answer matches, or `MOVES` when every key is
	 * answered in `answers` and at least one relocatable index moved (`fillAnswered` can then run read-only in parallel).
	 */
	public static function resolve(lowered:HlLoweredFunction, answers:HlRequestAnswers):Int {
		var made = lowered.requests, count = made.length, requests = answers.keys, moved = false;
		for (index in 0...count) {
			var key = made.key(index), answer = answers.answer(key), before = made.answer(index, count);
			if (answer != before) {
				if (requests.table(key) == HlRequestKeys.CHECK || answer < 0 || before < 0)
					return STALE;
				moved = true;
			}
		}
		return moved ? MOVES : STAYS;
	}

	/**
	 * Fills `remap` from already-resolved `answers` (read-only on `answers` and `answers.keys`, safe for parallel
	 * workers with thread-local `remap`); returns false when two requests that shared an index before now differ.
	 */
	public static function fillAnswered(lowered:HlLoweredFunction, answers:HlRequestAnswers, remap:HlRemap):Bool {
		var made = lowered.requests, count = made.length, requests = answers.keys;
		remap.start();
		for (index in 0...count) {
			var key = made.key(index), table = requests.table(key), before = made.answer(index, count);
			if (table != HlRequestKeys.CHECK && before >= 0 && !remap.note(table, before, answers.answeredValue(key)))
				return false;
		}
		return true;
	}

	/**
	 * Whether `lowered`, kept as the build that lowered it made it (its facts held), holds in this build's tables: every request
	 * but the ones that index a table has the answer it had. Asks every request, so this build's tables hold what the function
	 * names; `STALE`, `STAYS`, or `MOVES` with `remap` filled.
	 */
	public static function relocate(lowered:HlLoweredFunction, answers:HlRequestAnswers, remap:HlRemap):Int {
		var status = resolve(lowered, answers);
		return status != MOVES ? status : fillAnswered(lowered, answers, remap) ? MOVES : STALE;
	}

	/**
	 * Fills `remap` with where this build's tables hold each index `lowered`'s code uses; null when they do, else the request that
	 * shared an index with another and now has its own.
	 */
	public static function fill(lowered:HlLoweredFunction, answers:HlRequestAnswers, remap:HlRemap):Null<String> {
		var made = lowered.requests, count = made.length, requests = answers.keys;
		remap.start();
		for (index in 0...count) {
			var key = made.key(index), table = requests.table(key), before = made.answer(index, count);
			// A request answered with no entry (a field without narrow storage) names nothing the code uses.
			if (table != HlRequestKeys.CHECK && before >= 0 && !remap.note(table, before, answers.answer(key)))
				return describe(requests.request(key)) + ", which shared an index with another request";
		}
		return null;
	}

	/** `fn` with the indices `remap` gives it, as function `own`. */
	public static function rewritten(fn:HlFunction, own:Int, remap:HlRemap):HlFunction {
		var src = fn.packedDebugAssignments, dst:Null<Array<Int>> = null;
		if (src.length > 0) {
			dst = [];
			dst.resize(src.length);
			var at = 0;
			while (at < src.length) {
				dst[at] = index(remap, HlRequestKeys.STRINGS, src[at], "debug name");
				dst[at + 1] = src[at + 1];
				dst[at + 2] = src[at + 2];
				at += 3;
			}
		}
		return HlFunction.ofBody(index(remap, HlRequestKeys.TYPES, fn.type, "function type"), own,
			[for (register in fn.registers) index(remap, HlRequestKeys.TYPES, register, "register type")],
			rewriteBody(fn.body, remap), fn.debugLocations, null, dst, fn.inlineVariables).sharingAnchors(fn);
	}

	static function describe(request:HlSymbolRequest):String
		return switch request {
			case FieldSlot(owner, name, _): 'field $owner.$name moved';
			case MethodSlot(typeName, name, _): 'method $typeName.$name moved';
			case MethodSlotKnown(typeName, name, _): 'method slot of $typeName.$name changed';
			case FunctionRef(name, _): 'function $name is gone';
			case NativeStorage(type, _, _): "native storage of " + ValueText.of(type);
			default: 'request ${ValueText.of(request)} changed';
		};

	/** An index the function uses must be one of its requests: anything else would be moved by no one. */
	static function index(remap:HlRemap, table:Int, from:Int, what:String):Int {
		var to = remap.get(table, from);
		if (to < 0)
			throw new InternalError('HashLink link: $what index $from was not requested while the function was lowered');
		return to;
	}

	static function rewriteBody(body:HlBody, remap:HlRemap):HlBody
		return HlBody.remapTableRefs(body, true, (kind, value) -> switch kind {
			case HlBody.REF_INT: index(remap, HlRequestKeys.INTS, value, "integer constant");
			case HlBody.REF_FLOAT: index(remap, HlRequestKeys.FLOATS, value, "float constant");
			case HlBody.REF_STRING: index(remap, HlRequestKeys.STRINGS, value, "string");
			case HlBody.REF_TYPE: index(remap, HlRequestKeys.TYPES, value, "type");
			case HlBody.REF_GLOBAL: index(remap, HlRequestKeys.GLOBALS, value, "global");
			case HlBody.REF_FUNCTION: index(remap, HlRequestKeys.FUNCTIONS, value, "function");
			default: value;
		});
}
