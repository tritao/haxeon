package tools.dev;

import build.AotCompiler;
import build.AotCompiler.SourcesDigest;
import build.HashLinkPath;
import build.HaxeonSdk;
import build.execution.CompilerClient;
import build.execution.Directories;
import compiler.core.InternalError;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon dev build-stdlib-cache [--output=<dir>] [--target=hl] [--build-mode=release]`: prebuilds a read-only base build cache
 * (defaulting to `<sdk>/build-cache`) by compiling a minimal stdlib seed program with the SDK's compiler. Cold project builds
 * using this SDK auto-detect `<sdk>/build-cache` via `CompilerClient.withQueryStore` and restore unchanged stdlib modules from it.
 */
class StdlibStoreBuild {
	static final SEED_SOURCE = [
		"import haxe.Json;",
		"import haxe.ds.ObjectMap;",
		"import haxe.io.Bytes;",
		"import haxe.io.Path;",
		"",
		"class StdlibSeed {",
		"\tpublic static function main():Void {",
		"\t\tvar text = StringTools.trim(\"  haxeon  \");",
		"\t\tvar buf = new StringBuf();",
		"\t\tbuf.add(text);",
		"\t\tvar bytes = Bytes.ofString(buf.toString());",
		"\t\tvar sm = new Map<String, Int>();",
		"\t\tsm.set(text, bytes.length);",
		"\t\tvar im = new Map<Int, String>();",
		"\t\tim.set(1, text);",
		"\t\tvar om = new ObjectMap<Dynamic, Int>();",
		"\t\tom.set(bytes, 1);",
		"\t\tvar parsed:Dynamic = Json.parse(Json.stringify({a: sm.get(text), b: im.get(1)}));",
		"\t\tvar date = Date.now();",
		"\t\tvar value = Math.floor(Math.sqrt(Std.parseFloat(\"16\")));",
		"\t\tvar cls = Type.getClassName(StdlibSeed);",
		"\t\tvar hasField = Reflect.hasField(parsed, \"a\");",
		"\t\tvar re = new EReg(\"^[a-z]+$\", \"i\");",
		"\t\tvar matched = re.match(text);",
		"\t\tvar joined = Path.join([\"a\", \"b\"]);",
		"\t\t#if sys",
		"\t\tvar cwd = Sys.getCwd();",
		"\t\tvar exists = sys.FileSystem.exists(cwd);",
		"\t\tif (false)",
		"\t\t\tsys.io.File.getContent(joined);",
		"\t\tif (parsed == null && date == null && value < 0 && cls == \"\" && !hasField && !matched && !exists)",
		"\t\t\tSys.println(\"\");",
		"\t\t#else",
		"\t\tif (parsed == null && date == null && value < 0 && cls == \"\" && !hasField && !matched && joined == \"\")",
		"\t\t\ttrace(\"\");",
		"\t\t#end",
		"\t}",
		"}",
		""
	].join("\n");

	public static function run(arguments:Array<String>, home:String):Int {
		home = Path.normalize(home);
		var sdk = HaxeonSdk.ofCheckout(home),
			output = HaxeonSdk.buildCache(sdk),
			target = "hl",
			buildMode = "release";
		for (argument in arguments)
			if (StringTools.startsWith(argument, "--output="))
				output = absolute(argument.substr("--output=".length));
			else if (StringTools.startsWith(argument, "--target="))
				target = argument.substr("--target=".length);
			else if (StringTools.startsWith(argument, "--build-mode="))
				buildMode = argument.substr("--build-mode=".length);
			else
				throw new InternalError('Usage: haxeon dev build-stdlib-cache [--output=DIR] [--target=TARGET] [--build-mode=MODE] (unexpected "$argument")');
		if (output == "")
			throw new InternalError("--output takes a directory");
		if (target == "")
			throw new InternalError("--target takes a target name");
		if (buildMode != "release" && buildMode != "development")
			throw new InternalError('--build-mode takes release or development, not "$buildMode"');

		var vm = HashLinkPath.executable(sdk);
		if (!FileSystem.exists(vm))
			throw new InternalError('Missing $vm: build the native runtime first (haxeon dev native)');

		var stdlib = HaxeonSdk.stdlib(sdk),
			compilerSource = Sys.getEnv("HAXEON_COMPILER_SOURCE"),
			compilerSourcePath = compilerSource == null
				|| compilerSource == "" ? AotCompiler.sources(sdk) : compilerSource,
			sources = new SourcesDigest(sdk, compilerSourcePath, null),
			nonce = StringTools.hex(Std.random(0x3fffffff), 8).toLowerCase() + "-"
				+ StringTools.hex(Std.random(0x3fffffff), 8).toLowerCase(),
			workDir = Path.join([home, "out", ".stdlib-store-seed-" + nonce]),
			seedSource = Path.join([workDir, "StdlibSeed.hx"]),
			seedOutput = Path.join([workDir, target == "hl" ? "seed.hl" : "seed.out"]);

		try {
			Directories.ensure(workDir);
			File.saveContent(seedSource, SEED_SOURCE);
			removeTree(output);
			Directories.ensure(output);
			var compileArgs = [
				"--target=" + target,
				"--build-mode=" + buildMode,
				"--entry=StdlibSeed",
				"--root=" + workDir,
				"--stdlib=" + stdlib,
				"--session=fresh",
				"--build-cache=" + output,
				"--base-cache=off",
				"--output=" + seedOutput,
				seedSource
			];
			var status = CompilerClient.runOneShotServer(vm, sources, compileArgs, workDir,
				() -> CompilerClient.runOneShot(vm, sources, compileArgs, workDir,
				CompilerClient.runtimeLibraryEnvironment(sdk), () -> 1),
				null, true);
			removeTree(workDir);
			if (status != 0)
				return status;
			Sys.println('Built stdlib build cache in $output (target=$target, build-mode=$buildMode)');
			return 0;
		} catch (error:Dynamic) {
			removeTree(workDir);
			throw error;
		}
	}

	static function absolute(path:String):String
		return Path.normalize(Path.isAbsolute(path) ? path : Path.join([Sys.getCwd(), path]));

	static function removeTree(path:String):Void {
		try {
			if (!FileSystem.exists(path))
				return;
			if (FileSystem.isDirectory(path)) {
				for (entry in FileSystem.readDirectory(path))
					removeTree(Path.join([path, entry]));
				FileSystem.deleteDirectory(path);
			} else
				FileSystem.deleteFile(path);
		} catch (_:Dynamic) {}
	}
}
