import compiler.Compiler;

/** Type-only map dependencies and their specialized owners survive incremental edits. */
class SpecializedMapIncrementalMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Value.hx",
			"struct Value { public var number:Int; public function new(number:Int) this.number = number; }");
		compiler.update("Holder.hx",
			"class Holder { public var entries:Null<Map<Int, Value>>; public function new() {} }");
		compiler.update("Main.hx",
			"class Main { static function main():Int { var h = new Holder(); return h == null ? 1 : 42; } }");
		var first = compiler.compile("Main");
		if (GeneratedProgramRunner.exitCode(first) != 42) throw "type-only map field changed behavior";
		assertOwner(first.ir, true);
		compiler.update("Main.hx",
			"class Main { static function main():Int { var h = new Holder(); var entries = new Map(); h.entries = entries; entries.set(1, new Value(42)); var v = entries.get(1); return v == null ? 1 : v.number; } }");
		var second = compiler.compile("Main");
		if (GeneratedProgramRunner.exitCode(second) != 42) throw "map operations after edit lost their owner";
		assertOwner(second.ir, true);
		compiler.update("Holder.hx",
			"class Holder { public var entries:Null<Map<Int, Int>>; public function new() {} }");
		compiler.update("Main.hx",
			"class Main { static function main():Int { var h = new Holder(); return h == null ? 1 : 42; } }");
		var third = compiler.compile("Main");
		if (GeneratedProgramRunner.exitCode(third) != 42) throw "map type edit changed behavior";
		assertOwner(third.ir, false);
		checkSharedMapEdit();
		Sys.println("PASS: specialized map type dependencies and incremental pruning");
	}

	/** Replacing one reference type must retire its alias even when the shared HashMap stays live. */
	static function checkSharedMapEdit():Void {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new compiler.CompileOptions({checkReuse: true, keepSession: true});
		session.update("Other.hx", "class Other { public static function keep():Map<Int,String> return []; }");
		for (element in ["Int", "String", "Int"]) {
			session.update("Main.hx", 'function main():Int { var m = new Map<Int,Array<$element>>(); '
				+ 'm.set(1, []); return m.size() + Other.keep().size(); }');
			if (GeneratedProgramRunner.exitCode(session.compile("Main")) != 1)
				throw "Shared map changed after editing the value type";
		}
	}

	static function assertOwner(program:compiler.ir.Ir.IrProgram, expected:Bool):Void {
		var hasValue = false, hasInt = false;
		for (object in program.objects) {
			if (StringTools.startsWith(object.name, "__haxeon_hashable_map_")) throw "old generated map object remains";
			if (object.name.indexOf("$owner:std.collections.HashMap[layout,layout]<Int,class:Value<>>") >= 0)
				hasValue = true;
			if (object.name.indexOf("$owner:std.collections.HashMap[layout,layout]<Int,Int>") >= 0)
				hasInt = true;
		}
		if (hasValue != expected || hasInt == expected)
			throw 'Expected Value owner=$expected, got Value=$hasValue and Int=$hasInt';
	}
}
