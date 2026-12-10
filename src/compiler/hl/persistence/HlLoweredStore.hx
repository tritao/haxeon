package compiler.hl.persistence;

import compiler.core.InternalError;
import compiler.hl.HlBody;
import compiler.hl.HlFunction;
import compiler.hl.incremental.HlLoweredFunction;
import compiler.hl.incremental.HlRequestKeys;
import compiler.hl.incremental.HlSymbolRequest;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.model.IrColumn;
import compiler.ir.model.IrTypeIds;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * What a query store holds of HashLink lowering (ADR 0025, the step 3 plan's slice 3.4): the lowered functions (`hl-lowered`), each
 * written with its code as lowering made it, the IR function it was made from (`IrFunctionTable`), and its requests with the
 * answers they got. A request is a number of this process (`HlRequestKeys`), so the store holds the requests themselves, each
 * written once however many functions asked it, and a load numbers them again: a loaded function is relocated into the tables of
 * the build that takes it as a function lowered by an earlier build of the session is (`HlLink.relocate`).
 *
 * Debug locations name their anchors, which are numbers of this process too: the store holds each anchor's path and key once,
 * as it holds each request once.
 */
class HlLoweredStore extends QueryObjectTable {
	public static inline final NAME = "hl-lowering";

	final keys:HlRequestKeys;
	final functions:IrFunctionTable;

	/** The requests the store holds (`HlRequestKeys`), and the anchors its debug locations name (`SourceAnchor.id`). */
	final requests = new StoreNumbers();

	final anchors = new StoreNumbers();

	public function new(keys:HlRequestKeys, functions:IrFunctionTable) {
		super(NAME);
		this.keys = keys;
		this.functions = functions;
	}

	/** Writes `entry` of `hl-lowered`. */
	public function write(entry:HlLoweredFunction, output:QueryStoreWriter):Void {
		output.text(entry.name);
		output.int(functions.numberOf(entry.source));
		writeFunction(entry.fn, output);
		output.int(entry.keys.length);
		for (key in entry.keys)
			output.int(requests.numberOf(key));
		writeInts(output, entry.answers);
	}

	/** Reads an entry `write` wrote. */
	public function read(input:QueryStoreReader):HlLoweredFunction
		return readWith(input, requests.loadedIds(), anchors.loadedIds());

	/**
	 * Captures the loaded request, anchor, and function tables of the segment being loaded, returning a decoder that works
	 * lazily after `finishLoad`.
	 */
	public function segmentReader():(QueryStoreReader, Int) -> HlLoweredFunction {
		var requestIds = requests.loadedIds(),
			anchorIds = anchors.loadedIds(),
			functionSegment = functions.currentSegment();
		return (input, _) -> functions.withSegment(functionSegment, () -> readWith(input, requestIds, anchorIds));
	}

	function readWith(input:QueryStoreReader, requestIds:Array<Int>, anchorIds:Array<Int>):HlLoweredFunction {
		var name = input.text(), source = functions.loadedAt(input.int()), fn = readFunction(input, anchorIds);
		var keys = [for (_ in 0...input.int()) StoreNumbers.idAt(requestIds, input.int())];
		return new HlLoweredFunction(name, source, fn, keys, readInts(input));
	}

	function save(output:QueryStoreWriter):Void {
		var pending = requests.take(output);
		for (key in pending)
			writeRequest(keys.request(key), output);
		pending = anchors.take(output);
		for (id in pending) {
			var anchor = compiler.core.SourceAnchor.at(id);
			output.text(anchor.path);
			output.text(anchor.key);
		}
	}

	function load(input:QueryStoreReader):Void {
		for (_ in 0...requests.loading(input))
			requests.loaded(keys.keyOf(readRequest(input)));
		for (_ in 0...anchors.loading(input)) {
			var path = input.text(), key = input.text();
			anchors.loaded(compiler.core.SourceAnchor.of(path, key).id);
		}
	}

	function restart():Void {
		requests.restart();
		anchors.restart();
	}

	function finishLoad():Void {
		requests.finishLoad();
		anchors.finishLoad();
	}

	static function writeRequest(request:HlSymbolRequest, output:QueryStoreWriter):Void
		switch request {
			case ConstInt(value, index):
				output.int(0);
				output.int(value);
				output.int(index);
			case ConstFloat(value, index):
				output.int(1);
				output.float(value);
				output.int(index);
			case ConstString(value, index):
				output.int(2);
				output.text(value);
				output.int(index);
			case TypeOf(type, index):
				output.int(3);
				output.bytes(IrTypeCodec.encode(IrTypeIds.type(type)));
				output.int(index);
			case RefTo(type, index):
				output.int(4);
				output.bytes(IrTypeCodec.encode(IrTypeIds.type(type)));
				output.int(index);
			case RuntimeHeader(kind, index):
				output.int(5);
				output.int(kind == BytesHeader ? 0 : 1);
				output.int(index);
			case NativeStorage(type, layout, index):
				output.int(6);
				output.bytes(IrTypeCodec.encode(type));
				output.int(layout.size);
				output.int(layout.signed ? 1 : 0);
				writeOptional(output, index);
			case GlobalSlot(name, type, index):
				output.int(7);
				output.text(name);
				output.bytes(IrTypeCodec.encode(type));
				output.int(index);
			case GlobalByName(name, index):
				output.int(8);
				output.text(name);
				output.int(index);
			case StringLiteral(value, index):
				output.int(9);
				output.text(value);
				output.int(index);
			case EnumValue(enumName, constructor, index):
				output.int(10);
				output.text(enumName);
				output.int(constructor);
				output.int(index);
			case FunctionRef(name, index):
				output.int(11);
				output.text(name);
				output.int(index);
			case FieldSlot(owner, name, index):
				output.int(12);
				output.text(owner);
				output.text(name);
				writeOptional(output, index);
			case MethodSlot(typeName, name, index):
				output.int(13);
				output.text(typeName);
				output.text(name);
				output.int(index);
			case InterfaceType(interfaceName, index):
				output.int(14);
				output.text(interfaceName);
				output.int(index);
			case MethodSlotKnown(typeName, name, answer):
				output.int(15);
				output.text(typeName);
				output.text(name);
				output.int(answer);
		}

	static function readRequest(input:QueryStoreReader):HlSymbolRequest
		return switch input.int() {
			case 0:
				var value = input.int(), index = input.int();
				ConstInt(value, index);
			case 1:
				var value = input.float(), index = input.int();
				ConstFloat(value, index);
			case 2:
				var value = input.text(), index = input.int();
				ConstString(value, index);
			case 3:
				var type = IrTypeIds.id(IrTypeCodec.decode(input.bytes())), index = input.int();
				TypeOf(type, index);
			case 4:
				var type = IrTypeIds.id(IrTypeCodec.decode(input.bytes())), index = input.int();
				RefTo(type, index);
			case 5:
				var kind = input.int() == 0 ? BytesHeader : ArrayHeader, index = input.int();
				RuntimeHeader(kind, index);
			case 6:
				var type = IrTypeCodec.decode(input.bytes()),
					size = input.int(),
					signed = input.int() != 0,
					index = readOptional(input);
				NativeStorage(type, {size: size, signed: signed}, index);
			case 7:
				var name = input.text(), type = IrTypeCodec.decode(input.bytes()), index = input.int();
				GlobalSlot(name, type, index);
			case 8:
				var name = input.text(), index = input.int();
				GlobalByName(name, index);
			case 9:
				var value = input.text(), index = input.int();
				StringLiteral(value, index);
			case 10:
				var enumName = input.text(), constructor = input.int(), index = input.int();
				EnumValue(enumName, constructor, index);
			case 11:
				var name = input.text(), index = input.int();
				FunctionRef(name, index);
			case 12:
				var owner = input.text(), name = input.text(), index = readOptional(input);
				FieldSlot(owner, name, index);
			case 13:
				var typeName = input.text(), name = input.text(), index = input.int();
				MethodSlot(typeName, name, index);
			case 14:
				var interfaceName = input.text(), index = input.int();
				InterfaceType(interfaceName, index);
			case 15:
				var typeName = input.text(), name = input.text(), answer = input.int();
				MethodSlotKnown(typeName, name, answer);
			case other: throw new InternalError('invalid request kind $other in query store');
		};

	function writeFunction(fn:HlFunction, output:QueryStoreWriter):Void {
		output.int(fn.type);
		output.int(fn.functionIndex);
		writeInts(output, fn.registers);
		writeBody(fn.body, output);
		// The locations, each once, then which one each opcode has, in runs: one location serves an opcode run of its position.
		// A location is an interned position: equal locations are one Int.
		var locations = fn.debugLocations,
			distinct = new Map<Int, Int>(),
			order:Array<HlDebugLocation> = [];
		for (location in locations) {
			var key:Int = cast location;
			if (!distinct.exists(key)) {
				distinct.set(key, order.length);
				order.push(location);
			}
		}
		output.int(order.length);
		for (location in order) {
			output.int(anchors.numberOf(location.anchor));
			output.int(location.line);
			output.int(location.column);
			output.int(location.endLine);
			output.int(location.endColumn);
			output.int(location.start);
			output.int(location.end);
			output.int(location.flags);
			output.int(location.generatedText ? 1 : 0);
		}
		var runs:Array<Int> = [], at = 0;
		while (at < locations.length) {
			var location = locations[at], end = at + 1;
			while (end < locations.length && locations[end] == location)
				end++;
			var key:Int = cast location;
			runs.push(distinct.get(key) ?? 0);
			runs.push(end - at);
			at = end;
		}
		writeInts(output, runs);
		output.int(fn.debugAssignments.length);
		for (assignment in fn.debugAssignments) {
			output.int(assignment.name);
			output.int(assignment.position);
			output.int(assignment.scopeEnd);
		}
	}

	function readFunction(input:QueryStoreReader, anchorIds:Array<Int>):HlFunction {
		var type = input.int(), functionIndex = input.int(), registers = readInts(input);
		var body = readBody(input);
		var order:Array<HlDebugLocation> = [];
		for (_ in 0...input.int()) {
			var anchor = StoreNumbers.idAt(anchorIds, input.int()),
				line = input.int(),
				column = input.int(),
				endLine = input.int(),
				endColumn = input.int(),
				start = input.int(),
				end = input.int(),
				flags = input.int(),
				generatedText = input.int() != 0;
			order.push(HlDebugLocation.of(compiler.ir.model.IrPosition.make(true, anchor, start, end, line, column,
				endLine,
				endColumn, generatedText, flags == 1 ? HlDebugLocation.GENERATED : null)));
		}
		var runs = readInts(input), locations:Array<HlDebugLocation> = [], at = 0;
		while (at + 1 < runs.length) {
			var index = runs[at], count = runs[at + 1];
			if (index < 0 || index >= order.length || count <= 0)
				throw new InternalError("invalid debug locations in query store");
			for (_ in 0...count)
				locations.push(order[index]);
			at += 2;
		}
		var assignments:Array<HlDebugAssignment> = [];
		for (_ in 0...input.int()) {
			var name = input.int(), position = input.int(), scopeEnd = input.int();
			assignments.push({name: name, position: position, scopeEnd: scopeEnd});
		}
		return HlFunction.ofBody(type, functionIndex, registers, body, locations, assignments);
	}

	/** A body as its columns: the opcodes' bytes, then each operand column; an unused column (`HlBody`) is written empty. */
	static function writeBody(body:HlBody, output:QueryStoreWriter):Void {
		output.bytes(body.opcodes);
		writeColumn(body.a, output);
		writeColumn(body.b, output);
		writeColumn(body.c, output);
		writeColumn(body.d, output);
		writeColumn(body.pool, output);
	}

	function readBody(input:QueryStoreReader):HlBody {
		var opcodes = input.bytesInPlace();
		var a = readColumn(input),
			b = readColumn(input),
			c = readColumn(input),
			d = readColumn(input),
			pool = readColumn(input);
		return new HlBody(opcodes, a, b, c, d, pool);
	}

	static function writeColumn(column:IrColumn, output:QueryStoreWriter):Void
		output.laidOut(column.length * 4, (bytes, at) -> column.writeTo(bytes, at));

	static function readColumn(input:QueryStoreReader):IrColumn {
		var bytes = input.bytesInPlace();
		if (bytes.length == 0)
			return HlBody.EMPTY_COLUMN;
		return IrColumn.ofBytes(bytes, 0, bytes.length >> 2);
	}

	static function writeInts(output:QueryStoreWriter, values:Array<Int>):Void {
		output.int(values.length);
		output.ints(values, 0, values.length);
	}

	static function readInts(input:QueryStoreReader):Array<Int>
		return [for (_ in 0...input.int()) input.int()];

	static function writeOptional(output:QueryStoreWriter, value:Null<Int>):Void {
		output.int(value == null ? 0 : 1);
		output.int(value ?? 0);
	}

	static function readOptional(input:QueryStoreReader):Null<Int> {
		var present = input.int() != 0, value = input.int();
		return present ? value : null;
	}
}

/**
 * Numbers of the store for ids of this process (requests, anchors), each written once per store: a segment writes those numbered
 * since the one before (`take`), and a load gives each number the id this process has for what it names (`loaded`).
 */
private class StoreNumbers {
	/** By id, its number in the store, or -1. Kept until the store is written whole: an id met again is not written again. */
	final numbers:Array<Int> = [];

	var next = 0;

	/** The ids numbered since the last segment. */
	var pending:Array<Int> = [];

	/** While loading, the id of each number. */
	var ids:Array<Int> = [];

	public function new() {}

	public function numberOf(id:Int):Int {
		while (numbers.length <= id)
			numbers.push(-1);
		var known = numbers[id];
		if (known >= 0)
			return known;
		var number = next++;
		numbers[id] = number;
		pending.push(id);
		return number;
	}

	public inline function loadedIds():Array<Int>
		return ids;

	public static inline function idAt(ids:Array<Int>, number:Int):Int {
		if (number < 0 || number >= ids.length)
			throw new InternalError('invalid number $number in query store');
		return ids[number];
	}

	public inline function loadedId(number:Int):Int
		return idAt(ids, number);

	/** Writes where the segment's numbers start and how many there are, and returns their ids, which the caller writes. */
	public function take(output:QueryStoreWriter):Array<Int> {
		var taken = pending;
		output.int(next - taken.length);
		output.int(taken.length);
		pending = [];
		return taken;
	}

	/** Reads what `take` wrote: how many ids the segment holds, which the caller reads and gives `loaded` in order. */
	public function loading(input:QueryStoreReader):Int {
		var first = input.int(), count = input.int();
		if (first != ids.length || count < 0)
			throw new InternalError("the numbers of a query store segment do not follow the segment before");
		return count;
	}

	public function loaded(id:Int):Void {
		while (numbers.length <= id)
			numbers.push(-1);
		numbers[id] = ids.length;
		ids.push(id);
		next = ids.length;
	}

	public function restart():Void {
		for (index in 0...numbers.length)
			numbers[index] = -1;
		next = 0;
		pending = [];
	}

	public function finishLoad():Void
		ids = [];
}
