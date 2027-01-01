package cli;

import cli.diagnostics.AllocationReport;
import compiler.service.TypedLintRules;
import project.PackageManifest.LintManifest;

private typedef CommandHelp = {
	/** The command as typed; a placeholder (`SCRIPT.hx`) for a form that is not a word. */
	final name:String;

	final summary:String;

	/** The command's own help: its usage line, then its options. */
	final details:Array<String>;
}

private typedef CommandGroup = {
	final title:String;
	final commands:Array<CommandHelp>;
}

/** The CLI's help: the global overview, grouped by task, and each command's own (`haxeon help build`, `haxeon build --help`). */
class CliHelp {
	// The tables are functions: only help reads them, and a static would build them in every command's startup.
	static function buildOptions():Array<String>
		return [
			"  --project PATH               The manifest to build, or its directory (default: this directory's haxeon.toml)",
			"  --target TARGET              host, android, wasm32, wasm-gc or OS-ARCH (default: the project's; see haxeon platforms)",
			"  --build-mode MODE            development (default), release, or optimized-debug (release ahead of time with full debug info)",
			"  --define NAME[=VALUE]        Add a conditional compilation define (repeatable)",
			"  -W NAME=LEVEL, -W LEVEL      Set a warning's level (off, warn, error), or every warning's (repeatable; -W error fails on any)",
			"  --warnings-as-errors         Fail when any non-suppressed warning is emitted",
			"  --output PATH                Write the module to PATH",
			"  --build-dir PATH             Keep the build's state and outputs in PATH instead of the project's outputDir",
			"  -v, --verbosity LEVEL        quiet, minimal (default), normal, detailed or diagnostic",
			"  --color WHEN                 Colour diagnostics: auto (default; honours NO_COLOR), always or never",
			"  --diagnostic-format FORMAT   full (default) or short, one line per diagnostic",
			"  -j, --jobs COUNT             Run up to COUNT independent actions at once (default: a quarter of the processors, 4 to 8)",
			"  --no-inline                  Compile without inlining, whatever the project says",
			"  --aot                        Compile a console program ahead of time in either build mode (build and run);",
			"                               a development one is built without inlining, for a native debugger",
			"  --frozen-ffi                 Fail if any [[ffi.audit]] .hxi file is stale instead of regenerating (default on CI)",
			"  --build-cache=<dir>|off      Keep build cache in <dir> (or HAXEON_BUILD_CACHE), or off to disable",
			"  --self-hosted                Compile with bootstrap/compiler.hl",
		];

	public static final FFI_IMPORT_USAGE =
		"Usage: haxeon ffi import [--manifest=<file>] --target=<triple> --output=<file> [--language=c|c++] [--cxx-profile=default|direct|virtual] [--std=<standard>] [--clang=<path>] [--cxx-trivial-values] [--cxx-lifetimes] [--cxx-virtual] [--cxx-thunks=<file>] [--cxx-owned=<factory>=<release>] [--cxx-select=<qualified-declaration>] [--library=<name>] [--interface=<name>] [--haxe-output-dir=<directory>] [--haxe-source-manifest=<file>] [--depends=<interface>] [--include=<dir>] [--define=<name[=value]>] [--compile-commands=<path>] [--source-label=<path>] [--exclude-header=<path>] <header>";
	public static final FFI_AUDIT_USAGE =
		"Usage: haxeon ffi audit --target=<triple> --target=<triple> [--profile=portable|portable-abi64|portable-abi32] [--format=text|json] [--output=<file>] [--library=<name>] [--interface=<name>] [--depends=<interface>] [--dependency-hxi=<path>] [--include=<dir>] [--define=<name[=value]>] [--source-label=<path>] [--exclude-header=<path>] [--exclude-declaration=<pattern>] [--keep-declaration=<pattern>] [--inputs-sha256=<hex>] <header>";
	public static final FFI_SYNC_USAGE =
		"Usage: haxeon ffi sync [--check] [--force] [--project PATH | --workspace PATH]";
	public static final FFI_CHECK_USAGE =
		"Usage: haxeon ffi check [--profile=portable-abi64|portable-abi32] <interface.hxi>...";
	public static final FFI_PROJECT_USAGE =
		"Usage: haxeon ffi project [--profile=portable-abi64|portable-abi32] [--projection=FILE.hxmap]... [--module=NAME] [--calls] <interface.hxi>...";
	public static final HEAP_INSPECT_USAGE = "Usage: haxeon heap inspect BYTECODE DUMP [--report PATH] | --capture DIR";
	static final PACKAGE_CHECK_USAGE = "Usage: haxeon package check [--project PATH]";

	static function subcommandHelp(name:String):Null<String>
		return switch name {
			case "package check": PACKAGE_CHECK_USAGE;
			case "heap inspect": HEAP_INSPECT_USAGE;
			case "heap allocations": AllocationReport.USAGE;
			case "ffi import": FFI_IMPORT_USAGE;
			case "ffi audit": FFI_AUDIT_USAGE;
			case "ffi sync": FFI_SYNC_USAGE;
			case "ffi check": FFI_CHECK_USAGE;
			case "ffi project": FFI_PROJECT_USAGE;
			default: null;
		}

	static function commandTable():Array<CommandGroup>
		return [
			{
				title: "Project",
				commands: [
					{
						name: "create",
						summary: "Create a project from a template, or add what one lacks",
						details: [
							"Usage: haxeon create DIRECTORY [-t|--template app|console|package|native-package] [--platforms LIST] [--org PREFIX]",
							"       haxeon create DIRECTORY --eject [PLATFORM[,...]]",
							"       haxeon create DIRECTORY --update-runner [--platforms LIST]",
							"",
							"  DIRECTORY                    A new directory, or . to add the template's missing files here",
							"  -t, --template NAME          app (default), console, package (library with tests), or native-package (C library with CMake)",
							"  --platforms LIST             An app's platforms, comma-separated (default: every platform the template has a runner for)",
							"  --org PREFIX                 The app identifier's prefix (default com.example)",
							"  --eject [PLATFORMS]          Copy platform runner project(s) into <platform>/ for customization",
							"  --update-runner              Update ejected runner(s) in place, preserving modified files",
							"",
							"  Apps use SDK-managed runners by default. Existing files are never overwritten unless --update-runner updates an unmodified runner file."
						]
					},
					{
						name: "migrate",
						summary: "Turn haxeon.json or *.workspace.json into TOML",
						details: [
							"Usage: haxeon migrate [--dry-run] [--project PATH | --workspace PATH]",
							"",
							"Writes the matching .toml file with the same settings, checks that it reads back to them, and removes the .json file.",
							"",
							"  --dry-run                    Print the TOML instead of writing it",
							"  --project PATH               A project manifest (haxeon.json or haxeon.<variant>.json), or its directory",
							"  --workspace PATH             A workspace file (*.workspace.json), or its directory"
						]
					},
					{
						name: "clean",
						summary: "Remove the project's build outputs",
						details: [
							"Usage: haxeon clean [--project PATH]",
							"",
							"Removes the project's outputDir (and the instrumented build's beside it) and its tests project's.",
							"Caches shared between projects stay."
						]
					},
					{
						name: "doctor",
						summary: "Check the installation, the C and C++ toolchain, and Android tools",
						details: ["Usage: haxeon doctor"]
					},
					{
						name: "setup",
						summary: "Install an optional target or build toolchain (android, zig, ninja, cmake)",
						details: [
							"Usage: haxeon setup <android|zig|ninja|cmake>",
							"",
							"  android  Downloads the pinned Android command-line tools (if absent) and installs",
							"           platform-tools, Android platform, build-tools, NDK, and CMake into",
							"           ANDROID_HOME (or .tools/android-sdk when ANDROID_HOME is not set).",
							"  zig      Downloads the pinned Zig C/C++ toolchain (zig cc / zig c++) with SHA-256",
							"           verification into HAXEON_ZIG_HOME (or .tools/zig) and creates CMake wrappers.",
							"  ninja    Downloads the pinned Ninja build tool with SHA-256 verification into",
							"           .tools/ninja (or the user toolchain cache for packaged SDKs).",
							"  cmake    Downloads the pinned CMake release with SHA-256 verification into",
							"           .tools/cmake (or the user toolchain cache for packaged SDKs)."
						]
					},
					{
						name: "platforms",
						summary: "Show the targets this CLI builds for",
						details: ["Usage: haxeon platforms"]
					},
					{
						name: "devices",
						summary: "List connected Android devices",
						details: ["Usage: haxeon devices"]
					}
				]
			},
			{
				title: "Build & run",
				commands: [
					{
						name: "build",
						summary: "Build the project in haxeon.toml",
						details: [
							"Usage: haxeon build [options]",
							""
						].concat(buildOptions()).concat([
							"  --plan                       Print the artifact and action plans instead of building",
							"  --explain                    With --plan, say why each artifact is there",
							"  --timings                    Print where the build's time went, and the compiler's reports",
							"  --compiler-only              Run only the Haxe compile",
							"  --patchable                  With --compiler-only, build a module the next builds publish patches",
							"                               of (.hlp and .live.* beside it), for a host that applies them itself",
							"  --gradle-inputs FILE         Android: prepare the Gradle runner and describe its inputs in FILE",
							"  --wasm-memory-stats          wasm32: export the allocator's statistics (haxeon.memory.*)",
							"  --wasm-gc-allocation-count   wasm-gc: count allocations and export the count (__allocation_count)",
							"  --compiler-profile-port PORT Compile in a worker on the VM that serves hlprof-live on PORT"
						])
					},
					{
						name: "check",
						summary: "Type-check the project, writing nothing",
						details: [
							"Usage: haxeon check [options]",
							"       haxeon check --workspace FILE [haxeon workspace check options]",
							"       haxeon check --libraries [--workspace FILE] [-j N] [options]",
							"",
							"Reports the diagnostics a build would, without generating or writing a module.",
							"A library, whose manifest names no entry, has every module under its sourceRoots checked.",
							"",
							"  --workspace FILE             Check the projects a workspace file lists, as haxeon workspace check does, with its",
							"                               options (--tag, --only, --jobs, ...); standalone libraries are not among them",
							"  --libraries                  Check instead every library below the workspace file (default: the *.workspace.toml",
							"                               here), listed or not: each haxeon*.toml with a [package] and no entry that its",
							"                               [lint] exclude does not leave out, -j N at once (default: 3). Reports each as pass,",
							"                               FAIL or skip (it has no .hx file), and exits with 1 when one fails. The options",
							"                               below apply to each library, except --project and --build-dir",
							""
						].concat(buildOptions().filter(line -> !line.contains("--output")
							&& !line.contains("--self-hosted")))
							.concat(["  --timings                    Print where the check's time went, and the compiler's reports"])
					},
					{
						name: "doc",
						summary: "Describe the project's public API as JSON",
						details: [
							"Usage: haxeon doc [options]",
							"       haxeon doc --output-dir DIR [--workspace PATH] [--from-project PATH] [--project PATH] [options]",
							"",
							"Types the project as haxeon check does and writes its API: each public type, member and module-level",
							"function and variable, with its doc comment. A package's API is its own modules, except those of a",
							"package named internal; a library needs no entry. The JSON format is versioned.",
							"With --output-dir it describes many packages from one compiler process, each as DIR/<package>.json.",
							""
						].concat(buildOptions().filter(line -> !line.contains("--output")
							&& !line.contains("--self-hosted")))
							.concat([
								"  --output PATH                Write the description to PATH (default: build/api.json)",
								"  --standard-library           Describe the standard library, each of its modules, instead of a project",
								"  --output-dir DIR             Describe many packages, each into DIR/<package>.json: those of the options below,",
								"                               or of the *.workspace.toml in the current directory",
								"  --workspace PATH             The workspace's packages and the local packages they depend on (not programs or tests)",
								"  --from-project PATH          The local packages a project depends on, and the project unless it is a program; repeatable",
								"  --project PATH               With --output-dir, a package to describe; repeatable"
							])
					},
					{
						name: "run",
						summary: "Build, then launch the program (host or Android)",
						details: [
							"Usage: haxeon run [options] [-- PROGRAM ARGUMENTS]",
							"       haxeon run SCRIPT.hx [ARGUMENTS]",
							"",
							"  Desktop app arguments after --: --frames=N (stop after N presented frames, even while idle).",
							"  Desktop UI: --capture=DIR (write diagnostics and, on X11, an image of the app window).",
							""
						].concat(buildOptions()).concat([
							"  --quiet                      Print the build only if it fails",
							"  --device SERIAL              The Android device to run on",
							"  --debug-port PORT            Wait for a debugger on a local port, built without inlining (host development only)",
							"  --gc-concurrent-mark         Enable startup SATB concurrent marking in the launched host hl VM",
							"  --diagnostics-port PORT      Hold the program until a profiler (hlprof-live) attaches on a local port",
							"  --launch-plan PATH           Build the host development program and write its launch details as JSON",
							"  --watch                      On source edits, patch the running app when its entry class has the",
							"                               live entry points (start, tick, saveState, restoreState, close),",
							"                               else rebuild and relaunch it",
							"  --restart                    With --watch, rebuild and relaunch even an app that can be patched",
							"  --strict-live                With --watch, report an edit that cannot patch instead of reloading",
							"  --profile[=SOURCES]          Record a profile: instrument (default), sampling, alloc",
							"  --profile-output PATH        Where the capture goes (implies --profile)",
							"  --profile-start=launch|manual, --profile-duration=SEC, --profile-max-size=MIB,",
							"  --profile-window=START:END, --profile-min-call=US   (docs/reference/PROFILING.md)"
						])
					},
					{
						name: "SCRIPT.hx",
						summary: "Build and run one Haxe file, with no project",
						details: ["Usage: haxeon SCRIPT.hx [ARGUMENTS]   (or haxeon run SCRIPT.hx [ARGUMENTS])"]
					},
					{
						name: "FILE.hxml",
						summary: "Build a Haxe command line or .hxml file",
						details: [
							"Usage: haxeon BUILD.hxml   or   haxeon -cp src -main Main --hl out.hl",
							"",
							"Reads Haxe's arguments as Haxe does (.hxml files, --next, --each, --cwd) and builds each compilation:",
							"  -cp, -main, -D, --hl FILE.hl, --debug, --dce std|full, --no-inline, --no-output, --cmd, -lib NAME:VERSION,",
							"  -v, --times, dot paths. No target (or --no-output) checks the program, as Haxe only types it then.",
							"Anything else (--js, --interp, --macro, ...) is one error listing each. See 'Haxe command lines' in CLI.md."
						]
					},
					{
						name: "workspace",
						summary: "Build, test, or type-check many projects as one build graph",
						details: [
							"Usage: haxeon workspace " + WorkspaceOptions.COMMANDS.join("|") + " [options]",
							"",
							"plan prints the merged build graph, build builds each project, test also runs its tests, and check only",
							"type-checks it, as haxeon check does. test and check end with a line for each project, and fail when one fails.",
							"",
							"  --workspace PATH             The workspace file (default: the *.workspace.toml or *.workspace.json here)",
							"  --tag TAG                    Only projects with TAG; repeated or TAG,TAG, with any of them",
							"  --exclude-tag TAG            No project with TAG; repeated or TAG,TAG, with any of them (also --skip-tag)",
							"  --only NAME                  Only the project NAME; may repeat",
							"  -j, --jobs N                 Job limit (default: the processor count)",
							"  --compilers N                Simultaneous compiles (default: 3)",
							"  --keep-going                 Go on with the other projects when one fails (the default)",
							"  --fail-fast                  Start nothing more once an action fails",
							"  --no-test-cache              Run every test, cached or not",
							"  -W NAME=LEVEL, -W LEVEL      Set a warning's level (off, warn, error), or every warning's (repeatable)",
							"  --warnings-as-errors         Fail when any non-suppressed warning is emitted",
							"  --frozen-ffi                 Fail if any [[ffi.audit]] .hxi file is stale instead of regenerating (default on CI)",
							"  -v, --verbosity LEVEL        quiet, minimal, normal (default), detailed or diagnostic",
							"  --color WHEN                 Colour diagnostics: auto (default; honours NO_COLOR), always or never",
							"  --diagnostic-format FORMAT   full (default for check) or short, one line per diagnostic (default for build and test)",
							"  --actions                    With plan, list every action"
						]
					}
				]
			},
			{
				title: "Test & quality",
				commands: [
					{
						name: "test",
						summary: "Build the project's tests (the project in tests/) and run them",
						details: [
							"Usage: haxeon test [options] [-- TEST ARGUMENTS]",
							"",
							"Builds and runs the project in tests/ beside the project (or the project itself in a directory named tests),",
							"and exits with 0 when the tests pass and 1 when they fail. With --target wasm32 or wasm-gc, Node runs",
							"the tests as a Wasm module, without native libraries.",
							""
						].concat(buildOptions()).concat([
							"  --quiet                      Print the build only if it fails",
							"  --watch                      Build and run the tests again on source edits"
						])
					},
					{
						name: "fmt",
						summary: "Format Haxeon sources and HXON documents",
						details: [
							"Usage: haxeon fmt [--check] PATH... | --stdin [PATH]",
							"       haxeon fmt [--check] --workspace FILE [PATH...]",
							"",
							"  --check                      Report files that would change instead of rewriting them",
							"  --workspace FILE             Format every .hx and .hxon file below the workspace file, but those its [lint]",
							"                               exclude and excludeFiles leave out; with PATHs, only the files they name or hold",
							"  --stdin                      Format standard input to standard output, as the file PATH when there is one",
							"                               (.hxon is HXON), else as Haxeon",
							"A PATH that is a directory stands for the .hx and .hxon files under it. Exits with 0 when every file is",
							"formatted, 1 when --check finds one that is not, and 2 when a file cannot be formatted.",
							"HXON has one layout. For Haxeon the style comes from the nearest [format] section above a file, of haxeon.toml or",
							"NAME.workspace.toml (or legacy NAME.workspace.json; default: tabs, 120 columns)."
						]
					},
					{
						name: "lint",
						summary: "Report (or fix) lint issues across default, style, correctness, or custom rule sets",
						// Built on demand in lintDetails() so rule groups, --fix support, and --no-server stay in sync with LintManifest.
						details: []
					}
				]
			},
			{
				title: "Packages",
				commands: [
					{
						name: "add",
						summary: "Add a package dependency",
						details: [
							"Usage: haxeon add NAME [--version RANGE] [--registry NAME] [--project PATH]",
							"       haxeon add --git URL --rev REF [NAME] [--project PATH]",
							"  NAME alone adds the latest release from the haxeon registry, written as NAME = \"^VERSION\""
						]
					},
					{
						name: "install",
						summary: "Resolve dependencies and write haxeon.lock",
						details: ["Usage: haxeon install [--locked] [--project PATH]"]
					},
					{
						name: "update",
						summary: "Resolve refs again and rewrite haxeon.lock",
						details: ["Usage: haxeon update [--project PATH]"]
					},
					{
						name: "tree",
						summary: "Show the resolved package graph",
						details: ["Usage: haxeon tree [--project PATH]"]
					},
					{
						name: "why",
						summary: "Show how a package is reached",
						details: ["Usage: haxeon why PACKAGE [--project PATH]"]
					},
					{
						name: "publish",
						summary: "Publish an immutable local release",
						details: ["Usage: haxeon publish --registry NAME --version VERSION [--project PATH]"]
					},
					{
						name: "package",
						summary: "Validate the resolved package graph",
						details: [PACKAGE_CHECK_USAGE]
					}
				]
			},
			{
				title: "Tools",
				commands: [
					{
						name: "lsp",
						summary: "The language server, over standard input and output",
						details: [
							"Usage: haxeon lsp [--no-server] [--warm-projects=N]",
							"",
							"  --no-server                  Answer every request in the language server, not in the session the project's",
							"                               last haxeon check keeps",
							"  --warm-projects=N            Keep what the language server itself typed of the N projects used last (3)"
						]
					},
					{
						name: "debug-adapter",
						summary: "The debug adapter, over standard input and output",
						details: [
							"Usage: haxeon debug-adapter",
							"",
							"Speaks the Debug Adapter Protocol: an editor starts one for each debugging session. Requires x64."
						]
					},
					{
						name: "ffi",
						summary: "Import C or C++ headers as HXI, audit their ABI across targets, check HXI interfaces, or print their Haxe",
						details: [
							"Usage: haxeon ffi import ...   (docs/reference/C_HEADER_FFI.md)",
							"       haxeon ffi audit ...",
							"       haxeon ffi sync [--check] [--force] [--project PATH | --workspace PATH]",
							"       haxeon ffi check ...",
							"       haxeon ffi project ..."
						]
					},
					{
						name: "heap",
						summary: "Inspect a HashLink heap snapshot, or where a program allocates",
						details: [HEAP_INSPECT_USAGE, AllocationReport.USAGE]
					},
					{
						name: "hl-stat",
						summary: "What a HashLink module is made of: part sizes, opcodes, largest functions, one function's code",
						details: [
							"Usage: haxeon hl-stat MODULE [--ops [N]] [--top N] [--dump NAME [--index I]] [--around OPCODE] [--sections] [--link OUT]",
							"",
							"  (no option)                  The bytes of each part, and the function, instruction and register counts",
							"  --ops [N]                    The N most frequent opcodes (30)",
							"  --top N                      The N largest functions, with instruction and register counts",
							"  --dump NAME [--index I]      One function's instructions, NAME as --top prints it; I picks one of several",
							"  --around OPCODE              The opcodes before and after OPCODE, by count",
							"  --sections                   The debug sections and their sizes",
							"  --link OUT                   Write the HLB 11 module a module of sections (HLB 9) links into"
						]
					},
					{
						name: "identity-path",
						summary: "Why the code identity of one module depends on another",
						details: ["Usage: haxeon identity-path [--project PATH] FROM TO"]
					},
					{
						name: "dev",
						summary: "Checkout tasks: tool builds, the test driver (see 'haxeon dev help')",
						details: ["Usage: haxeon dev COMMAND ...   (haxeon dev help lists them)"]
					},
					{
						name: "version",
						summary: "Print the versions of haxeon, its compiler and HashLink",
						details: ["Usage: haxeon version   (or haxeon --version)"]
					},
					{
						name: "help",
						summary: "Print this help, or a command's",
						details: ["Usage: haxeon help [COMMAND]   (or haxeon COMMAND --help)"]
					}
				]
			}
		];

	/** Every command name, for suggestions. */
	public static function commandNames():Array<String>
		return [
			for (group in commandTable())
				for (command in group.commands)
				if (!command.name.contains(".")) command.name
		];

	/** The group titles and command names in overview order. */
	public static function commandGroups():Array<{title:String, commands:Array<String>}>
		return [for (group in commandTable())
			{
				title: group.title, commands: [for (command in group.commands) command.name]
			}];

	/** The overview: each group's commands with a line each. */
	public static function overview():String {
		var lines = ["Usage: haxeon <command> [options]", ""];
		for (group in commandTable()) {
			lines.push(group.title + ":");
			for (command in group.commands)
				lines.push("  " + command.name.padEnd(16, " ") + command.summary);
			lines.push("");
		}
		lines.push("Run 'haxeon help <command>' or 'haxeon <command> --help' for a command's options.");
		lines.push("Docs: docs/reference/CLI.md");
		return lines.join("\n");
	}

	/** A command's own help, or null when there is no such command. */
	public static function command(name:String):Null<String> {
		var words = name.split(" ");
		if (words[0] == "dev")
			return switch words.length {
				case 1: cli.dev.DevCommand.help();
				case 2: cli.dev.DevCommand.help(words[1]);
				default: null;
			}
		if (words.length == 2) {
			if (words[0] == "workspace" && WorkspaceOptions.COMMANDS.indexOf(words[1]) >= 0) {
				var workspaceHelp = command("workspace");
				return workspaceHelp == null
					? null : workspaceHelp.replace(WorkspaceOptions.COMMANDS.join("|"), words[1]);
			}
			return subcommandHelp(name);
		}
		for (group in commandTable())
			for (command in group.commands)
				if (command.name == name) {
					var details = name == "lint" ? lintDetails() : command.details;
					return command.summary + "\n\n" + details.join("\n");
				}
		return null;
	}

	/** Builds `haxeon lint --help` details dynamically from `LintManifest` and `TypedLintRules.LINT_RULES`. */
	static function lintDetails():Array<String> {
		inline function fixableOf(group:Array<String>):Array<String>
			return [for (rule in group) if (LintManifest.FIXABLE_RULES.indexOf(rule) >= 0) rule];
		var lines = [
			"Usage: haxeon lint [--fix] [--all | --only RULE[,RULE...]] [--exclude RULE[,RULE...]] [--no-server] [--manifest FILE]... FILE...",
			"       haxeon lint [--fix] [--all | --only RULE[,RULE...]] [--exclude RULE[,RULE...]] --workspace FILE [--layering FILE] [PATH...]",
			"       haxeon lint --only " + LintManifest.WORKSPACE_RULES.join("|")
				+ "[,...] --workspace FILE [--layering FILE]",
			"       haxeon lint --only TYPED_RULE[,...] [--exclude RULE[,...]] --workspace FILE [--layering FILE] [PATH...]",
			"       haxeon lint --only boundaries",
			"",
			"  --fix                        Apply safe automatic fixes for active fixable rules; report-only rules",
			"                               still report remaining findings. Fixable rules:"
		];
		lines = lines.concat(wrapRuleList("                                 default: ",
			"                                   ", fixableOf(LintManifest.DEFAULT_RULES)));
		lines = lines.concat(wrapRuleList("                                 style: ",
			"                                   ", fixableOf(LintManifest.STYLE_RULES)));
		lines = lines.concat(wrapRuleList("                                 correctness: ",
			"                                   ", fixableOf(LintManifest.CORRECTNESS_RULES)));
		lines = lines.concat(wrapRuleList("                                 opt-in: ",
			"                                   ", fixableOf(LintManifest.OPT_IN_RULES)));
		lines.push("  --all                        Run default + style + correctness rule groups (shorthand for --only all)");
		lines.push("  --only RULE[,RULE...]        Run named rules or groups (repeatable, comma-separated):");
		lines.push("                               groups: " + LintManifest.PRESETS.join(", "));
		lines = lines.concat(wrapRuleList("                               default: ",
			"                                 ", LintManifest.DEFAULT_RULES));
		lines = lines.concat(wrapRuleList("                               style: ",
			"                                 ", LintManifest.STYLE_RULES));
		lines = lines.concat(wrapRuleList("                               correctness: ",
			"                                 ", LintManifest.CORRECTNESS_RULES));
		lines = lines.concat(wrapRuleList("                               strict (all, and these opt-in rules): ",
			"                                 ", LintManifest.STRICT_RULES));
		lines = lines.concat(wrapRuleList("                               opt-in: ",
			"                                 ", LintManifest.OPT_IN_RULES.concat(LintManifest.WORKSPACE_RULES)));
		lines.push("                               boundaries: the [[boundaries]] of each linted file's haxeon.toml. It runs");
		lines.push("                               unless --only leaves it out; with no FILE, for the current directory's project");
		lines.push("  --exclude RULE[,RULE...]     Remove named rules or groups from the selected set (repeatable)");
		lines = lines.concat(wrapWords("  --no-server                  ", "                               ",
			"Run " + formatEnglishList(TypedLintRules.LINT_RULES)
			+ " in a process of their own, not in the compile server haxeon check keeps for the files' project or, with --workspace, the one the workspace's "
			+ "lints keep; unreachable and missing-import too, with --workspace"));
		lines = lines.concat([
			"  --manifest FILE              A haxeon.toml whose source roots resolve imports",
			"  --workspace FILE             Lint every .hx file below the workspace file, each by its nearest haxeon.toml's",
			"                               rules, with imports resolved against every manifest of the workspace; with PATHs,",
			"                               only the files they name or hold. Its [lint] exclude (directories) and excludeFiles",
			"                               (files, with * and **) are left out, and the files [lint.excludeFilesByRule] lists",
			"                               for a rule or group (RULE = [FILES]) out of that rule alone. With --only layering,",
			"                               split-packages, manifest-policy, unused-dependencies, undeclared-dependencies",
			"                               or a typed rule, the workspace that rule checks as a whole",
			"  --layering FILE              Read the layering/lint policy from FILE instead of the workspace file",
			"  --fix --pin-wire TYPE FILE   Add permanent wire IDs to one declaration",
			"",
			"When neither --only nor --all is passed, [lint] in the nearest haxeon.toml configures preset,",
			"enable and disable (default preset: default)."
		]);
		return lines;
	}

	static function wrapRuleList(firstPrefix:String, continuationPrefix:String, items:Array<String>,
			maxLength:Int = 108):Array<String> {
		if (items.length == 0)
			return [firstPrefix + "(none)"];
		var lines:Array<String> = [];
		var current = firstPrefix;
		for (index in 0...items.length) {
			var piece = items[index] + (index + 1 < items.length ? "," : "");
			var sep = current == firstPrefix || current == continuationPrefix ? "" : " ";
			if (sep != "" && current.codePointCount() + sep.codePointCount() + piece.codePointCount() > maxLength) {
				lines.push(current);
				current = continuationPrefix + piece;
			} else {
				current += sep + piece;
			}
		}
		lines.push(current);
		return lines;
	}

	static function wrapWords(firstPrefix:String, continuationPrefix:String, text:String,
			maxLength:Int = 108):Array<String> {
		var lines:Array<String> = [];
		var current = firstPrefix;
		for (word in text.split(" ")) {
			var sep = current == firstPrefix || current == continuationPrefix ? "" : " ";
			if (sep != "" && current.codePointCount() + sep.codePointCount() + word.codePointCount() > maxLength) {
				lines.push(current);
				current = continuationPrefix + word;
			} else {
				current += sep + word;
			}
		}
		lines.push(current);
		return lines;
	}

	static function formatEnglishList(items:Array<String>):String {
		if (items.length == 0)
			return "";
		if (items.length == 1)
			return items[0];
		return items.slice(0, items.length - 1).join(", ") + " and " + items[items.length - 1];
	}

	/** The command closest to `typed` by edit distance, when it is close enough to be a typo. */
	public static function suggestion(typed:String):Null<String> {
		var best:Null<String> = null, bestDistance = 0;
		for (name in commandNames()) {
			var distance = editDistance(typed, name);
			if (best == null || distance < bestDistance) {
				best = name;
				bestDistance = distance;
			}
		}
		return best != null && bestDistance <= (best.codePointCount() <= 3 ? 1 : (best.codePointCount() <= 8 ? 2 : 3))
			? best : null;
	}

	static function editDistance(left:String, right:String):Int {
		var leftUnits = [for (unit in left.utf16Units()) unit], rightUnits = [for (unit in right.utf16Units()) unit];
		var previous = [for (index in 0...rightUnits.length + 1) index];
		for (i in 0...leftUnits.length) {
			var current = [i + 1];
			for (j in 0...rightUnits.length) {
				var substitution = previous[j] + (leftUnits[i] == rightUnits[j] ? 0 : 1);
				current.push(Math.min(substitution, Math.min(previous[j + 1] + 1, current[j] + 1)).toInt());
			}
			previous = current;
		}
		return previous[rightUnits.length];
	}
}
