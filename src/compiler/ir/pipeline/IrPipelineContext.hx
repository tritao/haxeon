package compiler.ir.pipeline;

import compiler.ir.Ir.IrClassIdState;
import compiler.ir.Ir.IrObject;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrPassScratch;
import compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.reuse.IrStageMemos;

/**
 * What the stages of one `IrPipeline` run read besides the program: the target, the program tables and caches the passes take, and
 * the check-mode state. One per run; the stage lists themselves hold no build state.
 */
class IrPipelineContext {
	/** Immutable descriptor of the target's profile, value lanes, pointer width, and pipeline capabilities. */
	public final capabilities:TargetCapabilities;

	public final profile:TargetProfile;

	/** The value-array lane layout of the target; null when the build has none (`IrProgramAssembler.generate`). */
	public final laneTarget:Null<IrValueLaneTarget>;

	// Assembly (`IrPipeline.assembly`).
	public var entryPoint:Null<String> = null;
	public var staticInitializers:Array<IrFunction> = [];
	public var exportedFunctions:Null<Array<String>> = null;
	public var canonicalObjects:Null<Array<IrObject>> = null;

	/** The session's memos of the stages (`IrStageMemos`); null in a compile that keeps no session. */
	public var stageMemos:Null<IrStageMemos> = null;

	/**
	 * The class ids (`IrClassIds`): the session's before the build, then the assignment the `class-ids` stage gives the assembled
	 * program's classes, which the interface dispatch entries read (`IrInterfaceDispatch`). Null in a cold build until that stage.
	 */
	public var classIds:Null<IrClassIdState> = null;

	/** The roots of the early prune: the entry function, the static initializers and the exported functions. */
	public var pruneRoots:Array<String> = [];

	/** Whether the build is a live session's, which patches and reloads a running program (assembly and target lowering). */
	public var livePatching:Bool = false;

	// Target lowering (`IrPipeline.target`).
	public var developmentMetadata:Bool = false;

	/** The build's sources, for what reports positions in them (`SourceAnchors`). */
	public var sources = new compiler.core.SourceAnchor.SourceAnchors([]);

	public var reflectable:Null<Array<String>> = null;
	public var instrumentScope:Null<IrInstrumentationScope> = null;

	/** The tables the passes over bodies before the inliner reuse. */
	public final passScratch = new IrPassScratch();

	/** The compile's passes and self-checks (`CompileOptions`): with `checkReuse`, the memoized verification is followed by a full one. */
	public var options = new compiler.CompileOptions();

	/** The object table scalar replacement reads, taken before it runs. */
	public var scalarObjects:Null<IrObjectTable> = null;

	/** What the inliner changed (`IrInliner.run`), for the functions a build lowers and patches again. */
	public var inlinerChanged:Array<String> = [];

	// Check mode of the early prune (`IrEntryPrune`).

	/**
	 * The build decides from what its entry reaches (`IrEntryPrune.walk`): every build but a live HashLink one, whose host can call any function (Wasm has no live host).
	 * Which natives reached code calls decides whether the program reflects over object layouts (`IrObjectReflection.usedByProgram`).
	 */
	public var walkFromEntry:Bool = false;

	/** The build also prunes the program from its entry (`IrEntryPrune.run`); it then walks from it too. */
	public var pruneFromEntry:Bool = false;

	/** What the prune removed; empty without it. */
	public var pruned:compiler.core.Symbol.SymbolMap<Bool> = new compiler.core.Symbol.SymbolMap<Bool>();

	/**
	 * The prune keeps every method of every class in its table, one nothing reaches with a declaration stub: a live layout, which
	 * a later edit's reach must not move (`IrEntryPrune.run`).
	 */
	public var declaredMethods:Bool = false;

	/** The functions the prune gave a declaration stub; empty without it. */
	public var stubbed:compiler.core.Symbol.SymbolMap<Bool> = new compiler.core.Symbol.SymbolMap<Bool>();

	/** The statics whose initializer stores the prune removed; empty without it. */
	public var uninitialized:Map<String, Bool> = [];

	/**
	 * With `declaredMethods`, the bodies the prune removed or stubbed: a live layout's runtime surface is what they need too, since
	 * natives come before every function slot and a later edit may reach them (`IrProgramAssembler.finish`).
	 */
	public var unreachedBodies:Array<IrFunction> = [];

	/** Runtime surface flags and string fast paths conservatively scanned from unreached `TypedFunction`s whose IR was deferred. */
	public var unreachedRuntimeFlags:Int = 0;

	public var unreachedFastPaths:Array<String> = [];

	/** Functions skipped before assembly by on-demand IR generation (`IrDemandWalk`), merged into `IrProgram.prunedFunctions`. */
	public var demandPruned:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;

	/** Where the stages record their time and allocation, when the compile reports them; null for pipelines that do not. */
	public var meter:Null<compiler.core.IrPassMeter> = null;

	/** The (class, method) table entries the early prune removed, as `class\u0001method`. */
	public var prunedMethods:Map<String, Bool> = [];

	/** Set at the prune point: the stages after it check that nothing calls what it removed. */
	public var checkPrune:Bool = false;

	public function new(profile:TargetProfile, laneTarget:Null<IrValueLaneTarget>,
			?capabilities:TargetCapabilities) {
		var caps = capabilities ?? TargetCapabilities.of(profile, laneTarget);
		this.capabilities = caps;
		this.profile = caps.profile;
		this.laneTarget = caps.laneTarget;
	}

	/** Pipeline context configured directly from an immutable `TargetCapabilities` descriptor. */
	public static function forCapabilities(capabilities:TargetCapabilities):IrPipelineContext
		return new IrPipelineContext(capabilities.profile, capabilities.laneTarget, capabilities);

	/** The value-array lane layout the target stages and the enum lowerings lower to; only a build with a target runs them. */
	public function lanes():IrValueLaneTarget
		return capabilities.lanes();

	/** Native pointer width in bits (`64` or `32`). */
	public inline function pointerBits():Int
		return capabilities.pointerBits;

	/**
	 * Whether the program is built to ship: neither metadata for development tools nor live patching. What the passes of such a
	 * build may give up for size and speed, every other build keeps (`IrStageHooks.releaseOnly`).
	 */
	public inline function isRelease():Bool
		return !developmentMetadata && !livePatching;

	public inline function isWasm():Bool
		return capabilities.isWasm;

	/** Whether this live-patching run can be handed another load's objects (live HashLink sessions). */
	public inline function retainsLiveObjects():Bool
		return livePatching && capabilities.retainsLiveObjects;
}
