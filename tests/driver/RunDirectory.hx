package driver;

import haxe.io.Path;
import sys.FileSystem;
import sys.io.Process;

/**
 * The directory a program or test main runs in: a fresh one under out/cases, holding a link to every entry of the repository root
 * except `out`, which is a new directory linking only the native build (out/cmake, the SDK in out/sdk and the libraries), so what
 * a program creates there is its own, and removed afterwards. Relative paths such as `out/x` and `tests/fixtures/...` resolve
 * there, so what a program writes can never collide with another run of it (the live, plain and warm builds run together) or with
 * another program, and leaves nothing in the tree. The tree itself is reached only through the links.
 */
class RunDirectory {
	/** Shell commands that make the directory `$d` for the repository root `$r`. */
	static inline final CREATE =
		"mkdir -p \"$r/out/cases\" && d=$(mktemp -d \"$r/out/cases/run.XXXXXX\") || exit 125; for e in \"$r\"/* \"$r\"/.[!.]*; do case \"${e##*/}\" in out|.git) continue;; esac; [ -e \"$e\" ] && ln -s \"$e\" \"$d/\"; done; mkdir \"$d/out\"; for e in \"$r\"/out/cmake \"$r\"/out/sdk \"$r\"/out/*.hdll \"$r\"/out/*.so*; do [ -e \"$e\" ] && ln -s \"$e\" \"$d/out/\"; done; ";

	final path:String;

	/** What the directory and its `out` hold when a program starts. */
	final entries:Array<String>;

	function new(path:String) {
		this.path = path;
		entries = list();
	}

	/** Runs `command` in a run directory made for it and removed when it ends. Windows, which has no such links, uses the tree. */
	public static function run(root:String, command:Array<String>):Process {
		if (Sys.systemName() == "Windows")
			return new Process(command[0], command.slice(1));
		return new Process("sh", [
			"-c",
			"r=$1; shift; " + CREATE + "(cd \"$d\" && \"$@\"); s=$?; rm -rf \"$d\"; exit $s",
			"sh",
			root
		].concat(command));
	}

	/** A run directory for several programs in turn, or null on Windows, where they run in the tree. */
	public static function create(root:String):Null<RunDirectory> {
		if (Sys.systemName() == "Windows")
			return null;
		var made = new Process("sh", ["-c", "r=$1; " + CREATE + "printf %s \"$d\"", "sh", root]),
			path = made.stdout.readAll().toString(),
			status = (made.exitCode() ?? throw new Exception("A process waited for has no exit code"));
		made.close();
		if (status != 0 || path == "")
			throw new haxe.Exception('cannot make a run directory under $root/out/cases (exit $status)');
		return new RunDirectory(path);
	}

	/** Starts `command` here; it is the process itself, not a shell around it, so ending the process ends the command. */
	public function start(command:Array<String>):Process
		return new Process("sh", ["-c", "cd \"$1\" && shift && exec \"$@\"", "sh", path].concat(command));

	function list():Array<String>
		return FileSystem.readDirectory(path).concat([
			for (entry in FileSystem.readDirectory(Path.join([path, "out"]))) "out/" + entry
		]);

	/** Removes what a program added. False when the directory cannot be made as it was. */
	public function restore():Bool {
		// A program that removed its `out` leaves no directory to list.
		var current = try list() catch (_:haxe.Exception) [];
		for (entry in entries)
			if (!current.contains(entry))
				return false;
		var added = [for (entry in current) if (!entries.contains(entry)) Path.join([path, entry])];
		return added.length == 0 || delete(added);
	}

	public function remove():Void
		delete([path]);

	/** Deletes with `rm`, which removes a link itself, never what it links to. */
	static function delete(paths:Array<String>):Bool
		return Sys.command("rm", ["-rf", "--"].concat(paths)) == 0;
}
