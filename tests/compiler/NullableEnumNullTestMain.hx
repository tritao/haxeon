import compiler.Compiler;

/**
 * A nullable enum field compared with null right after a write. The write makes the read's type non-null, so the
 * comparison is between an enum and the null literal; it must test for null, not read the literal's case.
 */
class NullableEnumNullTestMain {
	static final SOURCE = "enum Loose { One(x:String); Two; }\n"
		+ "enum Plain { A; B; }\n"
		+ "class Holder {\n"
		+ "\tpublic var loose:Null<Loose>;\n"
		+ "\tpublic var plain:Null<Plain>;\n"
		+ "\tpublic function new() {}\n"
		+ "}\n"
		+ "class Main {\n"
		+ "\tstatic function main():Int {\n"
		+ "\t\tvar holder = new Holder(), bits = 0;\n"
		+ "\t\tif (holder.loose == null && null == holder.plain) bits |= 1;\n"
		+ "\t\tholder.loose = Two;\n"
		+ "\t\tholder.plain = B;\n"
		+ "\t\tif (holder.loose != null && null != holder.loose) bits |= 2;\n"
		+ "\t\tif (holder.plain != null && null != holder.plain) bits |= 4;\n"
		+ "\t\tholder.loose = One(\"a\");\n"
		+ "\t\tif (holder.loose != null) bits |= 8;\n"
		+ "\t\tholder.loose = null;\n"
		+ "\t\tholder.plain = null;\n"
		+ "\t\tif (holder.loose == null && holder.plain == null) bits |= 16;\n"
		+ "\t\treturn bits;\n"
		+ "\t}\n"
		+ "}\n";

	static function main():Void {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.update("Main.hx", SOURCE);
		var code = GeneratedProgramRunner.exitCode(session.compile("Main"));
		if (code != 31)
			throw 'expected 31, got $code';
		Sys.println("PASS: a nullable enum field compares with null after a write");
	}
}
