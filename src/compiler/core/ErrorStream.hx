package compiler.core;

import std.io.Stdio;

/** Text on standard error for callers that treat a failed write as exceptional. */
class ErrorStream {
	public static function write(text:String):Void
		DiskFiles.written(Stdio.stderr().writeText(text));

	public static function flush():Void
		DiskFiles.written(Stdio.stderr().flush());
}
