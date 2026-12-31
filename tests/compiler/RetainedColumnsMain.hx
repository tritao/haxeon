import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunctionEquality;
import compiler.backend.hl.incremental.HlRequestList;
import compiler.core.ColdArena;
import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.core.NameIndex;
import compiler.core.SharedNames;
import compiler.core.Source.SourceFile;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrEdges.IrEdgeGivers;
import compiler.ir.reuse.IrFunctionList;
import compiler.query.NarrowColumn;
import platform.HostFiles;
import platform.HostSystem;

/**
 * What a session keeps between builds in fewer bytes reads back as what it was made from: integer columns narrowed and written
 * again (`NarrowColumn`), lists of functions that share pages (`IrFunctionList`), lowered functions packed with their tables
 * (`HlFunction.pack`), their requests (`HlRequestList`) and names made one string (`SharedNames`). The first two are compared with
 * plain arrays over many random edits. What a waiting server moves out of the heap (`ColdArena`) reads the same there, after a
 * collection too, and is written there or moves back.
 */
@:access(compiler.ir.IrFunction)
class RetainedColumnsMain {
	static var seed = 12345;

	static function random(below:Int):Int {
		seed = seed * 1103515245 + 12345;
		return ((seed >>> 8) & 0xFFFFF) % below;
	}

	static function main():Void {
		columns();
		scanBoundaries();
		scanPatterns();
		coldColumns();
		coldNames();
		coldSource();
		coldEdges();
		functionLists();
		loweredFunctions();
		requestLists();
		names();
		println("PASS: narrowed columns, function lists, packed HashLink functions, requests and shared names read back as written");
	}

	static function columns():Void {
		for (round in 0...200) {
			var column = new NarrowColumn(), model:Array<Int> = [], revision = 1 + random(3) * 70000, shape = random(5);
			function value(index:Int):Int
				return switch shape {
					case 0: revision;
					case 1: index + 1;
					case 2: random(9) == 0 ? 0 : revision + random(200);
					case 3: random(4) == 0 ? -1 : random(1 << 20) * 4;
					default: (random(1 << 20) << 10) - (1 << 29);
				}
			for (index in 0...random(1500)) {
				var next = value(index);
				model.push(next);
				column.push(next);
			}
			for (step in 0...8) {
				switch random(4) {
					case 0:
						column.narrow();
					case 3:
						ColdArena.during(directory(), () -> column.narrow());
					case 1:
						column.settle();
					default:
						column.narrowTo(revision + 500);
				}
				revision += random(150);
				for (_ in 0...random(300))
					editColumn(column, model, value, revision);
				if (column.length != model.length)
					throw 'round $round: column has ${column.length} entries, not ${model.length}';
				for (index in 0...model.length)
					if (column[index] != model[index])
						throw 'round $round, step $step, shape $shape: entry $index is ${column[index]}, not ${model[index]}';
			}
		}
	}

	/**
	 * `nextUsedBelow` and `nextUsedSet` of sparse columns, each held flat and in runs: matches on both sides of the edges of runs,
	 * with long stretches of 0 between them.
	 */
	static function scanBoundaries():Void {
		var count = 5000,
			hits = [0, 31, 32, 63, 64, 1023, 1024, 1055, 3000, count - 1],
			model = [for (_ in 0...count) 0];
		for (hit in hits)
			model[hit] = 100 + hit % 7;
		for (usedInRuns in [false, true])
			for (valuesInRuns in [false, true]) {
				var used = scanColumn(model, usedInRuns),
					values = scanColumn(model, valuesInRuns),
					label = 'used in runs $usedInRuns, values in runs $valuesInRuns';
				for (from in [
					0, 1, 30, 31, 32, 33, 65, 500, 1023, 1024, 1025, 1056, 2999, 3000, 3001, count - 1, count,
					count + 100
				]) {
					var expected = -1;
					for (hit in hits)
						if (hit >= from) {
							expected = hit;
							break;
						}
					var set = values.nextUsedSet(used, from), below = values.nextUsedBelow(used, 1000, from);
					if (set != expected || below != expected)
						throw '$label: from $from the scans give $set and $below, not $expected';
				}
				// The value at 3000 is 104: a limit does not take in itself.
				if (values.nextUsedBelow(used, 104, 3000) == 3000 || values.nextUsedBelow(used, 105, 3000) != 3000)
					throw '$label: the limit at 3000 is not exact';
				if (values.nextUsedBelow(used, 100, 0) != -1 || values.nextUsedBelow(used, 101, 0) != 0)
					throw '$label: the limit at 0 is not exact';
				refused('$label, nextUsedSet from -1', () -> values.nextUsedSet(used, -1));
				refused('$label, nextUsedBelow from -1', () -> values.nextUsedBelow(used, 1, -1));
				var longer = scanColumn(model, usedInRuns);
				longer.push(1);
				refused('$label, nextUsedSet by a longer column', () -> values.nextUsedSet(longer, 0));
				refused('$label, nextUsedBelow by a longer column', () -> values.nextUsedBelow(longer, 1, 0));
			}
		// A 0 of this column is below a positive limit, where `used` is set.
		var zeros = scanColumn([for (_ in 0...count) 0], true), used = scanColumn(model, true);
		if (zeros.nextUsedBelow(used, 1, 1) != 31 || zeros.nextUsedBelow(used, 0, 0) != -1
			|| zeros.nextUsedSet(used, 0) != -1)
			throw "the scans of a column of zeros are wrong";
	}

	/**
	 * A column of `model`, made flat or in runs: in runs when it is mostly 0 and narrowed, which its bytes show, and else flat, as
	 * a column never narrowed is.
	 */
	static function scanColumn(model:Array<Int>, inRuns:Bool):NarrowColumn {
		var column = NarrowColumn.of(model, model.length);
		if (inRuns) {
			column.narrow();
			if (column.bytes() >= model.length)
				throw 'a sparse column of ${model.length} entries takes ${column.bytes()} bytes: it is not in runs';
		}
		return column;
	}

	static function refused(what:String, scan:() -> Int):Void {
		try {
			scan();
		} catch (error:InternalError)
			return;
		throw '$what is not refused';
	}

	/** The scans against plain loops, over columns of random stretches held wide, narrow or in runs, and edited there. */
	static function scanPatterns():Void {
		for (round in 0...400) {
			var count = random(4) == 0 ? random(100) : random(2000),
				used = scanPattern(count),
				values = scanPattern(count + (random(3) == 0 ? random(100) : 0));
			for (limit in [-1, 0, 1, 1000, 1001, 1050, 1000000]) {
				var from = 0;
				while (true) {
					var below = -1, set = -1;
					for (index in from...count)
						if (used[index] != 0) {
							if (below < 0 && values[index] < limit)
								below = index;
							if (set < 0 && values[index] != 0)
								set = index;
						}
					var gotBelow = values.nextUsedBelow(used, limit, from), gotSet = values.nextUsedSet(used, from);
					if (gotBelow != below || gotSet != set)
						throw 'round $round, count $count, limit $limit, from $from: scans give $gotBelow and $gotSet, not $below and $set';
					if (from >= count)
						break;
					// On from a match, or from anywhere past `from`, up to past the end.
					from = random(2) == 0 && below >= 0 ? below + 1 : from + 1 + random(200);
				}
			}
		}
	}

	static function scanPattern(count:Int):NarrowColumn {
		var column = new NarrowColumn(),
			// Stretches of one value, mostly long: with few of mixed values the column goes into runs.
			mixed = random(4) * 3,
			longest = 1 + random(300);
		while (column.length < count) {
			var kind = random(10),
				value = random(3) == 0 ? 1000 + random(100) : 0;
			for (_ in 0...1 + random(longest))
				if (column.length < count)
					column.push(kind < mixed ? (random(3) == 0 ? 0 : 1000 + random(100)) : value);
		}
		if (random(4) != 0)
			column.narrow();
		if (count > 0)
			for (_ in 0...random(20))
				column[random(count)] = random(2) == 0 ? 0 : 1000 + random(100);
		// What a run held past a shorter length stays in it.
		if (random(5) == 0) {
			column.resize(random(count + 1));
			column.resize(count);
		}
		return column;
	}

	static function directory():String {
		var path = "build/tests/retained-columns";
		HostFiles.createDirectory(path);
		return path;
	}

	/**
	 * Runs `pack` as a pause does, then collects. With `first`, something must have moved, where files can be mapped to be written; after
	 * it, what was only written in place is there already.
	 */
	static function pause(what:String, first:Bool, pack:() -> Void):Void {
		var moved = ColdArena.during(directory(), pack);
		if (first && moved == 0 && HostSystem.systemName() != "Windows")
			throw '$what: nothing left the heap';
		std.memory.Collector.collect();
	}

	static function coldColumns():Void {
		var columns = [for (_ in 0...40) new IntColumn()], models = [for (_ in columns) new Array<Int>()];
		for (round in 0...6) {
			for (index in 0...columns.length)
				for (_ in 0...random(400)) {
					var column = columns[index], model = models[index], next = random(1 << 20);
					if (random(3) == 0 || model.length == 0) {
						model.push(next);
						column.push(next);
					} else {
						var at = random(model.length);
						model[at] = next;
						column[at] = next;
					}
				}
			pause("columns", round == 0, () -> for (column in columns) column.keepCold());
			for (index in 0...columns.length) {
				if (columns[index].length != models[index].length)
					throw 'cold round $round: column $index has ${columns[index].length} entries';
				for (at in 0...models[index].length)
					if (columns[index][at] != models[index][at])
						throw 'cold round $round: column $index holds ${columns[index][at]} at $at, not ${models[index][at]}';
			}
		}
	}

	static function coldNames():Void {
		var names = new TestNames();
		for (round in 0...4) {
			for (_ in 0...3000) {
				var name = "name" + names.texts.length;
				if (names.find(name) != -1)
					throw '$name was found before it was added';
				names.texts.push(name);
				names.add(name, names.texts.length - 1);
			}
			pause("names", round == 0, () -> names.keepCold());
			for (number in 0...names.texts.length)
				if (names.find("name" + number) != number)
					throw 'name$number has the number ${names.find("name" + number)}';
			if (names.find("other") != -1)
				throw "a name never added was found";
		}
	}

	static function coldSource():Void {
		var text = new std.text.StringBuilder();
		for (line in 0...500)
			text.append('function f$line() return "\u00e9$line";\n');
		var content = text.toString(),
			expected = std.bytes.Bytes.ofString(content),
			other = content,
			file = new SourceFile("Cold.hx", content),
			view = file.generatedView("test"),
			held = file.bytes,
			starts:Array<Int> = [],
			ends:Array<Int> = [],
			keys:Array<String> = [],
			at = 0;
		for (line in 0...500) {
			var end = at + std.bytes.Bytes.ofString('function f$line() return "\u00e9$line";').length;
			starts.push(at);
			ends.push(end);
			keys.push("f" + line);
			at = end + 1;
		}
		file.declareAnchors(starts, ends, keys);
		pause("source", true, () -> file.keepCold());
		// Blocks of the text's size take the place of any that was let go of too soon.
		var filler = [for (_ in 0...200) std.bytes.Bytes.alloc(expected.length + 1)];
		for (block in filler)
			block.fill(0, block.length, 0x7E);
		for (bytes in [file.bytes, view.bytes, held])
			if (bytes.compare(expected) != 0)
				throw "the bytes of a moved text differ";
		if (file.text != other || other.byteLength() != content.byteLength()
			|| std.bytes.Bytes.ofString(other).compare(expected) != 0
			|| file.text + "" != expected.toString())
			throw "a moved text differs";
		for (index in 0...starts.length)
			if (file.lineAt(starts[index]) != index + 1 || file.anchorAt(starts[index]) != index
				|| file.anchorIndex(file.anchorId(index)) != index)
				throw 'declaration $index of a moved source is not found';
	}

	static function coldEdges():Void {
		var givers = new IrEdgeGivers(), model:Map<Int, Int> = [];
		for (round in 0...4) {
			for (_ in 0...2000) {
				var edge = random(6000) - 1000, giver = random(50), first = !model.exists(edge);
				if (first)
					model.set(edge, giver);
				if (givers.take(edge, giver) != first)
					throw 'edge $edge was ${first ? "already" : "not"} taken';
			}
			pause("edges", round == 0, () -> givers.keepCold());
			for (edge in -1100...5100)
				if (givers.has(edge) != model.exists(edge))
					throw 'edge $edge is ${givers.has(edge) ? "" : "not "}held';
		}
	}

	static function editColumn(column:NarrowColumn, model:Array<Int>, value:Int->Int, revision:Int):Void {
		var action = random(200);
		if (action < 16) {
			var next = value(model.length);
			model.push(next);
			column.push(next);
		} else if (action == 16) {
			var length = random(model.length + 200);
			while (model.length > length)
				model.pop();
			while (model.length < length)
				model.push(0);
			column.resize(length);
		} else if (action == 17)
			column.reserve(model.length + random(1000));
		else if (action < 20) {
			var index = model.length + random(100), next = value(index);
			while (model.length <= index)
				model.push(0);
			model[index] = next;
			column[index] = next;
		} else if (action == 20)
			for (index in 0...model.length) {
				model[index] = revision;
				column[index] = revision;
			}
			else if (action < 24) {
				var at = random(model.length + 1), next = value(at);
				model.insert(at, next);
				column.insert(at, next);
			} else if (action < 28 && model.length > 0) {
				var at = random(model.length);
				model.splice(at, 1);
				column.removeAt(at);
			} else if (model.length > 0) {
				var index = random(model.length),
					next = random(3) == 0 ? value(index) : random(8) == 0 ? 0 : revision;
				model[index] = next;
				column[index] = next;
			}
	}

	static function functionLists():Void {
		var functions = [
			for (index in 0...400)
				new IrFunction("f" + index, [], IrType.Void, false, Reachable, Ordinary, 0, null, null)
		];
		for (round in 0...60) {
			var lists:Array<IrFunctionList> = [],
				models:Array<Array<Null<IrFunction>>> = [],
				start = functions.slice(0, random(400));
			for (_ in 0...3) {
				lists.push(IrFunctionList.of(start, lists.length == 0 ? null : lists[lists.length - 1]));
				models.push([for (fn in start) fn]);
			}
			for (step in 0...12) {
				for (_ in 0...random(40)) {
					var which = random(3);
					editList(lists[which], models[which], functions[random(400)]);
				}
				if (random(4) == 0) {
					var which = random(3), given = functions.slice(random(100), 100 + random(300));
					lists[which].assign(given, lists[random(3)]);
					models[which] = [for (fn in given) fn];
				}
				if (random(2) == 0) {
					var pool = new IrFunctionPagePool();
					for (list in lists)
						list.share(pool);
				}
				for (which in 0...3)
					compareList(lists[which], models[which], 'round $round, step $step, list $which');
			}
		}
	}

	static function editList(list:IrFunctionList, model:Array<Null<IrFunction>>, fn:IrFunction):Void
		switch random(20) {
			case 0 | 1:
				list.push(fn);
				model.push(fn);
			case 2 | 3:
				var at = random(model.length + 1);
				list.insert(at, fn);
				model.insert(at, fn);
			case 4 | 5 if (model.length > 0):
				var at = random(model.length);
				list.removeAt(at);
				model.splice(at, 1);
			case 6 if (random(4) == 0):
				var length = random(model.length + 150);
				list.resize(length);
				while (model.length > length)
					model.pop();
				while (model.length < length)
					model.push(null);
			default:
				if (model.length > 0) {
					var at = random(model.length);
					list[at] = fn;
					model[at] = fn;
				}
		}

	static function compareList(list:IrFunctionList, model:Array<Null<IrFunction>>, where:String):Void {
		if (list.length != model.length)
			throw '$where: ${list.length} functions, not ${model.length}';
		for (index in 0...model.length)
			if (list[index] != model[index])
				throw '$where: entry $index is another function';
		var other = [for (fn in model) fn], places:Array<Int> = [];
		if (other.contains(null))
			return;
		for (index in 0...other.length)
			if (random(30) == 0) {
				other[index] = new IrFunction("other", [], IrType.Void, false, Reachable, Ordinary, 0, null, null);
				places.push(index);
			}
		var found:Array<Int> = [], next = list.nextDifference(cast other, 0);
		while (next >= 0) {
			found.push(next);
			next = list.nextDifference(cast other, next + 1);
		}
		if (found.join(",") != places.join(","))
			throw '$where: differs at $found, not $places';
	}

	static function loweredFunctions():Void {
		var scratch = new compiler.core.Lz4Scratch();
		for (size in [0, 1, 2, 3, 5, 40, 700]) {
			var registers = [for (_ in 0...size) random(70000)],
				assignments = [for (index in 0...size * 3) index % 3 == 0 ? random(90000) : random(300) - 1],
				locations = [
					for (index in 0...size * 2)
						HlDebugLocation.inFile("Kept.hx", 1 + (index >> 2), index % 7, 2 + (index >> 2), 3, index,
						index + 5,
						index & 1)
				];
			function made():HlFunction
				return HlFunction.ofBody(3, 9, registers.copy(), HlBody.EMPTY, locations.copy(), null,
					assignments.copy());
			var kept = made(), packed = made();
			packed.pack(scratch);
			if (packed.bodyDecoded())
				throw 'a packed function of $size registers still has tables to pack';
			for (_ in 0...2) {
				var difference = HlFunctionEquality.difference(kept, packed);
				if (difference != null)
					throw 'a packed function of $size registers reads otherwise: $difference';
				if (packed.registers.join(",") != registers.join(",") || packed.registerCount != size)
					throw 'a packed function of $size registers has others';
				if (packed.packedDebugAssignments.join(",") != assignments.join(","))
					throw 'a packed function of $size registers has other debug assignments';
				if (packed.debugLocationCount() != locations.length
					|| packed.anchors().join(",") != kept.anchors().join(","))
					throw 'a packed function of $size registers has other debug locations';
				packed.pack(scratch);
			}
		}
	}

	static function requestLists():Void {
		if (HlRequestList.EMPTY.length != 0)
			throw "the empty request list has requests";
		for (largest in [1, 253, 254, 255, 256, 65533, 65535, 65536, 16777215, 16777216, 1000000000])
			for (count in [1, 2, 7]) {
				var keys = [for (index in 0...count) index == 0 ? largest : random(largest)],
					answers = [for (index in 0...count) index == count - 1 ? largest : random(3) - 2],
					list = HlRequestList.of(keys, answers);
				if (list.length != count)
					throw 'a list of $count requests up to $largest has ${list.length}';
				for (index in 0...count)
					if (list.key(index) != keys[index] || list.answer(index, count) != answers[index])
						throw 'request $index up to $largest is ${list.key(index)} with ${list.answer(index, count)}';
				if (!list.isSame(list) || list.isSame(HlRequestList.of(keys, answers)))
					throw "a request list is another one";
			}
	}

	static function names():Void {
		var shared = new SharedNames(),
			given = ["retained.name", "other.name", "retained.name", ""],
			held = shared.list(given);
		if (held.join("|") != given.join("|"))
			throw "shared names differ from the names given";
		shared.within(given);
		if (given.join("|") != held.join("|"))
			throw "names shared in place differ";
	}
}

private class TestNames extends NameIndex {
	public final texts:Array<String> = [];

	function text(number:Int):String
		return texts[number];
}
