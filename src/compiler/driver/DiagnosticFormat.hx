package compiler.driver;

/** How a compile prints its diagnostics (`--diagnostic-format=`). */
enum abstract DiagnosticFormat(String) to String {
	/** Each diagnostic starts with `Main.hx:2:14: E1002: message` relative to its source root. Help lines follow when available. */
	var Short = "short";

	/** For people: `src/Main.hx:2:14: error[E1002]: message`, the path from `--diagnostic-directory`, the line with a caret, and a count. */
	var Full = "full";

	public static final NAMES = ["short", "full"];

	public static function parse(name:String):Null<DiagnosticFormat>
		return switch name {
			case "short": Short;
			case "full": Full;
			case _: null;
		};
}
