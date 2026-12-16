package std.text.unicode;

import std.text.StringBuilder;
import std.text.unicode.Tables;

/**
	The Unicode properties std.text and std.regex read, from `Tables`: each table is decoded the first time it is read, and
	a program carries only the tables its calls reach. Code points are Unicode scalars, 0 to 0x10FFFF.
**/
@:threadSafe
internal class Unicode {
	static final lock = new std.thread.Mutex();
	static var categoryTable:Null<RunTable> = null;
	static var scriptTable:Null<RunTable> = null;
	static var scriptNameIndex:Null<Map<String, Int>> = null;
	static var graphemeTable:Null<RunTable> = null;
	static var casedSet:Null<RangeSet> = null;
	static var caseIgnorableSet:Null<RangeSet> = null;
	static var lowerTable:Null<MappingTable> = null;
	static var upperTable:Null<MappingTable> = null;
	static var foldTable:Null<MappingTable> = null;
	static var specialTable:Null<Map<Int, {lower:Array<Int>, upper:Array<Int>}>> = null;
	static var orbitTable:Null<Map<Int, Array<Int>>> = null;

	/** The general category of `code`, as its index in `Tables.categoryNames()`. */
	public static function category(code:Int):Int
		return categories().valueOf(code);

	/** The code points whose general category is one `wanted` accepts (by index), as sorted inclusive ranges. */
	public static function categoryRanges(wanted:Int->Bool):Array<Int>
		return categories().ranges(wanted);

	/**
		The code points of the general category (or group of them, such as `L` or `Letter`) named `name`, matched loosely,
		as sorted inclusive ranges; null when no category has that name.
	**/
	public static function namedCategoryRanges(name:String):Null<Array<Int>> {
		var wanted = loose(name), names = Tables.categoryNames();
		for (entry in Tables.categoryAliases()) {
			var parts = entry.split(":");
			for (alias in parts[0].split("|"))
				if (loose(alias) == wanted) {
					var members = [for (member in parts[1].split(",")) names.indexOf(member)];
					return categoryRanges(value -> members.indexOf(value) >= 0);
				}
		}
		return null;
	}

	/** The index of the script named `name` (long or short, matched loosely), or -1. */
	public static function scriptIndex(name:String):Int {
		var indexMap = scriptNameIndex;
		if (indexMap == null) {
			lock.acquire();
			indexMap = scriptNameIndex;
			if (indexMap == null) {
				var built:Map<String, Int> = [];
				var names = Tables.scriptNames();
				for (index in 0...names.length)
					for (alias in names[index].split("|"))
						built.set(loose(alias), index);
				scriptNameIndex = indexMap = built;
			}
			lock.release();
		}
		return indexMap.get(loose(name)) ?? -1;
	}

	/** The code points of the script with index `index`, as sorted inclusive ranges. */
	public static function scriptRanges(index:Int):Array<Int> {
		var table = scriptTable;
		if (table == null) {
			lock.acquire();
			table = scriptTable;
			if (table == null)
				scriptTable = table = new RunTable(Tables.decode(Tables.scripts()));
			lock.release();
		}
		return table.ranges(value -> value == index);
	}

	/** `code`'s Grapheme_Cluster_Break, plus 16 when it is Extended_Pictographic, plus 32 times its Indic_Conjunct_Break. */
	public static function graphemeBreak(code:Int):Int {
		var table = graphemeTable;
		if (table == null) {
			lock.acquire();
			table = graphemeTable;
			if (table == null)
				graphemeTable = table = new RunTable(Tables.decode(Tables.graphemeBreaks()));
			lock.release();
		}
		return table.valueOf(code);
	}

	/** Whether `code` is Cased. */
	public static function isCased(code:Int):Bool {
		var set = casedSet;
		if (set == null) {
			lock.acquire();
			set = casedSet;
			if (set == null) {
				set = new RangeSet(Tables.decode(Tables.cased()));
				casedSet = set;
			}
			lock.release();
		}
		return set.contains(code);
	}

	/** Whether `code` is Case_Ignorable. */
	public static function isCaseIgnorable(code:Int):Bool {
		var set = caseIgnorableSet;
		if (set == null) {
			lock.acquire();
			set = caseIgnorableSet;
			if (set == null) {
				set = new RangeSet(Tables.decode(Tables.caseIgnorable()));
				caseIgnorableSet = set;
			}
			lock.release();
		}
		return set.contains(code);
	}

	/** `code`'s simple lowercase mapping, or `code`. */
	public static function lower(code:Int):Int {
		var table = lowerTable;
		if (table == null) {
			lock.acquire();
			table = lowerTable;
			if (table == null) {
				table = new MappingTable(Tables.decode(Tables.lowercaseMappings()));
				lowerTable = table;
			}
			lock.release();
		}
		return table.map(code);
	}

	/** `code`'s simple uppercase mapping, or `code`. */
	public static function upper(code:Int):Int {
		var table = upperTable;
		if (table == null) {
			lock.acquire();
			table = upperTable;
			if (table == null) {
				table = new MappingTable(Tables.decode(Tables.uppercaseMappings()));
				upperTable = table;
			}
			lock.release();
		}
		return table.map(code);
	}

	/** `code`'s simple case fold, or `code`. */
	public static function fold(code:Int):Int
		return folds().map(code);

	/** `code`'s unconditional full lowercase or uppercase mapping, when it is more than one code point; else null. */
	public static function special(code:Int, lowercase:Bool):Null<Array<Int>> {
		var table = specialTable;
		if (table == null) {
			lock.acquire();
			table = specialTable;
			if (table == null) {
				table = [];
				var numbers = Tables.decode(Tables.specialCasing()), at = 0;
				while (at < numbers.length) {
					var code = numbers[at], lowerCount = numbers[at + 1];
					var lower = numbers.slice(at + 2, at + 2 + lowerCount), upperCount = numbers[at + 2 + lowerCount];
					var upper = numbers.slice(at + 3 + lowerCount, at + 3 + lowerCount + upperCount);
					table.set(code, {lower: lower, upper: upper});
					at += 3 + lowerCount + upperCount;
				}
				specialTable = table;
			}
			lock.release();
		}
		var entry = table.get(code);
		return entry == null ? null : lowercase ? entry.lower : entry.upper;
	}

	/** Every code point that folds as `code` does, `code` among them: those a case-insensitive match takes for it. */
	public static function caseOrbit(code:Int):Array<Int>
		return orbits().get(fold(code)) ?? [code];

	/** The case orbits: by the code point a set folds to, every code point that folds to it, that one first. */
	static function orbits():Map<Int, Array<Int>> {
		var known = orbitTable;
		if (known != null)
			return known;
		var table = folds();
		lock.acquire();
		known = orbitTable;
		if (known == null) {
			var built:Map<Int, Array<Int>> = [];
			for (source in table.sources()) {
				var target = table.map(source), orbit = built.get(target);
				if (orbit == null) {
					orbit = [target];
					built.set(target, orbit);
				}
				orbit.push(source);
			}
			orbitTable = known = built;
		}
		lock.release();
		return known;
	}

	/**
		`ranges` (sorted inclusive pairs) with every code point added that folds as one of theirs does: what a
		case-insensitive match of the set takes. Unsorted; the caller normalizes.
	**/
	public static function foldClosure(ranges:Array<Int>):Array<Int> {
		var out = ranges.copy();
		for (orbit in orbits()) {
			var reached = false;
			for (code in orbit)
				if (inRanges(ranges, code)) {
					reached = true;
					break;
				}
			if (reached)
				for (code in orbit) {
					out.push(code);
					out.push(code);
				}
		}
		return out;
	}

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

	static function categories():RunTable {
		var table = categoryTable;
		if (table == null) {
			lock.acquire();
			table = categoryTable;
			if (table == null)
				categoryTable = table = new RunTable(Tables.decode(Tables.generalCategories()));
			lock.release();
		}
		return table;
	}

	static function folds():MappingTable {
		var table = foldTable;
		if (table == null) {
			lock.acquire();
			table = foldTable;
			if (table == null)
				foldTable = table = new MappingTable(Tables.decode(Tables.caseFolds()));
			lock.release();
		}
		return table;
	}

	/** `name` as UAX #44 matches property values loosely: case, spaces, hyphens and underscores ignored. */
	public static function loose(name:String):String {
		var out = new StringBuilder();
		for (code in name.codePoints())
			if (code != " ".code && code != "-".code && code != "_".code)
				out.appendChar(code >= "A".code && code <= "Z".code ? code + 32 : code);
		return out.toString();
	}
}

/** A property with a value per code point, as runs of equal values from `[gap, value, ...]`. */
private class RunTable {
	final starts:Array<Int> = [];
	final values:Array<Int> = [];

	public function new(numbers:Array<Int>) {
		var start = 0;
		for (index in 0...(numbers.length >> 1)) {
			start += numbers[index * 2];
			starts.push(start);
			values.push(numbers[index * 2 + 1]);
		}
	}

	public function valueOf(code:Int):Int {
		var low = 0, high = starts.length - 1;
		while (low < high) {
			var middle = (low + high + 1) >> 1;
			if (starts[middle] <= code)
				low = middle;
			else
				high = middle - 1;
		}
		return values[low];
	}

	public function ranges(wanted:Int->Bool):Array<Int> {
		var out:Array<Int> = [];
		for (index in 0...starts.length)
			if (wanted(values[index])) {
				var low = starts[index], high = index + 1 < starts.length ? starts[index + 1] - 1 : 0x10FFFF;
				if (out.length > 0 && out[out.length - 1] == low - 1)
					out[out.length - 1] = high;
				else {
					out.push(low);
					out.push(high);
				}
			}
		return out;
	}
}

/** A set of code points, as ranges from `[gap, length, ...]`. */
private class RangeSet {
	final starts:Array<Int> = [];
	final ends:Array<Int> = [];

	public function new(numbers:Array<Int>) {
		var at = 0;
		for (index in 0...(numbers.length >> 1)) {
			at += numbers[index * 2];
			starts.push(at);
			at += numbers[index * 2 + 1];
			ends.push(at);
		}
	}

	public function contains(code:Int):Bool {
		var low = 0, high = starts.length - 1;
		while (low <= high) {
			var middle = (low + high) >> 1;
			if (code < starts[middle])
				high = middle - 1;
			else if (code >= ends[middle])
				low = middle + 1;
			else
				return true;
		}
		return false;
	}
}

/** A code point mapping, as runs `[gap, count, step, delta + 0x110000, ...]` of code points `step` apart moved by `delta`. */
private class MappingTable {
	final starts:Array<Int> = [];
	final counts:Array<Int> = [];
	final steps:Array<Int> = [];
	final deltas:Array<Int> = [];

	/** The runs, in order of their starts; none overlaps another (scripts/unicode-tables.py). */
	public function new(numbers:Array<Int>) {
		var start = 0;
		for (index in 0...(numbers.length >> 2)) {
			start += numbers[index * 4];
			starts.push(start);
			counts.push(numbers[index * 4 + 1]);
			steps.push(numbers[index * 4 + 2]);
			deltas.push(numbers[index * 4 + 3] - 0x110000);
		}
	}

	public function map(code:Int):Int {
		var low = 0, high = starts.length - 1;
		if (high < 0 || code < starts[0])
			return code;
		while (low < high) {
			var middle = (low + high + 1) >> 1;
			if (starts[middle] <= code)
				low = middle;
			else
				high = middle - 1;
		}
		var offset = code - starts[low], step = steps[low];
		return (step == 1 || (offset & 1) == 0) && offset < counts[low] * step ? code + deltas[low] : code;
	}

	/** Every code point the mapping moves. */
	public function sources():Array<Int> {
		var out:Array<Int> = [];
		for (index in 0...starts.length)
			for (each in 0...counts[index])
				out.push(starts[index] + each * steps[index]);
		return out;
	}
}
