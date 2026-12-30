package compiler;

import compiler.NullSafetyRule.NullSafetyMode;
import compiler.SourcePackages.SourcePackage;
import compiler.WarningRule.WarningLevel;
import compiler.core.Paths;
import runtime.NumberText;
import std.process.Environment;

/** The options a request sets, each left out for its default. */
typedef CompileOptionsInit = {
	final ?inlining:Bool;
	final ?loadStoreForwarding:Bool;
	final ?strengthReduction:Bool;
	final ?checkReuse:Bool;
	final ?shiftStoreIds:Bool;
	final ?wasmLegacyExceptions:Bool;
	final ?wasmHostStacks:Bool;
	final ?reverseTypingOrder:Bool;
	final ?parseThreads:Int;
	final ?keepSession:Bool;
	final ?keepIr:Bool;
	final ?verifyIr:Bool;
	final ?checkIrBody:Bool;
	final ?phaseCollections:Bool;
	final ?irCensus:Bool;
	final ?inlineAllocation:Bool;
	final ?requireDocumentation:Bool;
	final ?lambdaTrailingValues:Bool;
	final ?nullSafety:Array<NullSafetyRule>;
	final ?warnings:Array<WarningRule>;
	final ?warningsAsErrors:Bool;
	final ?escapingClosures:Array<String>;
	final ?sourcePackages:Array<SourcePackage>;
	final ?scriptModule:String;
	final ?compatHaxe:Bool;
}

/**
 * What a compile does beyond its sources and target: its optimization passes and its self-checks. Each request states them
 * (`--no-inline`, `--check-reuse`, ...; see `CompilerArguments`), and nothing reads them from the environment or keeps them
 * in a static, so one compile server serves any mix of them and a cached result names the options it was made with.
 */
class CompileOptions {
	/** Inline small functions into their callers (`IrInliner`). */
	public final inlining:Bool;

	/** Forward a value stored to a field or element to the loads that read it back (`IrLoadStoreForwarding`). */
	public final loadStoreForwarding:Bool;

	/** Replace costly arithmetic by cheaper equivalent operations (`IrStrengthReduction`). */
	public final strengthReduction:Bool;

	/**
	 * Check every reuse (cached IR and lowerings, links, modules, memoized inlining and verification, the early prune) against
	 * what a fresh build makes, and fail on a difference. Slow; for the test suites.
	 */
	public final checkReuse:Bool;

	/**
	 * Load a query store with every identity table numbered otherwise than the process that wrote it numbered it (ADR 0025, the
	 * shifted load): an id one process gave that the store holds then names another entry, and the restart's checks fail. A
	 * fresh process numbers its tables as the writer did, which hides such an id. For the test suites.
	 */
	public final shiftStoreIds:Bool;

	/** Emit Wasm exception handling in the legacy try/catch encoding, for hosts without the standard one. */
	public final wasmLegacyExceptions:Bool;

	/**
	 * Name the call stack of each exception a Wasm guest makes through its host (`haxeon_host.stack_capture`), so
	 * `Exception.stack` has frames and an uncaught exception is reported with them. Without it the module imports nothing
	 * for stacks, and they are empty.
	 */
	public final wasmHostStacks:Bool;

	/**
	 * Type the program's function bodies and field initializers in reverse declaration order, and lower its functions to IR in
	 * reverse order. Output must not change: a body's typing and a function's IR may depend only on the program and the body,
	 * never on which were typed or lowered before it (ADR 0036). For the tests that check so.
	 */
	public final reverseTypingOrder:Bool;

	/**
	 * Threads that parse the modules ahead of the graph walk (`ModuleAnalyzer.prefetchParses`). 1, the default, parses each module
	 * as the walk reaches it. Changes no output, so `key` leaves it out.
	 */
	public final parseThreads:Int;

	/**
	 * Keep what a next build in the same session would reuse: the modules' syntax trees, typed and IR bodies, the pipeline
	 * snapshot, the caches. Off for a process that compiles once (`CompilerMain`), which releases them before the backend and so
	 * peaks lower. Changes no output, so `key` leaves it out.
	 */
	public final keepSession:Bool;

	/**
	 * Keep the final program's IR in the result once the backend has made its module: what `--ir-output` writes, and what tools and
	 * tests read. A compile that keeps no session keeps none unless asked (`--keep-ir`, implied by `--ir-output`): its HashLink
	 * backend lets each function's IR go once it is lowered, so its blocks hold the next functions' code instead of new pages. A
	 * session keeps its IR anyway. Changes no output, so `key` leaves it out.
	 */
	public final keepIr:Bool;

	/**
	 * Check the final IR before lowering (`IrVerifier`). On by default and in tests; a release build turns it off (`CompilerArguments`), since a valid compiler only ever makes valid IR.
	 * A cached result names it, so a checked build never reuses an unchecked one.
	 */
	public final verifyIr:Bool;

	/**
	 * Check the layout of every body the verifier checks (`IrBody.layoutDifference`: row links, block ends, defining rows);
	 * implies `verifyIr`. Off by default: it walks every row again.
	 */
	public final checkIrBody:Bool;

	/**
	 * Collect at the end of each of the compile's phases (`PhaseCollections`), so the peak is the live data at a boundary plus a
	 * phase's allocation, not wherever the byte trigger happens to fire. On by default for a compile that keeps no session; a
	 * session's process keeps the byte trigger alone. Changes no output, so `key` leaves it out.
	 */
	public final phaseCollections:Bool;

	/** Emit IR/backend opportunity and size census to stderr (`--ir-census`). Changes no output, so `key` leaves it out. */
	public final irCensus:Bool;

	/**
	 * Allocate objects in a `--target=hlc` build's C from the thread's allocation buffer inline, as the JIT does on Linux.
	 * Off by default: the C build allocates through `hl_alloc_obj` unless asked.
	 */
	public final inlineAllocation:Bool;

	/**
	 * Fail a check of the sources an API model describes (`--api-source`) when one of their public declarations has no doc comment
	 * (`DocumentationCoverage`): what a package's `package.documentation = "required"` becomes. It changes what a compile reports,
	 * so `key` keeps it.
	 */
	public final requireDocumentation:Bool;

	/**
	 * Record each lambda whose block ends in an expression, and whether an arrow would mean the same there
	 * (`TypedProgram.lambdaTrailingValues`), for `haxeon lint --fix` (`lint.TypedLint`): `--lambda-trailing-values`. The
	 * typer types a lambda once per call it is tried at, so a compile that asks for nothing records none. It changes what an
	 * analysis gives, so `key` keeps it.
	 */
	public final lambdaTrailingValues:Bool;

	/**
	 * The null-safety rules of the compile (`--null-safety=MODE[:PATH[:shallow]]`): what Haxe's `--macro nullSafety(...)` states,
	 * and what a project's `nullSafety` setting becomes. Empty by default, where strict null safety is on for every module.
	 * They change what a compile reports, so `key` keeps them.
	 */
	public final nullSafety:Array<NullSafetyRule>;

	/**
	 * The warning rules of the compile (`--warning=NAME=LEVEL[:PATH]`): what a project's `warnings` setting and the command line's
	 * `-W` become. Empty by default, so every warning is reported as one. They change only how warnings are reported, never what
	 * a compile makes, so `key` leaves them out (`Compiler.warnings` applies them).
	 */
	public final warnings:Array<WarningRule>;

	/**
	 * Fail the compile when any non-suppressed warning is emitted (`--warnings-as-errors`). Like `warnings`, it changes only how
	 * warnings are reported, never what a compile makes, so `key` and `baseKey` leave it out.
	 */
	public final warningsAsErrors:Bool;

	/**
	 * The source roots whose modules' function-typed parameters may be kept past the call unless they say otherwise
	 * (`--escaping-closures=DIRECTORY`, ADR 0015), and the empty directory for every module. A build passes the roots of each
	 * package whose `closureParameters` is `"escaping"`, a project's default. Elsewhere, and always in the standard library, a
	 * function-typed parameter is borrowed unless marked `@:escaping`. They change how declarations are read, so `key` keeps
	 * them.
	 */
	public final escapingClosures:Array<String>;

	/**
	 * `escapingClosures` absolute, each with a trailing slash. Made once, and only read, since modules may be parsed on several
	 * threads (`parseThreads`).
	 */
	final escapingRoots:Array<String>;

	/**
	 * The packages the sources belong to (`--source-package=NAME=DIRECTORY`), which decide where an `internal` declaration may
	 * be used and how the API model gives each source. A build states every package of its project. They change what a compile
	 * reports, so `key` keeps them.
	 */
	public final sourcePackages:Array<SourcePackage>;

	/** The single module compiled with script grammar, when invoked as a script. */
	public final scriptModule:Null<String>;

	/**
	 * Whether legacy Haxe 4 compatibility APIs (`haxe.*`, `sys.*`, ADR 0047) are enabled (`--compat=haxe`).
	 * Disabled by default for Haxeon projects; included in `key()` and `baseKey()` so sessions, query stores,
	 * and `.hxcu` compilation unit caches stay sound.
	 */
	public final compatHaxe:Bool;

	public function new(?init:CompileOptionsInit) {
		scriptModule = init == null ? null : init.scriptModule;
		compatHaxe = init != null && init.compatHaxe == true;
		inlining = init == null || init.inlining != false;
		loadStoreForwarding = init == null || init.loadStoreForwarding != false;
		strengthReduction = init == null || init.strengthReduction != false;
		checkReuse = init != null && init.checkReuse == true;
		shiftStoreIds = init != null && init.shiftStoreIds == true;
		wasmLegacyExceptions = init != null && init.wasmLegacyExceptions == true;
		wasmHostStacks = init != null && init.wasmHostStacks == true;
		reverseTypingOrder = init != null && init.reverseTypingOrder == true;
		final rawParseThreads = init == null ? null : init.parseThreads;
		parseThreads = rawParseThreads == null || rawParseThreads < 1 ? 1 : rawParseThreads;
		keepSession = init == null || init.keepSession != false;
		keepIr = keepSession || (init != null && init.keepIr == true);
		checkIrBody = init != null && init.checkIrBody == true;
		verifyIr = checkIrBody || (init == null || init.verifyIr != false);
		final rawPhaseCollections = init == null ? null : init.phaseCollections;
		phaseCollections = rawPhaseCollections == null ? !keepSession : rawPhaseCollections;
		irCensus = init != null && init.irCensus == true;
		inlineAllocation = init != null && init.inlineAllocation == true;
		requireDocumentation = init != null && init.requireDocumentation == true;
		lambdaTrailingValues = init != null && init.lambdaTrailingValues == true;
		final rawNullSafety = init == null ? null : init.nullSafety;
		nullSafety = rawNullSafety == null ? [] : rawNullSafety;
		final rawWarnings = init == null ? null : init.warnings;
		warnings = rawWarnings == null ? [] : rawWarnings;
		warningsAsErrors = init != null && init.warningsAsErrors == true;
		final rawEscapingClosures = init == null ? null : init.escapingClosures;
		escapingClosures = rawEscapingClosures == null ? [] : rawEscapingClosures;
		escapingRoots = [
			for (directory in escapingClosures)
				if (directory != "") Paths.addTrailingSlash(SourcePackages.absolute(directory))
		];
		final rawSourcePackages = init == null ? null : init.sourcePackages;
		sourcePackages = rawSourcePackages == null ? [] : rawSourcePackages;
	}

	/** These options with `inlining` set, the others kept. */
	public function withInlining(value:Bool):CompileOptions
		return copy(value, nullSafety, warnings, sourcePackages, lambdaTrailingValues);

	/** These options with the null-safety rules `rules`, the others kept: what a language server takes from the project. */
	public function withNullSafety(rules:Array<NullSafetyRule>):CompileOptions
		return copy(inlining, rules, warnings, sourcePackages, lambdaTrailingValues);

	/** These options with the warning rules `rules`, the others kept: what a language server takes from the project. */
	public function withWarnings(rules:Array<WarningRule>):CompileOptions
		return copy(inlining, nullSafety, rules, sourcePackages, lambdaTrailingValues);

	/** These options with `warningsAsErrors` set, the others kept. */
	public function withWarningsAsErrors(value:Bool):CompileOptions
		return copy(inlining, nullSafety, warnings, sourcePackages, lambdaTrailingValues, null, null, value);

	/** These options with the escaping-closure roots `directories`, the others kept: what a language server takes from the project. */
	public function withEscapingClosures(directories:Array<String>):CompileOptions
		return copy(inlining, nullSafety, warnings, sourcePackages, lambdaTrailingValues, directories);

	/**
	 * Whether the module read from `sourcePath` lets its function-typed parameters escape unless it says otherwise
	 * (`escapingClosures`): one of them holds it. A standard library module never does: its callers rely on its parameters
	 * not being kept.
	 */
	public function escapesByDefault(sourcePath:String, standardLibrary:Bool):Bool {
		if (standardLibrary || escapingClosures.length == 0)
			return false;
		if (escapingClosures.indexOf("") >= 0)
			return true;
		var full = SourcePackages.absolute(sourcePath);
		for (root in escapingRoots)
			if (full.startsWith(root))
				return true;
		return false;
	}

	/** These options with the packages `packages`, the others kept: what a language server takes from the project. */
	public function withSourcePackages(packages:Array<SourcePackage>):CompileOptions
		return copy(inlining, nullSafety, warnings, packages, lambdaTrailingValues);

	/** These options with `lambdaTrailingValues` set, the others kept: what the typed lint's language service asks for. */
	public function withLambdaTrailingValues(value:Bool):CompileOptions
		return copy(inlining, nullSafety, warnings, sourcePackages, value);

	/** These options with `compatHaxe` set, the others kept: what the language server takes from the project. */
	public function withCompatHaxe(value:Bool):CompileOptions
		return copy(inlining, nullSafety, warnings, sourcePackages, lambdaTrailingValues, null, value);

	/** These options without `checkReuse`, the others kept: what `NoGcCheck` lowers a program with, after its analysis. */
	public function withoutReuseChecks():CompileOptions
		return copy(inlining, nullSafety, warnings, sourcePackages, lambdaTrailingValues, null, null, null, false);

	function copy(inlining:Bool, nullSafety:Array<NullSafetyRule>, warnings:Array<WarningRule>,
			sourcePackages:Array<SourcePackage>, lambdaTrailingValues:Bool,
			?escapingClosures:Array<String>, ?compatHaxe:Bool, ?warningsAsErrors:Bool,
			?checkReuse:Bool):CompileOptions
		return new CompileOptions({
			inlining: inlining,
			loadStoreForwarding: loadStoreForwarding,
			strengthReduction: strengthReduction,
			checkReuse: checkReuse ?? this.checkReuse,
			shiftStoreIds: shiftStoreIds,
			wasmLegacyExceptions: wasmLegacyExceptions,
			wasmHostStacks: wasmHostStacks,
			reverseTypingOrder: reverseTypingOrder,
			parseThreads: parseThreads,
			keepSession: keepSession,
			keepIr: keepIr,
			verifyIr: verifyIr,
			checkIrBody: checkIrBody,
			phaseCollections: phaseCollections,
			irCensus: irCensus,
			inlineAllocation: inlineAllocation,
			requireDocumentation: requireDocumentation,
			lambdaTrailingValues: lambdaTrailingValues,
			nullSafety: nullSafety,
			warnings: warnings,
			warningsAsErrors: warningsAsErrors ?? this.warningsAsErrors,
			escapingClosures: escapingClosures ?? this.escapingClosures,
			sourcePackages: sourcePackages,
			scriptModule: scriptModule,
			compatHaxe: compatHaxe ?? this.compatHaxe
		});

	/** The command-line flags that state these options, the defaults left out; `CompilerArguments` reads them back. */
	public function arguments():Array<String> {
		var flags:Array<String> = [];
		if (!inlining)
			flags.push("--no-inline");
		if (!loadStoreForwarding)
			flags.push("--no-load-store-forwarding");
		if (!strengthReduction)
			flags.push("--no-strength-reduction");
		if (checkReuse)
			flags.push(CHECK_REUSE);
		if (shiftStoreIds)
			flags.push(SHIFT_STORE_IDS);
		if (wasmLegacyExceptions)
			flags.push("--wasm-legacy-exceptions");
		if (wasmHostStacks)
			flags.push(WASM_HOST_STACKS);
		if (reverseTypingOrder)
			flags.push("--reverse-typing-order");
		if (parseThreads > 1)
			flags.push(PARSE_THREADS + parseThreads);
		if (!keepSession)
			flags.push(NO_KEEP_SESSION);
		if (keepIr && !keepSession)
			flags.push(KEEP_IR);
		if (!verifyIr)
			flags.push(NO_VERIFY_IR);
		if (checkIrBody)
			flags.push(CHECK_IR_BODY);
		if (phaseCollections && keepSession)
			flags.push(PHASE_COLLECTIONS);
		if (!phaseCollections && !keepSession)
			flags.push(NO_PHASE_COLLECTIONS);
		if (irCensus)
			flags.push(IR_CENSUS);
		if (inlineAllocation)
			flags.push(INLINE_ALLOCATION);
		if (requireDocumentation)
			flags.push(REQUIRE_DOCS);
		if (lambdaTrailingValues)
			flags.push(LAMBDA_TRAILING_VALUES);
		if (scriptModule != null)
			flags.push(SCRIPT_MODULE + scriptModule);
		if (compatHaxe)
			flags.push(COMPAT_HAXE);
		for (rule in nullSafety)
			flags.push(NULL_SAFETY + rule.argument());
		for (rule in warnings)
			flags.push(WARNING + rule.argument());
		if (warningsAsErrors)
			flags.push(WARNINGS_AS_ERRORS);
		for (directory in escapingClosures)
			flags.push(ESCAPING_CLOSURES + directory);
		for (entry in sourcePackages) {
			flags.push(SOURCE_PACKAGE + entry.argument());
			for (friend in entry.friends)
				flags.push(PACKAGE_FRIEND + entry.name + "=" + friend);
			if (entry.compatHaxe)
				flags.push(PACKAGE_COMPAT_HAXE + entry.name);
		}
		return flags;
	}

	public static inline final SCRIPT_MODULE = "--script-module=";

	/** Enables legacy Haxe 4 compatibility APIs (`compatHaxe`, ADR 0047). */
	public static inline final COMPAT_HAXE = "--compat=haxe";

	/** Disables legacy Haxe 4 compatibility APIs (`compatHaxe`, ADR 0047). */
	public static inline final NO_COMPAT_HAXE = "--no-compat=haxe";

	static inline final COMPAT_PREFIX = "--compat=";
	static inline final NO_COMPAT_PREFIX = "--no-compat=";

	static inline final PARSE_THREADS = "--parse-threads=";

	/** Allocates objects inline in a `--target=hlc` build (`inlineAllocation`). */
	public static inline final INLINE_ALLOCATION = "--inline-allocation";

	/** `wasmHostStacks`. */
	public static inline final WASM_HOST_STACKS = "--wasm-host-stacks";

	/** Fails a check on an undocumented public declaration (`requireDocumentation`). */
	public static inline final REQUIRE_DOCS = "--require-docs";

	/** Records the lambdas whose block ends in an expression (`lambdaTrailingValues`). */
	public static inline final LAMBDA_TRAILING_VALUES = "--lambda-trailing-values";

	/** One null-safety rule (`nullSafety`). */
	public static inline final NULL_SAFETY = "--null-safety=";

	/** One warning rule (`warnings`). */
	public static inline final WARNING = "--warning=";

	/** Fails the compile when any non-suppressed warning is emitted (`warningsAsErrors`). */
	public static inline final WARNINGS_AS_ERRORS = "--warnings-as-errors";

	/** One source root whose modules' function-typed parameters escape by default (`escapingClosures`). */
	public static inline final ESCAPING_CLOSURES = "--escaping-closures=";

	/** One package and its directory (`sourcePackages`). */
	public static inline final SOURCE_PACKAGE = "--source-package=";

	/** A package that may use another's internal declarations (`SourcePackage.friends`): OWNER=FRIEND. */
	public static inline final PACKAGE_FRIEND = "--package-friend=";

	/** A package that declared `compat = ["haxe"]` (`SourcePackage.compatHaxe`): NAME. */
	public static inline final PACKAGE_COMPAT_HAXE = "--package-compat-haxe=";

	public static inline final NO_KEEP_SESSION = "--no-keep-session";

	/** Keeps the final IR in the result of a compile that keeps no session (`keepIr`). */
	public static inline final KEEP_IR = "--keep-ir";

	/** Makes every reused result again and fails the compile on a difference (`checkReuse`). */
	public static inline final CHECK_REUSE = "--check-reuse";

	/** Loads a query store with its identity tables numbered otherwise (`shiftStoreIds`). */
	public static inline final SHIFT_STORE_IDS = "--shift-store-ids";
	public static inline final NO_VERIFY_IR = "--no-verify-ir";

	/** Verifies the IR even where the build mode would not (`verifyIr`). */
	public static inline final VERIFY_IR = "--verify-ir";

	/** Checks the `IrBody` layout of every verified function (`checkIrBody`). */
	public static inline final CHECK_IR_BODY = "--check-ir-body";

	/** Collects at phase ends in a compile that keeps its session too (`phaseCollections`). */
	public static inline final PHASE_COLLECTIONS = "--phase-collections";

	/** Leaves collections to the byte trigger alone in a compile that keeps no session. */
	public static inline final NO_PHASE_COLLECTIONS = "--no-phase-collections";

	/** Emits the IR and backend opportunity/size census to stderr (`irCensus`). */
	public static inline final IR_CENSUS = "--ir-census";

	/**
	 * One spelling of the options that change what a compile makes, for a session's identity, a query store's and a cached result's
	 * key: their flags, or "" for the defaults. How many threads parse, the warning rules, the reuse checks (`checkReuse`, which
	 * fail a compile whose reused results differ from those made again, and change nothing it makes) and the shifted load
	 * (`shiftStoreIds`, which loads the store it is the key of) are left out.
	 */
	public function key():String
		return [
			for (flag in arguments())
				if (!flag.startsWith(PARSE_THREADS) && !flag.startsWith(WARNING)
				&& flag != WARNINGS_AS_ERRORS
				&& flag != NO_KEEP_SESSION && flag != KEEP_IR && flag != PHASE_COLLECTIONS
				&& flag != NO_PHASE_COLLECTIONS && flag != IR_CENSUS && flag != CHECK_REUSE
				&& flag != SHIFT_STORE_IDS) flag
		].join(" ");

	/**
	 * The part of `key` that applies to shared/stdlib modules loaded from a read-only `--query-store-base`: leaves out
	 * project-scoped source-package, friend, escaping-closure, and script-module flags so a prebuilt stdlib store matches
	 * projects with the same global compiler options.
	 */
	public function baseKey():String
		return [
			for (flag in arguments())
				if (!flag.startsWith(PARSE_THREADS) && !flag.startsWith(WARNING)
				&& flag != WARNINGS_AS_ERRORS
				&& !flag.startsWith(SOURCE_PACKAGE) && !flag.startsWith(PACKAGE_FRIEND)
				&& !flag.startsWith(PACKAGE_COMPAT_HAXE)
				&& !flag.startsWith(ESCAPING_CLOSURES) && !flag.startsWith(SCRIPT_MODULE)
				&& !isScopedNullSafety(flag)
				&& flag != NO_KEEP_SESSION && flag != KEEP_IR && flag != PHASE_COLLECTIONS
				&& flag != NO_PHASE_COLLECTIONS && flag != IR_CENSUS && flag != CHECK_REUSE
				&& flag != SHIFT_STORE_IDS) flag
		].join(" ");

	static function isScopedNullSafety(flag:String):Bool {
		if (!flag.startsWith(NULL_SAFETY))
			return false;
		var rule = NullSafetyRule.parse(flag.removePrefix(NULL_SAFETY));
		return rule != null && rule.path != "";
	}

	/** Whether `argument` is one of the flags `arguments` writes. */
	public static function isFlag(argument:String):Bool
		return switch argument {
			case "--no-inline", "--no-load-store-forwarding", "--no-strength-reduction",
				CHECK_REUSE, SHIFT_STORE_IDS,
				"--wasm-legacy-exceptions", "--reverse-typing-order": true;
			case NO_KEEP_SESSION, KEEP_IR, NO_VERIFY_IR, VERIFY_IR, CHECK_IR_BODY, PHASE_COLLECTIONS,
				NO_PHASE_COLLECTIONS, IR_CENSUS,
				INLINE_ALLOCATION, REQUIRE_DOCS, LAMBDA_TRAILING_VALUES, WASM_HOST_STACKS, WARNINGS_AS_ERRORS: true;
			default: argument.startsWith(PARSE_THREADS) || argument.startsWith(NULL_SAFETY)
				|| argument.startsWith(WARNING) || argument.startsWith(SOURCE_PACKAGE)
				|| argument.startsWith(PACKAGE_FRIEND)
				|| argument.startsWith(PACKAGE_COMPAT_HAXE)
				|| argument.startsWith(ESCAPING_CLOSURES)
				|| argument.startsWith(SCRIPT_MODULE)
				|| argument.startsWith(COMPAT_PREFIX)
				|| argument.startsWith(NO_COMPAT_PREFIX);
		};

	/** The options the flags among `arguments` state, the others left at their defaults. */
	public static function fromArguments(arguments:Array<String>):CompileOptions
		return new CompileOptions({
			inlining: arguments.indexOf("--no-inline") < 0,
			loadStoreForwarding: arguments.indexOf("--no-load-store-forwarding") < 0,
			strengthReduction: arguments.indexOf("--no-strength-reduction") < 0,
			checkReuse: arguments.indexOf(CHECK_REUSE) >= 0,
			shiftStoreIds: arguments.indexOf(SHIFT_STORE_IDS) >= 0,
			wasmLegacyExceptions: arguments.indexOf("--wasm-legacy-exceptions") >= 0,
			wasmHostStacks: arguments.indexOf(WASM_HOST_STACKS) >= 0,
			reverseTypingOrder: arguments.indexOf("--reverse-typing-order") >= 0,
			parseThreads: threadsFrom(arguments),
			keepSession: arguments.indexOf(NO_KEEP_SESSION) < 0,
			keepIr: arguments.indexOf(KEEP_IR) >= 0,
			verifyIr: arguments.indexOf(NO_VERIFY_IR) < 0 || arguments.indexOf(VERIFY_IR) >= 0,
			checkIrBody: arguments.indexOf(CHECK_IR_BODY) >= 0,
			phaseCollections: arguments.indexOf(PHASE_COLLECTIONS) >= 0 ? true : arguments.indexOf(NO_PHASE_COLLECTIONS)
				>= 0 ? false : null,
			irCensus: arguments.indexOf(IR_CENSUS) >= 0 || Environment.variable("HAXEON_IR_CENSUS") == "1",
			inlineAllocation: arguments.indexOf(INLINE_ALLOCATION) >= 0,
			requireDocumentation: arguments.indexOf(REQUIRE_DOCS) >= 0,
			lambdaTrailingValues: arguments.indexOf(LAMBDA_TRAILING_VALUES) >= 0,
			nullSafety: nullSafetyFrom(arguments),
			warnings: warningsFrom(arguments),
			warningsAsErrors: arguments.indexOf(WARNINGS_AS_ERRORS) >= 0,
			escapingClosures: escapingClosuresFrom(arguments),
			sourcePackages: sourcePackagesFrom(arguments),
			scriptModule: scriptModuleFrom(arguments),
			compatHaxe: compatHaxeFrom(arguments)
		});

	/** The packages of the `--source-package=` flags among `arguments`, in order. A malformed one is a usage error. */
	static function sourcePackagesFrom(arguments:Array<String>):Array<SourcePackage> {
		var packages:Array<SourcePackage> = [],
			friends:Map<String, Array<String>> = [],
			compatPackages:Map<String, Bool> = [];
		for (argument in arguments)
			if (argument.startsWith(SOURCE_PACKAGE)) {
				var value = argument.removePrefix(SOURCE_PACKAGE), entry = SourcePackage.parse(value);
				if (entry == null)
					throw new compiler.core.UsageError('Compiler option "$SOURCE_PACKAGE" takes NAME=DIRECTORY, not "$value"');
				packages.push(entry);
			} else if (argument.startsWith(PACKAGE_FRIEND)) {
				var value = argument.removePrefix(PACKAGE_FRIEND), pair = value.splitOnce("=");
				if (pair == null || pair.before.isEmpty() || pair.after.isEmpty())
					throw new compiler.core.UsageError('Compiler option "$PACKAGE_FRIEND" takes OWNER=FRIEND, not "$value"');
				var owner = pair.before;
				var list = friends.get(owner);
				if (list == null) {
					list = [];
					friends.set(owner, list);
				}
				list.push(pair.after);
			} else if (argument.startsWith(PACKAGE_COMPAT_HAXE)) {
				var name = argument.removePrefix(PACKAGE_COMPAT_HAXE);
				if (name.isEmpty())
					throw new compiler.core.UsageError('Compiler option "$PACKAGE_COMPAT_HAXE" takes NAME, not "$name"');
				compatPackages.set(name, true);
			}
		return [for (entry in packages) {
			final entryFriends = friends.get(entry.name);
			final entryCompat = compatPackages.exists(entry.name);
			entryFriends != null || entryCompat
				? new SourcePackage(entry.name, entry.root, entryFriends, entryCompat) : entry;
		}];
	}

	static function scriptModuleFrom(arguments:Array<String>):Null<String> {
		for (argument in arguments)
			if (argument.startsWith(SCRIPT_MODULE))
				return argument.removePrefix(SCRIPT_MODULE);
		return null;
	}

	/** Whether `--compat=haxe` is enabled among `arguments` (last `--compat=` / `--no-compat=` wins). */
	static function compatHaxeFrom(arguments:Array<String>):Bool {
		var enabled = false;
		for (argument in arguments) {
			if (argument.startsWith(COMPAT_PREFIX)) {
				var value = argument.removePrefix(COMPAT_PREFIX);
				if (value != "haxe")
					throw new compiler.core.UsageError('Compiler option "$COMPAT_PREFIX" takes haxe, not "$value"');
				enabled = true;
			} else if (argument.startsWith(NO_COMPAT_PREFIX)) {
				var value = argument.removePrefix(NO_COMPAT_PREFIX);
				if (value != "haxe")
					throw new compiler.core.UsageError('Compiler option "$NO_COMPAT_PREFIX" takes haxe, not "$value"');
				enabled = false;
			}
		}
		return enabled;
	}

	/** The rules of the `--null-safety=` flags among `arguments`, in order. A malformed one is a usage error. */
	static function nullSafetyFrom(arguments:Array<String>):Array<NullSafetyRule> {
		var rules:Array<NullSafetyRule> = [];
		for (argument in arguments)
			if (argument.startsWith(NULL_SAFETY)) {
				var value = argument.removePrefix(NULL_SAFETY), rule = NullSafetyRule.parse(value);
				if (rule == null)
					throw new compiler.core.UsageError('Compiler option "$NULL_SAFETY" takes MODE, MODE:PATH or MODE:PATH:shallow, '
						+ 'MODE one of ${NullSafetyMode.NAMES.join(", ")}, not "$value"');
				rules.push(rule);
			}
		return rules;
	}

	/** The rules of the `--warning=` flags among `arguments`, in order. A malformed one is a usage error. */
	static function warningsFrom(arguments:Array<String>):Array<WarningRule> {
		var rules:Array<WarningRule> = [];
		for (argument in arguments)
			if (argument.startsWith(WARNING)) {
				var value = argument.removePrefix(WARNING), rule = WarningRule.parse(value);
				if (rule == null)
					throw new compiler.core.UsageError('Compiler option "$WARNING" takes NAME=LEVEL or NAME=LEVEL:PATH, NAME one of '
						+ '${WarningRule.NAMES.join(", ")} and LEVEL one of ${WarningLevel.NAMES.join(", ")}, not "$value"');
				rules.push(rule);
			}
		return rules;
	}

	/** The directories of the `--escaping-closures=` flags among `arguments`, in order. */
	static function escapingClosuresFrom(arguments:Array<String>):Array<String>
		return [
			for (argument in arguments)
				if (argument.startsWith(ESCAPING_CLOSURES)) argument.removePrefix(ESCAPING_CLOSURES)
		];

	/** The value of the last `--parse-threads=N` among `arguments`, or 1. */
	static function threadsFrom(arguments:Array<String>):Int {
		var threads = 1;
		for (argument in arguments)
			if (argument.startsWith(PARSE_THREADS)) {
				var value = NumberText.parseIntPrefix(argument.removePrefix(PARSE_THREADS));
				if (value != null && value > 0)
					threads = value;
			}
		return threads;
	}
}
