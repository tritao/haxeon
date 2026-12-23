using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrPackedBody;
import compiler.ir.codec.IrFunctionStateEquality;

/**
 * A session holds the forms its IR stages made packed between builds (`IrStageMemos.pack`). Each packed form decodes to the body
 * it was made from, word for word, and the function then holds it undecoded: every one where the backend reads only the functions
 * a build changed, the forms that backend makes itself among them (`IrSharedRuntimeCalls`), all but the forms the program ended
 * with where it reads every function in each build. A warm build after packing, of an edit to a function body or to a value type
 * many functions read, writes the module a fresh build does, as it is and checking its reuse.
 */
@:access(compiler.ir.IrBody)
@:access(compiler.ir.reuse.IrStageMemos)
@:access(compiler.ir.reuse.IrFunctionValues)
class IrPackedBodyMain {
	static final posSource =
		"struct Pos { public final x:Int; public final y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } }";
	static final sumSource = "class Sum { public static function of(p:Pos):Int return p.x + p.y; }";
	static final useSource = "class Use { public static function run(n:Int):Int { var total = 0; "
		+ "for (i in 0...n) total += Sum.of(new Pos(i, n)); return total; } }";
	static final textSource =
		"class Text { public static function of(n:Int):Null<String> return n < 0 ? null : 'n=' + n; }";
	static final listSource = "class List { public static function of(n:Int):Array<Int> { var out:Array<Int> = []; "
		+ "for (i in 0...n) out.push(i); return out; } }";
	static final mainSource = "class Main { static function main():Int { var t = Text.of(2); "
		+ "return Use.run(3) + List.of(4).length + (t == null ? 0 : t.length); } }";

	static function initialSources():Map<String, String>
		return [
			"Pos.hx" => posSource,
			"Sum.hx" => sumSource,
			"Use.hx" => useSource,
			"Text.hx" => textSource,
			"List.hx" => listSource,
			"Main.hx" => mainSource
		];

	static function main():Void {
		for (check in [false, true]) {
			roundTrip(check, null);
			roundTrip(check, "wasm-gc");
			warmAfterPacking(check, "Sum.hx", StringTools.replace(sumSource, "p.x + p.y", "p.x + p.y + 1"));
			warmAfterPacking(check, "Pos.hx",
				StringTools.replace(posSource, "public final y:Int;", "public final y:Int; public final z:Int = 0;"));
		}
		numberedOnce();
		Sys.println("IrPackedBodyMain: ok");
	}

	/**
	 * A query store's table writes a packed body once and holds no decode of it: the number is noted with the packed form, so the
	 * function stays packed, each later decode carries the number, and a function made of one adds no body to the next segment.
	 */
	static function numberedOnce():Void {
		var session = newCompiler(initialSources(), false);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos, made = memos.madeToPack.copy();
		memos.pack();
		var packed = [for (fn in made) if (!fn.bodyDecoded()) fn];
		if (packed.length == 0)
			throw "packing held no form packed";
		var table = new compiler.ir.codec.IrFunctionTable();
		for (fn in packed)
			table.numberOf(fn);
		@:privateAccess {
			var writer = new compiler.query.QueryStore.QueryStoreWriter(), section = writer.beginSection();
			table.save(writer);
			writer.endSection(section);
			var written = table.nextBody, epoch = table.epoch;
			if (written != packed.length)
				throw 'the store wrote $written bodies for ${packed.length} packed functions';
			for (fn in packed) {
				if (fn.bodyDecoded())
					throw '${fn.name}: writing the store left a packed form held decoded';
				var number = fn.bodyNumberIn(epoch), decoded = fn.encodedBody();
				if (number < 0 || decoded.storeEpoch != epoch || decoded.storeNumber != number)
					throw '${fn.name}: a decode of a body the store wrote does not carry its number';
				table.numberOf(IrFunction.ofBody(decoded));
			}
			writer = new compiler.query.QueryStore.QueryStoreWriter();
			section = writer.beginSection();
			table.save(writer);
			writer.endSection(section);
			if (table.nextBody != written)
				throw "the store wrote again a body it had written packed";
		}
	}

	/**
	 * Every form a build made to pack decodes from its packed form to the same body, and is held packed after `pack`: also the
	 * forms the program ended with for HashLink (`target` null), which lowers again only what changed, and all but those for a
	 * `target` whose backend reads every function in each build.
	 */
	static function roundTrip(check:Bool, target:Null<String>):Void {
		var session = newCompiler(initialSources(), check, target);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos, made = memos.madeToPack.copy(), packable:Array<IrFunction> = [];
		if (made.length == 0)
			throw "the build made no form to pack";
		var scratch = new portable.Lz4Scratch();
		for (fn in made) {
			var body = fn.encodedBody(), form = IrPackedBody.of(body, scratch);
			if (form == null)
				continue;
			packable.push(fn);
			var decoded = form.body();
			if (!decoded.frozen)
				throw '${fn.name}: its packed form decodes to a body not frozen';
			if (!IrFunctionStateEquality.sameBodies(body, decoded) || !sameWords(body, decoded))
				throw '${fn.name}: its packed form decodes to another body';
		}
		if (packable.length == 0)
			throw "no form the build made could be packed";
		var ended = memos.endedWith.copy(), endedMade = 0;
		if ((ended.length == 0) != (target == null))
			throw '${target ?? "hl"}: the build ${target == null ? "named functions it ended with" : "named no function it ended with"}';
		memos.pack();
		var held = 0;
		for (fn in made) {
			var packs = packable.indexOf(fn) >= 0 && ended.indexOf(fn) < 0;
			if (packs == fn.bodyDecoded())
				throw '${fn.name}: after packing, ${packs ? "a form to pack is held decoded" : "a form to leave decoded is held packed"}';
			if (packs)
				held++;
			else if (packable.indexOf(fn) >= 0)
				endedMade++;
		}
		if (held == 0)
			throw "packing held no form packed";
		if (target != null && endedMade == 0)
			throw '$target: the program ended with no form the build made, so the test left none decoded';
		if (memos.madeToPack.length != 0)
			throw "packing left forms to pack";
		if (target == null) {
			var shared = 0;
			for (form in session.sessionScope.hlFunctions.sharedCalls.values) {
				var fn = form == null ? null : form.result;
				if (fn == null)
					continue;
				shared++;
				if (fn.bodyDecoded())
					throw '${fn.name}: after packing, its form with shared runtime calls is held decoded';
			}
			if (shared == 0)
				throw "no function of the program calls a shared runtime helper";
		}
	}

	/** After the first build's forms are packed, the build of `path` changed to `text` writes a fresh build's module. */
	static function warmAfterPacking(check:Bool, path:String, text:String):Void {
		var files = initialSources(), session = newCompiler(files, check);
		session.compile("Main");
		session.sessionScope.stageMemos.pack();
		files.set(path, text);
		session.update(path, text);
		var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().flatten(),
			fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().flatten();
		if (warm.compare(fresh) != 0)
			throw 'after packing, the warm build of an edit to $path (checking reuse: $check) differs from a fresh one';
	}

	/** Whether the blocks of `left` and `right` hold the same columns, word for word. */
	static function sameWords(left:IrBody, right:IrBody):Bool {
		if (left.length != right.length || left.rowDataLength != right.rowDataLength
			|| left.operandPoolLength != right.operandPoolLength || left.intsLength != right.intsLength
			|| left.blocksLength != right.blocksLength || left.valuesLength != right.valuesLength
			|| left.argumentIdsLength != right.argumentIdsLength || left.bindingsLength != right.bindingsLength
			|| left.opcodesLength != right.opcodesLength)
			return false;
		for (word in 0...left.length)
			if (IrBody.load(left.currentBlock(), word) != IrBody.load(right.currentBlock(), word))
				return false;
		return true;
	}

	static function newCompiler(files:Map<String, String>, check:Bool, ?target:String):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({checkReuse: check});
		if (target != null) {
			session.developmentMetadata = false;
			session.configure("packed-body-" + target, "packed-body", compiler.backend.BackendTargets.defines(target));
		}
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}
