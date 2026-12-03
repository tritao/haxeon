/*
 * Copyright (C)2005-2019 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 * IN THE SOFTWARE.
 */

package sys.io;

import std.build.InputFiles;
import haxe.io.Bytes;
import std.fs.FileHandle;
import std.fs.FileNatives;
import std.fs.FileNatives.WriteMode;
import std.fs.OpenMode;

/**
 * Files read and written whole, or opened as streams (`read`, `write`, `append`, `update`), as Haxe's API has them,
 * throwing where an operation fails. Whole files go through `std.fs`, which answers the same operations with a
 * `Result` instead; on Wasm the files are the session's in-memory filesystem.
 */
class File {
	/**
	 * The text of the file `path`, read as UTF-8. Throws when it cannot be read. While `std.build.InputFiles` records,
	 * the read is noted for the cache that depends on it, as are the other reads and the writes here.
	 */
	public static function getContent(path:String):String {
		var text = FileNatives.readText(null, path);
		if (text == null) {
			if (InputFiles.isRecording())
				InputFiles.readFailed(path);
			throw failed("read", path);
		}
		if (InputFiles.isRecording())
			InputFiles.textRead(path, text);
		return text;
	}

	/** The bytes of the file `path`. Throws when it cannot be read. */
	public static function getBytes(path:String):Bytes {
		var bytes = FileNatives.read(null, path);
		if (bytes == null) {
			if (InputFiles.isRecording())
				InputFiles.readFailed(path);
			throw failed("read", path);
		}
		if (InputFiles.isRecording())
			InputFiles.bytesRead(path, bytes);
		return bytes;
	}

	/** Writes `content`, in UTF-8, as the file `path`, replacing what it held. */
	public static function saveContent(path:String, content:String):Void
		saveBytes(path, Bytes.ofString(content == null ? "" : content));

	/** Adds `content`, in UTF-8, at the end of the file `path`, creating it when missing. */
	public static function appendContent(path:String, content:String):Void {
		InputFiles.wrote(path);
		if (!FileNatives.write(null, path, Bytes.ofString(content == null ? "" : content), WriteMode.Append))
			throw failed("append to", path);
	}

	/** Writes `bytes` as the file `path`, replacing what it held. */
	public static function saveBytes(path:String, bytes:Bytes):Void {
		InputFiles.wrote(path);
		if (!FileNatives.write(null, path, bytes, Replace))
			throw failed("write", path);
	}

	/**
	 * Opens `path` to read it as a stream; throws when it cannot be opened. Files are read as their bytes on every
	 * system: `binary` is Haxe's, and Windows' text mode, which converts line ends, is not offered.
	 */
	public static function read(path:String, binary:Bool = true):FileInput {
		var file = open(path, OpenMode.Read, "open");
		return new FileInput(file, file);
	}

	/** Creates or truncates `path` and opens it to write. */
	public static function write(path:String, binary:Bool = true):FileOutput
		return output(path, OpenMode.Write);

	/** Opens `path` to write at its end, creating it when missing. */
	public static function append(path:String, binary:Bool = true):FileOutput
		return output(path, OpenMode.Append);

	/** Opens the existing file at `path` to write over it from its start, keeping what is not overwritten, as Haxe's. */
	public static function update(path:String, binary:Bool = true):FileOutput
		return output(path, OpenMode.ReadWrite);

	/** Copies the file at `srcPath` to `dstPath`, as Haxe's `File.copy`. */
	public static function copy(srcPath:String, dstPath:String):Void
		saveBytes(dstPath, getBytes(srcPath));

	static function output(path:String, mode:OpenMode):FileOutput {
		var file = open(path, mode, "open");
		return new FileOutput(file, file);
	}

	static function open(path:String, mode:OpenMode, operation:String):FileHandle
		return switch FileHandle.open(path, mode) {
			case Ok(file): file;
			case Err(error): throw 'Could not $operation "$path": ${error.describe()}';
		}

	/** What a failed operation throws: `Could not read "a.txt": not found`. */
	static function failed(operation:String, path:String):String
		return 'Could not $operation "$path": ${FileNatives.lastError().describe()}';
}
