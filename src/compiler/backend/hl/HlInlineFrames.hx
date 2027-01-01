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
 * The inline frames of one function (ADR 0026, decision 4), in the positions its opcodes are written at: its frames, each after
 * the frame its call is in; the runs of opcodes by their innermost frame; and the variables of the inlined functions.
 */
class HlInlineFrames {
	/** The integers per run of `ranges`: the first opcode, how many, and the index of the innermost frame. */
	public static inline final RANGE_STRIDE = 3;

	/** The integers per variable of `variables`: its frame's index, its name's `IrSymbol` id, its register, and the opcode that sets it plus one (0: set on entry). */
	public static inline final VARIABLE_STRIDE = 4;

	/** The function's index, as its opcode spans name it. */
	public final index:Int;

	public final frames:Array<HlInlineFrame> = [];
	public final ranges:Array<Int> = [];
	public final variables:Array<Int> = [];

	/** By a call's fields, its frame's index. */
	final known:Map<String, Int> = [];

	/** By location, the index of its innermost frame. */
	final byLocation:Map<Int, Int> = [];

	function new(index:Int)
		this.index = index;

	/**
	 * The inline frames of the function `index`, whose opcodes have `locations` and are written at `positions`
	 * (`HlWriter.layoutBody`), with the variables `variables` (`HlFunction.inlineVariables`); null when it has none.
	 */
	public static function of(index:Int, locations:std.collections.ReadonlyArray<HlDebugLocation>,
			variables:std.collections.ReadonlyArray<Int>, positions:Array<Int>):Null<HlInlineFrames> {
		var result:Null<HlInlineFrames> = null;
		var run = -1, from = 0, previous = -1, frame = -1;
		for (opcode in 0...locations.length) {
			if (positions[opcode + 1] == positions[opcode])
				continue;
			var location = locations[opcode];
			if (location.toInt() != previous) {
				previous = location.toInt();
				frame = -1;
				if (location.isInlined()) {
					var made = result;
					if (made == null)
						result = made = new HlInlineFrames(index);
					frame = made.frameOf(location);
				}
			}
			if (frame != run) {
				if (run >= 0)
					addRange(cast result, from, positions[opcode], run);
				run = frame;
				from = positions[opcode];
			}
		}
		if (run >= 0)
			addRange(cast result, from, positions[locations.length], run);
		var at = 0;
		while (at < variables.length) {
			var marker = HlDebugLocation.fromInt(variables[at]), position = variables[at + 3];
			var made = result;
			if (made == null)
				result = made = new HlInlineFrames(index);
			made.variables.push(made.frameOf(marker));
			made.variables.push(variables[at + 1]);
			made.variables.push(variables[at + 2]);
			made.variables.push(position < 0 ? 0 : positions[position] + 1);
			at += HlFunction.INLINE_VARIABLE_STRIDE;
		}
		return result;
	}

	static function addRange(frames:HlInlineFrames, from:Int, to:Int, frame:Int):Void {
		frames.ranges.push(from);
		frames.ranges.push(to - from);
		frames.ranges.push(frame);
	}

	/** The index of the innermost frame of `location`, which is inlined, adding it and the frames around it when new. */
	function frameOf(location:HlDebugLocation):Int {
		var found = byLocation.get(location.toInt());
		if (found != null)
			return found;
		var call = location.inlinedAt(),
			name = location.inlinedFunction(),
			parent = call.isInlined() ? frameOf(call) + 1 : 0;
		var text = '$parent:$name';
		if (call.located)
			for (field in [call.anchor, call.start, call.end, call.line, call.column, call.endLine, call.endColumn])
				text += ':$field';
		var index = known.get(text);
		if (index == null) {
			index = frames.length;
			known.set(text, index);
			frames.push({parent: parent, name: name, call: call});
		}
		byLocation.set(location.toInt(), index);
		return index;
	}
}
