package compiler.driver;

import compiler.core.DiagnosticFormat;
import compiler.core.Verbosity;
import compiler.modules.PackageSourceRoot;
import compiler.service.EditorMessages.EditorAnalysis;

/** What a compile server does with the session its last requests built (`--session=`). */
enum abstract CompileSessionMode(String) to String {
	/** Build on what the session holds: the default. A request with other settings starts it over anyway. */
	var Reuse = "reuse";

	/** Start the session over before compiling, so the result depends on the request alone, never on what came before it. */
	var Fresh = "fresh";
}

/**
 * Whether a session keeps a query store (`--build-cache`), and where: under the directory given, one store per identity (the
 * compiler build and the configuration, `CompilerSession.storeIdentity`), so builds of other configurations keep theirs.
 */
enum QueryStoreMode {
	Off;

	/** Loads the store under `directory` and never writes it, as a build that reads a store a cache restored. */
	Read(directory:String);

	ReadWrite(directory:String);
}

typedef CompilerRequest = {
	/** Only present on a decoded Analyze request, never supplied by command-line flags. */
	final ?editorAnalysis:EditorAnalysis;
	final target:String;
	/** Build mode controls metadata required by development tools. */
	final buildMode:String;
	final defines:Array<String>;
	final output:String;
	/** Where to write the program's API model (docs/design/API_MODEL.md) as JSON. */
	final apiJsonOutput:Null<String>;

	/** The source roots whose modules the API model describes; every loaded module but the standard library's when empty. */
	final apiSources:Array<String>;

	/**
	 * Whether the API model describes the standard library, each module its roots hold, instead of `apiSources`: its reference,
	 * which no program's entry reaches in full.
	 */
	final apiStandardLibrary:Bool;

	final irOutput:Null<String>;
	/** Where to write the modules this compile read: one `[name, path, sha256 of its text]` per module, sorted by name. */
	final inputsOutput:Null<String>;
	final entry:String;
	final dumpFunction:Int;
	final importMemory:Bool;
	final ?sharedMemory:Bool;
	final memoryBase:Int;
	final memoryContract:Null<String>;
	final wasmMemoryStats:Bool;
	final wasmGcAllocationCount:Bool;
	final wasmGcStress:Bool;
	final wasmRuntimeNeutral:Bool;

	/** The passes and self-checks the compile runs (`--no-inline`, `--check-reuse`, ...). */
	final options:compiler.CompileOptions;

	/** Whether a compile server builds on its session or starts it over (`--session=reuse` or `--session=fresh`). */
	final session:CompileSessionMode;

	/**
	 * What the compile reports besides its diagnostics (`--verbosity=`, default `normal`): presentation only, so it is no part of
	 * a session's identity or of a build action's fingerprint.
	 */
	final verbosity:Verbosity;

	/** How diagnostics are printed (`--diagnostic-format=short|full`, default short): presentation, like `verbosity`. */
	final diagnosticFormat:DiagnosticFormat;

	/** Whether the full format is coloured (`--color=always|never`, default never); the caller knows whether a terminal reads it. */
	final color:Bool;

	/** The directory the full format gives paths relative to (`--diagnostic-directory=`): where the user ran the command. */
	final diagnosticDirectory:Null<String>;

	/**
	 * Keep the append-only function, symbol and stable-id history across requests so a running module can be
	 * patched (`haxeon run --watch` of an app it patches). Without it every compile assembles from scratch and its bytes are a
	 * function of the source alone, whatever the session compiled before.
	 */
	final live:Bool;

	/**
	 * Type the program and report its diagnostics without generating or writing anything (`--no-output`, Haxe's name): what
	 * `haxeon check` asks for. `output` is not written.
	 */
	final noOutput:Bool;

	/**
	 * Where `output` is published when the compile server stages it under a temporary name. A live session that starts
	 * without history resumes the module published there, not the staged copy.
	 */
	final ?publishedOutput:String;

	/**
	 * An identity state (`Compiler.exportIdentityState`, an Android `.hcs`) to compile against instead of the session's own
	 * history: the module a device runs, so the result patches or reloads that module. Requires `live`.
	 */
	final ?baseline:String;

	/** Where to write the identity state after the module is published: the baseline a later `baseline` request starts from. */
	final ?baselineOutput:String;

	/**
	 * The query store (ADR 0025) a new session loads, and the session writes after a build, so a compiler that starts again
	 * builds on the work of the one before. A store keeps the session (`CompileOptions.keepSession`).
	 */
	final queryStore:QueryStoreMode;

	/**
	 * Optional content-addressed compilation unit cache directory (`--unit-cache=`, ADR 0005 Migration Step 2):
	 * caches compiled stdlib/package unit artifacts (`.hxcu`) across cold sessions.
	 */
	final ?unitCache:String;

	/**
	 * Optional standalone compilation unit name (`--compile-unit=`, ADR 0005 Migration Step 4):
	 * compiles the unit's modules, captures and stores its `.hxcu` artifact into `unitCache`,
	 * and exits without linking or emitting a backend binary.
	 */
	final ?compileUnit:String;

	/**
	 * Optional stamp file path (`--unit-stamp=`) written by `--compile-unit` with the resolved `.hxcu`
	 * path on success, for downstream DAG actions to pass via `--unit-input=`.
	 */
	final ?unitStamp:String;

	/**
	 * Pre-resolved `.hxcu` or `--unit-stamp` file paths (`--unit-input=`) produced by upstream
	 * `CompilationUnit` DAG actions so the link step can seed directly without re-scanning dependency roots.
	 */
	final ?unitInputs:Array<String>;

	final exports:Array<String>;
	final ffiHeader:Null<String>;
	final ffiLibrary:Null<String>;
	final ffiInterfaces:Array<String>;
	final ffiProjections:Array<String>;

	/**
	 * The packages that declare FFI files (`--ffi-owner=NAME=PATH`), which may lie outside the package's directory: only the units
	 * of such a package and of what depends on it are keyed by the file. A file with no owner here belongs to the package whose
	 * directory holds it.
	 */
	final ?ffiOwners:Array<PackageSourceRoot>;
	final roots:Array<String>;

	/**
	 * The standard library (`--stdlib=`, default `stdlib` in the working directory, where the checkout's scripts and tools run):
	 * the CLI names its SDK's (`project.Sdk.stdlib`), so a compile does not depend on where it runs.
	 */
	final stdlib:String;
	final packageRoots:Array<PackageSourceRoot>;

	/**
	 * The roots among `roots` and `packageRoots` that hold a dependency's sources (`--dependency-root=`): package code, of which a
	 * kept session keeps only what other code and the output need (`ModuleState.packageCode`).
	 */
	final dependencyRoots:Array<String>;

	/**
	 * What of the dependency packages a build compiles, each as its own compilation unit, is typed whole (`--check-root=`): a
	 * source root, or one source file of a package that lists its sources. A check (`--no-output`) types them with the entry so
	 * that it reports what the build would, not only what the entry reaches; without an entry they are those of the package
	 * being checked, a library, and its modules are the whole program. A `--compile-unit` request takes them as its unit's
	 * modules.
	 */
	final checkRoots:Array<String>;

	final paths:Array<String>;
}
