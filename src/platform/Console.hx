package platform;

import std.io.IoError;
import std.io.Stdio;

/** Text on the standard streams for callers that treat a failed write as exceptional. `println` writes standard output. */
class Console {
	public static function write(text:String):Void
		check(Stdio.stdout().writeText(text));

	public static function writeError(text:String):Void
		check(Stdio.stderr().writeText(text));

	public static function flush():Void
		check(Stdio.stdout().flush());

	public static function flushError():Void
		check(Stdio.stderr().flush());

	static function check(result:Result<Void, IoError>):Void
		switch result {
			case Ok(_):
			case Err(error):
				throw Exception(error.describe());
		}
}
