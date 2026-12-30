// std.fs.Files (writeBytesAtomic, writeTextAtomic) and std.fs.FileTree (walk, removeAll, copyAll).
import std.bytes.Bytes;
import std.fs.FileError;
import std.fs.FileTree;
import std.fs.Files;
import std.fs.Path;
#if !wasm
import std.process.Environment;
#end

final baseDir = "out/std-fs-tree-atomic-"
	+ programStem();

function isOk<T>(result:Result<T, FileError>):Bool
	return switch result {
		case Ok(_): true;
		case Err(_): false;
	}

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	var root = Path.of(baseDir);
	// Clean any stale output from a prior run.
	if (!isOk(FileTree.removeAll(root)))
		return 1;
	defer _ = FileTree.removeAll(root);

	if (!isOk(Files.createDirectory(root)))
		return 2;

	// 1. Files.writeBytesAtomic & Files.writeTextAtomic (String and Path arguments).
	var binPath = root.join("data.bin");
	var payload1 = Bytes.ofHex("deadbeef01020304");
	if (!isOk(Files.writeBytesAtomic(binPath.toString(), payload1)))
		return 3;
	var read1 = switch Files.read(binPath) {
		case Ok(b): b;
		case Err(_): return 4;
	};
	if (read1.compare(payload1) != 0)
		return 5;

	// Atomic overwrite replaces content cleanly without leaving sibling temp files.
	var payload2 = Bytes.ofHex("cafebabe");
	if (!isOk(Files.writeBytesAtomic(binPath, payload2)))
		return 6;
	var read2 = switch Files.read(binPath) {
		case Ok(b): b;
		case Err(_): return 7;
	};
	if (read2.compare(payload2) != 0)
		return 8;

	var textPath = root.join("note.txt");
	if (!isOk(Files.writeTextAtomic(textPath.toString(), "first line")))
		return 9;
	if (!isOk(Files.writeTextAtomic(textPath, "updated café")))
		return 10;
	var readText = switch Files.readText(textPath) {
		case Ok(s): s;
		case Err(_): return 11;
	};
	if (readText != "updated café")
		return 12;

	// Atomic write into a missing parent directory fails with NotFound and leaves no temp file.
	switch Files.writeBytesAtomic(root.join("missing/file.bin"), payload2) {
		case Err(NotFound):
		default:
			return 13;
	}
	switch Files.writeTextAtomic(root.join("missing/file.txt"), "x") {
		case Err(NotFound):
		default:
			return 14;
	}

	// Only our two files should exist in root (no leftover temp files).
	var rootEntries = switch FileTree.walk(root.toString()) {
		case Ok(list): list;
		case Err(_): return 15;
	};
	if (rootEntries.join(",") != "data.bin,note.txt")
		return 16;

	// 2. FileTree.walk returns sorted relative paths across nested directories.
	var srcTree = root.join("src");
	if (!isOk(Files.createDirectory(srcTree.join("b/deep"))) || !isOk(Files.createDirectory(srcTree.join("a"))))
		return 17;
	if (!isOk(Files.writeTextAtomic(srcTree.join("z.txt"), "z"))
		|| !isOk(Files.writeTextAtomic(srcTree.join("a/one.txt"), "one"))
		|| !isOk(Files.writeTextAtomic(srcTree.join("b/deep/two.txt"), "two")))
		return 18;

	var walked = switch FileTree.walk(srcTree.toString()) {
		case Ok(list): list;
		case Err(_): return 19;
	};
	var expected = "a,a/one.txt,b,b/deep,b/deep/two.txt,z.txt";
	if (walked.join(",") != expected)
		return 20;

	// Walking a missing directory returns NotFound.
	switch FileTree.walk(root.join("does-not-exist")) {
		case Err(NotFound):
		default:
			return 21;
	}

	// 3. FileTree.copyAll copies a whole directory tree and also handles single files.
	var dstTree = root.join("dst");
	if (!isOk(FileTree.copyAll(srcTree.toString(), dstTree.toString())))
		return 22;
	var copiedWalk = switch FileTree.walk(dstTree) {
		case Ok(list): list;
		case Err(_): return 23;
	};
	if (copiedWalk.join(",") != expected)
		return 24;
	if (Files.readText(dstTree.join("a/one.txt")).unwrapOr("") != "one"
		|| Files.readText(dstTree.join("b/deep/two.txt")).unwrapOr("") != "two"
		|| Files.readText(dstTree.join("z.txt")).unwrapOr("") != "z")
		return 25;

	var singleDest = root.join("single/nested/copied.txt");
	if (!isOk(FileTree.copyAll(textPath, singleDest)))
		return 26;
	if (Files.readText(singleDest).unwrapOr("") != "updated café")
		return 27;

	// 4. FileTree.removeAll removes the directory tree and is idempotent on missing paths.
	if (!isOk(FileTree.removeAll(dstTree.toString())))
		return 28;
	switch Files.metadata(dstTree) {
		case Err(NotFound):
		default:
			return 29;
	}
	if (!isOk(FileTree.removeAll(dstTree)))
		return 30;

	return 42;
}
