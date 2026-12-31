package std.fs;

import std.bytes.Bytes;
import std.fs.EntryKind;
import std.fs.FileNatives;
import std.fs.FileNatives.RootHandle;
import std.fs.FileNatives.WriteMode;

// What `Files` and `Root` do, written once: each takes the root it resolves paths beneath, null for the process's own
// view, and turns the natives' answer into a Result.

// While `std.build.InputFiles` records, whole-file reads, listings, queries and writes by path (not beneath a `Root`, whose paths
// name no file on their own) are noted as `sys.io.File` and `sys.FileSystem` note theirs.

internal function read(root:Null<RootHandle>, path:Path):Result<Bytes, FileError> {
	var bytes = FileNatives.read(root, path.toString());
	if (bytes == null) {
		var error = FileNatives.lastError();
		if (root == null && FileObservation.isRecording())
			FileObservation.readFailed(path.toString());
		return Err(error);
	}
	if (root == null && FileObservation.isRecording())
		FileObservation.bytesRead(path.toString(), bytes);
	return Ok(bytes);
}

internal function readText(root:Null<RootHandle>, path:Path):Result<String, FileError> {
	var text = FileNatives.readText(root, path.toString());
	if (text == null) {
		var error = FileNatives.lastError();
		if (root == null && FileObservation.isRecording())
			FileObservation.readFailed(path.toString());
		return Err(error);
	}
	if (root == null && FileObservation.isRecording())
		FileObservation.textRead(path.toString(), text);
	return Ok(text);
}

internal function write(root:Null<RootHandle>, path:Path, content:Bytes, mode:WriteMode):Result<Void, FileError> {
	if (root == null)
		FileObservation.wrote(path.toString());
	return done(FileNatives.write(root, path.toString(), content, mode));
}

internal function writeAtomic(root:Null<RootHandle>, path:Path, content:Bytes):Result<Void, FileError> {
	if (root == null)
		FileObservation.wrote(path.toString());
	return done(FileNatives.writeAtomic(root, path.toString(), content, true));
}

internal function metadata(root:Null<RootHandle>, path:Path, follow:Bool):Result<Metadata, FileError> {
	var found = FileNatives.metadata(root, path.toString(), follow);
	// Read before anything else calls a native, which would replace the failure's reason.
	var result:Result<Metadata, FileError> = found == null ? Err(FileNatives.lastError()) : Ok(found);
	// One query answers both "is it there" and "is it a directory", so both are noted.
	if (root == null && follow && FileObservation.isRecording()) {
		FileObservation.existsQuery(path.toString(), found != null);
		FileObservation.directoryQuery(path.toString(), found != null && found.isDirectory());
	}
	return result;
}

internal function setPermissions(root:Null<RootHandle>, path:Path, permissions:Int):Result<Void, FileError>
	return done(FileNatives.setPermissions(root, path.toString(), permissions & 0x1FF));

internal function setExecutable(root:Null<RootHandle>, path:Path, executable:Bool):Result<Void, FileError> {
	var described = try metadata(root, path, true);
	if (described.permissions == 0)
		return Ok();
	var next = executable ? (described.permissions | ((described.permissions & 0x124) >> 2) | 0x40)
		: (described.permissions & ~0x49);
	return setPermissions(root, path, next);
}

internal function list(root:Null<RootHandle>, path:Path):Result<Array<Entry>, FileError> {
	var entries = FileNatives.list(root, path.toString());
	if (entries == null) {
		var error = FileNatives.lastError();
		if (root == null && FileObservation.isRecording())
			FileObservation.listingFailed(path.toString());
		return Err(error);
	}
	if (root == null && FileObservation.isRecording())
		FileObservation.listingRead(path.toString(), [for (entry in entries) entry.name]);
	return Ok(entries);
}

internal function createDirectory(root:Null<RootHandle>, path:Path):Result<Void, FileError> {
	if (FileNatives.createDirectory(root, path.toString()))
		return Ok();
	var error = FileNatives.lastError();
	switch error {
		case AlreadyExists:
			return isDirectory(root, path) ? Ok() : Err(AlreadyExists);
		case NotFound:
			var parent = path.parent();
			if (parent == null)
				return Err(error);
			try createDirectory(root, parent);
			// The parent exists now; another process may have made `path` meanwhile.
			if (FileNatives.createDirectory(root, path.toString()))
				return Ok();
			var retried = FileNatives.lastError();
			return isDirectory(root, path) ? Ok() : Err(retried);
		default:
			return Err(error);
	}
}

internal function remove(root:Null<RootHandle>, path:Path):Result<Void, FileError>
	return switch delete(root, path) {
		case Err(NotFound): Ok();
		case other: other;
	}

internal function delete(root:Null<RootHandle>, path:Path):Result<Void, FileError> {
	var text = path.toString();
	var described = FileNatives.metadata(root, text, false);
	if (described == null)
		return Err(FileNatives.lastError());
	return done(described.kind == Directory ? FileNatives.deleteDirectory(root, text) : FileNatives.deleteFile(root,
		text));
}

internal function removeTree(root:Null<RootHandle>, path:Path):Result<Void, FileError> {
	// A root cannot remove itself, so it does not remove what it holds on the way either.
	if (root != null && path.toString() == ".")
		return Err(PermissionDenied);
	var described = FileNatives.metadata(root, path.toString(), false);
	if (described == null)
		return switch FileNatives.lastError() {
			case NotFound: Ok();
			case error: Err(error);
		}
	if (described.kind == Directory) {
		var entries = FileNatives.list(root, path.toString());
		if (entries == null)
			return Err(FileNatives.lastError());
		for (entry in entries) {
			var child = path.join(entry.name);
			if (entry.kind == Directory) {
				try removeTree(root, child);
			} else {
				try remove(root, child);
			}
		}
	}
	return remove(root, path);
}

internal function rename(root:Null<RootHandle>, path:Path, target:Path):Result<Void, FileError>
	return done(FileNatives.rename(root, path.toString(), target.toString()));

internal function copy(root:Null<RootHandle>, path:Path, target:Path):Result<Void, FileError> {
	var sourceMeta = try metadata(root, path, true);
	var bytes = try read(root, path);
	try write(root, target, bytes, Replace);
	if (sourceMeta.permissions != 0)
		try setPermissions(root, target, sourceMeta.permissions);
	return Ok();
}

internal function walk(root:Null<RootHandle>, path:Path, enter:Null<Path->Bool>):Result<Array<Entry>, FileError> {
	var found:Array<Entry> = [];
	try walkBeneath(root, path, Path.of("."), enter, found);
	return Ok(found);
}

/** Adds what is beneath `path.join(relative)` to `found`, named relative to `path`, each directory before its entries. */
internal function walkBeneath(root:Null<RootHandle>, path:Path, relative:Path, enter:Null<Path->Bool>,
		found:Array<Entry>):Result<Void, FileError> {
	var entries = try list(root, path.join(relative));
	for (entry in entries) {
		var named = relative.join(entry.name);
		found.push(Entry(named.toString(), entry.kind));
		// A symbolic link is listed, never entered: one leading back up the tree would never end.
		if (entry.kind == Directory && (enter == null || enter(path.join(named))))
			try walkBeneath(root, path, named, enter, found);
	}
	return Ok();
}

internal function copyTree(root:Null<RootHandle>, path:Path, target:Path):Result<Void, FileError> {
	var described = try metadata(root, path, true);
	if (described.kind != Directory)
		return Err(NotADirectory);
	// The whole tree is listed before anything is made, so a target beneath `path` is not copied into itself.
	var entries = try walk(root, path, null);
	try createDirectory(root, target);
	for (entry in entries) {
		var source = path.join(entry.name), copied = target.join(entry.name);
		switch entry.kind {
			case Directory:
				try createDirectory(root, copied);
			case File:
				try copy(root, source, copied);
			case SymbolicLink:
				// What the link leads to is copied when it is a file; a linked directory could lead back up the tree.
				var linked = try metadata(root, source, true);
				if (linked.kind != File)
					return Err(Unsupported);
				try copy(root, source, copied);
			case Other:
				return Err(Unsupported);
		}
	}
	return Ok();
}

internal function isDirectory(root:Null<RootHandle>, path:Path):Bool {
	var described = FileNatives.metadata(root, path.toString(), true);
	return described != null && described.kind == Directory;
}

/** The result of a change that `succeeded`, or why it did not. */
internal function done(succeeded:Bool):Result<Void, FileError>
	return succeeded ? Ok() : Err(FileNatives.lastError());
