# Bytes

`std.bytes.Bytes` is a fixed-length sequence of bytes, read and written in place. `std.bytes.BytesBuffer` builds one
from pieces. Haxe's `haxe.io.Bytes` and `haxe.io.BytesBuffer` are the same types, so a value passes between Haxe's API
and std's as it is.

```haxe
import std.bytes.Bytes;

function header(length:Int):Bytes {
	var bytes = Bytes.alloc(8);
	bytes.setInt32(0, 0x48584E31);
	bytes.setInt32(4, length);
	return bytes;
}
```

## Making bytes

| Function | Makes |
| --- | --- |
| `Bytes.alloc(length)` | `length` zero bytes |
| `Bytes.ofString(text, encoding)` | the bytes of `text`: UTF-8 by default, or `Utf16`, its UTF-16 code units, little-endian |
| `Bytes.ofHex(text)` | the bytes two hexadecimal digits each spell, in either case; any other text throws |
| `Bytes.view(bytes, offset, length)` | `Bytes` sharing a range of `bytes`, which copies nothing and may be kept |
| `bytes.view(offset, length)` | a [`BytesView`](#reading-in-place) of a range, the whole by default |

For read-only access to a string's UTF-8 storage, use `text.utf8Bytes()` and read `get(offset)` up to
`text.byteLength()` (exclusive). Use `Bytes.ofString(text)` when you need a writable copy.

## Reading and writing

Numbers are little-endian: `get`/`set` a byte, `getUInt16`, `getInt32`, `getInt64`, `getFloat`, `getDouble` and their
setters. `blit` copies a range from other bytes, `fill` sets a range to one value, `sub` copies a range out, `compare`
orders two by their bytes, `getString(pos, length, encoding)` decodes a range, and `toHex` spells the bytes in lowercase
hexadecimal.

A read, a write, `sub` or `getString` outside the bytes is a misuse, and throws.

`getStruct<T>(pos)` reads a copy and `setStruct<T>(pos, value)` writes fields without changing the padding.
Use `Bytes.sizeOf<T>()` for the stride, including padding (see [Flat structs](ARENAS.md#flat-structs)).

## Reading in place

`bytes.view(offset, length)` is a `std.bytes.BytesView`: a range of the bytes, read where they lie. Making, slicing and passing one copies
no byte and makes no object. It is also what a [mapped file](FILES.md#mapped-files) gives (`file.view()`), and an
[arena's](ARENAS.md) memory (`slice.asView()`), so a parser that takes a `BytesView` reads all three.

```haxe
import std.bytes.BytesView;

function checksum(data:BytesView):Int {
	var sum = 0;
	for (index in 0...data.length)
		sum = sum * 31 + data.get(index);
	return sum;
}

function body(packet:Bytes):Int
	return checksum(packet.view(8)); // past the header
```

- It reads: `length`, `isEmpty()`, `get`, `getInt16`, `getUInt16`, `getInt32`, `getInt64`, `getFloat32`, `getFloat64`, `getStruct<T>` and
  `getString(position, count)`, with positions from the view's start. `slice(position, count)` is a part of it, `copyTo` copies a range
  into `Bytes`, and `toBytes()` copies all of it.
- It is a borrowed view ([error E1037](ERRORS.md#e1037-borrowed-view-escapes)): it stays in locals, arguments and results. To
  keep bytes, copy them or use the static `Bytes.view(bytes, offset, length)`, which makes `Bytes` that share the memory.
- All of its methods but `getString` and `toBytes` can be called from a [`@:noGc`](ERRORS.md#e1038-allocation-in-a-nogc-function) function, and so can
  `bytes.view()`.
- `BytesView.viewStructs(array)` is the memory of an array of flat structs, on HashLink and native targets.

## Buffers

`new BytesBuffer()` starts empty; `addByte`, `add`, `addBytes`, `addString(text, encoding)`, `addInt32`, `addInt64`,
`addFloat` and `addDouble` append, and `getBytes()` hands out what was added without copying it. The buffer copies its
bytes before its next addition, so what `getBytes` returned never changes.

To encode many times, keep one buffer. Once its storage has grown to the largest encoding, this allocates nothing:

```haxe
function send(buffer:BytesBuffer, items:Array<Item>, output:Writer):Result<Void, IoError> {
	buffer.reset();
	var start = buffer.reserve(4); // the length, not known yet
	buffer.writeVarUInt(items.length);
	for (item in items)
		buffer.writeInt32(item.id);
	buffer.patchInt32(start, buffer.length - start - 4);
	return buffer.writeTo(output);
}
```

- `writeByte`, `writeUInt16`, `writeInt32`, `writeUInt32`, `writeInt64`, `writeFloat` and `writeDouble` write numbers, little-endian;
  `writeVarUInt` and `writeVarInt` write them in unsigned and signed LEB128. `writeUtf8` writes text and `writeView` a `BytesView`,
  without making `Bytes` of either.
- `reserve(count)` answers where the bytes it makes room for start, and `patchInt32` and `patchByte` write there later, so a part goes
  after its length in the same buffer. Until then those bytes hold anything.
- `insertSize(start)` puts the size of what was added from `start` before it, in LEB128; `truncate(length)` takes back what was added
  after `length`. `takeBytes()` copies out what was added and empties the buffer, for results that are kept.
- `asView()` reads what was added in place, and `writeTo(output)` writes it to a `std.io.Writer`. Neither copies it nor shares the
  storage, as `getBytes()` does. Make the view once the writing is done: every method that changes the buffer (`add...`, `write...`,
  `patch...`, `reserve`, `ensure`, `reset`, `trim`) may move its storage, and so ends the views made before
  ([E1037](ERRORS.md#e1037-borrowed-view-escapes)).
- `reset()` empties the buffer and keeps its storage. `trim(maxCapacity)` lets go of what is past `maxCapacity` bytes (by default 65,536), for a
  buffer that waits for its next use.

A large result put together from parts, such as a file written section by section, fits `std.bytes.SegmentedBytes` better: it never
moves what was added, and `addShared` takes a whole `Bytes` without copying it. `toBytes()` joins the segments, or
`segmentBytes(index)` and `segmentLength(index)` give them one by one to write out.
