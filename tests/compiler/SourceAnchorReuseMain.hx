import compiler.core.Source.SourceFile;
import compiler.core.SourceAnchor;

/**
 * A build's sources start from the last build's placements (`SourceAnchors` with `previous`): an anchor of a file whose text is the
 * same is taken, one of a file that changed is placed in the new text, and a build that failed leaves the last one's as they were,
 * in its tables and in the session's history of where anchors were last placed (`SourceAnchorHistory`).
 */
class SourceAnchorReuseMain {
	static function main():Void {
		checkRetiredSource();
		var history = new SourceAnchorHistory(),
			kept = file("Kept.hx", "class A {\n\tfunction a() {}\n\tfunction b() {}\n}", ["a", "b"]),
			edited = file("Edited.hx", "class A {\n\tfunction c() {}\n\tfunction d() {}\n}", ["c", "d"]),
			a = SourceAnchor.of("Kept.hx", "A.a").id,
			b = SourceAnchor.of("Kept.hx", "A.b").id,
			c = SourceAnchor.of("Edited.hx", "A.c").id,
			d = SourceAnchor.of("Edited.hx", "A.d").id,
			files = ["Kept.hx" => kept, "Edited.hx" => edited];
		var first = new SourceAnchors(files, history);
		for (anchor in [a, b, c, d])
			first.offset(anchor);
		var placed = [for (anchor in [a, b, c, d]) anchor => place(first, anchor)];

		// A build that moves both declarations of one file, then fails: its placements must not reach the last build's.
		var moved = file("Edited.hx", "class A {\n\n\n\tfunction d() {}\n\tfunction c() {}\n}", ["c", "d"]),
			failed = new SourceAnchors(["Kept.hx" => kept, "Edited.hx" => moved], history, first, true);
		expect(failed.checkedTaken == 2,
			'the failed build took ${failed.checkedTaken} placements, not those of Kept.hx');
		expect(place(failed, a) == placed.get(a), "an anchor of an unchanged file was placed elsewhere");
		expect(place(failed, c) == place(fresh(["Kept.hx" => kept, "Edited.hx" => moved]), c),
			"an anchor of a changed file kept the last build's place");
		place(failed, d);
		for (anchor in [a, b, c, d])
			expect(place(first, anchor) == placed.get(anchor),
				'the failed build moved anchor $anchor in the last build\'s tables');

		// The next build starts from the last one that succeeded, with its texts: every placement is taken and is the same.
		var next = new SourceAnchors(files, history, first, true);
		expect(next.checkedTaken == 4, 'the next build took ${next.checkedTaken} placements of the last one, not 4');
		for (anchor in [a, b, c, d])
			expect(place(next, anchor) == placed.get(anchor), 'anchor $anchor is not where the last build placed it');

		// An edit that removes `d`: it is where the last build that succeeded put it, not where the failed one did.
		var removed = file("Edited.hx", "class A {\n\tfunction c() {}\n}", ["c"]),
			after = new SourceAnchors(["Kept.hx" => kept, "Edited.hx" => removed], history, next, true);
		expect(!after.places(d) || place(after, d) == placed.get(d),
			'a removed anchor is at ${place(after, d)}, not where the last build placed it, ${placed.get(d)}');
		expect(after.places(d), "a removed anchor the last build placed has no place");
		for (anchor in [a, b, c])
			expect(place(after, anchor) == place(fresh(["Kept.hx" => kept, "Edited.hx" => removed]), anchor),
				'anchor $anchor is not where a fresh build places it');
		Sys.println("PASS: a build takes the anchor placements of unchanged files from the last build, which a failed build leaves as they were");
	}

	static function checkRetiredSource():Void {
		var source = new SourceFile("Old.hx", "a\nb\nc");
		source.declareAnchors([0, 2, 4], [1, 3, 5], ["a", "b", "a"]);
		var view = source.generatedView("test"),
			a = source.anchorId(0),
			b = source.anchorId(1),
			whole = source.anchorId(SourceFile.FILE_ANCHOR);
		expect(source.anchorIndex(a) == 2, "expected the last declaration for a repeated key");
		source.releaseText(true);
		source.declareAnchors([], [], []);
		expect(view.anchorIndex(a) == 2 && view.anchorLine(2) == 3, "lost generated location after retirement");
		expect(source.anchorIndex(b) == 1 && source.anchorOffset(1) == 2, "lost retired declaration");
		expect(source.anchorIndex(whole) == SourceFile.FILE_ANCHOR, "lost retired file anchor");
		expect(source.anchorIndex(SourceAnchor.of("Old.hx", "missing").id) == SourceFile.NO_ANCHOR,
			"missing declaration resolved after retirement");
	}

	static function fresh(files:Map<String, SourceFile>):SourceAnchors
		return new SourceAnchors(files, new SourceAnchorHistory());

	static function place(sources:SourceAnchors, anchor:Int):String
		return sources.offset(anchor) + ":" + sources.line(anchor) + ":" + sources.hash(anchor);

	/** A file of `text` whose members are the functions `names`, each a declaration of class `A`. */
	static function file(path:String, text:String, names:Array<String>):SourceFile {
		var source = new SourceFile(path, text), starts:Array<Int> = [], ends:Array<Int> = [], keys:Array<String> = [];
		for (name in names) {
			var start = text.utf8Bytes().indexOf("function " + name);
			starts.push(start);
			ends.push(start + text.utf8Bytes().drop(start).utf8Bytes().indexOf("}") + 1);
			keys.push("A." + name);
		}
		source.declareAnchors(starts, ends, keys);
		return source;
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;
}
