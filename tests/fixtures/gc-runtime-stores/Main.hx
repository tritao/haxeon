// Values the runtime's own natives store into blocks of the collector's while they allocate more (native/runtime), for
// test-gc-young-natives.sh: a collection in the middle of one makes the block old, so each store must go through the write
// barrier or the next young collection frees what was stored. Run alone, it only checks the values.
import std.Exception;
import std.RuntimeError;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;

class Holder {
	public final items:Array<Int> = [];

	public function new() {}
}

class Main {
	static var kept:Array<Array<String>> = [];

	/** A directory's names: the listing is one array that grows while the names are made. */
	static function listing(directory:Path, files:Int):Void {
		var names = [for (entry in Files.list(directory).unwrap()) entry.name];
		if (names.length != files)
			throw new Exception('listed ${names.length} of $files files');
		std.Comparison.sort(names);
		for (index in 0...files)
			if (names[index] != fileName(index))
				throw new Exception('listed "${names[index]}" for "${fileName(index)}"');
		kept.push(names);
		if (kept.length > 8)
			kept.shift();
	}

	static function fileName(index:Int):String
		return 'a-file-with-a-long-name-${1000 + index}';

	/** A failed check compiled code makes: its message is boxed, then converted. */
	static function failure(value:Dynamic):Void {
		try {
			var holder:Holder = cast(value, Holder);
			throw new Exception('cast to ${holder.items.length} items');
		} catch (error:RuntimeError) {
			if (!error.message.contains("Holder"))
				throw new Exception('a failed cast says "${error.message}"');
		}
	}

	/** Text split, joined and read back, and the process's own lists of strings. */
	static function texts(round:Int):Void {
		var parts = [for (index in 0...40) 'part $index of $round'];
		var split = parts.join(";").split(";");
		for (index in 0...parts.length)
			if (split[index] != parts[index])
				throw new Exception('split "${split[index]}" for "${parts[index]}"');
	}

	static function main():Void {
		var directory = Path.of(Environment.arguments()[0]), files = 300;
		for (index in 0...files)
			Files.writeText(directory.join(fileName(index)), "").unwrap();
		for (round in 0...12) {
			listing(directory, files);
			for (_ in 0...20)
				failure("text");
			texts(round);
		}
		println('runtime stores checked ${kept.length}');
	}
}
