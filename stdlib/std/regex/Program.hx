package std.regex;

import std.regex.PatternParser.AssertionKind;
import std.regex.PatternParser.PatternNode;
import std.text.Storage;

/** The threads at one position of the text, in priority order, each at most once per instruction. */
private class ThreadList {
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
	static inline final CODE_POINT = 0;
	static inline final ANY = 1;
	static inline final SET = 2;
	static inline final SPLIT = 3;
	static inline final JUMP = 4;
	static inline final SAVE = 5;
	static inline final ASSERT = 6;
	static inline final MATCH = 7;

	/** The most instructions a pattern may compile to. */
	static inline final MAX_INSTRUCTIONS = 100000;

	final operations:Array<Int> = [];
	final first:Array<Int> = [];
	final second:Array<Int> = [];
	final sets:Array<Array<Int>> = [];
	final negatedSets:Array<Bool> = [];

	/** Two capture slots per group, group 0 the whole match. */
	public final slotCount:Int;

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
		return program;
	}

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
			case Repetition(inner, min, max, greedy):
				for (_ in 0...min)
					compileNode(inner);
				if (max < 0) {
					var split = emit(SPLIT), body = operations.length;
					compileNode(inner);
					emit(JUMP, split);
					choose(split, body, operations.length, greedy);
				} else {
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
	}

	/** Points `split` at `repeat` and `leave`, the one taken first being `repeat` when `greedy`. */
	function choose(split:Int, repeat:Int, leave:Int, greedy:Bool):Void {
		first[split] = greedy ? repeat : leave;
		second[split] = greedy ? leave : repeat;
	}

	/**
		The capture slots of the first match in `text` that starts at `start` or later (exactly at `start` when `anchored`),
		as storage offsets, -1 for a group that took no part; null when there is none. With `toEnd`, only a match that ends
		where `text` does counts. Each search has its own threads, so a program is shared freely, across threads too.
	**/
	public function search(text:String, start:Int, anchored:Bool, toEnd:Bool):Null<Array<Int>> {
		var end = Storage.end(text), position = start, matched:Null<Array<Int>> = null;
		var clist = new ThreadList(operations.length),
			nlist = new ThreadList(operations.length),
			empty = [for (_ in 0...slotCount) -1],
			pending = new PendingThreads();
		while (true) {
			if (matched == null && (!anchored || position == start))
				addThread(clist, pending, 0, empty, text, position);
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
					matched = slots;
					break;
				}
				if (operation == CODE_POINT ? code == first[instruction] : operation == ANY ? code >= 0
					&& (code != 10 || first[instruction] == 1) : code >= 0 && inSet(first[instruction], code))
					addThread(nlist, pending, instruction + 1, slots, text, next);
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

	/**
		Adds the thread at `instruction` to `list`, following jumps, splits, saves and assertions at `position` until each
		branch reaches an instruction that reads a code point or matches, in priority order.
	**/
	function addThread(list:ThreadList, pending:PendingThreads, instruction:Int, slots:Array<Int>, text:String,
			position:Int):Void {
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
						if (!holds(first[at], text, position))
							break;
						at++;
					default:
						list.add(at, captures);
						break;
				}
			}
		}
	}

	function holds(kind:Int, text:String, position:Int):Bool {
		var end = Storage.end(text);
		return switch (cast kind:AssertionKind) {
			case TextStart: position == 0;
			case TextEnd: position == end;
			case LineStart: position == 0 || Storage.codePointAt(text, Storage.previous(text, position)) == 10;
			case LineEnd: position == end || Storage.codePointAt(text, position) == 10;
			case WordBoundary: wordBefore(text, position) != wordAt(text, position);
			case NotWordBoundary: wordBefore(text, position) == wordAt(text, position);
		}
	}

	static function wordBefore(text:String, position:Int):Bool
		return position > 0 && isWord(Storage.codePointAt(text, Storage.previous(text, position)));

	static function wordAt(text:String, position:Int):Bool
		return position < Storage.end(text) && isWord(Storage.codePointAt(text, position));

	static function isWord(code:Int):Bool
		return code >= "0".code && code <= "9".code || code >= "A".code && code <= "Z".code || code >= "a".code
			&& code <= "z".code || code == "_".code;

	function inSet(index:Int, code:Int):Bool {
		var ranges = sets[index], low = 0, high = (ranges.length >> 1) - 1, found = false;
		while (low <= high) {
			var middle = (low + high) >> 1;
			if (code < ranges[middle * 2])
				high = middle - 1;
			else if (code > ranges[middle * 2 + 1])
				low = middle + 1;
			else {
				found = true;
				break;
			}
		}
		return found != negatedSets[index];
	}
}

/** The branches `Program.addThread` has still to follow, kept for the whole search so they are allocated once. */
private class PendingThreads {
	public final instructions:Array<Int> = [];
	public final captures:Array<Array<Int>> = [];

	public function new() {}
}

private class ProgramTooLarge extends Exception {
	public function new()
		super("the pattern compiles to too many instructions");
}
