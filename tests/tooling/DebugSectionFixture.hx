import compiler.Frontend;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.core.Source.SourceFile;
import haxe.io.Bytes;
import sys.io.File;

class DebugSectionFixture {
	static function main():Void {
		var args = Sys.args();
		if (args.length != 2)
			throw "Expected valid and malformed output paths";
		var program = Frontend.compileFile(new SourceFile("debug-section-fixture.hx",
			"function main():Int return 0;\n"));
		var code = HlLower.lower(program);
		code.debugSections.push(compiler.backend.hl.HlCode.HlDebugSection.of(0x3FFF, 9, 0,
			Bytes.ofString("unknown-section")));
		var encoded = HlWriter.encode(code).flatten();
		File.saveBytes(args[0], encoded);
		File.saveBytes(args[1], encoded.sub(0, encoded.length - 1));
	}
}
