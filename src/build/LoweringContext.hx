package build;

import build.BuildEnvironment;
import build.native.NativeCMakeProvider.CMakeTree;
import platform.TargetLayout;
import project.ResolvedProject;
import project.Sdk;

/** What a check describes, and where it writes the API model (`haxeon doc`). */
typedef ApiDescription = {
	/** Where the API model (docs/design/API_MODEL.md) is written. */
	final output:String;

	/** Whether the standard library is described, each of its modules, instead of the root package (`--standard-library`). */
	final standardLibrary:Bool;

	/**
	 * Takes the compile's arguments in place of running it, for one compiler to describe many projects (`haxeon doc --workspace`);
	 * null runs it.
	 */
	final ?collect:(command:String, sources:build.AotCompiler.SourcesDigest, arguments:Array<String>) -> Void;
}

/** What a lowering is given beside its environment, each left out for its default (`LoweringContext`). */
typedef LoweringOptions = {
	final ?cmakePreset:String;
	final ?vmOnly:Bool;
	final ?project:ResolvedProject;
	final ?output:String;
	final ?compilerHome:String;
	final ?extraDefines:Array<String>;
	final ?warnings:Array<compiler.WarningRule>;
	final ?warningsAsErrors:Bool;
	final ?buildCache:String;
	final ?unitCache:String;
	final ?compilerProfilePort:Int;
	final ?selfHosted:Bool;
	final ?sharedNative:Bool;
	final ?sharedCMakeDependencies:Map<String, Array<CMakeTree>>;
	final ?live:Bool;
	final ?session:BuildSession;
	final ?nativeCache:() -> Null<String>;
	final ?developmentMetadata:Bool;
	final ?nativeDebugInfo:Bool;
	final ?baseline:String;
	final ?reportStyle:compiler.core.ReportStyle;
	final ?checkOnly:Bool;
	final ?skipNative:Bool;
	final ?skipUnsupportedWasmNative:Bool;
	final ?scriptModule:String;
	final ?webHost:String;
	final ?webRunner:String;
	final ?nativesFromHost:Bool;
	final ?api:ApiDescription;
	final ?lint:build.execution.CompilerClient.ServedLint;
	final ?wasmMemoryStats:Bool;
	final ?wasmGcAllocationCount:Bool;
}

/** Immutable inputs shared by all providers while lowering one build plan. */
class LoweringContext {
	public final environment:BuildEnvironment;
	public final layout:TargetLayout;
	public final cmakePreset:String;

	/** Whether the native runtime build makes the VM alone (`haxeon-vm`), not the programs it runs too. */
	public final vmOnly:Bool;

	public final project:Null<ResolvedProject>;
	public final output:Null<String>;
	/** Haxeon's home, the SDK the build uses (`Sdk`); by default the one the checkout being built stages. */
	public final compilerHome:String;
	public final extraDefines:Array<String>;

	/** The command line's warning rules (`haxeon build -W`), applied after the packages' own (`CompilerInputs.warnings`). */
	public final warnings:Array<compiler.WarningRule>;

	/** Fail on any emitted warning (`--warnings-as-errors`). */
	public final warningsAsErrors:Bool;

	/** Build cache directory or `"off"` (`CompilerClient.withQueryStore`); null uses the shared user cache default. */
	public final buildCache:Null<String>;

	/** Compilation unit cache directory or `"off"` (`CompilerClient.withQueryStore`); null uses the shared user cache default. */
	public final unitCache:Null<String>;

	/** The loopback port the compile worker serves a profiler on (`haxeon build --compiler-profile-port`); null for none. */
	public final compilerProfilePort:Null<Int>;

	public final selfHosted:Bool;

	/** Module metadata policy, independent of native optimization and debug information. */
	public final developmentMetadata:Bool;

	/** An optimized-debug build (`BuildModes.OPTIMIZED_DEBUG`): a release build ahead of time with full debug information. */
	public final nativeDebugInfo:Bool;

	/** Lower CMake packages onto workspace-wide trees keyed by (source, target) instead of per package. */
	public final sharedNative:Bool;

	/**
	 * Canonical dependency trees per shared `(source, target)` identity, computed across all workspace projects before
	 * per-project lowering so every package sharing a tree emits the same `CMAKE_PREFIX_PATH` and action dependencies.
	 */
	public final sharedCMakeDependencies:Null<Map<String, Array<CMakeTree>>>;

	/**
	 * Directory of the CMake trees that project builds share (NativeCache), or null when each project builds its own. It is
	 * found when a CMake package first asks: finding it runs CMake, which a project without such a package need not have.
	 */
	public var nativeCache(get, never):Null<String>;

	var findNativeCache:Null<() -> Null<String>>;
	var foundNativeCache:Null<String> = null;

	/**
	 * Build for a live session (`haxeon run --watch` of an app the live host runs, `build --compiler-only --patchable`): the
	 * compiler keeps the history patches address the running module by.
	 */
	public final live:Bool;

	/**
	 * The identity state an Android edit compiles against (the `.hcs` of the module the device runs), or null for a build. The
	 * module is then a patch or a reload of that one.
	 */
	public final baseline:Null<String>;

	/** What a watching process keeps between rebuilds; null for one-shot builds. */
	public final session:Null<BuildSession>;

	/** How the compiler reports (`--verbosity=`, diagnostics): given when the compile runs, so it never enters the action's fingerprint. */
	public final reportStyle:compiler.core.ReportStyle;

	/** Type the program without writing a module (`BuildScope.Check`): the compile is a `--no-output` request with no outputs. */
	public final checkOnly:Bool;
	public final skipNative:Bool;

	/** Skip host-only `[native]` blocks whose `native.targets` do not include the Wasm build target. */
	public final skipUnsupportedWasmNative:Bool;

	public final scriptModule:Null<String>;

	public final webHost:Null<String>;

	/** The host the module runs in gives the native libraries, so no package's are built (`ProjectBuild`). */
	public final nativesFromHost:Bool;

	/** What a check also describes, and where it writes that (`haxeon doc`); null for none. */
	public final api:Null<ApiDescription>;

	/** The typed lint a check's compile server runs in place of the check (`haxeon lint`, `CompilerClient.lint`); null for none. */
	public final lint:Null<build.execution.CompilerClient.ServedLint>;

	/** The app's web runner directory, whose `exports.txt` names the functions its page calls; null for none. */
	public final webRunner:Null<String>;

	/** A wasm32 module exports its allocator's statistics (`haxeon build --wasm-memory-stats`). */
	public final wasmMemoryStats:Bool;

	/** A wasm-gc module counts its allocations and exports the count (`haxeon build --wasm-gc-allocation-count`). */
	public final wasmGcAllocationCount:Bool;

	/** The digest of the compiler's sources this lowering's compile actions share, so the trees are checked once for them. */
	public var sourcesDigest:Null<build.AotCompiler.SourcesDigest> = null;

	public function new(environment:BuildEnvironment, ?options:LoweringOptions) {
		var given:LoweringOptions = options == null ? {} : options;
		this.environment = environment;
		this.layout = new TargetLayout(environment);
		this.cmakePreset = given.cmakePreset == null ? '${environment.profile}' : given.cmakePreset;
		this.vmOnly = given.vmOnly == true;
		this.project = given.project;
		this.output = given.output;
		this.compilerHome = given.compilerHome == null
			? Sdk.ofCheckout(environment.projectRoot) : given.compilerHome;
		this.extraDefines = given.extraDefines == null ? [] : given.extraDefines.copy();
		this.warnings = given.warnings == null ? [] : given.warnings.copy();
		this.warningsAsErrors = given.warningsAsErrors == true;
		this.buildCache = given.buildCache;
		this.unitCache = given.unitCache;
		this.compilerProfilePort = given.compilerProfilePort;
		this.selfHosted = given.selfHosted == true;
		this.sharedNative = given.sharedNative == true;
		this.sharedCMakeDependencies = given.sharedCMakeDependencies;
		this.live = given.live == true;
		this.session = given.session;
		this.findNativeCache = given.nativeCache;
		this.developmentMetadata = given.developmentMetadata != false;
		this.nativeDebugInfo = !developmentMetadata && given.nativeDebugInfo == true;
		this.baseline = given.baseline;
		this.reportStyle = given.reportStyle == null ? compiler.core.ReportStyle.DEFAULT : given.reportStyle;
		this.checkOnly = given.checkOnly == true;
		this.skipNative = given.skipNative == true;
		this.skipUnsupportedWasmNative = given.skipUnsupportedWasmNative == true;
		this.scriptModule = given.scriptModule;
		this.webHost = given.webHost;
		this.webRunner = given.webRunner;
		this.nativesFromHost = given.webHost != null || given.nativesFromHost == true;
		this.api = given.api;
		this.lint = given.lint;
		this.wasmMemoryStats = given.wasmMemoryStats == true;
		this.wasmGcAllocationCount = given.wasmGcAllocationCount == true;
	}
	function get_nativeCache():Null<String> {
		var find = findNativeCache;
		if (find != null) {
			findNativeCache = null;
			foundNativeCache = find();
		}
		return foundNativeCache;
	}

}
