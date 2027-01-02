using compiler.compilation.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.IrSymbol;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.scalars.IrValueScalarReplacement;
import compiler.ir.passes.values.IrValueConstructorJoins;
import runtime.ValueText;

/**
 * A leaf body edit in a struct-heavy program with composite (nested and accessor-expanding) value constructors must not
 * trigger a cache-bust cascade through `value-constructor-joins`, `scalar-arguments`, and `value-scalar-replacement`.
 *
 * Also checks soundness when a nested constructor, an `inline` struct accessor, a newly-`inline` struct method, or a
 * scalar-argument candidate body actually changes: warm output must remain byte-for-byte identical to a cold build both
 * normally and with `--check-reuse`.
 */
class StructLeafWarmEditMain {
	static final pointSource = "struct Point {\n"
		+ "\tpublic var x:Float;\n"
		+ "\tpublic var y:Float;\n"
		+ "\tpublic function new(x:Float, y:Float) {\n"
		+ "\t\tthis.x = x;\n"
		+ "\t\tthis.y = y;\n"
		+ "\t}\n"
		+ "}\n";

	static final sizeSource = "struct Size {\n"
		+ "\tpublic var w:Float;\n"
		+ "\tpublic var h:Float;\n"
		+ "\tpublic function new(w:Float, h:Float) {\n"
		+ "\t\tthis.w = w;\n"
		+ "\t\tthis.h = h;\n"
		+ "\t}\n"
		+ "}\n";

	static final rectSource = "struct Rect {\n"
		+ "\tpublic var origin:Point;\n"
		+ "\tpublic var size:Size;\n"
		+ "\tpublic function new(x:Float, y:Float, w:Float, h:Float) {\n"
		+ "\t\tthis.origin = new Point(x, y);\n"
		+ "\t\tthis.size = new Size(w, h);\n"
		+ "\t}\n"
		+ "\tpublic function area():Float return size.w * size.h;\n"
		+ "\tpublic function bump(dx:Float):Float return origin.x + dx + size.w;\n"
		+ "}\n";

	static final boundedSource = "struct BoundedRect {\n"
		+ "\tpublic var origin:Point;\n"
		+ "\tpublic var w:Float;\n"
		+ "\tpublic function new(x:Float, y:Float, w:Float) {\n"
		+ "\t\tthis.origin = new Point(x, y);\n"
		+ "\t\tthis.w = w < 0.0 ? 0.0 : w;\n"
		+ "\t}\n"
		+ "}\n";

	static final styleSource = "struct Style {\n"
		+ "\tpublic var pad:Int;\n"
		+ "\tpublic var gap:Int;\n"
		+ "\tpublic function new(p:Int, g:Int) {\n"
		+ "\t\tthis.pad = 0;\n"
		+ "\t\tthis.gap = g;\n"
		+ "\t\tthis.setPad(p);\n"
		+ "\t}\n"
		+ "\tpublic inline function setPad(v:Int):Void {\n"
		+ "\t\tthis.pad = v;\n"
		+ "\t}\n"
		+ "\tpublic function extraGap():Int return this.gap + 1;\n"
		+ "}\n";

	static final leafSource = "class Leaf {\n"
		+ "\tpublic static function caption(n:Int):String {\n"
		+ "\t\treturn n == 0 ? \"initial caption\" : \"count \" + n;\n"
		+ "\t}\n"
		+ "}\n";

	static function consumersSource():String {
		var buf = new std.text.StringBuilder();
		buf.append("class Consumers {\n");
		// A function with a struct signature that escapes to Dynamic (rejected by IrScalarArguments):
		// if value-constructor-joins spuriously rewrites it, IrScalarArguments.tryIncrementalChoice bails out to full choose().
		buf.append("\tpublic static function escaped(r:Rect):Int {\n");
		buf.append("\t\tvar a = new Rect(r.origin.x, r.origin.y, r.size.w, r.size.h);\n");
		buf.append("\t\tvar boxed:Dynamic = a;\n");
		buf.append("\t\treturn boxed == null ? 0 : 1;\n");
		buf.append("\t}\n");
		buf.append("\tpublic static function sumRect(r:Rect):Float return r.origin.x + r.origin.y + r.area();\n");
		for (i in 0...24) {
			buf.append('\tpublic static function use$i(flag:Bool, n:Int):Float {\n');
			buf.append('\t\tvar r = flag ? new Rect($i.0, 1.0, 2.0 + n, 3.0) : new Rect(0.0, $i.0, 4.0, 5.0);\n');
			buf.append('\t\tvar b = new BoundedRect(r.origin.x, r.origin.y, r.size.w - 1.0);\n');
			buf.append('\t\tvar s = new Style($i, n);\n');
			buf.append('\t\treturn sumRect(r) + b.w + s.pad + s.extraGap();\n');
			buf.append('\t}\n');
		}
		buf.append("\tpublic static function runAll(flag:Bool, n:Int):Float {\n");
		buf.append("\t\tvar total = 0.0 + escaped(new Rect(1.0, 2.0, 3.0, 4.0));\n");
		for (i in 0...24)
			buf.append('\t\ttotal += use$i(flag, n);\n');
		buf.append("\t\treturn total;\n");
		buf.append("\t}\n");
		buf.append("}\n");
		return buf.toString();
	}

	static final mainSource = "class Main {\n"
		+ "\tstatic function main():Int {\n"
		+ "\t\tvar text = Leaf.caption(0);\n"
		+ "\t\tvar sum = Consumers.runAll(true, text.byteLength());\n"
		+ "\t\treturn sum > 0.0 ? 0 : 1;\n"
		+ "\t}\n"
		+ "}\n";

	static function initialSources():Map<String, String>
		return [
			"Point.hx" => pointSource,
			"Size.hx" => sizeSource,
			"Rect.hx" => rectSource,
			"BoundedRect.hx" => boundedSource,
			"Style.hx" => styleSource,
			"Leaf.hx" => leafSource,
			"Consumers.hx" => consumersSource(),
			"Main.hx" => mainSource
		];

	static function newCompiler(files:Map<String, String>, checkReuse:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({inlining: true, checkReuse: checkReuse});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}

	static function countRewrittenInStage(session:Compiler, stageName:String, beforeRev:Int):Array<String> {
		var kind = session.sessionScope.stageMemos.stage(stageName).functions;
		var rewritten:Array<String> = [];
		for (slot in 0...kind.capacity())
			if (kind.verifiedIn(slot) != 0 && kind.computedIn(slot) > beforeRev) {
				var key = kind.keyOf(slot);
				if (key >= 0)
					rewritten.push(IrSymbol.ofFunctionKey(key).name);
			}
		return rewritten;
	}

	static function assertByteIdentical(label:String, warm:Compiler.CompileResult,
			files:Map<String, String>):Void {
		var fresh = newCompiler(files, false).compile("Main");
		var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes();
		var freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
		if (warmBytes.compare(freshBytes) != 0)
			throw '$label: warm module differs from fresh cold build (${warmBytes.length} vs ${freshBytes.length} bytes)';
	}

	static function checkLeafEditBounds():Void {
		for (checkReuse in [false, true]) {
			var files = initialSources();
			var session = newCompiler(files, checkReuse);
			session.compile("Main");
			var choiceMemo = IrScalarArguments.CHOICE.of(session.sessionScope.stageMemos);
			var walksBefore = choiceMemo.walkCount;
			var beforeRev = session.state.queries.revision;

			var updatedLeaf = leafSource.replace("initial caption", "edited caption");
			files.set("Leaf.hx", updatedLeaf);
			session.update("Leaf.hx", updatedLeaf);
			session.addSourceRoot("stdlib");
			var warm = session.compile("Main");
			assertByteIdentical('leaf edit (checkReuse=$checkReuse)', warm, files);

			if (!checkReuse) {
				var walksAfter = choiceMemo.walkCount;
				if (walksAfter != walksBefore)
					throw 'leaf edit re-walked IrScalarArguments.CHOICE ($walksBefore -> $walksAfter)';
				for (stageName in [
					IrValueConstructorJoins.STAGE,
					IrScalarArguments.STAGE,
					IrValueScalarReplacement.STAGE
				]) {
					var rewritten = countRewrittenInStage(session, stageName, beforeRev);
					if (rewritten.length > 2)
						throw 'leaf edit rewrote ${rewritten.length} functions in $stageName '
							+ '(expected O(1) <= 2): [${rewritten.join(", ")}]';
				}
			}
		}
	}

	static function checkSoundnessEdits():Void {
		var edits:Array<{label:String, file:String, update:String->String}> = [
			{
				label: "edit nested Point.new used by Rect.new and BoundedRect.new",
				file: "Point.hx",
				update: s -> s.replace("this.x = x;", "this.x = x + 1.5;")
			},
			{
				label: "edit inline accessor Style.setPad expanded inside Style.new",
				file: "Style.hx",
				update: s -> s.replace("this.pad = v;", "this.pad = v + 3;")
			},
			{
				label: "promote Style.extraGap to inline accessor",
				file: "Style.hx",
				update: s -> s.replace("public function extraGap()", "public inline function extraGap()")
			},
			{
				label: "edit scalar-argument candidate Consumers.sumRect body",
				file: "Consumers.hx",
				update: s -> s.replace("r.origin.x + r.origin.y + r.area()", "r.origin.x * 2.0 + r.area()")
			}
		];
		for (edit in edits)
			for (checkReuse in [false, true]) {
				var files = initialSources();
				var session = newCompiler(files, checkReuse);
				session.compile("Main");
				var next = edit.update(files.get(edit.file) ?? "");
				files.set(edit.file, next);
				session.update(edit.file, next);
				session.addSourceRoot("stdlib");
				var warm = session.compile("Main");
				assertByteIdentical('${edit.label} (checkReuse=$checkReuse)', warm, files);
			}
	}

	static function main():Void {
		var failures:Array<String> = [];
		try
			checkLeafEditBounds()
		catch (error:Dynamic)
			failures.push("checkLeafEditBounds: " + ValueText.of(error));
		try
			checkSoundnessEdits()
		catch (error:Dynamic)
			failures.push("checkSoundnessEdits: " + ValueText.of(error));
		if (failures.length > 0)
			throw failures.join("\n");
		println("PASS: struct-heavy leaf edits rewrite O(1) functions across value/scalar stages and composite edits stay sound");
	}
}
