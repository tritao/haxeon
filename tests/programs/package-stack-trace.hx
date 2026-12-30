// A stack frame in a module of a package names the module's file by its path under the source root, as on HashLink.

import stackfiles.Thrower;
import std.StackTrace;

function main():Int {
	try {
		Thrower.fail(0);
	} catch (error:Exception) {
		for (frame in StackTrace.exceptionStack()) {
			var file = frame.file;
			if (file != null) {
				var at = file.utf8Bytes().lastIndexOf("stackfiles/");
				println('${at < 0 ? file : file.utf8Bytes().drop(at)}:${frame.line}');
			}
		}
	}
	return 42;
}
