using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.semantic.UnitKind;
import runtime.ValueText;

/**
 * Every kind of unit (`UnitKind`) against every kind of edit. Each pair is one edit of a small program in a session that built it:
 * the module is a fresh build's, byte for byte, and the build did the work the pair is expected to need, which is how many
 * functions it typed again and what became of the mark of the program's units (`ProgramUnits`). Undoing the edit gives the first
 * module again. All of it is done with and without `--check-reuse`.
 *
 * A build that is right and does more than it needs is the failure this is for: a rule that forgets a kind still gives the right
 * module, and marks the whole program again for a comment. Code that names a function it did not name before, or no longer names
 * one, walks the program's demand whole today, so the mark is made afresh with it; docs/design/COMPILER_FOUNDATIONS.md, gap 1, is
 * to change that, and these expectations with it.
 */
class UnitKindEditsMain {
	static final kinds = [
		Function,
		Constructor,
		Initializer,
		InlineConstant,
		Declaration,
		Specialization,
		OwnerSpecialization,
		OwnerMember,
		SharedHelper,
		Made
	];

	/**
	 * A program with a unit of `kind`: `source` declares it in module `Subject`, `changed` declares it with another content,
	 * `another` is a second one's declaration, and `use` and `useAnother` are the expressions by which `User.of` asks for them.
	 */
	static function program(kind:UnitKind):KindProgram {
		return switch kind {
			case Function: {
				work: ["1 same", "1 same", "1 extended", "1 afresh", "1 same"],
				source: "class Subject {\n\tpublic static function sub(n:Int):Int return n > 0 ? sub(n - 1) : 3;\n}\n",
				changed: "class Subject {\n\tpublic static function sub(n:Int):Int return n > 0 ? sub(n - 1) : 4;\n}\n",
				another: "class Another {\n\tpublic static function sub(n:Int):Int return n > 0 ? sub(n - 1) : 5;\n}\n",
				use: "Subject.sub(1)",
				useAnother: "Another.sub(1)"
			};
			case Constructor: {
				work: ["1 same", "1 same", "2 afresh", "1 afresh", "1 afresh"],
				source: "class Subject {\n\tpublic var n:Int;\n\tpublic function new(n:Int) this.n = n;\n}\n",
				changed: "class Subject {\n\tpublic var n:Int;\n\tpublic function new(n:Int) this.n = n + 1;\n}\n",
				another: "class Another {\n\tpublic var n:Int;\n\tpublic function new(n:Int) this.n = n + 2;\n}\n",
				use: "new Subject(1).n",
				useAnother: "new Another(1).n"
			};
			case Initializer: {
				work: ["0 same", "0 same", "2 extended", "1 afresh", "1 afresh"],
				source: "class Subject {\n\tpublic static var made:Array<Int> = [1, 2];\n}\n",
				changed: "class Subject {\n\tpublic static var made:Array<Int> = [1, 2, 3];\n}\n",
				another: "class Another {\n\tpublic static var made:Array<Int> = [4];\n}\n",
				use: "Subject.made.length",
				useAnother: "Another.made.length"
			};
			case InlineConstant: {
				work: ["1 same", "1 same", "2 afresh", "1 afresh", "1 afresh"],
				source: "class Subject {\n\tpublic static inline final LIMIT = 3;\n}\n",
				changed: "class Subject {\n\tpublic static inline final LIMIT = 4;\n}\n",
				another: "class Another {\n\tpublic static inline final LIMIT = 5;\n}\n",
				use: "Subject.LIMIT",
				useAnother: "Another.LIMIT"
			};
			case Declaration: {
				work: ["0 same", "2 same", "1 afresh", "1 afresh", "1 afresh"],
				source: "class Subject {\n\tpublic var note:Null<String>;\n\tpublic function new() {}\n}\n",
				changed: "class Subject {\n\tpublic var note:Null<Array<Int>>;\n\tpublic function new() {}\n}\n",
				another: "class Another {\n\tpublic var note:Null<String>;\n\tpublic function new() {}\n}\n",
				use: "(new Subject().note == null ? 1 : 2)",
				useAnother: "(new Another().note == null ? 3 : 4)"
			};
			case Specialization: {
				work: ["1 same", "1 same", "2 extended", "1 afresh", "1 afresh"],
				source: "class Subject {\n\t@:generic public static function twice<T>(x:T):Array<T> return [x, x];\n}\n",
				changed: "class Subject {\n\t@:generic public static function twice<T>(x:T):Array<T> return [x, x, x];\n}\n",
				another: "class Another {\n\t@:generic public static function twice<T>(x:T):Array<T> return [x];\n}\n",
				use: "Subject.twice(\"a\").length",
				useAnother: "Another.twice(\"a\").length"
			};
			case OwnerSpecialization: {
				work: ["2 same", "2 same", "1 afresh", "2 afresh", "2 afresh"],
				source: "@:generic class Subject<T> {\n\tpublic final item:T;\n\tpublic function new(item:T) this.item = item;\n}\n",
				changed: "@:generic class Subject<T> {\n\tpublic var note:Null<Int>;\n\tpublic final item:T;\n"
					+ "\tpublic function new(item:T) this.item = item;\n}\n",
				another: "@:generic class Another<T> {\n\tpublic final item:T;\n\tpublic function new(item:T) this.item = item;\n}\n",
				use: "new Subject<String>(\"a\").item != null ? 1 : 0",
				useAnother: "new Another<String>(\"a\").item != null ? 1 : 0"
			};
			case OwnerMember: {
				work: ["4 same", "2 same", "1 afresh", "2 afresh", "2 afresh"],
				source: "@:generic class Subject<T> {\n\tfinal items:Array<T> = [];\n\tpublic function new() {}\n"
					+ "\tpublic function count(x:T):Int return items.push(x);\n}\n",
				changed: "@:generic class Subject<T> {\n\tfinal items:Array<T> = [];\n\tpublic function new() {}\n"
					+ "\tpublic function count(x:T):Int return items.push(x) + 1;\n}\n",
				another: "@:generic class Another<T> {\n\tfinal items:Array<T> = [];\n\tpublic function new() {}\n"
					+ "\tpublic function count(x:T):Int return items.push(x) + 2;\n}\n",
				use: "new Subject<String>().count(\"a\")",
				useAnother: "new Another<String>().count(\"a\")"
			};
			case SharedHelper: {
				work: ["2 same", "2 same", "2 extended", "2 afresh", "2 afresh"],
				source: "enum Subject implements Equatable {\n\tOne(n:Int);\n\tNone;\n}\n",
				changed: "enum Subject implements Equatable {\n\tOne(n:Int);\n\tNone;\n\tTwo(text:String);\n}\n",
				another: "enum Another implements Equatable {\n\tOne(n:Int);\n\tNone;\n}\n",
				use: "(Subject.One(n) == Subject.One(1) ? 1 : 2)",
				useAnother: "(Another.One(n) == Another.One(1) ? 3 : 4)"
			};
			case Made: {
				work: ["2 same", "2 same", "1 extended", "2 afresh", "2 same"],
				source: "class Subject {\n\tpublic static function sub(n:Int):Int {\n\t\tvar add = (k:Int) -> k + n;\n"
					+ "\t\treturn n > 0 ? sub(n - 1) + add(1) : add(2);\n\t}\n}\n",
				changed: "class Subject {\n\tpublic static function sub(n:Int):Int {\n\t\tvar add = (k:Int) -> k * n;\n"
					+ "\t\treturn n > 0 ? sub(n - 1) + add(1) : add(2);\n\t}\n}\n",
				another: "class Another {\n\tpublic static function sub(n:Int):Int {\n\t\tvar add = (k:Int) -> k - n;\n"
					+ "\t\treturn n > 0 ? sub(n - 1) + add(1) : add(2);\n\t}\n}\n",
				use: "Subject.sub(1)",
				useAnother: "Another.sub(1)"
			};
		};
	}

	/** The files `edit` leaves: only those that change. */
	static function edited(edit:KindEdit, program:KindProgram):Map<String, String>
		return switch edit {
			case Moved: ["Subject.hx" => "// a comment\n" + program.source];
			case Changed: ["Subject.hx" => program.changed];
			case Added: [
				"Subject.hx" => program.source + program.another,
				"User.hx" => user(program.use + " + " + program.useAnother)
			];
			case Removed: ["Subject.hx" => "class Left {}\n", "User.hx" => user("7")];
			case LastUserGone: ["User.hx" => user("7")];
		};

	static function user(value:String):String
		return "import Subject;\nclass User {\n\tpublic static function of(n:Int):Int return n > 0 ? of(n - 1) : "
			+ value + ";\n}\n";

	static function main():Void {
		var failures:Array<String> = [];
		for (kind in kinds) {
			// The fresh build of each edit's sources, which the unchecked session and the checked one are both compared with.
			var fresh:Map<String, std.bytes.Bytes> = [];
			for (check in [false, true]) {
				var program = program(kind),
					first = [
						"Subject.hx" => program.source,
						"User.hx" => user(program.use),
						"Main.hx" => "class Main {\n\tstatic function main():Int return User.of(2);\n}\n"
					],
					session = newCompiler(first, check),
					cold = bytes(session.compile("Main"));
				if (!holds(session, kind))
					failures.push('the program of a ${kindName(kind)} has no unit of that kind');
				for (edit in [Moved, Changed, Added, Removed, LastUserGone]) {
					var label = '${kindName(kind)}, $edit${check ? ", checked" : ""}',
						changed = edited(edit, program),
						files = first.copy(),
						before = session.sessionScope.programUnits?.givers;
					try {
						for (path => text in changed) {
							files.set(path, text);
							session.update(path, text);
						}
						var result = session.compile("Main"),
							after = session.sessionScope.programUnits?.givers,
							mark = after == null || before == null ? "none" : after == before
								? "same" : (after.base ?? after) == (before.base ?? before)
								? "extended" : "afresh",
							work = '${result.metrics.retypedFunctions} $mark';
						var expected = fresh.get(ValueText.of(edit))
							?? bytes(newCompiler(files, false).compile("Main"));
						fresh.set(ValueText.of(edit), expected);
						if (bytes(result).compare(expected) != 0)
							failures.push('$label: the warm module differs from a fresh one');
						if (work != program.work[edit.getIndex()])
							failures.push('$label: the build did "$work", not "${program.work[edit.getIndex()]}"');
						for (path in changed.keys())
							session.update(path, first.get(path) ?? "");
						if (bytes(session.compile("Main")).compare(cold) != 0)
							failures.push('$label: undoing it does not give the first module again');
					} catch (error:Dynamic) {
						failures.push('$label: ${ValueText.of(error)}');
						session = newCompiler(first, check);
						session.compile("Main");
					}
				}
			}
		}
		editsTemplates(failures);
		if (failures.length > 0)
			throw failures.join("\n");
		println("PASS: every kind of unit follows every kind of edit as a fresh build, with the work it needs");
	}

	/**
	 * A generic method without `@:generic` has a record and no typed function of its own. The mark keeps it as a fresh build does
	 * while its class is used: when an edit beside it records it again, and when it comes, goes, or was a plain method before.
	 */
	static function editsTemplates(failures:Array<String>):Void {
		function subject(result:Int, member:String):String
			return "class Subject {\n\tpublic function new() {}\n\tpublic function use():Int return " + result + ";\n"
				+ member + "}\n";
		var plain = "\tstatic function other(n:Int):Int return n;\n",
			generic = "\tstatic function other<T>(n:T):T return n;\n",
			called =
				"\tpublic function first():Int return other([3]);\n\tstatic function other<T>(all:Array<T>):T return all[0];\n",
			main = "class Main { static function main():Int return new Subject().use(); }",
			sequences:Map<String, Array<String>> = [
				"a body beside a called template" => [subject(1, called), subject(2, called),
					"\n" + subject(2, called)],
				"a template comes and goes" => [subject(1, ""), subject(1, generic), subject(1, "")],
				"a template goes with a body edit" => [subject(1, generic), subject(2, "")],
				"a plain method becomes a template and goes" => [
					subject(1, ""),
					subject(1, plain),
					subject(1, generic),
					subject(2, "")
				],
				"a template becomes a plain method and back" => [
					subject(1, generic),
					subject(1, plain),
					subject(1, generic)
				]
			];
		for (what => versions in sequences) {
			var session = newCompiler(["Main.hx" => main, "Subject.hx" => versions[0]], true);
			for (step in 0...versions.length)
				try {
					session.update("Subject.hx", versions[step]);
					var fresh = newCompiler(["Main.hx" => main, "Subject.hx" => versions[step]], false).compile("Main");
					if (bytes(session.compile("Main")).compare(bytes(fresh)) != 0)
						failures.push('$what, step $step: the warm module differs from a fresh one');
				} catch (error:Dynamic) {
					failures.push('$what, step $step: ${ValueText.of(error)}');
					break;
				}
		}
	}

	/** Whether module `Subject` of the program `session` built holds a unit of `kind`: a typed function, or a record. */
	static function holds(session:Compiler, kind:UnitKind):Bool {
		var facts = session.state.declarationFacts, subject = session.modules.get("Subject");
		for (id in 0...facts.resultLimit)
			if (facts.unitRecord(id)?.module == "Subject" && UnitKind.of(facts.name(id)) == kind)
				return true;
		if (subject != null)
			for (name => unit in subject.units.all)
				if (unit.typed != null && UnitKind.of(name) == kind)
					return true;
		return false;
	}

	static function kindName(kind:UnitKind):String
		return switch kind {
			case Function: "function";
			case Constructor: "constructor";
			case Initializer: "initializer";
			case InlineConstant: "inline constant";
			case Declaration: "declaration";
			case Specialization: "specialization";
			case OwnerSpecialization: "specialized owner";
			case OwnerMember: "specialized owner's member";
			case SharedHelper: "shared helper";
			case Made: "function made for one unit";
		};

	static function bytes(result:CompileResult):std.bytes.Bytes
		return result.artifact.hashLink().hashLinkBytes().toBytes();

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.developmentMetadata = false;
		session.options = new CompileOptions({inlining: false, checkReuse: check, verifyIr: true});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}

typedef KindProgram = {
	/**
	 * What each edit does, in the order of `KindEdit`: how many functions the build types again, and what becomes of the mark of the
	 * program's units, the last build's (`same`), that with what joined it (`extended`), or one made `afresh`.
	 */
	final work:Array<String>;

	final source:String;
	final changed:String;
	final another:String;
	final use:String;
	final useAnother:String;
}

enum KindEdit {
	/** A line above it. */
	Moved;

	/** Its content is another. */
	Changed;

	/** Another of its kind comes, with code that asks for it. */
	Added;

	/** It is gone, with the code that asked for it. */
	Removed;

	/** The only code that asked for it no longer does. */
	LastUserGone;
}
