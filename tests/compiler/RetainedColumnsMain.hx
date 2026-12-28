import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunctionEquality;
import compiler.backend.hl.incremental.HlRequestList;
import compiler.core.SharedNames;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.reuse.IrFunctionList;
import compiler.query.NarrowColumn;

/**
 * What a session keeps between builds in fewer bytes reads back as what it was made from: integer columns narrowed and written
 * again (`NarrowColumn`), lists of functions that share pages (`IrFunctionList`), lowered functions packed with their tables
 * (`HlFunction.pack`), their requests (`HlRequestList`) and names made one string (`SharedNames`). The first two are compared with
 * plain arrays over many random edits.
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
		functionLists();
		loweredFunctions();
		requestLists();
		names();
		Sys.println("PASS: narrowed columns, function lists, packed HashLink functions, requests and shared names read back as written");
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
				switch random(3) {
					case 0:
						column.narrow();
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
