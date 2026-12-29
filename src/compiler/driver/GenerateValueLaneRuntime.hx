package compiler.driver;

import compiler.core.DiskFiles;
import compiler.core.InternalError;
import compiler.runtime.ValueLaneNativeSource;
import std.process.Environment;

/** Keep native lane policy a checked product of the portable SSA definition. */
class GenerateValueLaneRuntime {
	static function main():Void {
		var args = Environment.arguments(), check = args.length == 2 && args[0] == "--check";
		if (!(check || args.length == 1)) throw new InternalError("Usage: GenerateValueLaneRuntime [--check] output.h");
		var path = args[check ? 1 : 0], source = ValueLaneNativeSource.generate();
		if (check) {
			if (DiskFiles.readText(path) != source) throw new InternalError('Stale generated lane policy: $path');
		} else DiskFiles.writeText(path, source);
	}
}
