import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.hl.HlSectionPatch;
import compiler.backend.hl.HlStaticLink;
import compiler.core.Source.SourceFile;
import haxe.io.Bytes;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * A module section's opcode spans name the text they place code in by its file, and the module's snapshots have that text's hash:
 * an edit of a file leaves the sections of the other modules that hold its code, and what the sections link into has the hash of
 * the file as it is now.
 */
class SectionSpanTextsMain {
	static function main():Void {
		for (check in [false, true]) {
			leavesOtherSections(check);
			sharesOneText(check);
		}
		keepsOlderText();
		Sys.println("PASS: module sections name the texts of their code by file");
	}

	static function session(files:Map<String, String>, check:Bool):Compiler {
		var made = new Compiler("stdlib");
		made.livePatching = false;
		made.options = new CompileOptions({checkReuse: check});
		for (path => text in files)
			made.update(path, text);
		return made;
	}

	/** An edit at the end of a generic class's file, whose code is in the sections of the modules that use it. */
	static function leavesOtherSections(check:Bool):Void {
		function box(extra:String):String
			return "class Box<T> { public var value:T; public function new(v:T) value = v; "
				+ "public function map<U>(f:T->U):Box<U> return new Box(f(value)); " + extra + " }";
		var files = ["Box.hx" => box(""), "Main.hx" => "function main():Int return First.run() + Second.run();"];
		for (name in ["First", "Second"])
			files.set(name + ".hx", "function run():Int return new Box(21).map(v -> v * 2).value;");
		var warm = session(files, check);
		warm.compile("Main", null, false);
		var before = box(""), after = box("public function count():Int return 3;");
		files.set("Box.hx", after);
		warm.update("Box.hx", after);
		var edited = warm.compile("Main", null, false),
			encoded = edited.metrics.sectionsEncoded ?? "",
			bytes = edited.artifact.hashLink().hashLinkBytes().flatten();
		if (!StringTools.startsWith(encoded, "1 of "))
			throw 'an edit of a generic class encoded $encoded sections, not its own alone';
		sameAsFresh("a generic class's file", bytes, files);
		if (!placesCodeIn(bytes, after) || placesCodeIn(bytes, before))
			throw "the linked spans do not have the hash of the edited file's text";
	}

	/** Two files of one text share its snapshot, which names them both. */
	static function sharesOneText(check:Bool):Void {
		var text = "function run(value:Int):Int { var made = value; while (made < 9) made += value; return made; }",
			files = [
				"Left.hx" => text,
				"Right.hx" => text,
				"Main.hx" => "function main():Int return Left.run(2) + Right.run(3);"
			],
			warm = session(files, check);
		sameAsFresh("two files of one text", warm.compile("Main", null, false).artifact.hashLink().hashLinkBytes()
			.flatten(), files);
		for (next in [text + " // other", text]) {
			files.set("Right.hx", next);
			warm.update("Right.hx", next);
			sameAsFresh(next == text ? "two files of one text again" : "one of two files of one text",
				warm.compile("Main", null, false).artifact.hashLink().hashLinkBytes().flatten(), files);
		}
	}

	/** A live module keeps the code of a function an edit removed, whose text is the file's before the edit. */
	static function keepsOlderText():Void {
		var kept = "function kept(value:Int):Int { var made = value; while (made < 9) made += value; return made; }\n",
			gone = "function gone(value:Int):Int { var made = value; while (made < 7) made += value; return made; }\n",
			live = new Compiler("stdlib");
		live.livePatching = true;
		live.update("Work.hx", kept + gone);
		live.update("Main.hx", "function main():Int { var run = Work.gone; return Work.kept(2) + run(3); }");
		live.compile("Main");
		live.update("Work.hx", kept);
		live.update("Main.hx", "function main():Int return Work.kept(2);");
		var edited = live.compile("Main").artifact.hashLink(),
			patch = edited.patchBytes;
		if (patch == null)
			throw "removing a function made no patch";
		var sources = HlSectionPatch.decode(patch).content.sources;
		if (![for (source in sources) if (source.path == "Work.hx") source.hash].contains(hashOf(kept)))
			throw 'the patch does not list the text of its section\'s file: $sources';
		if (!placesCodeIn(edited.hashLinkBytes().flatten(), kept))
			throw "the live module's spans do not have the hash of the file as it is";
		if (!placesCodeIn(edited.hashLinkBytes().flatten(), kept + gone))
			throw "the live module's spans of the removed function do not have the hash of its text";
	}

	static function sameAsFresh(label:String, warm:Bytes, files:Map<String, String>):Void {
		if (warm.compare(session(files, false).compile("Main", null, false).artifact.hashLink().hashLinkBytes()
			.flatten()) != 0)
			throw '$label: the warm module differs from a fresh one';
	}

	static function hashOf(text:String):Int
		return new SourceFile("any.hx", text).contentHash();

	/** Whether the module the sections of `module` link into, each of whose spans has its text's hash, places code in `text`. */
	static function placesCodeIn(module:Bytes, text:String):Bool {
		var linked = HlStaticLink.link(module), hash = hashOf(text), found = 0;
		for (at in 0...linked.length - 3)
			if (linked.getInt32(at) == hash)
				found++;
		// The snapshot of the text has its hash once.
		return found > 1;
	}
}
