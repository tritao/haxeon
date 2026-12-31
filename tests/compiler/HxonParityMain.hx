import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.core.HxonEmbed;
import compiler.core.HxonEmbed.HxonValue;
import compiler.core.HxonParser.HxonBlock;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.process.Environment;
import std.text.StringBuilder;
import std.time.Clock;

/**
 * One document of the shared corpus. `embed` and `runtime` are a part of the error each reader reports, null where it reads
 * the document. Where both read it they must evaluate it alike, unless `differs` says only one of them reads it, on purpose.
 */
private typedef ParityCase = {
	final name:String;
	final files:Array<{name:String, text:String}>;
	final ?embed:String;
	final ?runtime:String;
	final ?differs:Bool;
}

/**
 * Differential parity of the two HXON implementations: the compiler's (`compiler.core.HxonParser` and `HxonEmbed`, behind
 * `Embed.hxon`) and the packages' (`std.document`, `std.expression` and `std.schema`). Both read by one grammar
 * (`std.hxon.HxonReader`), so a syntax error has one message; a change to evaluation belongs in both, with a case here.
 *
 * Every document of the corpus is read by `HxonEmbed` here and by the packages in a generated program, which compares the
 * blocks and evaluated values of the two. A second group of documents goes through `Embed.hxon<T>` and `Hxon.bindStruct<T>`
 * into the same types, and the program compares what they hold.
 */
class HxonParityMain {
	/** Every unit suffix of `std.expression.Units.si()`; the program also checks that the list is complete. */
	static final UNITS = [
		"m", "cm", "mm", "um", "km", "in", "ft", "m2", "cm2", "mm2", "in2", "ft2", "m3", "cm3", "mm3", "in3", "ft3",
		"rad", "mrad", "deg", "rev", "s", "ms", "us", "ns", "min", "Hz", "kHz", "MHz", "kg", "g", "mg", "N", "mN",
		"kN", "J", "mJ", "kJ", "MJ", "Wh", "kWh", "Nm", "mNm", "Nmm", "W", "mW", "kW", "MW", "Pa", "kPa", "MPa",
		"GPa", "bar", "V", "mV", "kV", "A", "mA", "uA", "Nm_rad", "N_m", "N_mm", "Nms_rad", "Ns_m", "m_s", "mm_s",
		"rad_s", "deg_s", "rpm", "m_s2", "mm_s2", "rad_s2", "deg_s2"
	];

	static function main():Void {
		var work = makeTempDir("haxeon-hxon-parity");
		try {
			var cases = corpus();
			run(work, cases);
			println('PASS: HXON parity over ${cases.length} documents and ${typedDocuments().length} typed bindings');
		} catch (err:Exception) {
			removeTree(work);
			throw err;
		}
		removeTree(work);
	}

	// ---- the corpus ----

	static function repeat(text:String, count:Int):String
		return [for (_ in 0...count) text].join("");

	/** A document of one file that both readers evaluate alike. */
	static function same(name:String, text:String):ParityCase
		return {name: name, files: [{name: "main.hxon", text: text}]};

	/** A block `cfg` with one field per line of `values`, named `f0`, `f1` and so on. */
	static function values(name:String, values:Array<String>, prelude:String = ""):ParityCase {
		var out = new StringBuilder();
		out.append(prelude);
		out.append("cfg {\n");
		for (index in 0...values.length)
			out.append('\tf$index = ${values[index]}\n');
		out.append("}\n");
		return same(name, out.toString());
	}

	static function files(name:String, entries:Array<Array<String>>, ?error:String):ParityCase {
		var list = [for (entry in entries) {name: entry[0], text: entry[1]}];
		return error == null ? {name: name, files: list} : {name: name, files: list, embed: error, runtime: error};
	}

	/** A document both readers refuse, with `message` in each error. */
	static function fails(name:String, text:String, message:String, ?runtime:String):ParityCase
		return {
			name: name,
			files: [{name: "main.hxon", text: text}],
			embed: message,
			runtime: runtime ?? message
		};

	/** A field `n` with a value both readers refuse. */
	static function bad(name:String, value:String, message:String, ?runtime:String):ParityCase
		return fails(name, 'cfg {\n\tn = $value\n}\n', message, runtime);

	static function corpus():Array<ParityCase> {
		var cases:Array<ParityCase> = [
			// ---- literals ----
			values("integers", ["0", "1", "007", "-1", "- 2", "--3", "2147483648", "9007199254740993", "-0"]),
			values("floats", [
				"0.5",
				"-2.25",
				"1e3",
				"1E+3",
				"25e-2",
				"1.5e2",
				"3.14159265358979",
				"0.1 + 0.2",
				"1e-400"
			]),
			values("booleans and null", ["true", "false", "null", "!true", "!!false", "[null, true]"]),
			values("strings", [
				'""',
				'"plain"',
				'"quote \\" backslash \\\\ slash \\/"',
				'"\\b\\f\\n\\r\\t"',
				'"\\u0041\\u00e9\\u20ac\\ud83d\\ude00"',
				'"héllo ☃"',
				'"// not a comment /* nor this */"',
				'"#not-an-id"'
			]),
			values("lists and records", [
				"[]",
				"[1, 2, 3,]",
				"[[1], [[]], []]",
				"{}",
				"{ a = 1, b = { c = [2] }, }",
				"{ b = 1, a = 2 }",
				"[{ a = 1 }, { a = 2 }]",
				"(1)",
				"((2 + 3)) * 4"
			]),
			same("comments",
				"// head\ncfg /* a */ { /* b\n c */ n /* d */ = /* e */ 1 // f\n\ts = [1 /* g */, // h\n\t2] } // end"),
			same("separators", "cfg{a=1 b=2 c=\"x\" d=[1] e={x=1} f=(2) g=#i child#i{}}"),
			same("carriage returns", "cfg {\r\n\ta = 1\r\n\tb = 2 // two\r\tc = 3\r\n}\r\n"),
			// ---- blocks, attributes and identity ----
			same("blocks",
				'cfg "a label" "another" #root-1 {\n\tchild "x" {}\n\tchild "x" { n = 1 }\n\tother #o_2 { deep #3d { n = 2 } }\n\tto = #root-1\n\tfrom = [#o_2, #3d]\n}\n'),
			same("keywords as names",
				"cfg { if = 1 else = 2 in = 3 let = 4 defaults = 5 true = 6 import = 7 null = 8\n\tin {}\n\tlet \"x\" {}\n\tdefaults \"y\" {}\n\timport \"z\" { n = 1 }\n}"),
			fails("duplicate field", "cfg {\n\ta = 1\n\ta = 2\n}\n", 'Duplicate field "a"'),
			fails("duplicate record key", "cfg { r = { a = 1, a = 2 } }", "Duplicate record key"),
			fails("duplicate ID", "cfg { a #x {} b #x {} }", 'Duplicate block ID "#x"'),
			fails("unknown ID", "cfg { to = #nope }", "No block has the ID #nope"),
			fails("unknown ID in an untaken branch", "cfg { to = if (true) 1 else #nope }",
				"No block has the ID #nope"),
			fails("unknown ID past a short circuit", "cfg { to = true || #nope == \"x\" }",
				"No block has the ID #nope"),
			fails("unknown ID in an unused let", "let a = [#nope]\ncfg { n = 1 }", "No block has the ID #nope"),
			// ---- `let` ----
			values("let", ["a", "b", "a + b", "[a, b]"], "let a = 1\nlet b = a + 1\n"),
			values("forward references", ["a"], "let a = b * 2\nlet b = c\nlet c = 21\n"),
			same("shadowing",
				"let x = 1\nlet y = x + 10\ncfg {\n\tlet x = 2\n\ta = x\n\tb = y\n\tchild {\n\t\tlet x = 3\n\t\ta = x\n\t\tb = y\n\t\tinner { a = x }\n\t}\n\tchild { a = x }\n}\n"),
			same("let after its use", "cfg {\n\ta = x\n\tchild { a = x }\n\tlet x = 5\n}\n"),
			same("let sees its own scope", "let a = 1\ncfg {\n\tlet b = a\n\tlet a = 2\n\tn = b\n}\n"),
			same("top-level let after the block", "cfg { n = a }\nlet a = 1\n"),
			same("let of every kind",
				"let t = \"s\"\nlet n = null\nlet l = [1, [2]]\nlet r = { a = t }\nlet b = 2 in [2]\ncfg { a = t b = n c = l d = r e = b }"),
			same("let named like a unit",
				"let s = 2\nlet m = 3\ncfg {\n\ta = 4mm / s\n\tb = 4s + 1s\n\tc = s * m\n}\n"),
			values("unspaced division by a let", [
				"4mm/s",
				"2 * 6mm/s",
				"6mm/s * 2",
				"12mm/s/2",
				"-4mm/s",
				"(8mm/s)",
				"4mm/half"
			],
				"let s = 2\nlet half = 0.5\n"),
			same("unspaced division by a later let", "cfg { a = 4mm/s\n\tchild { b = [6mm/s] } }\nlet s = 2"),
			fails("cyclic let", "let a = b\nlet b = a\ncfg { n = a }", "Cyclic reference to"),
			fails("self reference", "cfg {\n\tlet a = a\n\tn = a\n}", "Cyclic reference to"),
			fails("unused cyclic let", "let a = a\ncfg { n = 1 }", "Cyclic reference to"),
			fails("unused failing let", "let a = 1 / 0\ncfg { n = 1 }", "Division by zero"),
			fails("unused ill-typed let in a block", "cfg {\n\tlet a = 1 + true\n\tn = 1\n}", "Cannot apply +",
				"Expected numbers or lists for +"),
			fails("unused let of an unknown name", "let a = nothing\ncfg { n = 1 }", '"nothing" is not a constant',
				"Unknown reference nothing"),
			fails("let out of scope", "cfg {\n\tchild { let a = 1 }\n\tn = a\n}", '"a" is not a constant',
				"Unknown reference a"),
			fails("sibling scope", "cfg {\n\ta { let x = 1 }\n\tb { n = x }\n}", '"x" is not a constant',
				"Unknown reference x"),
			fails("duplicate let", "cfg {\n\tlet x = 1\n\tlet x = 2\n}", 'Duplicate let "x"'),
			fails("duplicate top-level let", "let x = 1\nlet x = 1\ncfg {}", 'Duplicate let "x"'),
			fails("let without a value", "cfg {\n\tlet x =\n}", "has no value"),
			fails("let without =", "cfg {\n\tlet x 1\n}", 'Expected "="'),
			fails("let without separator", "cfg {\n\tlet x = [1]y = 2\n}", "Expected a space or line break"),
			fails("value without separator", "cfg {\n\ta = \"x\"b = 2\n}", "Expected a space or line break"),
			// ---- `in` ----
			values("in lists", [
				"1 in [1, 2]",
				"3 in [1, 2]",
				"1 in []",
				"\"a\" in [\"b\", \"a\"]",
				"true in [false]",
				"null in [1, null]",
				"null in [1]",
				"1 in [null, 1]",
				"3mm in [0.3cm, 1m]",
				"0.1 + 0.2 in [0.3]",
				"\"a\" in [\"a\"] + [\"b\"]",
				"1 in [1, 2] - [1]"
			]),
			values("in precedence", [
				"1 + 1 in [2]",
				"!(1 in [1])",
				"1 in [1] && 2 in [3]",
				"false || 2 in [2]",
				"(1 in [1]) == true",
				"2 * 3 in [6]"
			]),
			same("in as a name after a value", "cfg { a = 1\n\tin = 2\n\tb = 3\n\tin { c = 4 }\n}"),
			values("in beside comments", ["1/* a */in/* b */[1]", "x in[2]"], "let x = 2\n"),
			fails("in a string", "cfg { n = \"a\" in \"abc\" }", "Expected a list for in"),
			fails("in a record", "cfg { n = 1 in ({ a = 1 }) }", "Expected a list for in"),
			fails("in null", "cfg { n = 1 in null }", "Expected a list for in"),
			bad("in another dimension", "1mm in [1]", "Cannot compare a quantity of length with a number"),
			bad("in checks every item", "1 in [1, \"a\"]", "Cannot compare a number with text"),
			bad("list in lists", "[1] in [[1]]", "Cannot compare a list with a list"),
			bad("not in", "!1 in [1]", "Expected a boolean", "Expected a boolean for !"),
			bad("chained in", "1 in [1] in [true]", "Comparisons do not chain"),
			bad("chained in and ==", "1 in [1] == true", "Comparisons do not chain"),
			// ---- list `+` and `-` ----
			values("list concatenation", [
				"[] + []",
				"[1] + []",
				"[] + [1]",
				"[1, 2] + [2, 1]",
				"[1] + [\"a\"] + [null]",
				"[[1]] + [[2]]",
				"[1] + [2] - [1] + [1]"
			]),
			values("list removal", [
				"[] - []",
				"[1, 2] - []",
				"[] - [1]",
				"[1, 2, 1, 3] - [1]",
				"[1, 2] - [1, 1, 2]",
				"[\"a\", \"b\"] - [\"b\", \"z\"]",
				"[null, 1] - [null]",
				"[1, null] - [1]",
				"[true, false] - [true]",
				"[3mm, 1m] - [0.3cm]",
				"[0.1 + 0.2, 1] - [0.3]",
				"[[1]] - []",
				"[] - [[1]]",
				"[1, 2, 3] - [1] - [2]"
			]),
			bad("list plus number", "[1] + 1", "Cannot apply +", "Expected numbers or lists for +"),
			bad("number plus list", "1 + [1]", "Cannot apply +", "Expected numbers or lists for +"),
			bad("list times list", "[1] * [1]", "Cannot apply *", "Expected numbers for *"),
			bad("remove another type", "[1] - [\"a\"]", "Cannot compare a number with text"),
			bad("remove lists", "[[1]] - [[1]]", "Cannot compare a list with a list"),
			bad("text minus text", "\"a\" - \"a\"", "Cannot apply -", "Expected numbers or lists for -"),
			bad("text plus text", "\"a\" + \"b\"", "Cannot apply +", "Expected numbers or lists for +"),
			bad("list equality", "[1] == [1]", "Cannot apply ==", "Cannot compare a list with a list"),
			bad("list order", "[1] < [2]", "Cannot apply <", "Cannot compare a list with a list"),
			// ---- operators ----
			values("arithmetic", [
				"1 + 2 * 3 - 4 / 8",
				"(1 + 2) * 3",
				"10 - 2 - 3",
				"24 / 4 / 2",
				"-2 * -3",
				"1m + 50cm",
				"2 * 3mm",
				"3mm * 2",
				"1m / 2m",
				"9m / 3",
				"-(1m)",
				"1kg / 2"
			]),
			values("comparisons", [
				"1 < 2",
				"2 <= 2",
				"3 > 4",
				"4 >= 4",
				"1 == 1.0",
				"1 != 2",
				"\"a\" < \"b\"",
				"\"a\" == \"a\"",
				"true == false",
				"null == null",
				"null != 1",
				"[1] == null",
				"3mm == 0.3cm",
				"1in >= 2.54cm",
				"0.1 + 0.2 == 0.3",
				"0.1 + 0.2 <= 0.3"
			]),
			values("logic", [
				"true && false",
				"true || false && false",
				"false && 1 / 0 == 0",
				"true || 1",
				"!(1 == 2) && true"
			]),
			values("conditionals", [
				"if (true) 1 else 2",
				"if (false) 1 else if (false) 2 else 3",
				"if (1 < 2) 1 / 1 else 1 / 0",
				"if (false) 1 else 2 + 3",
				"(if (true) 2 else 3) * 4"
			]),
			bad("divide by zero", "1 / 0", "Division by zero"),
			bad("divide by negative zero", "1 / -0.0", "Division by zero"),
			bad("overflow", "1e308 * 10", "Non-finite number"),
			bad("huge literal", "1e999", "Non-finite number", ""),
			bad("mixed dimensions", "1m + 1s", "Cannot apply +", "Incompatible dimensions for +"),
			bad("area by multiplication", "1m * 1m", "Cannot apply *", "Incompatible dimensions for *"),
			bad("inverse", "1 / 1s", "Cannot apply /", "Incompatible dimensions for /"),
			bad("order across types", "1 < \"a\"", "Cannot apply <", "Cannot compare a number with text"),
			bad("order booleans", "true < false", "Cannot apply <", "Cannot compare a boolean with a boolean"),
			bad("equality across types", "1 == \"1\"", "Cannot apply ==", "Cannot compare a number with text"),
			bad("and of a number", "1 && true", "Expected a boolean for &&"),
			bad("condition of a number", "if (1) 2 else 3", "Expected a boolean for a condition",
				"Expected a boolean for if"),
			bad("negated text", "-\"a\"", "Expected a number", "Expected number"),
			bad("chained comparison", "1 < 2 < 3", "Comparisons do not chain"),
			bad("if without else", "if (true) 1", 'Expected "else"'),
			values("if not followed by (", ["if + 1"], "let if = 1\n"),
			// ---- units and calls ----
			values("units", [for (unit in UNITS) '3$unit'].concat([for (unit in UNITS) '0.7$unit == 0.7$unit'])),
			values("builtin calls", [
				"period(50Hz)",
				"frequency(20ms)",
				"period(frequency(4s))",
				"1s + period(1kHz)",
				"frequency(period(2Hz)) == 2Hz"
			]),
			bad("period of a time", "period(1s)", "period() expects a frequency"),
			bad("period of zero", "period(0Hz)", "positive finite frequency"),
			bad("period of nothing", "period()", "period() expects one"),
			bad("frequency of a number", "frequency(1)", "frequency() expects a time"),
			bad("frequency of two", "frequency(1s, 2s)", "frequency() expects one"),
			bad("unknown function", "foo(1)", "not a constant", "Unknown function foo"),
			bad("unknown unit", "1furlong", 'Unknown unit "furlong"', "Unknown suffix furlong"),
			bad("hexadecimal", "0x10", 'Unknown unit "x10"', "Unknown suffix x10"),
			// ---- syntax errors ----
			fails("empty", "  // nothing\n", "Empty HXON document", "the document is empty"),
			fails("unclosed block", "cfg {\n", "Unclosed"),
			fails("unclosed comment", "cfg { /* ", "Unclosed comment"),
			fails("unclosed string", "cfg { n = \"a ", "Unclosed string"),
			fails("invalid escape", "cfg { n = \"\\q\" }", "Invalid string"),
			bad("trailing dot", "1.", "Expected decimal digits"),
			bad("leading dot", ".5", "Expected a value"),
			bad("exponent without digits", "1e+", "Expected exponent digits"),
			bad("plus prefix", "+1", "Expected a value"),
			bad("trailing comma in a call", "period(1Hz,)", "Expected a value"),
			bad("lone comma", "[,]", "Expected a value"),
			bad("assignment in a value", "1 = 2", "Expected"),
			fails("comma between fields", "cfg { a = 1, b = 2 }", 'Unexpected ","'),
			fails("stray brace", "cfg {} }", 'Unmatched "}"'),
			fails("field outside a block", "n = 1", "outside any block"),
			fails("label after the ID", 'cfg #a "x" {}', "Labels come before the ID"),
			fails("two IDs", "cfg #a #b {}", 'already has the ID "#a"'),
			fails("neither value nor block", "cfg { a b }", 'Expected "=" or "{" after "a"'),
			fails("non-ASCII token", "cfg { n = é }", 'found "é"'),
			fails("bad ID", "cfg #a$b {}", "Invalid block ID"),
			fails("empty ID", "cfg # {}", "Empty block ID"),
			fails("deep expression", "cfg { n = " + repeat("[", 70) + repeat("]", 70) + " }",
				"Expression nesting limit"),
			fails("long chain", "cfg { n = 1" + repeat(" + 1", 200) + " }", "Expression depth exceeded"),
			fails("deep blocks", repeat("a { ", 70) + repeat("}", 70), "Block nesting limit"),
			// ---- imports ----
			files("imports into a block", [
				["main.hxon", "cfg {\n\tfirst {}\n\timport \"parts/a.hxon\"\n\tlast {}\n}\n"],
				["parts/a.hxon", "a { to = #b }\nimport \"../shared/b.hxon\"\n"],
				["shared/b.hxon", "b #b {}\n"]
			]),
			files("imports at the top of a single root", [
				[
					"main.hxon",
					"import \"a.hxon\"\nlet x = 1\ncfg { let y = 2\n\town {}\n}\nimport \"./sub/../b.hxon\"\n"
				],
				["a.hxon", "a { p = x q = y }\n"],
				["b.hxon", "b { p = x + y }\n"]
			]),
			files("imported lets", [
				["main.hxon", "let base = 10\ncfg {\n\tlet near = 1\n\timport \"a.hxon\"\n\tn = base\n}\n"],
				["a.hxon", "let base = 20\nlet mine = base + near\na { p = base q = mine }\n"]
			]),
			files("imported file is scoped to itself", [
				["main.hxon", "cfg {\n\timport \"a.hxon\"\n\tn = hidden\n}\n"],
				["a.hxon", "let hidden = 1\na {}\n"]
			], ""),
			files("empty imports", [
				["main.hxon", "cfg {\n\timport \"a.hxon\"\n\timport \"b.hxon\"\n\timport \"c.hxon\"\n\tn = 1\n}\n"],
				["a.hxon", ""],
				["b.hxon", "// only a comment\n"],
				["c.hxon", "let unused = 1\n"]
			]),
			files("shared catalog", [
				["main.hxon", "cfg {\n\timport \"a.hxon\"\n\timport \"b.hxon\"\n}\n"],
				["a.hxon", "import \"c.hxon\"\na {}\n"],
				["b.hxon", "import \"c.hxon\"\nb {}\n"],
				["c.hxon", "c #c {}\n"]
			]),
			files("catalog in two places", [
				["main.hxon", "cfg {\n\ta { import \"c.hxon\" }\n\tb { import \"c.hxon\" }\n}\n"],
				["c.hxon", "c {}\n"]
			], "already imported into"),
			files("import cycle", [
				["main.hxon", "cfg { import \"a.hxon\" }"],
				["a.hxon", "a { import \"main.hxon\" }"]
			], "Import cycle"),
			files("duplicate ID across files", [
				["main.hxon", "cfg #x { import \"a.hxon\" }"],
				["a.hxon", "a #x {}"]
			], 'Duplicate block ID "#x"'),
			fails("absolute import", "cfg { import \"/a.hxon\" }", "Invalid import"),
			fails("backslash import", "cfg { import \"a\\\\b.hxon\" }", "Invalid import"),
			// ---- what only one reads, on purpose ----
			{
				name: "ternary is for constants only",
				files: [{name: "main.hxon", text: "cfg { n = true ? 1 : 2 }"}],
				runtime: "",
				differs: true
			},
			{
				name: "a unit over a unit is for constants only",
				files: [{name: "main.hxon", text: "cfg { n = 7850kg/m3 }"}],
				runtime: "Unknown reference m3",
				differs: true
			},
			{
				name: "defaults blocks are runtime only",
				files: [{name: "main.hxon", text: "cfg {\n\tdefaults a { n = 1 }\n\ta {}\n\ta { n = 2 }\n}"}],
				embed: "cannot hold a defaults block",
				differs: true
			},
			{
				name: "fields of a block by ID are runtime only",
				files: [{name: "main.hxon", text: "cfg {\n\tn = #a.n\n\ta #a { n = 1 }\n}"}],
				embed: "Invalid block ID",
				differs: true
			},
			{
				name: "fields of a block by kind are runtime only",
				files: [{name: "main.hxon", text: "cfg {\n\tn = a.n\n\ta { n = 1 }\n}"}],
				embed: "is not a constant",
				differs: true
			}
		];
		return cases;
	}

	// ---- typed bindings ----

	static final TYPES = "import std.schema.BlockHeader;\n"
		+ "import std.schema.meta.*;\n"
		+ "import std.units.Length;\n"
		+ "enum Finish:String { Raw = \"raw\"; Painted = \"painted\"; }\n"
		+ "struct Point { public final x:Float; public final y:Float; public final z:Null<Float>; }\n"
		+ "typedef Mark = { final u:Int; final v:Null<Float>; }\n"
		+ "typedef Reach = { final d:Length; final far:Null<Length>; }\n"
		+ "struct Offset { public final x:Int; public final y:Int = 7; public final by:Length = 5mm;\n"
		+ "\tpublic final sum:Int = 3 + 4; public final rate:Float = (1 + 2) / 4; public final label:String = \"a\" + \"b\";\n"
		+ "\tpublic final tags:Array<String> = [\"t\"]; public final none:Array<Int> = []; }\n"
		+ "struct Branch { public final weight:Int = 2 * 3; public final branches:Array<Branch> = []; }\n"
		+ "@:Block(\"knot\") struct Knot { public final header:BlockHeader; public final size:Int = 1 + 1; public final knot:Array<Knot>; }\n"
		+ "@:Block(\"hole\") struct Hole {\n"
		+ "\tpublic final header:BlockHeader;\n"
		+ "\tpublic final at:Point;\n"
		+ "\tpublic final mark:Mark;\n"
		+ "\tpublic final marks:Array<Mark>;\n"
		+ "\tpublic final spot:Null<{a:Int, b:Null<String>}>;\n"
		+ "\tpublic final depth:Length;\n"
		+ "\tpublic final offset:Offset;\n"
		+ "\tpublic final offsets:Array<Offset>;\n"
		+ "\tpublic final reach:Reach;\n"
		+ "\tpublic final reaches:Array<Reach>;\n"
		+ "\tpublic final span:Null<{near:{d:Length}, all:Array<Length>}>;\n"
		+ "\tpublic final finish:Finish;\n"
		+ "}\n"
		+ "@:Block(\"plate\") struct Plate {\n"
		+ "\tpublic final header:BlockHeader;\n"
		+ "\tpublic final active:Bool;\n"
		+ "\tpublic final count:Int;\n"
		+ "\tpublic final ratio:Float;\n"
		+ "\tpublic final title:String;\n"
		+ "\tpublic final tags:Array<String>;\n"
		+ "\tpublic final grid:Array<Array<Int>>;\n"
		+ "\t@:Quantity(\"stiffness\")\n"
		+ "\tpublic final spring:Float;\n"
		+ "\tpublic final width:Length;\n"
		+ "\tpublic final note:Null<String>;\n"
		+ "\tpublic final spare:Null<Int>;\n"
		+ "\tpublic final scale:Float = 2.5;\n"
		+ "\t@:Reference(\"hole\")\n"
		+ "\tpublic final main:String;\n"
		+ "\t@:Range(0, 10)\n"
		+ "\tpublic final level:Int;\n"
		+ "\t@:rename(\"written_as\")\n"
		+ "\tpublic final renamed:Int;\n"
		+ "\tpublic final hole:Array<Hole>;\n"
		+ "\tpublic final tree:Array<Branch> = [];\n"
		+ "\tpublic final knot:Array<Knot>;\n"
		+ "}\n";

	/** Documents of one `Plate`, each a list of files with the main one first. */
	static function typedDocuments():Array<Array<Array<String>>>
		return [
			[
				[
					"typed0.hxon",
					"let tags0 = [\"a\", \"legacy\", \"b\"]\n"
						+ "let d = 12mm\n"
						+ "plate \"main\" #p1 {\n"
						+ "\tactive = \"a\" in tags0 && 3mm == 0.3cm\n"
						+ "\tcount = 3 * 4\n"
						+ "\tratio = 1 / 3\n"
						+ "\ttitle = \"Plate \\\"one\\\"\\n\"\n"
						+ "\ttags = tags0 - [\"legacy\"] + [\"c\"]\n"
						+ "\tgrid = [[1, 2], [], [3] + [4]]\n"
						+ "\tspring = 3N_mm + 2N_m\n"
						+ "\twidth = 1in + 2 * d\n"
						+ "\tnote = null\n"
						+ "\tmain = #h1\n"
						+ "\tlevel = if (2 in [1, 2]) 7 else 0\n"
						+ "\twritten_as = -5\n"
						+ "\ttree = [{ branches = [{ weight = 1, branches = [{}] }] }, { weight = 4 }]\n"
						+ "\tknot \"a\" { knot \"b\" { size = 5 knot \"c\" {} } }\n"
						+ "\thole \"left\" #h1 { at = { x = 1, y = 2 } mark = { u = 1 } marks = [{ u = 2, v = 0.5 }, { u = 3 }] depth = d finish = \"raw\" offset = { x = 1 } offsets = [{ x = 2 }, { x = 3, y = 0, by = 1m }] reach = { d = 1m } reaches = [{ d = 2cm, far = d }, { d = 50mm, far = null }] span = { near = { d = 1ft }, all = [d, 2in] } }\n"
						+ "\timport \"typed0b.hxon\"\n"
						+ "}\n"
				],
				[
					"typed0b.hxon",
					"let d2 = d / 2\nhole #h2 { at = { x = d2 / 1mm, y = 0.5, z = 1e2 } mark = { u = 4, v = null } marks = [] spot = { a = 5 } depth = d2 finish = \"painted\" offset = { x = 0, y = 8 } offsets = [] reach = { d = d2 } reaches = [] }\n"
				]
			],
			[[
				"typed1.hxon",
				"plate {\n\tactive = false\n\tcount = 0\n\tratio = -2.5e-3\n\ttitle = \"\"\n\ttags = []\n\tgrid = []\n"
					+ "\tspring = 0N_m\n\twidth = 0m\n\tnote = \"n\"\n\tspare = 4\n\tscale = 1\n\tmain = #h\n\tlevel = 10\n\twritten_as = 1\n"
					+ "\thole #h { at = { x = 0, y = 0, z = 1 } mark = { u = 0, v = 1 } marks = [] spot = { a = 0, b = \"b\" } depth = 1ft finish = \"raw\" offset = { x = 4, by = 2in } offsets = [] reach = { d = 1um, far = 1km } reaches = [] }\n}\n"
			]]
		];

	// ---- the compiler's side ----

	/** What `Embed.hxon` reads: the blocks and constants of a document, or the error. */
	static function embedded(work:String, index:Int, entry:ParityCase):String {
		var texts:Map<String, String> = [];
		for (file in entry.files)
			texts.set(file.name, file.text);
		var site = new SourceFile(Paths.join([work, 'case$index', "Main.hx"]), "Embed.hxon");
		try {
			var document = HxonEmbed.load(entry.files[0].name, site.span(0, 1), (name, at) -> {
				var text = texts.get(name);
				if (text == null)
					throw new Exception('No file "$name"');
				return text;
			});
			var out = new StringBuilder();
			out.append("OK ");
			for (root in document.roots)
				dumpBlock(out, document, root);
			return out.toString();
		} catch (error:CompileError) {
			return "ERR " + error.diagnostic.message;
		}
	}

	static function dumpBlock(out:StringBuilder, document:HxonEmbed, block:HxonBlock):Void {
		out.append(block.kind);
		for (label in block.labels)
			out.append(' "$label"');
		if (block.id != null)
			out.append(' #${block.id}');
		out.append(" {");
		for (field in block.fields) {
			out.append(' ${field.name}=');
			dumpValue(out, document.evaluate(field.value, block.file, HxonEmbed.siUnit, block).value);
		}
		for (child in block.children) {
			out.append(" ");
			dumpBlock(out, document, child);
		}
		out.append(" }");
	}

	static function dumpValue(out:StringBuilder, value:HxonValue):Void {
		switch value {
			case Number(amount, dimension):
				out.append('n($amount $dimension)');
			case Text(text):
				out.append('t(${text.byteLength()}:$text)');
			case Boolean(flag):
				out.append(flag ? "true" : "false");
			case Nil:
				out.append("null");
			case List(items):
				out.append("[");
				for (item in items) {
					dumpValue(out, item.value);
					out.append(",");
				}
				out.append("]");
			case Record(fields):
				out.append("{");
				for (field in fields) {
					out.append('${field.name}=');
					dumpValue(out, field.constant.value);
					out.append(",");
				}
				out.append("}");
		}
	}

	// ---- the program that reads with the packages ----

	/** The part of the program that does not depend on the corpus. */
	static final RUNTIME_READER = "
function dumpValue(out:StringBuilder, value:Value):Void {
	switch value {
		case Number(amount, dimension): out.append('n($amount $dimension)');
		case Text(text): out.append('t(${text.byteLength()}:$text)');
		case Boolean(flag): out.append(flag ? 'true' : 'false');
		case Nil: out.append('null');
		case List(items):
			out.append('[');
			for (item in items) { dumpValue(out, item); out.append(','); }
			out.append(']');
		case Record(fields):
			out.append('{');
			for (name => item in fields) { out.append('$name='); dumpValue(out, item); out.append(','); }
			out.append('}');
	}
}

/** The contract that takes any value in every field the document writes. */
function anySchema(roots:Array<Block>):String {
	final fields:Map<String, Array<String>> = [];
	final children:Map<String, Array<String>> = [];
	final kinds:Array<String> = [];
	final pending = roots.copy();
	var next = 0;
	while (next < pending.length) {
		final block = pending[next++];
		if (!fields.exists(block.kind)) {
			kinds.push(block.kind);
			fields.set(block.kind, []);
			children.set(block.kind, []);
		}
		final names = fields.get(block.kind) ?? [];
		final nested = children.get(block.kind) ?? [];
		for (field in block.fields)
			if (!names.contains(field.name)) names.push(field.name);
		for (child in block.children) {
			if (!nested.contains(child.kind)) nested.push(child.kind);
			pending.push(child);
		}
	}
	var text = 'schema \"' + roots[0].kind + '\" {\\n';
	for (kind in kinds) {
		text += '  block \"' + kind + '\" {\\n    children = [' + [for (c in children.get(kind) ?? []) '\"' + c + '\"'].join(', ') + ']\\n';
		for (name in fields.get(kind) ?? []) text += '    field \"' + name + '\" { type = \"Any\" required = false }\\n';
		text += '  }\\n';
	}
	return text + '}\\n';
}

/** The keys `Schema.validate` gives the blocks when each takes its kind for a path, as `a.n` names a field. */
function blockKeys(root:Block):Map<Block, String> {
	final nodes = [root];
	final sharing:Map<String, Int> = [];
	var next = 0;
	while (next < nodes.length) {
		final block = nodes[next++];
		sharing.set(block.kind, (sharing.get(block.kind) ?? 0) + 1);
		for (child in block.children) nodes.push(child);
	}
	final order:Map<String, Int> = [];
	final keys:Map<Block, String> = [];
	for (block in nodes) {
		if (sharing.get(block.kind) == 1) keys.set(block, block.kind);
		else {
			final place = (order.get(block.kind) ?? 0) + 1;
			order.set(block.kind, place);
			keys.set(block, block.kind + '~' + place);
		}
	}
	return keys;
}

function dumpBlock(out:StringBuilder, model:Evaluator, keys:Map<Block, String>, block:Block):Null<String> {
	out.append(block.kind);
	for (label in block.labels) out.append(' \"$label\"');
	if (block.id != null) out.append(' #${block.id}');
	out.append(' {');
	for (field in block.fields) {
		out.append(' ${field.name}=');
		switch model.resolve((keys.get(block) ?? '') + '.' + field.name) {
			case Ok(value): dumpValue(out, value);
			case Err(message): return message;
		}
	}
	for (child in block.children) {
		out.append(' ');
		final fault = dumpBlock(out, model, keys, child);
		if (fault != null) return fault;
	}
	out.append(' }');
	return null;
}

/** What the packages read: the blocks and values of a document, or the error. */
function packaged(files:Map<String, String>, main:String):String {
	final doc = switch Document.parseWithImports(files.get(main) ?? '', path -> {
		final text = files.get(path);
		return text == null ? Err('no file') : Ok(text);
	}, main) {
		case Ok(value): value;
		case Err(problem): return 'ERR ' + problem.message;
	}
	if (doc.roots.length != 1) return 'ERR expected one root, found ${doc.roots.length}';
	final schema = switch Schema.parse(anySchema(doc.roots)) {
		case Ok(value): value;
		case Err(message): return 'ERR schema: ' + message;
	}
	final model = switch schema.validate(doc, Units.si(), block -> block.kind) {
		case Ok(value): value;
		case Err(message): return 'ERR ' + message;
	}
	final out = new StringBuilder();
	out.append('OK ');
	final fault = dumpBlock(out, model, blockKeys(doc.roots[0]), doc.roots[0]);
	return fault == null ? out.toString() : 'ERR ' + fault;
}

var failures = 0;

function fail(message:String):Void {
	println('PARITY: ' + message);
	failures++;
}

function compare(name:String, files:Map<String, String>, main:String, embedded:String, embedError:Null<String>,
		runtimeError:Null<String>, differs:Bool):Void {
	final runtime = packaged(files, main);
	side(name, 'Embed.hxon', embedded, embedError);
	side(name, 'std.schema', runtime, runtimeError);
	if (!differs && embedError == null && runtimeError == null && embedded != runtime)
		fail('$name: values differ\\n  Embed.hxon: $embedded\\n  std.schema: $runtime');
}

function side(name:String, reader:String, result:String, error:Null<String>):Void {
	if (error == null) {
		if (!result.startsWith('OK ')) fail('$name: $reader refused it: $result');
	} else if (!result.startsWith('ERR ') || !result.contains(error)) {
		fail('$name: $reader should report \"$error\", gave: $result');
	}
}

function compareTyped<T>(name:String, embedded:T, bound:Result<Binding<T>, String>):Void {
	switch bound {
		case Ok(binding):
			final expected = Json.encode(embedded), actual = Json.encode(binding.value);
			if (expected != actual) fail('$name: values differ\\n  Embed.hxon: $expected\\n  std.schema: $actual');
		case Err(message): fail('$name: std.schema refused it: $message');
	}
}
";

	static function run(work:String, cases:Array<ParityCase>):Void {
		var source = new StringBuilder();
		source.append("import std.document.Block;\nimport std.document.Document;\nimport std.expression.Evaluator;\n"
			+ "import std.expression.Units;\nimport std.expression.Value;\nimport std.json.Json;\n"
			+ "import std.schema.Binding;\nimport std.schema.Hxon;\nimport std.schema.Schema;\n"
			+ "import std.text.StringBuilder;\nimport Types.*;\n");
		source.append(RUNTIME_READER);

		for (index in 0...cases.length) {
			var entry = cases[index];
			var files = [for (file in entry.files) '${literal(file.name)} => ${literal(file.text)}'].join(", ");
			source.append('function case$index():Void\n\tcompare(${literal(entry.name)}, [$files], ${literal(entry.files[0].name)},\n\t\t${literal(embedded(work, index, entry))},\n\t\t${optional(entry.embed)}, ${optional(entry.runtime)}, ${entry.differs == true});\n');
		}

		var typed = typedDocuments();
		var root = Paths.join([work, "program"]);
		HostFiles.createDirectory(root);
		for (index in 0...typed.length) {
			var documents = typed[index], map:Array<String> = [];
			for (file in documents) {
				HostFiles.writeText(Paths.join([root, file[0]]), file[1]);
				map.push('${literal(file[0])} => ${literal(file[1])}');
			}
			var name = literal(documents[0][0]);
			source.append('function typed$index():Void {\n\tfinal files = [${map.join(", ")}];\n'
				+ '\tfinal embedded:Plate = Embed.hxon($name);\n'
				+ '\tcompareTyped($name, embedded, Hxon.bindStructWithImports<Plate>(files.get($name) ?? "", path -> {\n'
				+ '\t\tfinal text = files.get(path);\n\t\treturn text == null ? Err("no file") : Ok(text);\n\t}, null, null, null, $name));\n}\n');
		}

		source.append("function main():Int {\n");
		for (index in 0...cases.length)
			source.append('\tcase$index();\n');
		for (index in 0...typed.length)
			source.append('\ttyped$index();\n');
		var units = [for (unit in UNITS) literal(unit)].join(", ");
		source.append('\tfinal listed = [$units];\n'
			+ '\tfor (suffix => _ in Units.si().units) if (!listed.contains(suffix)) fail("unit " + suffix + " is not compared");\n'
			+ "\treturn failures == 0 ? 42 : 1;\n}\n");

		var compiler = new Compiler("stdlib");
		var packages = [for (name in ["document", "expression", "schema"]) {
			name: "std." + name,
			path: HostFiles.fullPath('packages/$name/src')
		}];
		compiler.livePatching = false;
		compiler.options = new CompileOptions({
			checkIrBody: true,
			escapingClosures: [for (entry in packages) entry.path]
		});
		for (entry in packages)
			compiler.addPackageSourceRoot(entry.name, entry.path);
		// Apart from the reader, whose `std.document.Block` would take the name of `@:Block`.
		compiler.update("Types.hx", TYPES, null, Paths.join([root, "Types.hx"]));
		compiler.update("Main.hx", source.toString(), null, Paths.join([root, "Main.hx"]));
		var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (exit != 42)
			throw new Exception('HXON parity failed, see the "PARITY:" lines above (exit $exit)');
	}

	static function optional(value:Null<String>):String
		return value == null ? "null" : literal(value);

	/** `text` as a Haxe string literal. */
	static function literal(text:String):String
		return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r",
			"\\r").replace("\t",
			"\\t") + '"';

	static function makeTempDir(prefix:String):String {
		var base = Environment.variable("TMPDIR");
		if (base == null || base == "")
			base = "/tmp";
		var dir = Paths.join([base, '$prefix-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(100000)}']);
		HostFiles.createDirectory(dir);
		return dir;
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else {
			HostFiles.deleteFile(path);
		}
	}
}
