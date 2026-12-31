package compiler.core;

/**
 * The line format of the inputs report (`compiler.driver.InputsReport`). The build system reads the report and imports only
 * this: naming `InputsReport` there links the compiler's backends into every program with the build system, the language
 * server among them.
 */
class InputsLine {
	/**
	 * One line of the report. Of its fields only a path can hold a tab or a line break, which a file name may on POSIX: they are
	 * written as `%` escapes (and so is `%`), which leaves the back slashes of a Windows path as they are.
	 */
	public static function write(name:String, path:String, digest:String):String {
		var escaped = path.replace("%", "%25").replace("\t", "%09").replace("\n", "%0A").replace("\r", "%0D");
		return '$name\t$escaped\t$digest\n';
	}

	/** The path `write` wrote as `field`. */
	public static function unescapePath(field:String):String
		return field.replace("%09", "\t").replace("%0A", "\n").replace("%0D", "\r").replace("%25", "%");
}
