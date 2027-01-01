package compiler.backend.hl;

import compiler.backend.hl.HlFunction.HlDebugLocation;

/** One inline frame of a function: the function inlined, where it was called, and the frame the call was in. */
typedef HlInlineFrame = {
	/** The index of the frame of the function the call is in, plus one; 0 when the call is in the function itself. */
	final parent:Int;

	/** The `IrSymbol` id of the inlined function's name. */
	final name:Int;

	/** The call, which may name no place in source (`HlDebugLocation.located`). */
	final call:HlDebugLocation;
}

/**
 * Reusable flat collector for the inline frames of one module or section (ADR 0026, decision 4), in the positions each
 * function's opcodes are written at (`HlWriter.layoutBody`). Packs every function's frames, opcode ranges and inline variables
 * into flat integer arrays reused across sections so section encoding allocates no per-frame strings, structs or maps.
 */
class HlInlineFrames {
	/** The integers per frame of `frames`: `parent`, `name` (`IrSymbol` id), and `call` (`HlDebugLocation` id). */
	public static inline final FRAME_STRIDE = 3;

	/** The integers per run of `ranges`: the first opcode, how many, and the index of the innermost frame. */
	public static inline final RANGE_STRIDE = 3;

	/** The integers per variable of `variables`: its frame's index, its name's `IrSymbol` id, its register, and the opcode that sets it plus one (0: set on entry). */
	public static inline final VARIABLE_STRIDE = 4;

	/** Per function with inline frames: its function index and the `[start, count)` slice in `frames`, `ranges`, `variables`. */
	public final groupIndices:Array<Int> = [];

	public final groupFrameStarts:Array<Int> = [];
	public final groupFrameCounts:Array<Int> = [];
	public final groupRangeStarts:Array<Int> = [];
	public final groupRangeCounts:Array<Int> = [];
	public final groupVarStarts:Array<Int> = [];
	public final groupVarCounts:Array<Int> = [];

	public final frames:Array<Int> = [];
	public final ranges:Array<Int> = [];
	public final variables:Array<Int> = [];

	/** Scratch per-function dedup tables, cleared on each function with inline frames. */
	final byLocation:Map<Int, Int> = [];

	final frameBuckets:Map<Int, Int> = [];
	final frameNext:Array<Int> = [];

	public function new() {}

	public function reset():Void {
		groupIndices.truncate(0);
		groupFrameStarts.truncate(0);
		groupFrameCounts.truncate(0);
		groupRangeStarts.truncate(0);
		groupRangeCounts.truncate(0);
		groupVarStarts.truncate(0);
		groupVarCounts.truncate(0);
		frames.truncate(0);
		ranges.truncate(0);
		variables.truncate(0);
	}

	public inline function groupCount():Int
		return groupIndices.length;

	/**
	 * Collects the inline frames of the function `index`, whose opcodes have `locations` and are written at `positions`
	 * (`HlWriter.layoutBody`), with the variables `inlineVariables` (`HlFunction.inlineVariables`). Does nothing when the
	 * function has no inlined opcodes and no inline variables.
	 */
	public function collect(index:Int, locations:std.collections.ReadonlyArray<HlDebugLocation>,
			inlineVariables:std.collections.ReadonlyArray<Int>, positions:Array<Int>):Void {
		var frameStart = frames.length, rangeStart = ranges.length, varStart = variables.length;
		var started = false;
		var run = -1, from = 0, previous = -1, frame = -1;
		for (opcode in 0...locations.length) {
			if (positions[opcode + 1] == positions[opcode])
				continue;
			var location = locations[opcode];
			if (location.toInt() != previous) {
				previous = location.toInt();
				frame = -1;
				if (location.isInlined()) {
					if (!started) {
						started = true;
						byLocation.clear();
						frameBuckets.clear();
						frameNext.truncate(0);
					}
					frame = frameOf(location, frameStart);
				}
			}
			if (frame != run) {
				if (run >= 0) {
					ranges.push(from);
					ranges.push(positions[opcode] - from);
					ranges.push(run);
				}
				run = frame;
				from = positions[opcode];
			}
		}
		if (run >= 0) {
			ranges.push(from);
			ranges.push(positions[locations.length] - from);
			ranges.push(run);
		}
		var at = 0;
		while (at < inlineVariables.length) {
			if (!started) {
				started = true;
				byLocation.clear();
				frameBuckets.clear();
				frameNext.truncate(0);
			}
			var marker = HlDebugLocation.fromInt(inlineVariables[at]), position = inlineVariables[at + 3];
			variables.push(frameOf(marker, frameStart));
			variables.push(inlineVariables[at + 1]);
			variables.push(inlineVariables[at + 2]);
			variables.push(position < 0 ? 0 : positions[position] + 1);
			at += HlFunction.INLINE_VARIABLE_STRIDE;
		}
		if (!started)
			return;
		groupIndices.push(index);
		groupFrameStarts.push(frameStart);
		groupFrameCounts.push(Math.trunc((frames.length - frameStart) / FRAME_STRIDE));
		groupRangeStarts.push(rangeStart);
		groupRangeCounts.push(Math.trunc((ranges.length - rangeStart) / RANGE_STRIDE));
		groupVarStarts.push(varStart);
		groupVarCounts.push(Math.trunc((variables.length - varStart) / VARIABLE_STRIDE));
	}

	/** The index of the innermost frame of `location` within the current function, adding it and its parents when new. */
	function frameOf(location:HlDebugLocation, frameStart:Int):Int {
		var locId = location.toInt();
		var found = byLocation.get(locId);
		if (found != null)
			return found;
		var call = location.inlinedAt(),
			name = location.inlinedFunction(),
			parent = call.isInlined() ? frameOf(call, frameStart) + 1 : 0;
		var hash = parent * 31 + name;
		if (call.located) {
			hash = (hash * 31 + call.anchor) * 31 + call.start;
			hash = (hash * 31 + call.end) * 31 + call.line;
			hash = (hash * 31 + call.column) * 31 + call.endLine;
			hash = hash * 31 + call.endColumn;
		}
		var candidate = frameBuckets.get(hash);
		while (candidate != null) {
			var at = frameStart + candidate * FRAME_STRIDE;
			if (frames[at] == parent && frames[at + 1] == name
				&& sameCall(HlDebugLocation.fromInt(frames[at + 2]), call)) {
				byLocation.set(locId, candidate);
				return candidate;
			}
			var next = frameNext[candidate];
			candidate = next < 0 ? null : next;
		}
		var index = Math.trunc((frames.length - frameStart) / FRAME_STRIDE);
		var head = frameBuckets.get(hash);
		frameNext.push(head == null ? -1 : head);
		frameBuckets.set(hash, index);
		frames.push(parent);
		frames.push(name);
		frames.push(call.toInt());
		byLocation.set(locId, index);
		return index;
	}

	static inline function sameCall(a:HlDebugLocation, b:HlDebugLocation):Bool {
		if (a == b)
			return true;
		if (a.located != b.located)
			return false;
		if (!a.located)
			return true;
		return a.anchor == b.anchor && a.start == b.start && a.end == b.end && a.line == b.line
			&& a.column == b.column && a.endLine == b.endLine && a.endColumn == b.endColumn;
	}
}
