package std.regex;

import std.regex.PatternParser.AssertionKind;
import std.text.Storage;
import std.thread.Mutex;

/**
	A deterministic automaton over a `Program`, built as a search reaches its states, as RE2's is. A state is the ordered
	list of the program's threads at a position, before they follow their jumps, splits and assertions, and what the
	character already read was (the text's edge, a line feed, a word character); a step from it on a class of code points
	is computed once and kept, so a search reads each code point with one lookup instead of moving every thread.

	The threads keep their priority, and a match cuts the threads after it unless the automaton wants the longest match,
	so the end it finds is the end of the match a backtracking engine would find first. It finds no groups: a search runs
	it forward for where a match ends, backward over the reversed pattern for where it starts, and the Pike VM only over
	the match, for its groups. Its states are bounded: past the bound they are dropped and built again, and a search
	that drops them too often answers `GAVE_UP`, for the Pike VM to search instead.
**/
internal class Dfa {
	/** A search's answer when it finds no match. */
	public static inline final NONE = -1;

	/** A search's answer when the automaton is busy on another thread, or its states keep passing their bound. */
	public static inline final GAVE_UP = -2;

	/** In a state's threads: the thread that starts a match at each later position, until a match is found. */
	static inline final START = -1;

	static inline final EDGE = 1;
	static inline final NEWLINE = 2;
	static inline final WORD = 4;

	/** The most states an automaton keeps, when its classes are few. */
	static inline final MAX_STATES = 2000;

	/** The most steps (states times classes) it keeps: a pattern with many classes, as `\\p{L}` has, keeps fewer states. */
	static inline final MAX_STEPS = 1 << 20;

	/** The states this automaton keeps before it drops them: MAX_STATES, or fewer when its classes are many. */
	final maxStates:Int;
	/**
		A search whose states fill up while it reads less text than this (in storage units) for each, as RE2 judges,
		builds states faster than it uses them: it gives up for the Pike VM.
	**/
	static inline final MIN_READ_PER_STATE = 10;

	final program:Program;

	/** Whether a match keeps the threads after it, for the longest match; otherwise it cuts them. */
	final longest:Bool;

	/** Whether the automaton reads the text from its end towards its start. */
	final reverse:Bool;

	final lock = new Mutex();

	/** The lowest code point of each class, ascending: class `n` is `bounds[n]` up to `bounds[n + 1]`. */
	final bounds:Array<Int>;

	final asciiClasses:Array<Int>;

	/** A code point of each class, which every code point of it reads as. */
	final samples:Array<Int>;

	/** What reading a code point of each class tells an assertion: NEWLINE, WORD, or neither. */
	final classFlags:Array<Int>;

	/** The class of the text's edge, after its last code point or before its first. */
	final edgeClass:Int;

	final stride:Int;
	var keys:Map<String, Int> = [];
	var threads:Array<Array<Int>> = [];
	var sides:Array<Int> = [];

	/** Per state, whether its one thread is the one that starts a match, so a search may skip to the next start. */
	var waiting:Array<Bool> = [];

	/** The state a search starts in, by what comes before its start (or after its end, backward): -1 until built. */
	var entries:Array<Int> = [for (_ in 0...8) -1];

	/** Per state and class, the step: -1 until computed, else the next state times two, plus one when a match ends here. */
	var steps:Array<Int> = [];

	final marks:Array<Int>;
	var generation = 0;
	final expanded:Array<Int> = [];
	final stack:Array<Int> = [];

	public function new(program:Program, longest:Bool, reverse:Bool) {
		this.program = program;
		this.longest = longest;
		this.reverse = reverse;
		marks = [for (_ in 0...program.operations.length + 1) 0];
		var cuts = [
			0,
			10,
			11,
			"0".code,
			"9".code + 1,
			"A".code,
			"Z".code + 1,
			"_".code,
			"_".code + 1,
			"a".code,
			"z".code + 1
		];
		for (at in 0...program.operations.length)
			switch program.operations[at] {
				case Program.CODE_POINT:
					cuts.push(program.first[at]);
					cuts.push(program.first[at] + 1);
				case Program.SET:
					var ranges = program.sets[program.first[at]];
					for (index in 0...(ranges.length >> 1)) {
						cuts.push(ranges[index * 2]);
						cuts.push(ranges[index * 2 + 1] + 1);
					}
				default:
			}
		cuts.sort((left, right) -> left - right);
		bounds = [];
		for (cut in cuts)
			if (cut <= 0x10FFFF && (bounds.length == 0 || bounds[bounds.length - 1] != cut))
				bounds.push(cut);
		samples = bounds.copy();
		classFlags = [for (sample in samples) sample == 10 ? NEWLINE : isWord(sample) ? WORD : 0];
		edgeClass = bounds.length;
		stride = bounds.length + 1;
		var byBudget = (MAX_STEPS / stride).toInt();
		maxStates = byBudget < 16 ? 16 : byBudget > MAX_STATES ? MAX_STATES : byBudget;
		asciiClasses = [for (code in 0...128) search(code)];
	}

	/**
		Where the first match in `text` from `start` on ends, `text` ending at `end`; NONE or GAVE_UP. `anchored` keeps
		the match to `start`; `any` answers the first end found, which is enough to say whether there is a match.
	**/
	public function forward(text:String, start:Int, end:Int, anchored:Bool, any:Bool):Int {
		if (!lock.tryAcquire())
			return GAVE_UP;
		var answer = runForward(text, start, end, anchored, any);
		lock.release();
		return answer;
	}

	/** Where the longest match that ends at `end` and starts at `lowest` or later starts; NONE or GAVE_UP. */
	public function backward(text:String, end:Int, lowest:Int, textEnd:Int):Int {
		if (!lock.tryAcquire())
			return GAVE_UP;
		var answer = runBackward(text, end, lowest, textEnd);
		lock.release();
		return answer;
	}

	/** The state a search starts in, with `side` before its start; a search is anchored or not for an automaton's life. */
	function entry(anchored:Bool, side:Int):Int {
		var known = entries[side];
		return known >= 0 ? known : entries[side] = intern(anchored ? [0] : [START], side);
	}

	function sideBefore(text:String, position:Int):Int
		return position == 0 ? EDGE : classFlags[classOf(Storage.codePointAt(text, Storage.previous(text, position)))];

	function runForward(text:String, start:Int, end:Int, anchored:Bool, any:Bool):Int {
		var position = start, matched = NONE, filledFrom = start;
		var state = entry(anchored, sideBefore(text, start)), prefilter = !anchored && program.hasPrefilter();
		while (true) {
			// With only the starting thread left, a match can start no sooner than where the program's prefilter says.
			if (prefilter && waiting[state] && position < end) {
				var next = program.nextStart(text, position, end);
				if (next < 0)
					return matched;
				if (next != position) {
					position = next;
					state = entry(false, sideBefore(text, position));
				}
			}
			if (threads.length >= maxStates) {
				if (position - filledFrom < MIN_READ_PER_STATE * maxStates)
					return GAVE_UP;
				filledFrom = position;
				var kept = threads[state], side = sides[state];
				clear();
				state = intern(kept, side);
			}
			if (position >= end) {
				var last = stepOf(state, edgeClass);
				return (last & 1) != 0 ? position : matched;
			}
			var code = Storage.codePointAt(text, position), step = stepOf(state, classOf(code));
			if ((step & 1) != 0) {
				matched = position;
				if (any)
					return matched;
			}
			state = step >> 1;
			if (threads[state].length == 0)
				return matched;
			position += Storage.width(code);
		}
	}

	function runBackward(text:String, end:Int, lowest:Int, textEnd:Int):Int {
		var position = end, matched = NONE, filledFrom = end;
		var state = entry(true, end >= textEnd ? EDGE : classFlags[classOf(Storage.codePointAt(text, end))]);
		while (true) {
			if (threads.length >= maxStates) {
				if (filledFrom - position < MIN_READ_PER_STATE * maxStates)
					return GAVE_UP;
				filledFrom = position;
				var kept = threads[state], side = sides[state];
				clear();
				state = intern(kept, side);
			}
			var previous = position > 0 ? Storage.previous(text, position) : 0,
				cls = position > 0 ? classOf(Storage.codePointAt(text, previous)) : edgeClass;
			var step = stepOf(state, cls);
			if ((step & 1) != 0)
				matched = position;
			if (position <= lowest)
				return matched;
			state = step >> 1;
			if (threads[state].length == 0)
				return matched;
			position = previous;
		}
	}

	function clear():Void {
		keys = [];
		threads = [];
		sides = [];
		waiting = [];
		steps = [];
		entries = [for (_ in 0...8) -1];
	}

	function intern(list:Array<Int>, side:Int):Int {
		var key = side + ":" + list.join(","), known = keys.get(key);
		if (known != null)
			return known;
		var id = threads.length;
		keys.set(key, id);
		threads.push(list);
		sides.push(side);
		waiting.push(list.length == 1 && list[0] == START);
		for (_ in 0...stride)
			steps.push(-1);
		return id;
	}

	/** The step from `state` on a code point of class `cls`, computed the first time. */
	function stepOf(state:Int, cls:Int):Int {
		var known = steps[state * stride + cls];
		if (known >= 0)
			return known;
		var read = cls == edgeClass ? EDGE : classFlags[cls], side = sides[state];
		var left = reverse ? read : side, right = reverse ? side : read, matched = false;
		generation++;
		expanded.truncate(0);
		for (thread in threads[state]) {
			if (thread == START) {
				if (follow(0, left, right)) {
					matched = true;
					break;
				}
				expanded.push(START);
			} else if (follow(thread, left, right)) {
				matched = true;
				if (!longest)
					break;
			}
		}
		var next:Array<Int> = [];
		if (cls != edgeClass) {
			generation++;
			var sample = samples[cls];
			for (thread in expanded)
				if (thread == START)
					next.push(START);
				else if (reads(thread, sample) && mark(thread + 1))
					next.push(thread + 1);
		}
		var step = intern(next, read) * 2 + (matched ? 1 : 0);
		steps[state * stride + cls] = step;
		return step;
	}

	/**
		Follows the thread at `instruction` through jumps, splits, saves and assertions, in priority order, adding each
		instruction that reads a code point to `expanded`; answers whether it reaches a match, where a match that cuts
		stops it.
	**/
	function follow(instruction:Int, left:Int, right:Int):Bool {
		var operations = program.operations, first = program.first, second = program.second, matched = false;
		stack.truncate(0);
		stack.push(instruction);
		while (stack.length > 0) {
			var at = stack.pop() ?? 0;
			while (mark(at)) {
				var operation = operations[at];
				if (operation == Program.JUMP)
					at = first[at];
				else if (operation == Program.SPLIT) {
					stack.push(second[at]);
					at = first[at];
				} else if (operation == Program.SAVE)
					at++;
				else if (operation == Program.ASSERT) {
					if (!holds(first[at], left, right))
						break;
					at++;
				} else if (operation == Program.MATCH) {
					if (!longest)
						return true;
					matched = true;
					break;
				} else {
					expanded.push(at);
					break;
				}
			}
		}
		return matched;
	}

	inline function mark(instruction:Int):Bool {
		if (marks[instruction] == generation)
			return false;
		marks[instruction] = generation;
		return true;
	}

	function reads(instruction:Int, code:Int):Bool
		return switch program.operations[instruction] {
			case Program.CODE_POINT: code == program.first[instruction];
			case Program.ANY: code != 10 || program.first[instruction] == 1;
			case _: program.inSet(program.first[instruction], code);
		}

	static function holds(kind:Int, left:Int, right:Int):Bool
		return switch (cast kind:AssertionKind) {
			case TextStart: (left & EDGE) != 0;
			case TextEnd: (right & EDGE) != 0;
			case LineStart: (left & (EDGE | NEWLINE)) != 0;
			case LineEnd: (right & (EDGE | NEWLINE)) != 0;
			case WordBoundary: ((left & WORD) != 0) != ((right & WORD) != 0);
			case NotWordBoundary: ((left & WORD) != 0) == ((right & WORD) != 0);
		}

	inline function classOf(code:Int):Int
		return code < 128 ? asciiClasses[code] : search(code);

	function search(code:Int):Int {
		var low = 0, high = bounds.length - 1;
		while (low < high) {
			var middle = (low + high + 1) >> 1;
			if (bounds[middle] <= code)
				low = middle;
			else
				high = middle - 1;
		}
		return low;
	}

	static function isWord(code:Int):Bool
		return code >= "0".code && code <= "9".code || code >= "A".code && code <= "Z".code || code >= "a".code
			&& code <= "z".code || code == "_".code;
}
