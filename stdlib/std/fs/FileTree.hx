package std.fs;

import std.fs.Files;
#if !wasm
import std.process.Command;
import std.process.Environment;
#end

/*
 * Directory tree operations, called as `FileTree.walk(root)` after `import std.fs.FileTree;`. Each operation returns a
 * `Result` with `FileError` on failure and works on both the host filesystem and Wasm's in-memory filesystem.
 */

/**
 * Lists every entry beneath `root` as sorted relative paths (using `/` separators), without `.` or `..`.
 * Symbolic links are listed without being followed.
 */
function walk(root:Path):Result<Array<String>, FileError> {
	final entries = try Files.walk(root);
	var paths = [for (entry in entries) entry.name];
	paths.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
	return Ok(paths);
}

/**
 * Deletes `path` and everything beneath it recursively; succeeds with `Ok()` when nothing is at `path`.
 * A symbolic link is removed itself without following it. A Git checkout is deleted too: Git writes its objects read-only and
 * Windows deletes no read-only file, so when a directory is refused there, `cmd`'s `rmdir /s /q` deletes it. A path holding `%`
 * keeps its error, as `cmd` would expand it into another path.
 */
function removeAll(path:Path):Result<Void, FileError> {
	final removed = Files.removeTree(path);
	#if !wasm
	if (removed.isErr() && Environment.operatingSystem() == Windows && path.toString().indexOf("%") < 0) {
		final directory = path.toString().replace("/", "\\");
		// Its status says little about what was left, which the removal after it reports.
		_ = Command.shell('rmdir /s /q "$directory"').output();
		return Files.removeTree(path);
	}
	#end
	return removed;
}

/**
 * Copies `from` to `to` recursively. When `from` is a directory, creates `to` and its subdirectories and copies all
 * entries beneath it; when `from` is a file, creates any missing parent directories of `to` and copies the file.
 */
function copyAll(from:Path, to:Path):Result<Void, FileError> {
	final described = try Files.metadata(from);
	if (described.isDirectory())
		return Files.copyTree(from, to);
	if (described.isFile()) {
		final parent = to.parent();
		if (parent != null)
			try Files.createDirectory(parent);
		return Files.copy(from, to);
	}
	return Err(Unsupported);
}
