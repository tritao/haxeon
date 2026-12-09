# Streams

`std.io.Reader` and `std.io.Writer` are a source and a sink of bytes, read and written a part at a time. An open file
(`std.fs.FileHandle`, which is both), a child's streams (`ChildOutput`, `ChildInput`) and the
[standard streams](#the-standard-streams) are ones; code that takes a `Reader` or a `Writer` works with each.

```haxe
import std.io.IoError;
import std.io.Reader;

/** How many lines a source holds. */
function lines(source:Reader):Result<Int, IoError> {
	var text = try source.readText();
	return Ok(text.split("\n").length);
}
```

Every stream fails the same ways, with a `std.io.IoError`, so code that copies a file to a child's input handles one
error:

| Case | When |
| --- | --- |
| `Closed` | the other end is gone: a pipe no one reads any more, a child's input after it exited |
| `TimedOut` | the operation waited longer than the stream allows (`ChildOutput.readWithin`) |
| `Unsupported` | the stream cannot do this: writing a file opened to read, seeking a pipe, reading the standard input on Wasm |
| `Io(code, message)` | another failure, with the system's code and message |

What opens a stream keeps its own package's error, where the cases matter: opening a file fails with a `FileError`
(`NotFound`, `PermissionDenied`), starting a program with a `ProcessError`.

| Method | Does |
| --- | --- |
| `read(buffer, offset, length)` | reads up to `length` bytes into `buffer` from `offset` (by default to its end): how many it read, which may be fewer than asked, and 0 at the source's end |
| `readAll()` | reads to the end, and answers all of it |
| `readText()` | reads to the end, and answers it as UTF-8 text |
| `write(buffer, offset, length)` | writes `length` bytes of `buffer` from `offset` (by default all of it), every one of them |
| `writeText(text)` | writes `text` as UTF-8 |
| `flush()` | hands on what the sink holds back, such as standard output's buffer; most sinks hold nothing |

A range outside the buffer is a misuse, and throws.

## Buffering

A stream holds nothing back unless it is wrapped, so a file left unclosed loses nothing:

- `new BufferedReader(source, capacity)` reads ahead from `source`, `capacity` bytes at a time (16 KiB by default), so
  reading a little at a time costs a read of the source per buffer. It adds `readLine()`, the next line without its
  `"\n"` or `"\r\n"` (null when nothing is left), and `readUntil(byte)`, the bytes up to the next `byte`.
- `new BufferedWriter(sink, capacity)` holds what it is written until it is full or flushed, so many small writes cost
  one write of the sink. Disposing of it (`scoped`) flushes it; call `flush()` first to know whether that worked.

```haxe
import std.fs.FileHandle;
import std.io.BufferedReader;

function firstLine(path:String):Result<Null<String>, String> {
	scoped var file = switch FileHandle.open(path, Read) {
		case Ok(file): file;
		case Err(error): return Err(error.describe());
	};
	return new BufferedReader(file).readLine().mapErr(error -> error.describe());
}
```

## Writing a stream

`Reader` and `Writer` are interfaces with default methods. A source implements `Reader` and writes
`readRange(buffer, offset, length)`, which `read` calls with a range it has checked and that is not empty; a sink
implements `Writer` and writes `writeRange`, and `flush` when it holds bytes back. The other methods come with the
interface, and a stream may write its own. A stream that is both, as an open file is, implements both.

```haxe
import std.bytes.Bytes;
import std.io.IoError;
import std.io.Reader;

/** The same byte, forever. */
class Repeat implements Reader {
	final value:Int;

	public function new(value:Int)
		this.value = value;

	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, IoError> {
		buffer.fill(offset, length, value);
		return Ok(length);
	}
}
```

## The standard streams

`std.io.Stdio.stdin()`, `stdout()` and `stderr()` are the process's standard input, output and error, as the system or
the parent process connected them: a terminal, a pipe or a file. Writing a pipe whose reader is gone fails with
`Closed`.

```haxe
import std.io.Stdio;

function main() {
	var text = Stdio.stdin().readText().unwrap();
	Stdio.stdout().writeText(text.toUpperCase()).unwrap();
	Stdio.stdout().flush().unwrap();
}
```

- A read of the input answers what has arrived, waiting only while nothing has.
- The output and error go in order with `Sys.print`, `trace` and Haxe's `Sys.stdout()`, which write the same streams.
  The output holds bytes back until `flush`, a newline on a terminal, or the program's end; the error holds nothing
  back.
- On Windows the C runtime writes the output and error in text mode, which writes `"\n"` as `"\r\n"`.
  `Stdio.setBinary()`, called before the first read or write, makes the input and output carry bytes unchanged, for a
  protocol framed by byte counts.
- On Wasm the output and error go to the host, which hands them on a line at a time (`flush` hands on the rest), and a
  read of the input answers `Unsupported`.

Haxe's `Sys.stdin()`, `Sys.stdout()` and `Sys.stderr()` are these streams as `haxe.io.Input` and `Output`.
