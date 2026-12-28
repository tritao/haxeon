import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.bytes.BytesView;
import std.io.IoError;
import std.io.Writer;

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** A writer that keeps what it is given, and how many writes that took. */
class Sink implements Writer {
	public final held = new BytesBuffer();
	public var writes = 0;

	public function new() {}

	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		writes++;
		held.addBytes(buffer, offset, length);
		return Ok();
	}
}

/** Whether `buffer` holds exactly the bytes `expected`. */
function holds(buffer:BytesBuffer, expected:Array<Int>):Bool {
	var view = buffer.asView();
	if (buffer.length != expected.length || view.length != expected.length)
		return false;
	for (index in 0...expected.length)
		if (view.get(index) != expected[index])
			return false;
	return true;
}

/** Each number is little-endian, as `Bytes` reads it back. */
function numbers():Int {
	var buffer = new BytesBuffer(1);
	buffer.writeByte(0x1FE);
	buffer.writeUInt16(0x1ABCD);
	buffer.writeInt32(-2);
	buffer.writeUInt32(0x80000001);
	if (!holds(buffer, [0xFE, 0xCD, 0xAB, 0xFE, 0xFF, 0xFF, 0xFF, 1, 0, 0, 0x80]))
		return 1;
	buffer.reset();
	buffer.writeInt64(-1234567890123);
	buffer.writeFloat(1.5);
	buffer.writeDouble(-2.25);
	var view = buffer.asView();
	if (view.length != 20 || view.getInt64(0) != -1234567890123 || view.getFloat32(8) != 1.5
		|| view.getFloat64(12) != -2.25)
		return 2;
	// The `add` methods write the same bytes.
	var added = new BytesBuffer();
	added.addInt64(-1234567890123);
	added.addFloat(1.5);
	added.addDouble(-2.25);
	return added.getBytes().compare(buffer.getBytes()) == 0 ? 0 : 3;
}

function unsignedVar(value:Int):Array<Int> {
	var buffer = new BytesBuffer(1);
	buffer.writeVarUInt(value);
	return [for (index in 0...buffer.length) buffer.asView().get(index)];
}

function signedVar(value:Int):Array<Int> {
	var buffer = new BytesBuffer(1);
	buffer.writeVarInt(value);
	return [for (index in 0...buffer.length) buffer.asView().get(index)];
}

/** Reads back what `writeVarUInt` or, with `signed`, `writeVarInt` wrote. */
function readVar(view:BytesView, signed:Bool):Int {
	var value = 0, shift = 0;
	for (at in 0...view.length) {
		value |= (view.get(at) & 0x7F) << shift;
		shift += 7;
	}
	if (signed && shift < 32 && view.get(view.length - 1) & 0x40 != 0)
		value |= -1 << shift;
	return value;
}

/** LEB128 at each length's edges, against the encodings of the DWARF and Wasm specifications. */
function variableLength():Int {
	if (unsignedVar(0).join(",") != "0" || unsignedVar(127).join(",") != "127" || unsignedVar(128).join(",") != "128,1"
		|| unsignedVar(624485).join(",") != "229,142,38" || unsignedVar(-1).join(",") != "255,255,255,255,15")
		return 11;
	if (signedVar(0).join(",") != "0" || signedVar(63).join(",") != "63" || signedVar(64).join(",") != "192,0"
		|| signedVar(-1).join(",") != "127" || signedVar(-64).join(",") != "64" || signedVar(-65).join(",") != "191,127"
		|| signedVar(-123456).join(",") != "192,187,120" || signedVar(0x7FFFFFFF).join(",") != "255,255,255,255,7"
		|| signedVar(0x80000000).join(",") != "128,128,128,128,120")
		return 12;
	var buffer = new BytesBuffer();
	for (shift in 0...32)
		for (near in -2...3) {
			var value = (1 << shift) + near;
			buffer.reset();
			buffer.writeVarUInt(value);
			if (readVar(buffer.asView(), false) != value)
				return 13;
			buffer.reset();
			buffer.writeVarInt(value);
			if (readVar(buffer.asView(), true) != value)
				return 14;
		}
	return 0;
}

/** Text and views, a view of the buffer itself among them, also when writing it moves the storage. */
function parts():Int {
	var buffer = new BytesBuffer(1);
	buffer.writeUtf8("aé😀");
	if (!holds(buffer, [0x61, 0xC3, 0xA9, 0xF0, 0x9F, 0x98, 0x80]))
		return 21;
	buffer.writeUtf8("");
	buffer.writeView(Bytes.ofString("xyz").view(1, 1));
	buffer.writeView(Bytes.alloc(0).view());
	if (buffer.length != 8 || buffer.asView().getString(0, 8) != "aé😀y")
		return 22;
	for (_ in 0...6)
		buffer.writeView(buffer.asView());
	if (buffer.length != 512 || buffer.asView().getString(504, 8) != "aé😀y")
		return 23;
	return 0;
}

/** One section: its length in 4 bytes, then a tag, a name and, nested in the same way, `depth` more. */
function section(buffer:BytesBuffer, depth:Int):Void {
	var start = buffer.reserve(4);
	buffer.writeByte(depth);
	buffer.writeUtf8("section");
	if (depth > 0)
		section(buffer, depth - 1);
	buffer.patchInt32(start, buffer.length - start - 4);
}

/** Sections written in place, their lengths patched once known. */
function sections():Int {
	var buffer = new BytesBuffer(1);
	section(buffer, 2);
	var view = buffer.asView();
	if (view.length != 36 || view.getInt32(0) != 32 || view.getInt32(12) != 20 || view.getInt32(24) != 8
		|| view.get(4) != 2 || view.getString(29, 7) != "section")
		return 31;
	buffer.patchByte(4, 0x109);
	buffer.patchByte(35, 33);
	if (buffer.asView().get(4) != 9 || buffer.asView().get(35) != 33 || buffer.length != 36)
		return 32;
	// Only bytes already added are patched, whatever the storage has room for.
	if (!throws(() -> buffer.patchByte(36, 0)) || !throws(() -> buffer.patchByte(-1, 0))
		|| !throws(() -> buffer.patchInt32(33, 0)) || !throws(() -> buffer.patchInt32(-1, 0))
		|| !throws(() -> buffer.patchInt32(0x7FFFFFFF, 0)) || !throws(() -> buffer.reserve(-1)))
		return 33;
	buffer.reset();
	return throws(() -> buffer.patchByte(0, 0)) ? 0 : 34;
}

/** A size put before what it measures, at each width it can take, and nested; and taking back or taking out what was written. */
function sizes():Int {
	var large = Bytes.alloc(300000);
	for (index in 0...large.length)
		large.set(index, index * 7);
	var buffer = new BytesBuffer(1);
	for (count in [0, 1, 127, 128, 16383, 16384, 300000]) {
		buffer.reset();
		buffer.writeByte(9);
		var outer = buffer.length;
		buffer.writeByte(8);
		var inner = buffer.length;
		buffer.addBytes(large, 0, count);
		buffer.insertSize(inner);
		buffer.writeByte(7);
		buffer.insertSize(outer);
		var part = new BytesBuffer(), expected = new BytesBuffer();
		part.writeByte(8);
		part.writeVarUInt(count);
		part.addBytes(large, 0, count);
		part.writeByte(7);
		expected.writeByte(9);
		expected.writeVarUInt(part.length);
		expected.add(part.getBytes());
		if (buffer.takeBytes().compare(expected.getBytes()) != 0 || buffer.length != 0)
			return 35;
	}
	buffer.writeUtf8("kept, dropped");
	buffer.truncate(4);
	buffer.writeByte(33);
	var taken = buffer.takeBytes();
	buffer.writeUtf8("next!");
	if (taken.toString() != "kept!" || buffer.getBytes().toString() != "next!")
		return 36;
	return throws(() -> buffer.truncate(6)) && throws(() -> buffer.truncate(-1)) && throws(() -> buffer.insertSize(6))
		&& throws(() -> buffer.insertSize(-1)) ? 0 : 37;
}

/** What `getBytes` gave never changes: a patch, a write after `reset` and a `trim` leave it alone. */
function snapshots():Int {
	var buffer = new BytesBuffer();
	buffer.writeInt32(1);
	var first = buffer.getBytes();
	buffer.patchInt32(0, 2);
	if (first.getInt32(0) != 1 || buffer.asView().getInt32(0) != 2)
		return 41;
	var second = buffer.getBytes();
	buffer.reset();
	buffer.writeInt32(3);
	if (second.getInt32(0) != 2 || buffer.asView().getInt32(0) != 3)
		return 42;
	var third = buffer.getBytes();
	buffer.trim(0);
	buffer.patchByte(0, 4);
	return third.getInt32(0) == 3 && buffer.asView().getInt32(0) == 4 ? 0 : 43;
}

/** `trim` lets go of storage nothing needs and keeps what was added. */
function trims():Int {
	var buffer = new BytesBuffer();
	for (index in 0...50000)
		buffer.writeInt32(index);
	if (buffer.rawBytes().length < 200000)
		return 51;
	buffer.trim();
	if (buffer.rawBytes().length != 200000 || buffer.length != 200000 || buffer.asView().getInt32(199996) != 49999)
		return 52;
	buffer.reset();
	if (buffer.length != 0 || !buffer.asView().isEmpty() || buffer.rawBytes().length != 200000)
		return 53;
	buffer.trim();
	if (buffer.rawBytes().length != 65536)
		return 54;
	// Storage within the capacity stays as it is.
	var kept = buffer.rawBytes();
	buffer.trim();
	if (buffer.rawBytes() != kept)
		return 55;
	buffer.trim(0);
	buffer.writeByte(7);
	if (!holds(buffer, [7]))
		return 56;
	return throws(() -> buffer.trim(-1)) ? 0 : 57;
}

/** `writeTo` hands all of it to a writer at once and keeps it. */
function output():Int {
	var buffer = new BytesBuffer(256), sink = new Sink();
	if (buffer.writeTo(sink).isErr() || sink.writes != 0)
		return 61;
	buffer.writeUtf8("written");
	if (buffer.writeTo(sink).isErr() || buffer.writeTo(sink).isErr())
		return 62;
	return sink.writes == 2 && sink.held.getBytes().toString() == "writtenwritten" && buffer.length == 7 ? 0 : 63;
}

@:noGc function sum(view:BytesView):Int {
	var total = 0;
	for (index in 0...view.length)
		total += view.get(index);
	return total;
}

/** A view made after the writes, which moved the storage, reads all of them. One made before is an error (`BorrowedViewsMain`). */
function views():Int {
	var buffer = new BytesBuffer(4);
	buffer.writeInt32(0x01020304);
	if (buffer.asView().length != 4)
		return 73;
	for (_ in 0...1000)
		buffer.writeInt32(-1);
	var view = buffer.asView(), part = view.slice(1, 2);
	if (view.length != 4004 || view.getInt32(4000) != -1 || view.getInt32(0) != 0x01020304 || sum(part) != 5)
		return 71;
	if (!throws(() -> view.get(4004)) || !throws(() -> part.get(2)))
		return 72;
	return 0;
}

/** One encoding of everything the buffer writes, with a patched section and a view of what was written. */
function encode(buffer:BytesBuffer, source:Bytes, round:Int):Int {
	buffer.reset();
	var start = buffer.reserve(4);
	for (index in 0...50) {
		buffer.writeByte(index);
		buffer.writeUInt16(round);
		buffer.writeInt32(round * index);
		buffer.writeUInt32(index);
		buffer.writeInt64(5000000000);
		buffer.writeFloat(0.5);
		buffer.writeDouble(0.25);
		buffer.writeVarUInt(round << index);
		buffer.writeVarInt(-round);
		buffer.writeUtf8("naïve 😀");
		buffer.writeView(source.view(index, 8));
	}
	buffer.patchInt32(start, buffer.length - 4);
	buffer.patchByte(4, round);
	return buffer.asView().getInt32(0) + sum(buffer.asView().slice(4, 16));
}

/** Encoding again into the same buffer asks the collector for nothing. */
function steadyState():Int {
	var buffer = new BytesBuffer(), source = Bytes.alloc(64), total = 0;
	encode(buffer, source, 0xFFFFFF);
	#if !wasm
	var objects = std.memory.Collector.allocations(), bytes = std.memory.Collector.allocatedBytes();
	#end
	for (round in 0...1000)
		total += encode(buffer, source, round);
	#if !wasm
	if (std.memory.Collector.allocations() != objects || std.memory.Collector.allocatedBytes() != bytes)
		return 81;
	#end
	return total > 0 ? 0 : 82;
}

function main():Int {
	for (check in [numbers, variableLength, parts, sections, sizes, snapshots, trims, output, views, steadyState]) {
		var failure = check();
		if (failure != 0)
			return failure;
	}
	return 42;
}
