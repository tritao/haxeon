import std.Exception;
import std.bytes.Bytes;
import std.fs.FileError;
import std.fs.Files;
import std.fs.Path;
import std.fs.Root;
import std.fs.TempDir;
#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end

// This build's own directory: the test driver runs a program's builds at once, and on Windows in one directory.
final dir = "out/std-fs-" + programStem();

// std.fs answers each operation with a Result whose Err names the failure, on the runtime's natives and on Wasm's
// in-memory filesystem alike: reads and writes, create and atomic writes, metadata, listings, directories made with
// their parents, remove (succeeds on nothing) against delete (NotFound), whole trees, renames and copies, and the
// canonical path two spellings of one file share, and trees walked (pruned where asked) and copied whole.

function failure<T>(result:Result<T, FileError>):String
	return switch result {
		case Ok(_): "ok";
		case Err(error): error.describe();
	}

function paths():Int {
	var root:Path = "a//b/./c/";
	if (root.toString() != "a/b/c" || root.name() != "c" || root.parent()?.toString() != "a/b")
		return 1;
	if (Path.of("").toString() != "." || Path.of("/").parent() != null || Path.of("c").parent()?.toString() != ".")
		return 2;
	if (Path.of("/x").parent()?.toString() != "/" || Path.of("a/../b").toString() != "a/../b")
		return 3;
	if (root.join("d.txt").toString() != "a/b/c/d.txt" || root.join("/abs").toString() != "/abs"
		|| Path.of(".").join("e").toString() != "e")
		return 4;
	if (Path.of("x/archive.tar.gz").extension() != "gz" || Path.of(".hidden").extension() != ""
		|| !Path.of("/x").isAbsolute() || Path.of("x").isAbsolute())
		return 5;
	if (Path.of("./a").toString() != "a" || Path.of("a/.").toString() != "a" || Path.of("a/./b").toString() != "a/b"
		|| Path.of("a//b").toString() != "a/b" || Path.of("a/").toString() != "a")
		return 31;
	var clean = "/café/.hidden/../a.b/終";
	if (Path.of(clean).toString() != clean || Path.of(".").toString() != ".")
		return 32;
	#if !wasm
	if (Environment.operatingSystem() == OperatingSystem.Windows) {
		if (Path.of("C:\\dir\\file").toString() != "C:/dir/file" || Path.of("C:/").toString() != "C:/"
			|| Path.of("//server/share/file").toString() != "//server/share/file")
			return 33;
	} else if (Path.of("a\\b").toString() != "a\\b" || Path.of("//a/b").toString() != "/a/b")
		return 34;
	#end
	return 0;
}

/** Drive and share rules, whatever the host. */
function windowsRules():Int {
	var at = (text:String) -> Path.ofSystem(text, true);
	var up = (text:String) -> at(text).parent(true)?.toString() ?? "none";
	if (up("D:/a") != "D:/" || up("D:\\a\\b") != "D:/a" || up("D:/") != "none" || up("D:") != "." || up("D:a") != ".")
		return 40;
	if (up("//server/share/a") != "//server/share" || up("//server/share") != "none"
		|| up("\\\\server\\share\\a\\b") != "//server/share/a")
		return 41;
	if (at("D:").isAbsolute(true) || !at("D:/").isAbsolute(true) || at("D://").toString() != "D:/"
		|| at("D:/a").root(true) != "D:/" || at("//server/share/a").name(true) != "a" || at("D:/").name(true) != "")
		return 42;
	if (ancestorText("D:/a/b", true) != "D:/a/b|D:/a|D:/" || ancestorText("//server/share/a", true)
		!= "//server/share/a|//server/share")
		return 43;
	if (at("../c").resolve(at("D:/a/b"), true).toString() != "D:/a/c"
		|| at("../../../x").resolve(at("D:/a"), true).toString() != "D:/x"
		|| at("E:/y/../z").resolve(at("D:/a"), true).toString() != "E:/z"
		|| at("..").resolve(at("//server/share"), true).toString() != "//server/share")
		return 44;
	if (relative("D:/a/c", "d:/A/b", true) != "../c" || relative("D:/a", "C:/a", true) != "none"
		|| relative("//server/one/a", "//server/two/a", true) != "none" || relative("D:/a", "a", true) != "none"
		|| relative("D:/a", "D:/a", true) != "." || relative("//server/share/a/b", "//SERVER/share", true) != "a/b")
		return 45;
	if (at("d:\\Foo\\x\\..").comparisonKey(true) != at("D:/Foo").comparisonKey(true)
		|| at("D:/Foo").comparisonKey(true) != "d:/foo")
		return 46;
	if (at("C:./foo").toString() != "C:foo" || at("C:.").toString() != "C:"
		|| at("C:a/../b").collapsed(true).toString() != "C:b"
		|| at("C:../a").collapsed(true).toString() != "C:../a")
		return 47;
	return 0;
}

function posixRules():Int {
	var at = (text:String) -> Path.ofSystem(text, false);
	if (at("D:/a").isAbsolute(false) || ancestorText("D:/a", false) != "D:/a|D:|." || at("a\\b").toString() != "a\\b")
		return 50;
	if (ancestorText("/a/b", false) != "/a/b|/a|/" || ancestorText("a/b", false) != "a/b|a|.")
		return 51;
	if (at("../../x").resolve(at("/a"), false).toString() != "/x"
		|| at("../../x").resolve(at("a"), false).toString() != "../x"
		|| at("a/..").collapsed(false).toString() != ".")
		return 52;
	if (relative("/a/c", "/a/b", false) != "../c" || relative("/A", "/a", false) != "../A"
		|| relative("a", "/a", false) != "none" || relative("a", "../b", false) != "none"
		|| relative("../a", "../b", false) != "../a")
		return 53;
	if (at("/Foo/./x/..").comparisonKey(false) != "/Foo")
		return 54;
	return 0;
}

function ancestorText(text:String, windows:Bool):String
	return [for (path in Path.ofSystem(text, windows).ancestors(windows)) path.toString()].join("|");

function relative(path:String, base:String, windows:Bool):String
	return Path.ofSystem(path, windows).relativeTo(Path.ofSystem(base, windows), windows)?.toString() ?? "none";

function files(base:Path):Int {
	var file = base.join("notes.txt");
	if (failure(Files.writeText(file, "first")) != "ok" || failure(Files.appendText(file, " second")) != "ok")
		return 10;
	if (Files.readText(file).unwrapOr("") != "first second")
		return 11;
	var described = Files.metadata(file).unwrap();
	if (!described.isFile() || described.size != 12 || described.modified <= 0)
		return 12;
	// The type bits of `st_mode` say a regular file.
	if (described.changed < 0 || described.mode & 0xF000 != 0x8000)
		return 9;
	var absolute = Files.absolute(base.join("missing.txt")).unwrap();
	if (absolute.name() != "missing.txt" || !Files.absolute("x").unwrap().isAbsolute())
		return 8;
	if (failure(Files.create(file, Bytes.ofString("again"))) != "already exists"
		|| Files.readText(file).unwrapOr("") != "first second")
		return 13;
	if (failure(Files.writeAtomic(file, Bytes.ofString("atomic"))) != "ok"
		|| Files.readText(file).unwrapOr("") != "atomic")
		return 14;
	if (failure(Files.writeAtomicText(file, "atomic text")) != "ok"
		|| Files.readText(file).unwrapOr("") != "atomic text"
		|| failure(Files.writeAtomicText(base.join("missing/inner.txt"), "x")) != "not found")
		return 19;
	Files.writeAtomic(file, Bytes.ofString("atomic")).unwrap();
	if (failure(Files.read(base.join("missing.txt"))) != "not found"
		|| failure(Files.read(base.join("missing/inner.txt"))) != "not found")
		return 15;
	if (failure(Files.read(base)) != "is a directory" || failure(Files.writeText(base, "x")) != "is a directory")
		return 16;
	if (failure(Files.writeText(file.join("inner.txt"), "x")) != "not a directory")
		return 17;
	if (failure(Files.copy(file, base.join("copy.txt"))) != "ok"
		|| Files.readText(base.join("copy.txt")).unwrapOr("") != "atomic")
		return 18;
	return 0;
}

function canonical(base:Path):Int {
	Files.createDirectory(base.join("sub")).unwrap();
	var direct = Files.canonical(base.join("copy.txt")).unwrap();
	if (!direct.isAbsolute() || direct.name() != "copy.txt")
		return 35;
	if (Files.canonical(base.join("sub/../copy.txt")).unwrap().toString() != direct.toString())
		return 36;
	if (failure(Files.canonical(base.join("missing.txt"))) != "not found")
		return 37;
	return 0;
}

function directories(base:Path):Int {
	var deep = base.join("tree/one/two");
	if (failure(Files.createDirectory(deep)) != "ok" || failure(Files.createDirectory(deep)) != "ok")
		return 20;
	if (!Files.metadata(deep).unwrap().isDirectory())
		return 21;
	Files.writeText(deep.join("leaf.txt"), "leaf").unwrap();
	Files.writeText(base.join("tree/top.txt"), "top").unwrap();
	if (failure(Files.createDirectory(base.join("tree/top.txt"))) != "already exists")
		return 22;
	var names = [for (entry in Files.list(base.join("tree")).unwrap()) entry.name + ":" + entry.kind];
	std.Comparison.sort(names);
	if (names.join(",") != "one:Directory,top.txt:File")
		return 23;
	if (failure(Files.list(base.join("tree/top.txt"))) != "not a directory"
		|| failure(Files.list(base.join("none"))) != "not found")
		return 24;
	if (failure(Files.remove(base.join("tree/one"))) != "directory not empty")
		return 25;
	if (failure(Files.remove(base.join("tree/none"))) != "ok"
		|| failure(Files.delete(base.join("tree/none"))) != "not found")
		return 26;
	if (failure(Files.rename(base.join("tree/top.txt"), base.join("tree/one/top.txt"))) != "ok"
		|| Files.readText(base.join("tree/one/top.txt")).unwrapOr("") != "top")
		return 27;
	if (failure(Files.rename(base.join("tree/none"), base.join("tree/other"))) != "not found")
		return 28;
	if (failure(Files.removeTree(base.join("tree"))) != "ok"
		|| failure(Files.metadata(base.join("tree"))) != "not found")
		return 29;
	if (failure(Files.removeTree(base.join("tree"))) != "ok")
		return 30;
	return 0;
}

function walked(found:Result<Array<std.fs.Entry>, FileError>):String {
	var names = [for (entry in found.unwrap()) entry.name + ":" + entry.kind];
	std.Comparison.sort(names);
	return names.join(",");
}

function trees(base:Path):Int {
	var tree = base.join("walk");
	Files.createDirectory(tree.join("one/two")).unwrap();
	Files.createDirectory(tree.join("skip/deep")).unwrap();
	Files.writeText(tree.join("top.txt"), "top").unwrap();
	Files.writeText(tree.join("one/two/leaf.txt"), "leaf").unwrap();
	Files.writeText(tree.join("skip/deep/hidden.txt"), "hidden").unwrap();
	var all = Files.walk(tree);
	if (walked(all) != "one/two/leaf.txt:File,one/two:Directory,one:Directory,skip/deep/hidden.txt:File,"
		+ "skip/deep:Directory,skip:Directory,top.txt:File")
		return 60;
	// Each directory comes before what it holds.
	var order = [for (entry in all.unwrap()) entry.name];
	if (order.indexOf("one") > order.indexOf("one/two") || order.indexOf("one/two") > order.indexOf("one/two/leaf.txt"))
		return 61;
	var asked:Array<String> = [];
	var pruned = Files.walk(tree, directory -> {
		asked.push(directory.toString());
		return directory.name() != "skip";
	});
	std.Comparison.sort(asked);
	if (walked(pruned) != "one/two/leaf.txt:File,one/two:Directory,one:Directory,skip:Directory,top.txt:File"
		|| asked.join(",") != [tree.join("one"), tree.join("one/two"), tree.join("skip")].join(","))
		return 62;
	if (failure(Files.walk(base.join("none"))) != "not found"
		|| failure(Files.walk(tree.join("top.txt"))) != "not a directory")
		return 63;

	var root = Root.open(tree).unwrap();
	var beneath = walked(root.walk("."));
	var rootCopy = root.copyTree("one", "one-copy");
	var rootCopied = root.readText("one-copy/two/leaf.txt").unwrapOr("");
	var escaped = failure(root.copyTree("one", "../escaped"));
	root.close();
	if (beneath != walked(all) || failure(rootCopy) != "ok" || rootCopied != "leaf" || escaped != "escapes the root")
		return 69;
	Files.removeTree(tree.join("one-copy")).unwrap();

	var copied = base.join("copied/tree");
	Files.setExecutable(tree.join("top.txt")).unwrap();
	if (failure(Files.copyTree(tree, copied)) != "ok" || walked(Files.walk(copied)) != walked(all))
		return 64;
	if (Files.metadata(tree.join("top.txt")).unwrap().isExecutable()) {
		if (!Files.metadata(copied.join("top.txt")).unwrap().isExecutable())
			return 70;
		Files.setExecutable(copied.join("top.txt"), false).unwrap();
		if (Files.metadata(copied.join("top.txt")).unwrap().isExecutable())
			return 71;
		Files.setPermissions(copied.join("top.txt"), 0x1A4).unwrap();
		if (Files.metadata(copied.join("top.txt")).unwrap().permissions != 0x1A4)
			return 72;
	}
	if (Files.readText(copied.join("top.txt")).unwrapOr("") != "top"
		|| Files.readText(copied.join("one/two/leaf.txt")).unwrapOr("") != "leaf"
		|| Files.readText(copied.join("skip/deep/hidden.txt")).unwrapOr("") != "hidden")
		return 65;
	// Copying again replaces what the first copy left.
	Files.writeText(tree.join("top.txt"), "changed").unwrap();
	if (failure(Files.copyTree(tree, copied)) != "ok"
		|| Files.readText(copied.join("top.txt")).unwrapOr("") != "changed")
		return 66;
	if (failure(Files.copyTree(base.join("none"), base.join("other"))) != "not found"
		|| failure(Files.metadata(base.join("other"))) != "not found")
		return 67;
	if (failure(Files.copyTree(tree.join("top.txt"), base.join("other"))) != "not a directory")
		return 68;
	Files.removeTree(tree).unwrap();
	Files.removeTree(base.join("copied")).unwrap();
	return 0;
}

function tempDirs():Int {
	var first = TempDir.create("std-fs-").unwrap(), second = TempDir.create("std-fs-").unwrap();
	if (first.path.toString() == second.path.toString() || !first.path.name().startsWith("std-fs-")
		|| !Files.metadata(first.path).unwrap().isDirectory())
		return 50;
	Files.createDirectory(first.path.join("inner")).unwrap();
	Files.writeText(first.path.join("inner/leaf.txt"), "leaf").unwrap();
	first.dispose();
	if (!first.isDisposed() || failure(Files.metadata(first.path)) != "not found")
		return 51;
	first.dispose();
	second.dispose();
	if (failure(Files.metadata(second.path)) != "not found")
		return 52;
	var kept:Null<Path> = null;
	var named = TempDir.with("std-fs-", dir -> {
		kept = dir.path;
		Files.writeText(dir.path.join("note.txt"), "note").unwrap();
		return Files.readText(dir.path.join("note.txt")).unwrapOr("");
	});
	var used = kept;
	if (named.unwrapOr("") != "note" || used == null || failure(Files.metadata(used)) != "not found")
		return 53;
	kept = null;
	var thrown = false;
	try {
		_ = TempDir.with("std-fs-", dir -> {
			kept = dir.path;
			if (Files.metadata(dir.path).isOk())
				throw new Exception("action failed");
			return 0;
		});
	} catch (error:Exception) {
		thrown = error.message == "action failed";
	}
	used = kept;
	if (!thrown || used == null || failure(Files.metadata(used)) != "not found")
		return 54;
	return 0;
}

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	var base:Path = dir;
	Files.removeTree(base).unwrap();
	Files.createDirectory(base).unwrap();
	var failed = paths();
	if (failed == 0)
		failed = windowsRules();
	if (failed == 0)
		failed = posixRules();
	if (failed == 0)
		failed = files(base);
	if (failed == 0)
		failed = canonical(base);
	if (failed == 0)
		failed = directories(base);
	if (failed == 0)
		failed = trees(base);
	if (failed == 0)
		failed = tempDirs();
	Files.removeTree(base).unwrap();
	return failed == 0 ? 42 : failed;
}
