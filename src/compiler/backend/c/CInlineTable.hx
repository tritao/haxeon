package compiler.backend.c;

import compiler.backend.c.CInlineSites.CInlineCall;
import compiler.backend.c.CInlineSites.CInlineSite;
import compiler.core.InternalError;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/**
 * The inline frames of a C build as `image.c`'s `hlc_inline_table`, which the stack traces (native/aot/hlc_stack.c) and the
 * debugger scripts (tools/debug/haxeon_inline.py) read. It is one self-contained blob of little-endian 32-bit integers with
 * its strings after them, in a section of its own, so a debugger finds it in an executable without a symbol table:
 *
 *     magic "HXIN", version 1, functions, frames, rows, files, bytes of strings
 *     functions: slot, C name, first row                   (by slot)
 *     files:     name
 *     frames:    function name, call file's name, call line, frame the call is in
 *     rows:      line, column | file << 16, frame           (of each function by line, file and column)
 *     strings:   each ended by a zero
 *
 * A name is where it begins in the strings, -1 for a call of no place in source; a row's file is an index of the files, a
 * frame an index of the frames. A frame of parent -1 is called by the function itself. Code no row covers is the function's
 * own.
 */
class CInlineTable {
	static inline final MAGIC = 0x4E495848;
	static inline final VERSION = 1;

	final strings = new BytesBuffer();
	final texts:Map<String, Int> = [];
	final files:Array<Int> = [];
	final fileIndexes:Map<String, Int> = [];
	final frames:Array<Int> = [];
	final frameKeys:Map<String, Int> = [];

	function new() {}

	/** The table of the functions of `slots` (by slot, with their C names and sites); null when none has a site. */
	public static function encode(slots:Array<Int>, names:Array<String>,
			sites:Map<Int, Array<CInlineSite>>):Null<Bytes> {
		if (slots.length == 0)
			return null;
		var table = new CInlineTable(), functions:Array<Int> = [], rows:Array<Int> = [];
		slots.sort((a, b) -> a - b);
		for (slot in slots) {
			functions.push(slot);
			functions.push(table.text(names[slot]));
			functions.push(Math.trunc(rows.length / 3));
			var of = sites.get(slot);
			if (of == null)
				continue;
			var own:Array<Array<Int>> = [
				for (site in of)
					[site.line, table.file(site.file), site.column, table.frame(site.calls, 0)]
			];
			own.sort((a, b) -> a[0] != b[0] ? a[0] - b[0] : a[1] != b[1] ? a[1] - b[1] : a[2] - b[2]);
			for (row in own) {
				rows.push(row[0]);
				rows.push(row[2] | row[1] << 16);
				rows.push(row[3]);
			}
		}
		var out = new BytesBuffer();
		out.addInt32(MAGIC);
		out.addInt32(VERSION);
		out.addInt32(Math.trunc(functions.length / 3));
		out.addInt32(Math.trunc(table.frames.length / 4));
		out.addInt32(Math.trunc(rows.length / 3));
		out.addInt32(table.files.length);
		out.addInt32(table.strings.length);
		for (part in [functions, table.files, table.frames, rows])
			for (value in part)
				out.addInt32(value);
		out.addBytes(table.strings.rawBytes(), 0, table.strings.length);
		return out.getBytes();
	}

	function file(path:String):Int {
		var found = fileIndexes.get(path);
		if (found == null) {
			found = files.length;
			if (found > 0xFFFF)
				throw new InternalError('C backend: more than ${0x10000} source files with inlined code');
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
		var name = text(call.name), file = call.file == "" ? -1 : text(call.file);
		var key = '$name:$file:${call.line}:$parent';
		var found = frameKeys.get(key);
		if (found == null) {
			found = Math.trunc(frames.length / 4);
			frameKeys.set(key, found);
			frames.push(name);
			frames.push(file);
			frames.push(call.line);
			frames.push(parent);
		}
		return found;
	}
}
