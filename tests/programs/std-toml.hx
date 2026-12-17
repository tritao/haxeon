// std.toml: the value kinds Toml.parse reads, tables kept in document order, headers, dotted keys and arrays of tables,
// every string kind and escape, integers in four bases across the Int64 range, floats and dates, errors with their
// line and column, the depth limit, the typed table accessors, building tables, and printing documents that read back.
import std.toml.Toml;
import std.toml.TomlDateTime;
import std.toml.TomlField;
import std.toml.TomlTable;
import std.toml.TomlValue;

function parsed(text:String):TomlTable
	return Toml.parse(text).unwrap();

/** `line:column` of the error `text` gives, or "ok". */
function failure(text:String):String
	return switch Toml.parse(text) {
		case Ok(_): "ok";
		case Err(error): '${error.line}:${error.column}';
	}

function roundTrips(text:String):Bool {
	var first = Toml.stringify(parsed(text));
	return Toml.stringify(parsed(first)) == first;
}

function scalars():Int {
	var table = parsed('# a comment\nname = "demo" # trailing\nliteral = \'C:\\path\'\nyes = true\nno = false\n'
		+ 'int = +42\nneg = -17\nunder = 1_000_000\nhex = 0xDEAD_beef\noct = 0o755\nbin = 0b1101\n'
		+ 'max = 9223372036854775807\nmin = -9223372036854775808\nhexmax = 0x7FFFFFFFFFFFFFFF\n'
		+ 'pi = 3.1415\nexp = 5e+22\nfrac = -2E-2\nboth = 6.626e-34\nfloatunder = 224_617.445_991\n'
		+ 'inf = inf\nninf = -inf\nnan = nan\nzero = -0.0\n');
	if (table.length != 22 || table.fieldAt(0).name != "name" || table.fieldAt(21).name != "zero")
		return 101;
	if (table.string("name") != "demo" || table.string("literal") != "C:\\path" || table.bool("yes") != true
		|| table.bool("no") != false)
		return 102;
	if (table.int("int") != 42 || table.int("neg") != -17 || table.int("under") != 1000000
		|| table.integer("hex") != 0xDEADBEEF || table.int("oct") != 493 || table.int("bin") != 13)
		return 103;
	if (table.integer("max") != Int64.MAX || table.integer("min") != Int64.MIN
		|| table.integer("hexmax") != Int64.MAX || table.int("max") != null || table.number("max") == null)
		return 104;
	if (table.number("pi") != 3.1415 || table.number("exp") != 5e22 || table.number("frac") != -0.02
		|| table.number("both") != 6.626e-34 || table.number("floatunder") != 224617.445991)
		return 105;
	var inf = table.number("inf") ?? 0.0, ninf = table.number("ninf") ?? 0.0, nan = table.number("nan") ?? 0.0;
	if (inf.isFinite() || inf < 0 || ninf.isFinite() || ninf > 0 || !nan.isNaN())
		return 106;
	// A float is never an integer here: TOML keeps them apart.
	if (table.int("pi") != null || table.integer("exp") != null || table.int("name") != null
		|| table.int("missing") != null)
		return 107;
	switch table.field("int") {
		case Integer(value) if (value == 42):
		case _: return 108;
	}
	switch table.field("pi") {
		case TomlValue.Float(value) if (value == 3.1415):
		case _: return 109;
	}
	return 0;
}

function strings():Int {
	var table = parsed('basic = "tab\\there \\"q\\" \\\\ \\u00E9 \\U0001F600"\n'
		+ 'multi = """\nfirst\nsecond"""\n'
		+ 'folded = """\\\n    The quick \\\n    fox."""\n'
		+ 'quotes = """""two"""""\n'
		+ "raw = '''\nno \\escape here\n'''\n"
		+ 'unicode = "日本語"\n'
		+ '"quoted key" = 1\n'
		+ "'literal key' = 2\n"
		+ 'crlf = """a\r\nb"""\r\n');
	if (table.string("basic") != "tab\there \"q\" \\ \u00E9 \u{1F600}")
		return 201;
	if (table.string("multi") != "first\nsecond" || table.string("folded") != "The quick fox."
		|| table.string("quotes") != "\"\"two\"\"")
		return 202;
	if (table.string("raw") != "no \\escape here\n" || table.string("unicode") != "日本語")
		return 203;
	if (table.int("quoted key") != 1 || table.int("literal key") != 2 || table.string("crlf") != "a\r\nb")
		return 204;
	return 0;
}

function structure():Int {
	var table = parsed('title = "top"\n'
		+ 'a.b.c = 1\na.b.d = 2\n'
		+ '[server]\nhost = "localhost"\nport = 8080\n'
		+ '[server.tls]\nenabled = true\n'
		+ '[x.y.z]\nw = 1\n[x]\nv = 2\n'
		+ '[[bin]]\nname = "one"\n[[bin]]\nname = "two"\n[bin.extra]\nk = 3\n'
		+ '[mixed]\nitems = [1, "two", 3.0, [4], { five = 5 }, 1979-05-27]\n'
		+ 'nested = { inner = { deep = true }, list = [] }\n'
		+ 'multiline = [\n  1, # one\n  2,\n]\n');
	if (table.string("title") != "top")
		return 301;
	var a = table.table("a"), b = a?.table("b");
	if (a == null || b == null || b.int("c") != 1 || b.int("d") != 2 || b.length != 2)
		return 302;
	var server = table.table("server"), tls = server?.table("tls");
	if (server == null || server.string("host") != "localhost" || server.int("port") != 8080 || tls == null
		|| tls.bool("enabled") != true)
		return 303;
	var x = table.table("x");
	if (x == null || x.fieldAt(0).name != "y" || x.int("v") != 2 || x.table("y")?.table("z")?.int("w") != 1)
		return 304;
	var bins = table.array("bin");
	if (bins == null || bins.length != 2 || bins[0].field("name")?.asString() != "one"
		|| bins[1].asTable()?.table("extra")?.int("k") != 3)
		return 305;
	var mixed = table.table("mixed");
	var items = mixed?.array("items");
	if (mixed == null || items == null || items.length != 6 || items[0].asInteger() != 1 || items[1].asString() != "two"
		|| items[2].asNumber() != 3.0 || items[3].at(0)?.asInteger() != 4 || items[4].field("five")?.asInteger() != 5
		|| items[5].asDateTime()?.text != "1979-05-27" || items[0].at(0) != null)
		return 306;
	var nested = mixed.table("nested");
	if (nested == null || nested.table("inner")?.bool("deep") != true || nested.array("list")?.length != 0
		|| mixed.array("multiline")?.length != 2)
		return 307;
	// Field order is the document's, and iteration walks it.
	var names = [for (field in table) field.name].join(",");
	if (names != "title,a,server,x,bin,mixed")
		return 308;
	if (!table.has("bin") || table.has("missing") || table.table("title") != null || table.array("server") != null)
		return 309;
	return 0;
}

function dates():Int {
	var table = parsed('odt = 1979-05-27T07:32:00Z\nodt2 = 1979-05-27 00:32:00.999999-07:00\n'
		+ 'ldt = 1979-05-27T07:32:00\nld = 2024-02-29\nlt = 07:32:00.5\n');
	var odt = table.dateTime("odt"),
		odt2 = table.dateTime("odt2"),
		ldt = table.dateTime("ldt"),
		ld = table.dateTime("ld"),
		lt = table.dateTime("lt");
	if (odt == null || odt2 == null || ldt == null || ld == null || lt == null)
		return 401;
	if (odt.kind != OffsetDateTime || odt2.kind != OffsetDateTime || ldt.kind != LocalDateTime || ld.kind != LocalDate
		|| lt.kind != LocalTime)
		return 402;
	if (odt2.text != "1979-05-27 00:32:00.999999-07:00" || lt.toString() != "07:32:00.5"
		|| table.dateTime("missing") != null)
		return 403;
	switch TomlDateTime.parse("2000-01-01T00:00:00+01:00") {
		case Ok(value) if (value.kind == OffsetDateTime && value.text == "2000-01-01T00:00:00+01:00"):
		case _: return 404;
	}
	if (TomlDateTime.parse("2023-02-29").isOk() || TomlDateTime.parse("24:00:00").isOk()
		|| TomlDateTime.parse("1979-05-27 x").isOk() || TomlDateTime.parse("").isOk())
		return 405;
	return 0;
}

function errors():Int {
	var cases = [
		"a = 1\na = 2" => "2:1",
		"a = " => "1:5",
		"a = \"open" => "1:5",
		"[t]\n[t]" => "2:2",
		"a = 1 b = 2" => "1:7",
		"a = 01" => "1:5",
		"a = 9223372036854775808" => "1:5",
		"a = 0x8000000000000000" => "1:5",
		"a = 1__0" => "1:5",
		"a = 1." => "1:5",
		"a = \"\\q\"" => "1:6",
		"a = { b = 1 }\na.c = 2" => "2:1",
		"a.b = 1\n[a]" => "2:2",
		"a = [1 2]" => "1:8",
		"x = 'é' é" => "1:9",
		"a = 2023-13-01" => "1:5",
		"a = \"\\uD800\"" => "1:6",
		"a = \"x\u0001\"" => "1:7",
		"[[a]]\n[a]" => "2:2",
		"a = 1\n[[a]]" => "2:3",
		"a = true1" => "1:5",
		"= 1" => "1:1",
	];
	var index = 0;
	for (text => expected in cases) {
		index++;
		var actual = failure(text);
		if (actual != expected) {
			println('error case $index: ${text} gave $actual, expected $expected');
			return 500 + index;
		}
	}
	switch Toml.parse("a = 1\n\n  b = [1,\n  ?]") {
		case Err(error) if (error.line == 4 && error.column == 3 && error.message == 'invalid value "?"'
			&& error.toString() == 'line 4, column 3: invalid value "?"'
			&& '$error' == 'line 4, column 3: invalid value "?"'):
		case _: return 540;
	}
	return 0;
}

function depth():Int {
	var deep = [for (_ in 0...200) "["].join("") + [for (_ in 0...200) "]"].join("");
	if (failure('a = $deep') == "ok" || Toml.parse('a = $deep', 300).isErr())
		return 601;
	var inlineTables = [for (_ in 0...20) "{ a = "].join("") + "1" + [for (_ in 0...20) " }"].join("");
	if (Toml.parse('b = $inlineTables', 10).isOk() || Toml.parse('b = $inlineTables').isErr())
		return 602;
	var dotted = [for (index in 0...50) 'k$index'].join(".");
	if (Toml.parse('$dotted = 1', 40).isOk() || Toml.parse('[$dotted]', 40).isOk() || Toml.parse('$dotted = 1').isErr())
		return 603;
	var refused = try {
		_ = Toml.parse("a = 1", 0);
		false;
	} catch (_:Exception) true;
	return refused ? 0 : 604;
}

function printing():Int {
	var table = TomlTable.of([
		new TomlField("name", String("demo \"q\"\n\u0001")),
		new TomlField("count", Integer(Int64.MIN)),
		new TomlField("ratio", TomlValue.Float(2)),
		new TomlField("huge", TomlValue.Float(1e300)),
		new TomlField("specials", Array([TomlValue.Float(Math.NaN), TomlValue.Float(Math.NEGATIVE_INFINITY)])),
		new TomlField("on", Bool(true)),
		new TomlField("when", DateTime(TomlDateTime.parse("1979-05-27T07:32:00Z").unwrap())),
		new TomlField("odd key", Array([])),
		new TomlField("", Integer(0)),
		new TomlField("dependencies", Table(TomlTable.of([
			new TomlField("a", Table(TomlTable.of([new TomlField("path", String("../a"))]))),
			new TomlField("b", String("^1.0")),
			new TomlField("nested", Table(TomlTable.of([
				new TomlField("inner", Table(TomlTable.of([new TomlField("x", Integer(1))]))),
				new TomlField("leaf", Bool(false))
			])))
		]))),
		new TomlField("empty", Table(TomlTable.of([]))),
	]);
	var expected = 'name = "demo \\"q\\"\\n\\u0001"\ncount = -9223372036854775808\nratio = 2.0\nhuge = 1e+300\n'
		+ 'specials = [nan, -inf]\non = true\nwhen = 1979-05-27T07:32:00Z\n"odd key" = []\n"" = 0\n'
		+ '\n[dependencies]\na = { path = "../a" }\nb = "^1.0"\n'
		+ '\n[dependencies.nested]\ninner = { x = 1 }\nleaf = false\n'
		+ '\n[empty]\n';
	var printed = Toml.stringify(table);
	if (printed != expected && printed.replace("1e+300", "1e300") != expected.replace("1e+300", "1e300")) {
		println(printed);
		return 701;
	}
	var back = parsed(printed);
	if (back.string("name") != "demo \"q\"\n\u0001" || back.integer("count") != Int64.MIN || back.number("ratio") != 2.0
		|| back.integer("ratio") != null || back.number("huge") != 1e300
		|| back.table("dependencies")?.table("nested")?.table("inner")?.int("x") != 1 || back.int("") != 0
		|| back.table("empty")?.length != 0)
		return 702;
	if (Toml.stringify(back) != printed)
		return 703;
	if (!roundTrips('[package]\nname = "x"\n[[bin]]\nname = "a"\n[[bin]]\nname = "b"\n[a.b.c]\nd = 1\n'))
		return 704;
	if ('${Table(TomlTable.of([new TomlField("k", Integer(1))]))}' != "{ k = 1 }" || '${Array([])}' != "[]"
		|| '${String("x")}' != '"x"' || '$table' != printed)
		return 705;
	var refused = try {
		TomlTable.of([new TomlField("a", Integer(1)), new TomlField("a", Integer(2))]);
		false;
	} catch (_:Exception) true;
	if (!refused)
		return 706;
	// Above the scan limit the accessors look up through the index.
	var large = TomlTable.of([for (index in 0...20) new TomlField('k$index', Integer(index))]);
	if (!large.has("k19") || large.has("k20") || large.int("k13") != 13 || large.field("k0")?.asInteger() != 0)
		return 707;
	return 0;
}

function main():Int {
	for (check in [scalars, strings, structure, dates, errors, depth, printing]) {
		var code = check();
		if (code != 0)
			return code;
	}
	if (parsed("").length != 0 || parsed("\n# only a comment\n\n").length != 0)
		return 2;
	return 42;
}
