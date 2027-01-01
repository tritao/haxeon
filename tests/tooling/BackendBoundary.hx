import build.CompilerSources;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import project.ModuleBoundary;
import std.regex.Regex;

/**
 * Keeps the code generators out of the language server (`editor.lsp.LspMain`), the build tool (`src/build`) and the browser's
 * language server (`editor.lsp.WebLspMain`). A program is every module its sources import or name, so one line such as
 * `import compiler.driver.InputsReport` can link the HashLink and C backends into all of them. Each is a `ModuleBoundary`, as
 * `[[boundaries]]` of a haxeon.toml declares one: every backend, driver or whole-compiler module it reaches must be listed here,
 * and every entry listed must still be reached. The browser's server links none of the desktop's extensions either.
 *
 * No source under `src` names `compiler.core.DynamicJson` either: what ships reads and writes typed JSON (`std.json`,
 * `JsonValues`, `JsonText`).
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
	 * What the language server reaches besides: the target descriptors, which say what a configuration builds for and link no
	 * code generator. It takes nothing of the driver: like the build tool, it talks to a compiler process through
	 * `compiler.protocol`.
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
	 * take back, is denied on its own (`WEB_LSP_DENIED`), as the desktop server's extensions and all they own are.
	 */
	static final WEB_LSP_ONLY = [
		"compiler.CodegenCompiler",
		"compiler.backend.Backend",
		"compiler.backend.BackendTarget",
		"compiler.backend.BackendTargets",
		"compiler.backend.MemoryContract",
		"compiler.backend.wasm.*"
	];

	static final WEB_LSP_DENIED = [
		"compiler.backend.wasm.gc.*",
		"editor.lsp.DesktopLspHostExtensions",
		"editor.lsp.LspHxon",
		"editor.lsp.LspHxonLane",
		"profiler.*"
	];

	/** What it reaches besides, through the workspace: nothing, and nothing of the driver in particular. Keep it empty. */
	static final WEB_LSP_DEBT:Array<String> = [];

	/** The sources that may name `DynamicJson`: itself, and the debug adapter until it too reads typed JSON. */
	static final DYNAMIC_JSON_ALLOWED = ["src/compiler/core/DynamicJson.hx", "src/editor/debug/"];

	public static function check():Void {
		var buildModules:Array<String> = [], paths = ["src/editor/lsp/LspMain.hx"];
		collect("src/build", "build", buildModules, paths);
		var native = dependenciesOf(LSP_ROOT, paths, [LSP_ROOT].concat(buildModules), []),
			web = dependenciesOf(WEB_LSP_ROOT, ["src/editor/lsp/WebLspMain.hx"], [WEB_LSP_ROOT], ["--target=wasm-gc"]);
		var failures = violations(native, new ModuleBoundary("src/build", buildModules, GUARDED, []))
			.concat(violations(native,
			new ModuleBoundary(LSP_ROOT, [LSP_ROOT], GUARDED, LSP_ONLY)))
			.concat(violations(web,
			new ModuleBoundary(WEB_LSP_ROOT, [WEB_LSP_ROOT], GUARDED, WEB_LSP_ONLY.concat(WEB_LSP_DEBT))))
			.concat(violations(web, new ModuleBoundary(WEB_LSP_ROOT, [WEB_LSP_ROOT], WEB_LSP_DENIED, [])))
			.concat(dynamicJsonUses());
		if (failures.length > 0)
			throw new InternalError("Backend boundary (tests/tooling/BackendBoundary.hx):\n  " + failures.join("\n  "));
	}

	/**
	 * Each line of a source under `src` that names `DynamicJson` outside a comment. The sources are read as text: a module of its
	 * package needs no import, and a module no root reaches is in no dependency graph.
	 */
	static function dynamicJsonUses():Array<String> {
		var modules:Array<String> = [],
			paths:Array<String> = [],
			failures:Array<String> = [],
			name = Regex.compile("\\bDynamicJson\\b").unwrap();
		collect("src", "", modules, paths);
		for (path in paths) {
			var relative = path.replace("\\", "/");
			if (DYNAMIC_JSON_ALLOWED.any(allowed -> relative.startsWith(allowed)))
				continue;
			var lines = HostFiles.readText(path).split("\n");
			for (index in 0...lines.length) {
				var line = lines[index].trim();
				if (!line.startsWith("*") && !line.startsWith("/") && name.find(line) != null)
					failures.push('$relative:${index + 1} uses DynamicJson: read and write typed JSON (JsonValues, JsonText)');
			}
		}
		return failures;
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
