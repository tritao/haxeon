import std.bytes.Bytes;
import std.bytes.BytesView;
import std.fs.Files;
import std.fs.MappedFile;
import std.fs.Path;
import std.fs.TempDir;

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** Bytes over several pages, each telling where it is. */
function pattern(size:Int):Bytes {
	var bytes = Bytes.alloc(size);
	for (index in 0...size)
		bytes.set(index, index * 7 + (index >> 8));
	return bytes;
}

/** Maps `path`, which is there. */
function open(path:Path):MappedFile
	return switch MappedFile.openRead(path) {
		case Ok(file): file;
		case Err(error): throw Exception(error.describe());
	};

/** The sum of a view's bytes, which it only borrows. */
function sum(view:BytesView):Int {
	var total = 0;
	for (index in 0...view.length)
		total += view.get(index);
	return total;
}

/** A view of a view, given back: it reads the file its caller opened. */
function middle(view:BytesView):BytesView
	return view.slice(view.length >> 2, view.length >> 1);

/** Reads through views, whole, sliced and typed. */
function views(file:MappedFile, expected:Bytes):Int {
	if (file.length != expected.length || file.isDisposed())
		return 1;
	var all = file.view();
	for (index in 0...all.length)
		if (all.get(index) != expected.get(index))
			return 2;
	var part = file.view(4090, 20);
	if (part.length != 20 || part.getInt32(3) != expected.getInt32(4093)
		|| part.getInt64(5) != expected.getInt64(4095) || part.getUInt16(6) != expected.getUInt16(4096))
		return 3;
	var inner = part.slice(4, 16);
	if (inner.length != 16 || inner.get(0) != expected.get(4094) || inner.slice(2, 3).length != 3)
		return 4;
	if (middle(all).get(0) != expected.get(all.length >> 2))
		return 5;
	var copy = inner.toBytes(), target = Bytes.alloc(8);
	inner.copyTo(1, target, 2, 5);
	if (copy.length != 16 || copy.compare(expected.sub(4094, 16)) != 0 || target.get(1) != 0
		|| target.get(2) != expected.get(4095) || target.get(6) != expected.get(4099) || target.get(7) != 0)
		return 6;
	if (!throws(() -> file.view(-1)) || !throws(() -> file.view(0, file.length + 1))
		|| !throws(() -> file.view(file.length + 1)) || file.view(file.length).length != 0)
		return 7;
	if (!throws(() -> file.view(4090, 20).get(20)) || !throws(() -> file.view(4090, 20).getInt32(17))
		|| !throws(() -> file.view(4090, 20).get(-1)) || !throws(() -> file.view(4090, 20).slice(10, 11)))
		return 8;
	return 0;
}

/** Evicted pages read the same again, and advice changes nothing a read sees. */
function eviction(file:MappedFile, expected:Bytes):Int {
	var before = sum(file.view());
	file.adviseSequential();
	file.evict();
	if (sum(file.view()) != before)
		return 11;
	file.adviseRandom();
	// Part of a page, across a page's end, and nothing.
	file.evict(5000, 1);
	file.evict(4000, 9000);
	file.evict(file.length, 0);
	if (sum(file.view()) != before || file.view(5000, 1).get(0) != expected.get(5000))
		return 12;
	if (!throws(() -> file.evict(-1, 1)) || !throws(() -> file.evict(0, file.length + 1)))
		return 13;
	return 0;
}

/**
 * `file.dispose()` out of the caller's sight: a view may not be read after it where the compiler sees the call (E1037), and
 * `disposal` reads one to see that it throws.
 */
function finish(file:MappedFile):Void
	file.dispose();

/**
 * Two reads of one view with the file's end between them, out of sight: what the first found of the mapping does not hold for the
 * second, in an optimized build too.
 */
function readsAround(file:MappedFile):Int {
	var view = file.view(100, 8), before = view.getInt32(0);
	finish(file);
	return before + view.getInt32(0);
}

/** A loop that ends the file after its 50th read: the 51st throws. `done[0]` counts the reads made. */
function endsMidLoop(file:MappedFile, done:Array<Int>):Int {
	var view = file.view(100, 100), sum = 0;
	for (index in 0...100) {
		sum += view.get(index);
		done[0]++;
		if (index == 49)
			finish(file);
	}
	return sum;
}

/** After `dispose` views throw; `Bytes` the file gave out stay readable. */
function disposal(path:Path, expected:Bytes):Int {
	var file = open(path);
	var view = file.view(100, 10);
	if (view.get(0) != expected.get(100))
		return 21;
	finish(file);
	finish(file);
	if (!file.isDisposed() || !throws(() -> file.view()) || !throws(() -> file.bytes())
		|| !throws(() -> file.evict()) || !throws(() -> file.adviseRandom()))
		return 22;
	#if !wasm
	var threw = false;
	try {
		view.get(0);
	} catch (_:Exception) {
		threw = true;
	}
	if (!threw)
		return 23;
	if (!throws(() -> _ = readsAround(open(path))))
		return 26;
	var done = [0];
	if (!throws(() -> _ = endsMidLoop(open(path), done)) || done[0] != 50)
		return 27;
	#end
	if (file.length != expected.length)
		return 23;
	var shared = open(path);
	var kept = shared.bytes(), part = Bytes.view(kept, 9000, 50);
	var lent = shared.view(9000, 50);
	finish(shared);
	#if !wasm
	if (!throws(() -> lent.get(0)))
		return 25;
	#end
	if (kept.length != expected.length || kept.compare(expected) != 0 || part.get(49) != expected.get(9049))
		return 24;
	return 0;
}

/** Runs `check` on the file mapped, for the call. */
function mapped(path:Path, expected:Bytes, check:(MappedFile, Bytes) -> Int):Int {
	scoped var file = open(path);
	return check(file, expected);
}

/** An empty file has no bytes; what is not a file to read is an error. */
function edges(directory:Path):Int {
	var empty = directory.join("empty.bin");
	if (Files.write(empty, Bytes.alloc(0)).isErr())
		return 31;
	{
		scoped var file = open(empty);
		if (file.length != 0 || file.view().length != 0 || file.bytes().length != 0)
			return 32;
		file.evict();
		file.adviseSequential();
	}
	switch MappedFile.openRead(directory.join("missing.bin")) {
		case Err(Io(_, message)) if (message.byteLength() > 0):
		case _: return 33;
	}
	switch MappedFile.openRead(directory) {
		case Err(Io(_, message)) if (message.byteLength() > 0):
		case _: return 34;
	}
	return 0;
}

function main():Int {
	var directory = TempDir.create("std-mapped-file-").unwrap().path;
	defer {
		_ = Files.removeTree(directory);
	}
	var expected = pattern(20003), path = directory.join("data.bin");
	if (Files.write(path, expected).isErr())
		return 41;
	for (failure in [
		mapped(path, expected, views),
		mapped(path, expected, eviction),
		disposal(path, expected),
		edges(directory)
	])
		if (failure != 0)
			return failure;
	return 42;
}
