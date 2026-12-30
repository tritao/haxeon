import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.driver.QueryStoreFiles;
import platform.HostFiles;
import runtime.SystemRandom;
import std.bytes.Bytes;

/**
 * A query store that cannot be read never fails a build (ADR 0025, D1): a segment with a flipped byte, one cut short or one of
 * another format is discarded or passed over, the build runs as with no store and writes the bytes it writes cold, and the
 * store it writes then answers the next build again.
 */
class QueryStoreDamageMain {
	static final MAIN = "class Main { public static function main():Int return Lib.value() + 1; }";

	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/query-store-damage-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		HostFiles.writeText(root + "/Main.hx", MAIN);
		HostFiles.writeText(root + "/Lib.hx", "class Lib { public static function value():Int return 1; }");
		expect(!build(root).answered, "the first build is built");
		var store = QueryStoreFiles.stores(root + "/stores")[0];
		var cold = HostFiles.readBytes(root + "/main.hl");
		expect(build(root).answered, "the same build is answered by the store");

		damage(store, bytes -> {
			bytes.set(bytes.length - 8, bytes.get(bytes.length - 8) ^ 0x40);
			return bytes;
		});
		after(root, cold, "a segment with a flipped trailer byte");

		// Flip a byte in the middle of the body and remove the output so the build loads the store instead of answering from
		// `BuildResults` alone, exercising per-block body verification.
		damage(store, bytes -> {
			bytes.set(bytes.length >> 1, bytes.get(bytes.length >> 1) ^ 0x40);
			return bytes;
		});
		HostFiles.deleteFile(root + "/main.hl");
		after(root, cold, "a segment with a flipped body byte");

		damage(store, bytes -> bytes.sub(0, bytes.length - 100));
		after(root, cold, "a segment cut short");

		damage(store, bytes -> bytes.sub(0, 12));
		after(root, cold, "a segment cut inside its header");

		// A file of another format is not a store of this compiler: passed over, then replaced by a whole segment.
		HostFiles.writeText(store + "/00000099-other.whole.segment", "not a segment");
		HostFiles.writeText(store + "/00000100-stopped.whole.segment.tmp.7", "what a writer that stopped left");
		var other = build(root);
		expect(!other.answered && !other.discarded, "a segment of another format is passed over, not discarded");
		expect(HostFiles.readBytes(root + "/main.hl").compare(cold) == 0,
			"a build past another format writes the cold bytes");
		expect(QueryStoreFiles.count(store) == 1 && !HostFiles.exists(store + "/00000100-stopped.whole.segment.tmp.7"),
			"the store is written whole, without what was there");
		expect(build(root).answered, "the store written whole answers the next build");
		println("PASS: a damaged query store is discarded and the build writes the bytes it writes cold");
	}

	/** Builds after the newest segment of `store` was damaged: built, not answered, the store discarded, and written again. */
	static function after(root:String, cold:Bytes, what:String):Void {
		var damaged = build(root);
		expect(!damaged.answered && damaged.discarded, what + " is discarded");
		expect(HostFiles.readBytes(root + "/main.hl").compare(cold) == 0,
			"a build after " + what + " writes the cold bytes");
		expect(build(root).answered, "the store written after " + what + " answers the next build");
	}

	static function damage(store:String, change:Bytes->Bytes):Void {
		var path = QueryStoreFiles.newestFirst(store)[0];
		HostFiles.writeBytes(path, change(HostFiles.readBytes(path)));
	}

	/** One build in a session of its own, as a process of its own runs it, with the store in `root`. */
	static function build(root:String):{answered:Bool, discarded:Bool} {
		var request = CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--root=stdlib",
			"--verbosity=normal",
			"--build-cache=" + root + "/stores",
			"--output=" + root + "/main.hl",
			root + "/Main.hx",
			root + "/Lib.hx"
		]);
		var lines:Array<String> = [], session = new CompilerSession();
		CompilerDriver.compileOnce(request, line -> lines.push(line), session, _ -> {});
		session.saveQueryStore(request);
		session.reset();
		return {
			answered: [for (line in lines) if (line.endsWith("(stored result)")) line].length > 0,
			discarded: [for (line in lines) if (line.startsWith("query store discarded")) line].length > 0
		};
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw "QueryStoreDamageMain: " + message;
}
