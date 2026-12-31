import build.CompilerSources;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import project.ModuleBoundary;

/**
 * Keeps the code generators out of the language server (`editor.lsp.LspMain`), the build tool (`src/build`) and the browser's
 * language server (`editor.lsp.WebLspMain`). A program is every module its sources import or name, so one line such as
 * `import compiler.driver.InputsReport` can link the HashLink and C backends into all of them. Each is a `ModuleBoundary`, as
 * `[[boundaries]]` of a haxeon.toml declares one: every backend, driver or whole-compiler module it reaches must be listed here,
 * and every entry listed must still be reached.
 */
class BackendBoundary {
	static inline final LSP_ROOT = "editor.lsp.LspMain";

	static inline final WEB_LSP_ROOT = "editor.lsp.WebLspMain";

	/** The code generators, the compiler's driver and the whole compiler. */
	static final GUARDED = [
		"compiler.backend.*",
		"compiler.driver.*",
		"compiler.Compiler",
		"compiler.CodegenCompiler",
		"compiler.compilation.AllBackendsRegistry",
		"compiler.compilation.CBackendSession"
	];

	/**
	 * How the build tool and the language server talk to a compiler process: the compile server's wire protocol and the batch
	 * file of a one-shot compiler. Values they share besides belong to a lower package.
	 */
	static final SHARED_DRIVER = [
		"compiler.driver.CompilerBatch",
		"compiler.driver.CompilerServerProtocol",
		"compiler.driver.CompilerServerResponses"
	];

	/**
	 * What the language server reaches besides: the target descriptors, which say what a configuration builds for and link no
	 * code generator. It takes nothing of the driver beyond `SHARED_DRIVER`.
	 */
	static final LSP_ONLY = [
		"compiler.backend.Backend",
		"compiler.backend.BackendTarget",
		"compiler.backend.BackendTargets",
		"compiler.backend.MemoryContract"
	];

	/**
	 * What the browser's language server compiles the page's programs with: the whole compiler and the linear Wasm backend
	 * (`Wasm32OnlyBackendRegistry`). HashLink's and C's backends are not listed, and the Wasm-GC one, which `wasm.*` would
	 * take back, is denied on its own (`WEB_LSP_DENIED`).
	 */
	static final WEB_LSP_ONLY = [
		"compiler.CodegenCompiler",
		"compiler.backend.Backend",
		"compiler.backend.BackendTarget",
		"compiler.backend.BackendTargets",
		"compiler.backend.MemoryContract",
		"compiler.backend.wasm.*"
	];

	static final WEB_LSP_DENIED = ["compiler.backend.wasm.gc.*"];

	/** What it reaches besides, through the workspace: nothing, and nothing of the driver in particular. Keep it empty. */
	static final WEB_LSP_DEBT:Array<String> = [];

	public static function check():Void {
		var buildModules:Array<String> = [], paths = ["src/editor/lsp/LspMain.hx"];
		collect("src/build", "build", buildModules, paths);
		var native = dependenciesOf(LSP_ROOT, paths, [LSP_ROOT].concat(buildModules), []),
			web = dependenciesOf(WEB_LSP_ROOT, ["src/editor/lsp/WebLspMain.hx"], [WEB_LSP_ROOT], ["--target=wasm-gc"]);
		var failures = violations(native, new ModuleBoundary("src/build", buildModules, GUARDED, SHARED_DRIVER))
			.concat(violations(native,
			new ModuleBoundary(LSP_ROOT, [LSP_ROOT], GUARDED, SHARED_DRIVER.concat(LSP_ONLY))))
			.concat(violations(web,
			new ModuleBoundary(WEB_LSP_ROOT, [WEB_LSP_ROOT], GUARDED, WEB_LSP_ONLY.concat(WEB_LSP_DEBT))))
			.concat(violations(web, new ModuleBoundary(WEB_LSP_ROOT, [WEB_LSP_ROOT], WEB_LSP_DENIED, [])));
		if (failures.length > 0)
			throw new InternalError("Backend boundary (tests/tooling/BackendBoundary.hx):\n  " + failures.join("\n  "));
	}

	static function violations(dependencies:Map<String, Array<String>>, boundary:ModuleBoundary):Array<String>
		return boundary.check(boundary.roots, dependencies);

	static function collect(directory:String, packageName:String, modules:Array<String>, paths:Array<String>):Void {
		var entries = HostFiles.readDirectory(directory);
		std.Comparison.sort(entries);
		for (entry in entries) {
			var path = Paths.join([directory, entry]);
			if (HostFiles.isDirectory(path))
				collect(path, packageName + "." + entry, modules, paths);
			else if (entry.endsWith(".hx")) {
				modules.push(packageName + "." + entry.removeSuffix(".hx"));
				paths.push(path);
			}
		}
	}

	/** Each loaded module's dependencies, from one analysis of `roots` as the build of the program `entry` loads these sources. */
	static function dependenciesOf(entry:String, paths:Array<String>, roots:Array<String>,
			options:Array<String>):Map<String, Array<String>> {
		// Resolved through `src`: a test case runs where the checkout's directories are links, and the compiler matches the
		// packages' escaping-closure roots against the files' resolved paths.
		var checkout = Paths.directory(HostFiles.fullPath("src")),
			arguments = ["--no-output", '--entry=$entry', '--root=$checkout/src', '--stdlib=$checkout/stdlib']
				.concat(options)
				.concat(CompilerSources.packageArguments(checkout)),
			session = new CompilerSession(),
			compiler = session.prepare(CompilerArguments.parse(arguments.concat(paths)), _ -> {});
		compiler.analyze(entry, null, {
			requireEntry: true,
			roots: roots,
			indexSemantics: false,
			fastCheck: true
		});
		var dependencies:Map<String, Array<String>> = [];
		for (name => state in compiler.modules)
			dependencies.set(name, state.dependencies);
		return dependencies;
	}
}
