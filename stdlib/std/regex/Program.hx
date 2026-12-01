package std.regex;

import std.regex.PatternParser.AssertionKind;
import std.regex.PatternParser.PatternNode;
import std.text.Storage;
import std.text.StringBuilder;

/** The threads at one position of the text, in priority order, each at most once per instruction. */
internal class ThreadList {
	public final instructions:Array<Int> = [];
	public final captures:Array<Array<Int>> = [];
	public var count = 0;

	/** The generation each instruction was last added in; an instruction is on the list when it equals `generation`. */
	final marks:Array<Int>;

	var generation = 1;

	public function new(size:Int)
		marks = [for (_ in 0...size) 0];

	public function clear():Void {
		count = 0;
		generation++;
	}

	/** Marks `instruction` as on the list, answering whether it was not already. */
	public inline function mark(instruction:Int):Bool {
		if (marks[instruction] == generation)
			return false;
		marks[instruction] = generation;
		return true;
	}

	public function add(instruction:Int, slots:Array<Int>):Void {
		if (count == instructions.length) {
			instructions.push(instruction);
			captures.push(slots);
		} else {
			instructions[count] = instruction;
			captures[count] = slots;
		}
		count++;
	}
}

/**
	A pattern compiled to instructions for a Pike VM, which runs every thread of the pattern in step over the text, so a
	search takes time proportional to the text times the pattern, whatever either is, and never backtracks. A thread's
	priority follows the pattern's order of preference (greedy before lazy, left alternative before right), so the match is
	the one a backtracking engine would find first.
**/
internal class Program {
	internal static inline final CODE_POINT = 0;
	internal static inline final ANY = 1;
	internal static inline final SET = 2;
	internal static inline final SPLIT = 3;
	internal static inline final JUMP = 4;
	internal static inline final SAVE = 5;
	internal static inline final ASSERT = 6;
	internal static inline final MATCH = 7;

	/** The most instructions a pattern may compile to. */
	static inline final MAX_INSTRUCTIONS = 100000;

	internal final operations:Array<Int> = [];
	internal final first:Array<Int> = [];
	internal final second:Array<Int> = [];
	internal final sets:Array<Array<Int>> = [];
	final negatedSets:Array<Bool> = [];

	/** Two capture slots per group, group 0 the whole match. */
	public final slotCount:Int;

	/** A literal every match starts with, found by a text search; null when the pattern has none. */
	var startLiteral:Null<String> = null;

	/** The code points a match can start with, as sorted ranges; null when any can, or a match can be empty. */
	var startRanges:Null<Array<Int>> = null;

	function new(groups:Int)
		slotCount = (groups + 1) * 2;

	/** `node`, with `groups` capturing groups, as a program; null when it would pass the limit of instructions. */
	public static function compile(node:PatternNode, groups:Int):Null<Program> {
		var program = new Program(groups);
		try {
			program.emit(SAVE, 0);
			program.compileNode(node);
			program.emit(SAVE, 1);
			program.emit(MATCH);
		} catch (_:ProgramTooLarge) {
			return null;
		}
		program.findStart();
		return program;
	}

	/**
		`node` read from its end to its start, as a program that matches a text's reverse, for `Dfa` to find where a match
		that ends at a known place starts; without groups. Null when it would pass the limit of instructions.
	**/
	public static function compileReversed(node:PatternNode):Null<Program> {
		var program = new Program(0);
		try {
			program.compileNode(reversed(node));
			program.emit(MATCH);
		} catch (_:ProgramTooLarge) {
			return null;
		}
		return program;
	}

	/** `node` with each sequence in it the other way round; an assertion keeps its meaning at the same place. */
	static function reversed(node:PatternNode):PatternNode
		return switch node {
			case Sequence(nodes): Sequence([for (index in 0...nodes.length) reversed(nodes[nodes.length - 1 - index])]);
			case Group(inner, _): reversed(inner);
			case Alternation(branches): Alternation([for (branch in branches) reversed(branch)]);
			case Repetition(inner, min, max, greedy): Repetition(reversed(inner), min, max, greedy);
			case _: node;
		}

	/** Whether a search can skip to where a match can start: the program has a literal prefix or a set of first code points. */
	internal function hasPrefilter():Bool
		return startLiteral != null || startRanges != null;

	/**
		What every match starts with, so a search can skip the positions where none can start: the code points the one
		path from the start reads before it branches, or else every code point the first step of any path can read.
	**/
	function findStart():Void {
		var literal = new StringBuilder(), at = 0;
		while (at < operations.length) {
			var operation = operations[at];
			if (operation == SAVE || operation == ASSERT)
				at++;
			// NUL ends the literal: a HashLink string cannot hold it.
			else if (operation == CODE_POINT && first[at] > 0 && first[at] < 0xD800) {
				literal.append(String.fromCharCode(first[at]));
				at++;
			} else
				break;
		}
		if (literal.length > 0) {
			startLiteral = literal.toString();
			return;
		}
		var ranges:Array<Int> = [], seen = [for (_ in 0...operations.length) false], pending = [0];
		while (pending.length > 0) {
			var at:Int = pending.pop() ?? 0;
			if (seen[at])
				continue;
			seen[at] = true;
			switch operations[at] {
				case SAVE | ASSERT:
					pending.push(at + 1);
				case JUMP:
					pending.push(first[at]);
				case SPLIT:
					pending.push(first[at]);
					pending.push(second[at]);
				case CODE_POINT:
					ranges.push(first[at]);
					ranges.push(first[at]);
				case SET if (!negatedSets[first[at]]):
					for (bound in sets[first[at]])
						ranges.push(bound);
				// Any code point, all but a few, or the empty match: a match can start anywhere.
				default:
					return;
			}
		}
		startRanges = merged(ranges);
	}

	static function merged(ranges:Array<Int>):Array<Int> {
		var pairs = [for (index in 0...(ranges.length >> 1)) {low: ranges[index * 2], high: ranges[index * 2 + 1]}];
		pairs.sort((left, right) -> left.low - right.low);
		var result:Array<Int> = [];
		for (pair in pairs)
			if (result.length > 0 && pair.low <= result[result.length - 1] + 1) {
				if (pair.high > result[result.length - 1])
					result[result.length - 1] = pair.high;
			} else {
				result.push(pair.low);
				result.push(pair.high);
			}
		return result;
	}

	/** Threads for searches with this program, one at a time; a call that searches again and again keeps them. */
	public function threads():SearchThreads
		return new SearchThreads(operations.length, slotCount);

	function emit(operation:Int, a:Int = 0, b:Int = 0):Int {
		if (operations.length >= MAX_INSTRUCTIONS)
			throw new ProgramTooLarge();
		operations.push(operation);
		first.push(a);
		second.push(b);
		return operations.length - 1;
	}

	function compileNode(node:PatternNode):Void {
		switch node {
			case Empty:
			case Literal(code):
				emit(CODE_POINT, code);
			case AnyCodePoint(dotAll):
				emit(ANY, dotAll ? 1 : 0);
			case CodePointSet(ranges, negated):
				sets.push(ranges);
				negatedSets.push(negated);
				emit(SET, sets.length - 1);
			case Assertion(kind):
				emit(ASSERT, kind);
			case Group(inner, index):
				emit(SAVE, index * 2);
				compileNode(inner);
				emit(SAVE, index * 2 + 1);
			case Sequence(nodes):
				for (part in nodes)
					compileNode(part);
			case Alternation(branches):
				var jumps:Array<Int> = [];
				for (index in 0...branches.length) {
					if (index < branches.length - 1) {
						var split = emit(SPLIT);
						first[split] = operations.length;
						compileNode(branches[index]);
						jumps.push(emit(JUMP));
						second[split] = operations.length;
					} else
						compileNode(branches[index]);
				}
				for (jump in jumps)
					first[jump] = operations.length;
			case Repetition(inner, min, max, greedy) if (max < 0):
				// `x+` is one body with a split back to it, and `x*` is `(x+)?`, as RE2 compiles them: an iteration that
				// matches nothing reaches the split after the body, whose way back is taken already, and leaves the loop,
				// as Perl does, before a less preferred branch of the body can go on.
				for (_ in 1...min)
					compileNode(inner);
				var enter = min == 0 ? emit(SPLIT) : -1, body = operations.length;
				compileNode(inner);
				var loop = emit(SPLIT);
				choose(loop, body, operations.length, greedy);
				if (enter >= 0)
					choose(enter, body, operations.length, greedy);
			case Repetition(inner, min, max, greedy):
				for (_ in 0...min)
					compileNode(inner);
				var splits:Array<Int> = [];
				for (_ in min...max) {
					var split = emit(SPLIT);
					splits.push(split);
					first[split] = operations.length;
					compileNode(inner);
				}
				for (split in splits)
					choose(split, first[split], operations.length, greedy);
		}
	}

	/** Points `split` at `repeat` and `leave`, the one taken first being `repeat` when `greedy`. */
	function choose(split:Int, repeat:Int, leave:Int, greedy:Bool):Void {
		first[split] = greedy ? repeat : leave;
		second[split] = greedy ? leave : repeat;
	}

	/**
		The capture slots of the first match in `text` that starts at `start` or later (exactly at `start` when `anchored`),
		as storage offsets, -1 for a group that took no part; null when there is none. The text ends at `end` for the search,
		its anchors and its word boundaries alike. With `toEnd`, only a match that ends at `end` counts. With `any`, the
		first match found is answered, whichever the pattern prefers, which is enough to say whether there is one. The
		threads are `threads`, which no other search may be using.
	**/
	public function search(threads:SearchThreads, text:String, start:Int, end:Int, anchored:Bool, toEnd:Bool,
			any:Bool):Null<Array<Int>> {
		var position = start, matched:Null<Array<Int>> = null;
		var clist = threads.current, nlist = threads.next, pending = threads.pending;
		clist.clear();
		while (true) {
			if (matched == null && (!anchored || position == start)) {
				// With no thread running, the next one may as well start where a match can.
				if (clist.count == 0 && !anchored) {
					position = nextStart(text, position, end);
					if (position < 0)
						break;
				}
				addThread(clist, pending, 0, threads.empty, text, position, end);
			}
			// With no thread left, the search is over once a match is found or no new thread may start.
			if (clist.count == 0 && (matched != null || anchored))
				break;
			var code = position < end ? Storage.codePointAt(text, position) : -1,
				next = position < end ? Storage.next(text, position) : position;
			nlist.clear();
			for (index in 0...clist.count) {
				var instruction = clist.instructions[index],
					slots = clist.captures[index],
					operation = operations[instruction];
				// A match cuts the threads after it, which the pattern prefers less.
				if (operation == MATCH) {
					if (toEnd && position < end)
						continue;
					if (any)
						return slots;
					matched = slots;
					break;
				}
				if (operation == CODE_POINT ? code == first[instruction] : operation == ANY ? code >= 0
					&& (code != 10 || first[instruction] == 1) : code >= 0 && inSet(first[instruction], code))
					addThread(nlist, pending, instruction + 1, slots, text, next, end);
			}
			if (position >= end)
				break;
			position = next;
			var swap = clist;
			clist = nlist;
			nlist = swap;
		}
		return matched;
	}

	/** The first position at `position` or after it where a match can start; -1 when there is none. */
	internal function nextStart(text:String, position:Int, end:Int):Int {
		var literal = startLiteral, ranges = startRanges;
		if (literal != null) {
			var found = Storage.find(text, literal, position);
			return found < 0 || found + Storage.end(literal) > end ? -1 : found;
		}
		if (ranges == null)
			return position;
		var at = position;
		while (at < end) {
			if (inRanges(ranges, Storage.codePointAt(text, at)))
				return at;
			at = Storage.next(text, at);
		}
		return -1;
	}

	/**
		Adds the thread at `instruction` to `list`, following jumps, splits, saves and assertions at `position` until each
		branch reaches an instruction that reads a code point or matches, in priority order.
	**/
	function addThread(list:ThreadList, pending:PendingThreads, instruction:Int, slots:Array<Int>, text:String,
			position:Int, end:Int):Void {
		var pendingInstructions = pending.instructions, pendingCaptures = pending.captures, depth = 1;
		if (pendingInstructions.length == 0) {
			pendingInstructions.push(instruction);
			pendingCaptures.push(slots);
		} else {
			pendingInstructions[0] = instruction;
			pendingCaptures[0] = slots;
		}
		while (depth > 0) {
			depth--;
			var at = pendingInstructions[depth], captures = pendingCaptures[depth];
			while (list.mark(at)) {
				switch operations[at] {
					case JUMP:
						at = first[at];
					case SPLIT:
						if (depth == pendingInstructions.length) {
							pendingInstructions.push(second[at]);
							pendingCaptures.push(captures);
						} else {
							pendingInstructions[depth] = second[at];
							pendingCaptures[depth] = captures;
						}
						depth++;
						at = first[at];
					case SAVE:
						captures = captures.copy();
						captures[first[at]] = position;
						at++;
					case ASSERT:
						if (!holds(first[at], text, position, end))
							break;
						at++;
					default:
						list.add(at, captures);
						break;
				}
			}
		}
	}

	static function holds(kind:Int, text:String, position:Int, end:Int):Bool
		return switch (cast kind:AssertionKind) {
			case TextStart: position == 0;
			case TextEnd: position == end;
			case LineStart: position == 0 || Storage.codePointAt(text, Storage.previous(text, position)) == 10;
			case LineEnd: position == end || Storage.codePointAt(text, position) == 10;
			case WordBoundary: wordBefore(text, position) != wordAt(text, position, end);
			case NotWordBoundary: wordBefore(text, position) == wordAt(text, position, end);
		}

	static function wordBefore(text:String, position:Int):Bool
		return position > 0 && isWord(Storage.codePointAt(text, Storage.previous(text, position)));

	static function wordAt(text:String, position:Int, end:Int):Bool
		return position < end && isWord(Storage.codePointAt(text, position));

	static function isWord(code:Int):Bool
		return code >= "0".code && code <= "9".code || code >= "A".code && code <= "Z".code || code >= "a".code
			&& code <= "z".code || code == "_".code;

	internal function inSet(index:Int, code:Int):Bool
		return inRanges(sets[index], code) != negatedSets[index];

	static function inRanges(ranges:Array<Int>, code:Int):Bool {
		var low = 0, high = (ranges.length >> 1) - 1;
		while (low <= high) {
			var middle = (low + high) >> 1;
			if (code < ranges[middle * 2])
				high = middle - 1;
			else if (code > ranges[middle * 2 + 1])
				low = middle + 1;
			else
				return true;
		}
		return false;
	}
}

/** The threads of one search at a time, kept by a call that searches again and again, as `Regex.findAll` does. */
internal class SearchThreads {
	public final current:ThreadList;
	public final next:ThreadList;
	public final pending = new PendingThreads();

	/** The captures a thread starts with: no group has taken part. A save copies them before it writes. */
	public final empty:Array<Int>;

	public function new(instructions:Int, slots:Int) {
		current = new ThreadList(instructions);
		next = new ThreadList(instructions);
		empty = [for (_ in 0...slots) -1];
	}
}

/** The branches `Program.addThread` has still to follow, kept for the whole search so they are allocated once. */
internal class PendingThreads {
	public final instructions:Array<Int> = [];
	public final captures:Array<Array<Int>> = [];

	public function new() {}
}

private class ProgramTooLarge extends Exception {
	public function new()
		super("the pattern compiles to too many instructions");
}
