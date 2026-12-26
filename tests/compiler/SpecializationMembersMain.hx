import compiler.Compiler;

/**
 * A generic owner's specialization types only the members its program reaches (docs/design/DEMAND_TYPING.md, "Specialization
 * members"): a cold build leaves out members nothing calls, and a warm build types a member once an edit reaches it, by a
 * call, a map operation, a structure, reflection or a field of a `Dynamic` value, and drops it once no code reaches it, as a
 * fresh build of the same sources would. A live build types every member, as its layout keeps every declared method.
 */
class SpecializationMembersMain {
	static final BOX = "@:generic class Box<T> { public var value:T; public function new(value:T) this.value = value; "
		+ "public function used():T return value; public function extra():Int return 7; "
		+ "public function chained():Int return helper() + 1; function helper():Int return 4; "
		+ "public function toString():String return 'box'; }";

	static final EDITS:Array<{name:String, body:String, exit:Int, present:Array<String>, absent:Array<String>}> = [
		{
			name: "cold",
			body: "var b = new Box<Int>(3); var m = new Map<Int, Int>(); m.set(1, b.used()); return m.get(1) ?? 0;",
			exit: 3,
			// toString is typed for every specialization, but a program keeps it only where a dynamic stringification can call
			// it (IrReachability): "string" below.
			present: ["Box[layout]<Int>.used", "HashMap[layout,layout]<Int,Int>.set"],
			absent: [
				"Box[layout]<Int>.extra",
				"Box[layout]<Int>.chained",
				"Box[layout]<Int>.helper",
				"HashMap[layout,layout]<Int,Int>.copy",
				"HashMap[layout,layout]<Int,Int>.clear"
			]
		},
		{
			name: "bound method",
			body: "var b = new Box<Int>(3); var apply = b.extra; return apply();",
			exit: 7,
			present: ["Box[layout]<Int>.extra"],
			absent: ["Box[layout]<Int>.chained", "Box[layout]<Int>.helper"]
		},
		{
			name: "call",
			body: "var b = new Box<Int>(3); var m = new Map<Int, Int>(); m.set(1, b.used()); return b.chained();",
			exit: 5,
			present: ["Box[layout]<Int>.chained", "Box[layout]<Int>.helper"],
			absent: ["Box[layout]<Int>.extra"]
		},
		{
			name: "map copy",
			body: "var m = new Map<Int, Int>(); m.set(1, 2); var c = m.copy(); c.clear(); return m.get(1) ?? 0;",
			exit: 2,
			present: ["HashMap[layout,layout]<Int,Int>.copy", "HashMap[layout,layout]<Int,Int>.clear"],
			absent: ["Box[layout]<Int>.chained", "Box[layout]<Int>.helper"]
		},
		{
			name: "structure",
			body: "var b:Dynamic = new Box<Int>(3); var s:{function extra():Int;} = b; return s.extra();",
			exit: 7,
			present: ["Box[layout]<Int>.extra"],
			absent: ["HashMap[layout,layout]<Int,Int>.copy"]
		},
		{
			name: "dynamic field",
			body: "var b:Dynamic = new Box<Int>(3); return b.extra();",
			exit: 7,
			present: ["Box[layout]<Int>.extra"],
			absent: ["Box[layout]<Int>.chained"]
		},
		{
			name: "reflection",
			body: "var b:Dynamic = new Box<Int>(3); var name = 'cha' + 'ined'; var method:Dynamic = Reflect.field(b, name); return method();",
			exit: 5,
			present: ["Box[layout]<Int>.chained", "Box[layout]<Int>.extra"],
			absent: []
		},
		{
			name: "string",
			body: "var b:Dynamic = new Box<Int>(3); return Std.string(b) == 'box' ? 1 : 0;",
			exit: 1,
			present: ["Box[layout]<Int>.toString"],
			absent: ["Box[layout]<Int>.extra", "Box[layout]<Int>.chained"]
		},
		{
			name: "back to cold",
			body: "var b = new Box<Int>(3); var m = new Map<Int, Int>(); m.set(1, b.used()); return m.get(1) ?? 0;",
			exit: 3,
			present: ["Box[layout]<Int>.used"],
			absent: ["Box[layout]<Int>.extra", "Box[layout]<Int>.chained", "HashMap[layout,layout]<Int,Int>.copy"]
		}
	];

	static function main():Void {
		for (live in [false, true]) {
			var warm = session(live);
			for (edit in EDITS) {
				var source = mainSource(edit.body);
				warm.update("Main.hx", source);
				var program = warm.compile("Main");
				var context = '${edit.name} (${live ? "live" : "plain"})';
				if (GeneratedProgramRunner.exitCode(program) != edit.exit)
					throw '$context: expected exit ${edit.exit}';
				var names = functionNames(program.ir);
				for (member in edit.present)
					if (!has(names, member))
						throw '$context: $member was not typed';
				// A live layout keeps every declared method (docs/design/LIVE_PRUNING.md), so a live build types every member.
				if (!live)
					for (member in edit.absent)
						if (has(names, member))
							throw '$context: $member was typed though nothing reaches it';
				var fresh = session(live);
				fresh.update("Main.hx", source);
				var expected = functionNames(fresh.compile("Main").ir);
				if (expected.join("\n") != names.join("\n"))
					throw '$context: the warm build differs from a fresh one: ${difference(names, expected)}';
			}
		}
		Sys.println("PASS: specializations type only the members their program reaches");
	}

	static function session(live:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = live;
		compiler.options = new compiler.CompileOptions({
			inlining: false,
			checkReuse: true,
			keepSession: true,
			compatHaxe: true
		});
		compiler.update("Box.hx", BOX);
		return compiler;
	}

	static function mainSource(body:String):String
		return 'class Main { static function main():Int { $body } }';

	static function functionNames(program:compiler.ir.Ir.IrProgram):Array<String> {
		var names = [for (fn in program.functions) fn.name];
		names.sort(Reflect.compare);
		return names;
	}

	static function has(names:Array<String>, member:String):Bool {
		for (name in names)
			if (StringTools.endsWith(name, member))
				return true;
		return false;
	}

	static function difference(actual:Array<String>, expected:Array<String>):String {
		var extra = [for (name in actual) if (expected.indexOf(name) < 0) name];
		var missing = [for (name in expected) if (actual.indexOf(name) < 0) name];
		return 'extra ${extra.join(", ")}; missing ${missing.join(", ")}';
	}
}
