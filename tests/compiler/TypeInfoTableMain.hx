import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;

using compiler.compilation.BackendArtifact;

/**
 * A program holds a `typeInfo` descriptor as a constant table (`TypeInfoGenerator`): binding a document of many kinds of block
 * (`Hxon.bind`), whose descriptor holds a shared record again at each of its uses, makes no function that grows with the records
 * described, inlined or not, and the table has each once. A browser's compiler ran out of memory on such a function. An edit of a
 * record nested in the one described makes the table again, as a fresh build does.
 */
class TypeInfoTableMain {
	static inline final FIXTURE = "tests/fixtures/hxon-bind-nested/hxon-bind-nested.hx";

	/** The most code bytes, and locals, a Wasm function of the bound program may have, and the most instructions one of its IR. */
	static inline final MAX_BYTES = 8 * 1024;

	static inline final MAX_LOCALS = 64;
	static inline final MAX_INSTRUCTIONS = 2048;

	/** The most instructions a type's helper may have: two constants, a call and a return, and what a call costs the target. */
	static inline final MAX_HELPER_INSTRUCTIONS = 8;

	/** The most characters the table of the fixture's records may have. */
	static inline final MAX_TABLE = 6 * 1024;

	static function main():Void {
		for (inlining in [true, false]) {
			for (target in ["wasm32", "wasm-gc"])
				checkWasm(target, inlining);
			checkInstructions(inlining);
		}
		checkTable();
		checkEdits();
		Sys.println("PASS: a type descriptor is a table with each record once, and made again with them");
	}

	static function bound(target:String, inlining:Bool):Compiler {
		// The driver runs a case in a directory of links, and a source's path is the file's own.
		var packages = [for (name in ["document", "expression", "schema"]) {
			name: "std." + name,
			path: sys.FileSystem.fullPath('packages/$name/src')
		}];
		var session = new Compiler("stdlib");
		session.configure("hxon-bind-size-" + target, "hxon-bind-size-" + target, BackendTargets.defines(target));
		session.options = new CompileOptions({
			inlining: inlining,
			escapingClosures: [for (entry in packages) entry.path]
		});
		session.livePatching = false;
		for (entry in packages)
			session.addPackageSourceRoot(entry.name, entry.path);
		session.update("Main.hx", sys.io.File.getContent(FIXTURE));
		return session;
	}

	static function checkWasm(target:String, inlining:Bool):Void {
		var session = bound(target, inlining),
			bytes = new compiler.backend.wasm.WasmBackend().compile(session.compile("Main").ir,
				{
					target: target == "wasm32" ? Wasm32 : WasmGc,
					developmentMetadata: false,
					debugNames: false
				})
				.bytes,
			largest = largestFunction(bytes);
		Sys.println('SIZE $target inline=$inlining: largest function ${largest.bytes} bytes, most locals ${largest.locals}');
		if (largest.bytes > MAX_BYTES || largest.locals > MAX_LOCALS)
			throw '$target inline=$inlining: a function of ${largest.bytes} bytes or ${largest.locals} locals';
	}

	/** The most code bytes and the most locals of a function of module `bytes`, read from its code section. */
	static function largestFunction(bytes:haxe.io.Bytes):{bytes:Int, locals:Int} {
		var at = 8, most = 0, mostLocals = 0;
		function number():Int {
			var value = 0, shift = 0;
			while (true) {
				var next = bytes.get(at++);
				value |= (next & 127) << shift;
				if (next < 128)
					return value;
				shift += 7;
			}
		}
		while (at < bytes.length) {
			var section = bytes.get(at++), size = number(), end = at + size;
			if (section == 10)
				for (_ in 0...number()) {
					var length = number(), next = at + length, locals = 0;
					for (_ in 0...number()) {
						locals += number();
						var type = bytes.get(at++);
						// A reference type names its heap type.
						if (type == 0x63 || type == 0x64)
							number();
					}
					if (length > most)
						most = length;
					if (locals > mostLocals)
						mostLocals = locals;
					at = next;
				}
			at = end;
		}
		if (most == 0)
			throw "the module has no code";
		return {bytes: most, locals: mostLocals};
	}

	/** The functions HashLink compiles, which cost it more per instruction the larger they are. */
	static function checkInstructions(inlining:Bool):Void {
		var session = bound("hl", inlining), most = 0, name = "", helpers = 0;
		for (fn in session.compile("Main").ir.functions) {
			var count = fn.body.instructionCount();
			if (StringTools.startsWith(fn.name, compiler.types.typing.generators.TypeInfoGenerator.PREFIX)) {
				helpers++;
				if (count > MAX_HELPER_INSTRUCTIONS)
					throw 'hl inline=$inlining: ${fn.name} has $count instructions';
			}
			if (count > most) {
				most = count;
				name = fn.name;
			}
		}
		Sys.println('SIZE hl inline=$inlining: most instructions $most ($name)');
		if (inlining ? helpers > 1 : helpers != 1)
			throw 'hl inline=$inlining: $helpers functions describe the document';
		if (most > MAX_INSTRUCTIONS)
			throw 'hl inline=$inlining: $name has $most instructions';
	}

	/** The document's table describes each type and record in one row. */
	static function checkTable():Void {
		var tables = [
			for (text in bound("hl", true).compile("Main").artifact.hashLink().module.strings)
				if (text.contains("class:BuildingInput<>|")) text
		];
		if (tables.length != 1)
			throw '${tables.length} tables describe the document';
		var table = tables[0], rows = table.split("\n"), seen:Map<String, Bool> = [];
		Sys.println('SIZE table: ${table.byteLength()} characters, ${rows.length} rows');
		if (table.byteLength() > MAX_TABLE)
			throw 'the table has ${table.byteLength()} characters';
		for (row in rows) {
			if (seen.exists(row))
				throw 'the table repeats "$row"';
			seen.set(row, true);
		}
		for (record in ["Point", "Material", "Assembly", "std.schema.BlockHeader"])
			if (table.split('\nclass:$record<>|').length != 2)
				throw 'the table does not describe $record once';
	}

	/**
	 * Each edit of a record gives the module a fresh build gives: one that leaves the record, and one holding it, without a flat
	 * layout too.
	 */
	static function checkEdits():Void {
		var warm = new Compiler("stdlib");
		warm.options = new CompileOptions({checkReuse: true});
		function sources(leaf:String, other:String):Map<String, String>
			return [
				"Leaf.hx" => 'struct Leaf { $leaf }',
				"Other.hx" => 'struct Other { $other }',
				"Outer.hx" => "struct Outer { public final inner:Leaf; }",
				"Tree.hx"
					=> "struct Tree { public final leaf:Leaf; public final outer:Outer; public final more:Map<String, Tree>; }",
				"Main.hx"
					=> "function main():Int { return typeInfo<Tree>().fields[0].fields.length + typeInfo<Other>().fields.length; }"
			];
		function build(what:String, leaf:String, other:String):Array<String> {
			var fresh = new Compiler("stdlib");
			for (path => text in sources(leaf, other)) {
				warm.update(path, text);
				fresh.update(path, text);
			}
			var built = warm.compile("Main"),
				expected = fresh.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (built.artifact.hashLink().hashLinkBytes().toBytes().compare(expected) != 0)
				throw '$what: the warm module differs from a fresh one';
			return built.retyped;
		}
		var leaf = "public final a:Int;", other = "public final c:Int;";
		build("the first build", leaf, other);
		if (build("no edit", leaf, other).length != 0)
			throw "an unchanged build typed functions again";
		build("a field added to a nested record", leaf + " public final b:Int = 2;", other);
		build("its default changed", leaf + " public final b:Int = 3;", other);
		build("its field's type changed", leaf + " public final b:String = \"x\";", other);
		build("another record edited", leaf, other + " public final d:Bool;");
		build("back to the first", leaf, other);
	}
}
