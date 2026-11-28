# Streams

`std.io.Reader` and `std.io.Writer` are a source and a sink of bytes, read and written a part at a time. A file
(`FileHandle.reader()`, `FileHandle.writer()`), a child's streams (`ChildOutput`, `ChildInput`) and the
[standard streams](#the-standard-streams) are ones; code that takes a `Reader` or a `Writer` works with each.

```haxe
import std.io.Reader;

/** How many lines a source holds, whatever it fails with. */
function lines<E>(source:Reader<E>):Result<Int, E> {
	var text = try source.readText();
	return Ok(text.split("\n").length);
}
```

A stream's failures are its own: `Reader<E>` and `Writer<E>` fail with `E`, a `FileError` for a file and a
`ProcessError` for a child.

| Method | Does |
| --- | --- |
| `read(buffer, offset, length)` | reads up to `length` bytes into `buffer` from `offset` (by default to its end): how many it read, which may be fewer than asked, and 0 at the source's end |
| `readAll()` | reads to the end, and answers all of it |
| `readText()` | reads to the end, and answers it as UTF-8 text |
| `write(buffer, offset, length)` | writes `length` bytes of `buffer` from `offset` (by default all of it), every one of them |
| `writeText(text)` | writes `text` as UTF-8 |
| `flush()` | hands on what the sink holds back, such as standard output's buffer; most sinks hold nothing |

A range outside the buffer is a misuse, and throws.

## Writing a stream

`Reader` and `Writer` are abstract classes. A source extends `Reader` and writes `readRange(buffer, offset, length)`,
which `read` calls with a range it has checked and that is not empty; a sink extends `Writer` and writes
`writeRange`, and overrides `flush` when it holds bytes back. The other methods come with them.

```haxe
import std.bytes.Bytes;
import std.io.Reader;

/** The same byte, forever. */
class Repeat extends Reader<Void> {
	final value:Int;

	public function new(value:Int)
		this.value = value;

	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, Void> {
		buffer.fill(offset, length, value);
		return Ok(length);
	}
}
```

## The standard streams

`std.io.Standard.input()`, `output()` and `error()` are the process's standard input, output and error, as the system
or the parent process connected them: a terminal, a pipe or a file. Each fails as a file does, with a `FileError`.

```haxe
import std.io.Standard;

function main() {
	var text = Standard.input().readText().unwrap();
	Standard.output().writeText(text.toUpperCase()).unwrap();
	Standard.output().flush().unwrap();
}
```

- A read of the input answers what has arrived, waiting only while nothing has.
- The output and error go in order with `Sys.print`, `trace` and Haxe's `Sys.stdout()`, which write the same streams.
  The output holds bytes back until `flush`, a newline on a terminal, or the program's end; the error holds nothing
  back.
- On Windows the C runtime writes the output and error in text mode, which writes `"\n"` as `"\r\n"`.
- On Wasm the output and error go to the host, which hands them on a line at a time (`flush` hands on the rest), and a
  read of the input answers `Unsupported`.

Haxe's `Sys.stdin()`, `Sys.stdout()` and `Sys.stderr()` are these streams as `haxe.io.Input` and `Output`.
