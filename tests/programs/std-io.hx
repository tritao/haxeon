import std.bytes.Bytes;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.OpenMode;
import std.io.BufferedReader;
import std.io.BufferedWriter;
import std.io.IoError;
import std.io.Reader;
import std.io.Writer;
#if !wasm
import std.process.Environment;
#end

// This build's own directory: the test driver runs a program's builds at once, and on Windows in one directory.
final dir = "out/std-io-" + programStem();

// std.io: a file read and written as the Reader and Writer it is, code over any source or sink, the range checks every
// stream shares, buffering both ways, and a stream's failures as IoError.

/** What any source holds. */
function drain(source:Reader):String
	return switch source.readText() {
		case Ok(text): text;
		case Err(_): "<failed>";
	}

/** Writes `parts` to any sink: whether every write succeeded. */
function fill(sink:Writer, parts:Array<String>):Bool {
	for (part in parts)
		if (!sink.writeText(part).isOk())
			return false;
	return true;
}

function rejects(action:() -> Void):Bool {
	try {
		action();
		return false;
	} catch (_:Exception) {
		return true;
	}
}

/** A sink that counts its writes, to see what a `BufferedWriter` holds back. */
class Counting implements Writer {
	public var writes = 0;
	public var flushes = 0;
	public var text = "";

	public function new() {}

	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		writes++;
		text += buffer.getString(offset, length);
		return Ok();
	}

	public function flush():Result<Void, IoError> {
		flushes++;
		return Ok();
	}
}

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	_ = Files.removeTree(dir);
	Files.createDirectory(dir).unwrap();
	var path:std.fs.Path = dir + "/streams.txt";
	scoped var written = FileHandle.open(path, Write).unwrap();
	if (!fill(written, ["one ", "two ", "three"]))
		return 1;
	if (!written.write(Bytes.ofString("xx-four-xx"), 2, 6).isOk())
		return 2;
	written.close().unwrap();

	scoped var read = FileHandle.open(path, Read).unwrap();
	var head = Bytes.alloc(4);
	// A read may answer fewer bytes than asked, never more; at the end it answers 0.
	if (read.read(head).unwrap() != 4 || head.toString() != "one ")
		return 3;
	if (read.read(head, 1, 0).unwrap() != 0)
		return 4;
	if (drain(read) != "two three-four-")
		return 5;
	if (read.read(head).unwrap() != 0 || read.readAll().unwrap().length != 0)
		return 6;
	read.seek(4).unwrap();
	if (read.readText().unwrap() != "two three-four-")
		return 7;
	// A range outside the buffer is a misuse: it throws, whatever the stream.
	var probe = FileHandle.open(path, Read).unwrap();
	if (!rejects(() -> _ = probe.read(head, 3, 2)) || !rejects(() -> _ = probe.write(head, -1, 1))
		|| !rejects(() -> _ = probe.read(head, 5)))
		return 8;
	probe.close().unwrap();
	// A file opened to read cannot be written: the stream cannot do it.
	switch read.writeText("x") {
		case Err(Unsupported):
		case _:
			return 9;
	}
	read.close().unwrap();

	// Buffering: lines and delimiters from a file read ahead in small steps.
	Files.writeText(dir + "/lines.txt", "alpha\r\nbeta\n\ngamma;delta").unwrap();
	// In a block so the file is closed before the directory is removed: Windows cannot remove an open file.
	{
		scoped var lines = FileHandle.open(dir + "/lines.txt", Read).unwrap();
		var buffered = new BufferedReader(lines, 3);
		if (buffered.readLine().unwrap() != "alpha" || buffered.readLine().unwrap() != "beta"
			|| buffered.readLine().unwrap() != "")
			return 10;
		var part = buffered.readUntil(";".code).unwrap();
		if (part == null || part.toString() != "gamma")
			return 11;
		if (buffered.readLine().unwrap() != "delta" || buffered.readLine().unwrap() != null)
			return 12;
	}

	var counting = new Counting();
	var holding = new BufferedWriter(counting, 8);
	for (word in ["ab", "cd", "ef"])
		holding.writeText(word).unwrap();
	if (counting.writes != 0)
		return 13;
	// What no longer fits goes out first; a write as long as the buffer goes straight through.
	holding.writeText("ghi").unwrap();
	holding.writeText("0123456789").unwrap();
	if (counting.text != "abcdef" + "ghi" + "0123456789" || counting.writes != 3)
		return 14;
	holding.writeText("tail").unwrap();
	holding.flush().unwrap();
	if (counting.text != "abcdefghi0123456789tail" || counting.flushes != 1)
		return 15;
	{
		scoped var disposed = new BufferedWriter(counting);
		disposed.writeText("!").unwrap();
	}
	if (counting.text != "abcdefghi0123456789tail!")
		return 16;
	Files.removeTree(dir).unwrap();
	return 42;
}
