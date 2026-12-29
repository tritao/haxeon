import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.c.HlcFile;
import compiler.query.QueryStore.StoredQueries;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * Which statics AOT C names by their value (`CBootConstants`): those stored once, with a constant, before anything can read
 * them. One read early, stored again, or behind boot code the analysis does not see into stays a load of its global. A warm
 * build after an edit of the constant must not reuse C that names the old value.
 */
class CBootConstantsMain {
	static final SOURCE =
		'
class Reader {
	public function new() {}

	public function early():Int
		return Statics.readByMethod;
}

class Statics {
	public static var beforeDirect:Int = Statics.readDirectly + 1;
	public static var beforeMethod:Int = new Reader().early() + 2;
	public static var readDirectly:Int = 100;
	public static var readByMethod:Int = 7;
	public static var divisor:Int = 1 << 31;
	public static var scale:Float = 0.5;
	public static var counter:Int = 5;
}

class Main {
	static function use(value:Int):Int {
		Statics.counter += value;
		return value % Statics.divisor + Std.int(value * Statics.scale) + Statics.readDirectly + Statics.readByMethod
			+ Statics.counter + Statics.beforeDirect + Statics.beforeMethod;
	}

	static function main():Int
		return use(3);
}
';

	static function main():Void {
		var cold = makeCompiler();
		cold.update("Main.hx", SOURCE);
		var files = cold.compile("Main").artifact.c().files;
		// Wherever the inliner left the reads, they are in one of these files.
		var code = allText(files);
		expectNamed(code, "divisor");
		expectNamed(code, "scale");
		expect(code.indexOf("(-2147483647 - 1)") >= 0, "the divisor should be written as its value");
		for (field in ["counter", "readDirectly", "readByMethod", "beforeDirect", "beforeMethod"])
			expectLoaded(code, field);

		var store = cold.state.queries.save("hlc-boot-constants", true).bytes();
		var edited = makeCompiler([store]);
		edited.options = new CompileOptions({checkReuse: true, compatHaxe: true});
		edited.update("Main.hx", StringTools.replace(SOURCE, "1 << 31", "4096"));
		var editedCode = allText(edited.compile("Main").artifact.c().files);
		expect(editedCode.indexOf("4096") >= 0, "an edited constant should be written as its new value");

		Sys.println("CBootConstantsMain: OK");
	}

	static function makeCompiler(?segments:Array<haxe.io.Bytes>):Compiler {
		var stored = segments == null ? null : new StoredQueries("hlc-boot-constants", segments);
		var result = new Compiler("stdlib", null, null, stored);
		result.options = new CompileOptions({compatHaxe: true});
		result.livePatching = false;
		result.developmentMetadata = false;
		result.configure("hlc-boot-constants", "hlc-boot-constants", BackendTargets.defines("hlc"));
		return result;
	}

	static function allText(files:Array<HlcFile>):String
		return [for (file in files) file.content].join("\n");

	/** Whether some line assigns what the static's global holds. */
	static function loads(code:String, field:String):Bool {
		for (line in code.split("\n"))
			if (line.indexOf("= *((") >= 0 && line.indexOf('hlc_g_Statics_$field)') >= 0)
				return true;
		return false;
	}

	static function expectNamed(code:String, field:String):Void
		expect(!loads(code, field), 'Statics.$field should be named by its value');

	static function expectLoaded(code:String, field:String):Void
		expect(loads(code, field), 'Statics.$field should be loaded from its global');

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw 'CBootConstantsMain: $message';
}
