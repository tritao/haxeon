package std.regex;

import std.text.Storage;
import std.text.TextIndex;

/** Where a `Regex` matched in a text, and what its groups captured. */
class Match {
	/** The text that was searched. */
	public final text:String;

	/** Where the match starts in `text`. */
	public final start:TextIndex;

	/** Where the match ends in `text`; `start` for an empty match. */
	public final end:TextIndex;

	final slots:Array<Int>;
	final names:Map<String, Int>;

	internal function new(text:String, slots:Array<Int>, names:Map<String, Int>) {
		this.text = text;
		this.slots = slots;
		this.names = names;
		start = new TextIndex(slots[0]);
		end = new TextIndex(slots[1]);
	}

	/** The text matched. */
	public function value():String
		return Storage.slice(text, slots[0], slots[1]);

	/** How many capturing groups the pattern has; a group's number runs from 1 to this. */
	public function groupCount():Int
		return (slots.length >> 1) - 1;

	/**
		The text group `number` captured (0 is the whole match); null when the group took no part in the match. A number
		outside the pattern's groups is a misuse: it throws.
	**/
	public function group(number:Int):Null<String> {
		checkGroup(number);
		return slots[number * 2] < 0 ? null : Storage.slice(text, slots[number * 2], slots[number * 2 + 1]);
	}

	/** The text the group named `name`, `(?<name>...)`, captured; null when it took no part. An unknown name throws. */
	public function named(name:String):Null<String>
		return group(numberOf(name));

	/** Where group `number` starts in `text`; null when it took no part in the match. */
	public function groupStart(number:Int):Null<TextIndex> {
		checkGroup(number);
		return slots[number * 2] < 0 ? null : new TextIndex(slots[number * 2]);
	}

	/** Where group `number` ends in `text`; null when it took no part in the match. */
	public function groupEnd(number:Int):Null<TextIndex> {
		checkGroup(number);
		return slots[number * 2] < 0 ? null : new TextIndex(slots[number * 2 + 1]);
	}

	/** The number of the group named `name`; an unknown name throws. */
	internal function numberOf(name:String):Int {
		var number = names.get(name);
		if (number == null)
			throw new Exception('Match: the pattern has no group named "$name"');
		return number;
	}

	/** The storage offset where group `number` starts, -1 when it took no part. */
	internal function startOffset(number:Int):Int
		return slots[number * 2];

	/** The storage offset where group `number` ends, -1 when it took no part. */
	internal function endOffset(number:Int):Int
		return slots[number * 2 + 1];

	function checkGroup(number:Int):Void {
		if (number < 0 || number > groupCount())
			throw new Exception('Match: the pattern has no group $number');
	}
}
