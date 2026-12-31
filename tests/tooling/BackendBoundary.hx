import build.CompilerSources;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerSession;
import platform.HostFiles;

/** What one set of root modules may reach of the guarded modules. */
private typedef Boundary = {
	final name:String;
	final roots:Array<String>;
	/** Guarded modules reached today, each of which must still be reached. */
	final allowed:Array<String>;
	/** Guarded packages reached today, whole, each of which must still be reached. */
	final allowedPackages:Array<String>;
}

/**
 * Keeps the code generators out of the language server (`editor.lsp.LspMain`) and the build tool (`src/build`). A program is every
 * module its sources import or name, so one line such as `import compiler.driver.InputsReport` can link the HashLink and C backends
 * into both. The walk follows the compiler's own module dependencies, and every backend, driver or whole-compiler module it reaches
 * must be listed here.
 */
class BackendBoundary {
	static inline final LSP_ROOT = "editor.lsp.LspMain";

	/** The driver's value and protocol types, which the build tool and the language server share with the compiler's server. */
	static final SHARED_DRIVER = [
		"compiler.driver.CompilerBatch",
		"compiler.driver.CompilerServerProtocol",
		"compiler.driver.CompilerServerResponses",
		"compiler.driver.DiagnosticFormat",
		"compiler.driver.LiveHistoryFile",
		"compiler.driver.ReportStyle",
		"compiler.driver.ResponseFile",
		"compiler.driver.Verbosity"
	];

	/**
	 * What the language server reaches besides: target names, the artifact types `compiler.CompilerBase` holds, and what reading
	 * caches and measuring its memory take. These are debt, not permission: do not add to them for a new need.
	 */
	static final LSP_ONLY = [
		"compiler.backend.Backend",
		"compiler.backend.BackendTarget",
		"compiler.backend.BackendTargets",
		"compiler.backend.MemoryContract",
		"compiler.backend.c.CText",
		"compiler.backend.c.HlcDirectory",
		"compiler.backend.c.HlcFile",
		"compiler.backend.hl.HlBody",
		"compiler.backend.hl.HlCode",
		"compiler.backend.hl.HlFunction",
		"compiler.backend.hl.HlOp",
		"compiler.backend.hl.HlType",
		"compiler.backend.hl.incremental.HlFunctionSlots",
		"compiler.backend.hl.incremental.HlLink",
		"compiler.backend.hl.incremental.HlLoweredFunction",
		"compiler.backend.hl.incremental.HlRelocations",
		"compiler.backend.hl.incremental.HlRequestAnswers",
		"compiler.backend.hl.incremental.HlRequestKeys",
		"compiler.backend.hl.incremental.HlRequestList",
		"compiler.backend.hl.incremental.HlSymbolRequest",
		"compiler.backend.hl.incremental.HlSymbolTable",
		"compiler.driver.CompilerRequest",
		"compiler.driver.ProcessMemory",
		"compiler.driver.QueryStoreFiles",
		"compiler.driver.SourceManifestLoader"
	];

	/**
	 * The whole Wasm backend, which the language server still links: the backend interfaces (`compiler.compilation.BackendRegistry`,
	 * `BackendSession`) name the concrete `WasmBackendSession`, and `compiler.service.BuildCacheLoader` imports `WasmBuiltinRuntime`.
	 * Remove this once those are cut.
	 */
	static final LSP_DEBT_PACKAGES = ["compiler.backend.wasm."];

	public static function check():Void {
		var buildModules:Array<String> = [], paths = ["src/editor/lsp/LspMain.hx"];
		collect("src/build", "build", buildModules, paths);
		var dependencies = dependenciesOf(paths, [LSP_ROOT].concat(buildModules));
		var failures = violations(dependencies, {
			name: "src/build",
			roots: buildModules,
			allowed: SHARED_DRIVER,
			allowedPackages: []
		}).concat(violations(dependencies, {
			name: LSP_ROOT,
			roots: [LSP_ROOT],
			allowed: SHARED_DRIVER.concat(LSP_ONLY),
			allowedPackages: LSP_DEBT_PACKAGES
		}));
		if (failures.length > 0)
			throw new InternalError("Backend boundary (tests/tooling/BackendBoundary.hx):\n" + failures.join("\n"));
	}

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

	/** Each loaded module's dependencies, from one analysis of `roots` as the tools' builds load these sources. */
	static function dependenciesOf(paths:Array<String>, roots:Array<String>):Map<String, Array<String>> {
		// Resolved through `src`: a test case runs where the checkout's directories are links, and the compiler matches the
		// packages' escaping-closure roots against the files' resolved paths.
		var checkout = Paths.directory(HostFiles.fullPath("src")),
			arguments = ["--no-output", '--entry=$LSP_ROOT', '--root=$checkout/src',
				'--stdlib=$checkout/stdlib'].concat(CompilerSources.packageArguments(checkout)),
			session = new CompilerSession(),
			compiler = session.prepare(CompilerArguments.parse(arguments.concat(paths)), _ -> {});
		compiler.analyze(LSP_ROOT, null, {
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

	/** Guarded modules `boundary` reaches and does not list, with the chain that reaches each, and the entries it lists in vain. */
	static function violations(dependencies:Map<String, Array<String>>, boundary:Boundary):Array<String> {
		// Breadth first, so that a chain is a shortest one; `from` is empty for a root.
		var from:Map<String, String> = [], pending:Array<String> = [], next = 0;
		for (root in boundary.roots) {
			if (!dependencies.exists(root))
				throw new InternalError("Backend boundary: root module was not loaded: " + root);
			from.set(root, "");
			pending.push(root);
		}
		while (next < pending.length) {
			var name = pending[next++], found = dependencies.get(name);
			if (found == null)
				continue;
			var sorted = found.copy();
			std.Comparison.sort(sorted);
			for (dependency in sorted)
				if (!from.exists(dependency)) {
					from.set(dependency, name);
					pending.push(dependency);
				}
		}
		var failures:Array<String> = [], used:Map<String, Bool> = [];
		// The first few chains say which edge to cut; a whole backend behind it would be hundreds of lines.
		var unlisted = 0;
		for (name in pending) {
			if (!guarded(name))
				continue;
			if (boundary.allowed.indexOf(name) >= 0) {
				used.set(name, true);
				continue;
			}
			var covered = false;
			for (prefix in boundary.allowedPackages)
				if (name.startsWith(prefix)) {
					used.set(prefix, true);
					covered = true;
				}
			if (covered)
				continue;
			if (++unlisted <= 5)
				failures.push('  ${boundary.name} reaches $name:\n    ${chain(from, name)}');
		}
		if (unlisted > 5)
			failures.push('  ${boundary.name} reaches ${unlisted - 5} more unlisted modules');
		for (entry in boundary.allowed.concat(boundary.allowedPackages))
			if (!used.exists(entry))
				failures.push('  ${boundary.name} no longer reaches $entry: remove it from the list');
		return failures;
	}

	static function guarded(name:String):Bool
		return name.startsWith("compiler.backend.") || name.startsWith("compiler.driver.")
			|| name == "compiler.Compiler"
			|| name == "compiler.compilation.AllBackendsRegistry" || name == "compiler.compilation.CBackendSession";

	static function chain(from:Map<String, String>, name:String):String {
		var steps = [name], current = from.get(name);
		while (current != null && current != "") {
			steps.push(current);
			current = from.get(current);
		}
		steps.reverse();
		return steps.join(" -> ");
	}
}
