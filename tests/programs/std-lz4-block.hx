// std.compression.Lz4Block: blocks in the caller's buffers and the byte planes; std.fs.FileStamp and std.process.ShellQuote.
import std.bytes.Bytes;
import std.compression.Lz4Block;
import std.fs.FileStamp;
import std.fs.Files;
import std.fs.PublishedFile;
import std.fs.TempDir;
import std.process.ShellQuote;

function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

function blocks():Int {
	var source = Bytes.alloc(4000);
	for (index in 0...1000)
		source.setInt32(index * 4, index % 7 - 3);
	for (level in [Lz4Block.FAST, Lz4Block.COMPACT, Lz4Block.HIGH]) {
		var block = Lz4Block.compress(source, level), target = Bytes.alloc(Lz4Block.maxCompressedSize(4000));
		if (block.length >= 4000 || Lz4Block.decompress(block, 0, block.length, 4000).compare(source) != 0)
			return 1;
		if (Lz4Block.compressInto(source, 4000, target, level) != block.length
			|| target.sub(0, block.length).compare(block) != 0)
			return 2;
		if (Lz4Block.compressInto(source, 4000, Bytes.alloc(4), level) != 0
			|| Lz4Block.compressInto(source, 0, target, level) != 0)
			return 3;
		if (!throws(() -> {
			Lz4Block.decompress(block, 0, block.length, 3999);
		}) || !throws(() -> {
			Lz4Block.decompress(block, 1, block.length, 4000);
		}) || !throws(() -> {
			Lz4Block.compressInto(source, 4001, target, level);
		}))
			return 4;
	}
	return 0;
}

function planes():Int {
	var source = Bytes.alloc(4003);
	for (index in 0...1000)
		source.setInt32(3 + index * 4, (index % 2 == 0 ? index : -index) * 3);
	for (zigzag in [false, true]) {
		var split = Bytes.alloc(4003);
		split.blit(0, source, 0, 3);
		Lz4Block.transpose4(source, 3, split, 3, 1000, zigzag);
		var block = Lz4Block.compress(split, Lz4Block.HIGH);
		if (Lz4Block.decompressTranspose4(block, 0, block.length, 3, 1000, zigzag).compare(source) != 0)
			return 11;
	}
	var wide = Bytes.alloc(800), split = Bytes.alloc(800), back = Bytes.alloc(800);
	for (index in 0...100)
		wide.setDouble(index * 8, index * 1.5);
	Lz4Block.transpose8(wide, 0, split, 0, 100);
	var block = Lz4Block.compress(split, Lz4Block.HIGH);
	Lz4Block.decompressTranspose8To(block, 0, block.length, back.getData(), 100);
	if (back.compare(wide) != 0)
		return 12;
	return throws(() -> Lz4Block.transpose4(wide, 1, split, 0, 200, false))
		&& throws(() -> Lz4Block.transpose8(wide, 0, split, 8, 100)) ? 0 : 13;
}

function files():Int {
	scoped var directory = TempDir.create("haxeon-lz4-block").unwrap();
	var path = directory.path.toString() + "/kept", next = directory.path.toString() + "/next";
	if (FileStamp.read(path) != null)
		return 21;
	Files.writeText(path, "one").unwrap();
	var first = FileStamp.read(path);
	if (first == null || first.length != FileStamp.BYTES)
		return 22;
	Files.writeText(next, "second").unwrap();
	PublishedFile.replace(next, path);
	PublishedFile.startWriting(path);
	var second = FileStamp.read(path), again = FileStamp.read(path);
	if (second == null || again == null || first.compare(second) == 0 || second.compare(again) != 0
		|| Files.readText(path).unwrap() != "second" || FileStamp.read(next) != null)
		return 23;
	return throws(() -> PublishedFile.replace(next, path)) ? 0 : 24;
}

function quoting():Int
	return ShellQuote.posix("it's $HOME") == "'it'\\''s $HOME'" && ShellQuote.windows('a "b" c') == '"a \\"b\\" c"'
		? 0 : 31;

function main():Int {
	for (check in [blocks, planes, files, quoting]) {
		var failure = check();
		if (failure != 0)
			return failure;
	}
	return 42;
}
