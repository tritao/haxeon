using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

/** Confirms call-site positions are refreshed by an incremental source edit. */
class SourceLocationMain {
	static function main():Void {
		var arguments = Environment.arguments();
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		var source =
			"function position(?pos:SourceLocation):SourceLocation { if (pos == null) throw \"missing\"; return pos; }\nfunction main():Int {\n\treturn position().lineNumber;\n}\n";
		compiler.update("Position.hx", source);
		var initial = compiler.compile("Position");
		HostFiles.writeBytes(arguments[0], initial.artifact.hashLink().hashLinkBytes().toBytes());
		compiler.update("Position.hx", "\n" + source);
		var edited = compiler.compile("Position");
		if (edited.requiresReload || edited.artifact.hashLink().patchBytes == null
			|| edited.changedFunctions.length == 0)
			throw "moving a SourceLocation call site did not produce a hot patch";
		HostFiles.writeBytes(arguments[1], edited.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
