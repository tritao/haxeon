package compiler.backend.c;

import compiler.backend.c.CInlineSites.CInlineCall;
import compiler.backend.c.CInlineSites.CInlineSite;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.compression.Deflate;

/**
 * The inline frames of a C build as `image.c`'s `hlc_inline_table`, which the stack traces (native/aot/hlc_stack.c) and the
 * debugger scripts (tools/debug/haxeon_inline.py) read. It is one self-contained blob in a section of its own, so a debugger
 * finds it in an executable without a symbol table. The section is four little-endian 32-bit integers, then a zlib stream,
 * which is inflated only when a frame is first named:
 *
 *     magic "HXIN", version 2, bytes of the stream, bytes it inflates to
 *
 * The inflated bytes are numbers, then the strings, each ended by a zero. A number is a zigzag LEB128 integer. The numbers
 * are the counts of functions, files, frames and rows, then one column after another:
 *
 *     functions: (slot, C name, first row) of each, by slot
 *     files:     name
 *     frames:    function name; call file's name; call line; how many frames back the frame the call is in is
 *     rows:      line, less the row before's; column; file; frame, less the row before's
 *
 * The rows are by function, and of each function by line, file and column. A name is where it begins in the strings, -1 for a
 * call of no place in source; a row's file is an index of the files, a frame an index of the frames. A frame 0 frames back is
 * called by the function itself. Code no row covers is the function's own.
 */
class CInlineTable {
	static inline final MAGIC = 0x4E495848;
	static inline final VERSION = 2;

	final strings = new BytesBuffer();
	final texts:Map<String, Int> = [];
	final files:Array<Int> = [];
	final fileIndexes:Map<String, Int> = [];
	final frames:Array<Int> = [];
	final frameBuckets:Map<Int, Int> = [];
	final frameNext:Array<Int> = [];

	function new() {}

	/** The table of the functions of `slots` (by slot, with their C names and sites), not yet compressed; null when none has a site. */
	public static function encode(slots:Array<Int>, names:Array<String>,
			sites:Map<Int, Array<CInlineSite>>):Null<Bytes> {
		if (slots.length == 0)
			return null;
		var table = new CInlineTable(), functions:Array<Int> = [];
		var rowLines:Array<Int> = [], rowFiles:Array<Int> = [], rowColumns:Array<Int> = [], rowFrames:Array<Int> = [];
		var ownLines:Array<Int> = [], ownFiles:Array<Int> = [], ownColumns:Array<Int> = [], ownFrames:Array<Int> = [];
		var order:Array<Int> = [];
		slots.sort((a, b) -> a - b);
		for (slot in slots) {
			functions.push(slot);
			functions.push(table.text(names[slot]));
			functions.push(rowLines.length);
			var of = sites.get(slot);
			if (of == null || of.length == 0)
				continue;
			if (of.length == 1) {
				var site = of[0];
				rowLines.push(site.line);
				rowFiles.push(table.file(site.file));
				rowColumns.push(site.column);
				rowFrames.push(table.frame(site.calls, 0));
				continue;
			}
			ownLines.truncate(0);
			ownFiles.truncate(0);
			ownColumns.truncate(0);
			ownFrames.truncate(0);
			order.truncate(0);
			for (i in 0...of.length) {
				var site = of[i];
				ownLines.push(site.line);
				ownFiles.push(table.file(site.file));
				ownColumns.push(site.column);
				ownFrames.push(table.frame(site.calls, 0));
				order.push(i);
			}
			order.sort((a, b) -> ownLines[a] != ownLines[b] ? ownLines[a] - ownLines[b]
				: ownFiles[a] != ownFiles[b] ? ownFiles[a] - ownFiles[b] : ownColumns[a] - ownColumns[b]);
			for (i in order) {
				rowLines.push(ownLines[i]);
				rowFiles.push(ownFiles[i]);
				rowColumns.push(ownColumns[i]);
				rowFrames.push(ownFrames[i]);
			}
		}
		var out = new BytesBuffer(), frameCount = Math.trunc(table.frames.length / 4), rowCount = rowLines.length;
		number(out, Math.trunc(functions.length / 3));
		number(out, table.files.length);
		number(out, frameCount);
		number(out, rowCount);
		for (value in functions)
			number(out, value);
		for (value in table.files)
			number(out, value);
		for (column in 0...3)
			for (frame in 0...frameCount)
				number(out, table.frames[frame * 4 + column]);
		for (frame in 0...frameCount) {
			var parent = table.frames[frame * 4 + 3];
			number(out, parent < 0 ? 0 : frame - parent);
		}
		var last = 0;
		for (value in rowLines) {
			number(out, value - last);
			last = value;
		}
		for (value in rowColumns)
			number(out, value);
		for (value in rowFiles)
			number(out, value);
		last = 0;
		for (value in rowFrames) {
			number(out, value - last);
			last = value;
		}
		out.addBytes(table.strings.rawBytes(), 0, table.strings.length);
		return out.getBytes();
	}

	/** The section's bytes for the `table` of `encode`. */
	public static function section(table:Bytes):Bytes {
		var packed = Deflate.compressZlib(table), out = new BytesBuffer();
		out.addInt32(MAGIC);
		out.addInt32(VERSION);
		out.addInt32(packed.length);
		out.addInt32(table.length);
		out.addBytes(packed, 0, packed.length);
		return out.getBytes();
	}

	static function number(out:BytesBuffer, value:Int):Void {
		var rest = (value << 1) ^ (value >> 31);
		while (rest >>> 7 != 0) {
			out.addByte(rest & 0x7F | 0x80);
			rest >>>= 7;
		}
		out.addByte(rest);
	}

	function file(path:String):Int {
		var found = fileIndexes.get(path);
		if (found == null) {
			found = files.length;
			fileIndexes.set(path, found);
			files.push(text(path));
		}
		return found;
	}

	function text(value:String):Int {
		var found = texts.get(value);
		if (found == null) {
			found = strings.length;
			texts.set(value, found);
			strings.addString(value);
			strings.addByte(0);
		}
		return found;
	}

	/** The frame of `calls` from `first` on, innermost first, or -1 for none. */
	function frame(calls:Array<CInlineCall>, first:Int):Int {
		if (first >= calls.length)
			return -1;
		var call = calls[first], parent = frame(calls, first + 1);
		var name = text(call.name), file = call.file == "" ? -1 : text(call.file), line = call.line;
		var hash = (((name * 31 + file) * 31 + line) * 31 + parent);
		var candidate = frameBuckets.get(hash);
		while (candidate != null) {
			var at = candidate * 4;
			if (frames[at] == name && frames[at + 1] == file && frames[at + 2] == line && frames[at + 3] == parent)
				return candidate;
			var next = frameNext[candidate];
			candidate = next < 0 ? null : next;
		}
		var found = Math.trunc(frames.length / 4);
		var head = frameBuckets.get(hash);
		frameNext.push(head == null ? -1 : head);
		frameBuckets.set(hash, found);
		frames.push(name);
		frames.push(file);
		frames.push(line);
		frames.push(parent);
		return found;
	}
}
