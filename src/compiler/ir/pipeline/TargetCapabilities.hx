package compiler.ir.pipeline;

import compiler.backend.BackendTarget;
import compiler.core.InternalError;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;

/**
 * Immutable descriptor of the target properties queried by compilation and the IR pipeline:
 * the IR pass profile (`TargetProfile`), the value-array / inline-enum lane target (`IrValueLaneTarget`),
 * the native pointer width and portable C ABI, and every target-dependent pipeline capability predicate.
 *
 * `forBackend` is the single mapping table from `BackendTarget` to `TargetCapabilities`; adding or tuning
 * a backend target updates this class rather than scattered target switches across compilation and IR passes.
 */
class TargetCapabilities {
	public static inline final PORTABLE_ABI_32 = "portable-abi32";
	public static inline final PORTABLE_ABI_64 = "portable-abi64";

	/** The IR passes' target profile (`TargetProfile`). */
	public final profile:TargetProfile;

	/** The value-array / inline-enum lane layout target, or null when no value lanes are lowered. */
	public final laneTarget:Null<IrValueLaneTarget>;

	/** Native pointer width in bits (`64` or `32`). */
	public final pointerBits:Int;

	/** Portable C ABI profile used when laying out portable FFI interfaces (`portable-abi32` or `portable-abi64`). */
	public final portableAbi:String;

	/** Whether this target uses a WebAssembly profile (`TargetKind.Wasm`). */
	public final isWasm:Bool;

	/** Whether this target uses the HashLink runtime profile (`TargetKind.HashLink`, JIT or C). */
	public final isHashLink:Bool;

	/** Whether value-array and inline-enum lane lowering are enabled (`laneTarget != null`). */
	public final hasValueLanes:Bool;

	/** Whether scalar argument lowering runs (HashLink/C always; Wasm when using 32-bit value lanes). */
	public final usesScalarArguments:Bool;

	/** Whether scalar closure carrier lowering runs (HashLink/C; Wasm lowers closures in its backend). */
	public final usesScalarClosures:Bool;

	/** Whether `IrScalarArguments` lowers arguments only without result areas (Wasm). */
	public final scalarArgumentsOnly:Bool;

	/** Whether split nullable scalar returns use value pairs rather than result areas (Wasm). */
	public final usesNullableValuePairs:Bool;

	/**
	 * Whether a live-patching session can be handed another load's objects and therefore retains declared
	 * class methods, live initializers, and class ids across reloads (HashLink; Wasm patches preserve live type ids).
	 */
	public final retainsLiveObjects:Bool;

	/** Whether the synthesized entry installs the runtime failure hook (`RUNTIME_ERROR_INSTALL`). */
	public final installsRuntimeFailureHook:Bool;

	/** Whether `RawPtr.frameBytes` lowers to HashLink frame storage (`IrHlFrameStorage.FRAME_BYTES`). */
	public final supportsFrameBytes:Bool;

	/**
	 * Whether `IrInlineEnumPayloads` wraps `Array<Dynamic>` in its `__std_string` helper via
	 * HashLink array reflection natives (`__reflect_array_length`, `__reflect_array_get`).
	 */
	public final reflectsDynamicEnumArrays:Bool;

	/** Whether `IrPipeline.target` runs the frontend IR verifier and reuse-check verification stages. */
	public final verifiesInFrontendPipeline:Bool;

	/** Scalar bit width of `IrType.TypeRef` in value lanes. */
	public final typeRefBits:Int;

	/** Scalar bit width of `NativeCallback` in value lanes, or null when stored in the reference lane. */
	public final nativeCallbackScalarBits:Null<Int>;

	/**
	 * Maximum live float values at a loop header when hoisting cheap float loads (`IrLicm`).
	 * HashLink JIT keeps a tighter budget (6) to avoid spilling loop-carried XMM registers;
	 * C/AOT (full native register allocator) and Wasm (unlimited locals) allow more (16).
	 */
	public final floatLoadHoistBudget:Int;

	function new(profile:TargetProfile, laneTarget:Null<IrValueLaneTarget>, pointerBits:Int) {
		if (pointerBits != 32 && pointerBits != 64)
			throw new InternalError('Unsupported pointer width $pointerBits');
		this.profile = profile;
		this.laneTarget = laneTarget;
		this.pointerBits = pointerBits;
		portableAbi = pointerBits == 32 ? PORTABLE_ABI_32 : PORTABLE_ABI_64;
		isWasm = profile.isWasm();
		isHashLink = profile.isHashLink();
		hasValueLanes = laneTarget != null;
		usesScalarArguments = !isWasm
			|| laneTarget == IrValueLaneTarget.Wasm32
			|| laneTarget == IrValueLaneTarget.WasmGc;
		usesScalarClosures = !isWasm;
		scalarArgumentsOnly = isWasm;
		usesNullableValuePairs = isWasm;
		retainsLiveObjects = !isWasm;
		installsRuntimeFailureHook = isHashLink;
		supportsFrameBytes = profile.supportsFrameBytes();
		reflectsDynamicEnumArrays = laneTarget == IrValueLaneTarget.HashLink;
		verifiesInFrontendPipeline = !isWasm;
		typeRefBits = laneTarget != null ? typeRefBitsForLane(laneTarget, pointerBits) : pointerBits;
		nativeCallbackScalarBits = laneTarget != null ? nativeCallbackScalarBitsForLane(laneTarget) : null;
		floatLoadHoistBudget = isWasm || profile.cInlinesCalls ? 16 : 6;
	}

	public static final hashLink:TargetCapabilities =
		new TargetCapabilities(TargetProfile.hashLink, IrValueLaneTarget.HashLink, 64);

	public static final hashLinkRelease:TargetCapabilities =
		new TargetCapabilities(TargetProfile.hashLinkRelease, IrValueLaneTarget.HashLink, 64);

	public static final hashLinkC:TargetCapabilities =
		new TargetCapabilities(TargetProfile.c, IrValueLaneTarget.HashLink, 64);

	public static final wasm32:TargetCapabilities =
		new TargetCapabilities(TargetProfile.wasm, IrValueLaneTarget.Wasm32, 32);

	public static final wasm64:TargetCapabilities =
		new TargetCapabilities(TargetProfile.wasm, IrValueLaneTarget.HashLink, 64);

	public static final wasmGc:TargetCapabilities =
		new TargetCapabilities(TargetProfile.wasm, IrValueLaneTarget.WasmGc, 32);

	/** Canonical 64-bit layout target used for target-independent inline enum eligibility classification. */
	public static final canonical:TargetCapabilities = hashLink;

	/** The single mapping from `BackendTarget` (and whether inline debug records are kept) to `TargetCapabilities`. */
	public static function forBackend(target:BackendTarget, debugInlineRecords:Bool = false):TargetCapabilities
		return switch target {
			case HashLink: debugInlineRecords ? hashLink : hashLinkRelease;
			case HashLinkC: hashLinkC;
			case Wasm32: wasm32;
			case Wasm64: wasm64;
			case WasmGc: wasmGc;
		};

	/** Capabilities for an explicit `(profile, laneTarget)` pair, reusing singletons for standard targets. */
	public static function of(profile:TargetProfile, laneTarget:Null<IrValueLaneTarget>):TargetCapabilities {
		if (laneTarget == IrValueLaneTarget.HashLink) {
			if (profile == TargetProfile.hashLink)
				return hashLink;
			if (profile == TargetProfile.hashLinkRelease)
				return hashLinkRelease;
			if (profile == TargetProfile.c)
				return hashLinkC;
			if (profile == TargetProfile.wasm)
				return wasm64;
		} else if (profile == TargetProfile.wasm) {
			if (laneTarget == IrValueLaneTarget.Wasm32)
				return wasm32;
			if (laneTarget == IrValueLaneTarget.WasmGc)
				return wasmGc;
		}
		var bits = laneTarget != null ? pointerBitsForLane(laneTarget) : (profile.isWasm() ? 32 : 64);
		return new TargetCapabilities(profile, laneTarget, bits);
	}

	/** Distinct lane capability profiles used for pre-registering memoized lane layout configurations. */
	public static function laneProfiles():Array<TargetCapabilities>
		return [hashLink, wasm32, wasmGc];

	/** Native pointer width in bits for a value-lane target. */
	public static function pointerBitsForLane(target:IrValueLaneTarget):Int
		return switch target {
			case HashLink: 64;
			case Wasm32 | WasmGc: 32;
		};

	/** Scalar bit width of `IrType.TypeRef` for a value-lane target. */
	public static inline function typeRefBitsForLane(target:IrValueLaneTarget, pointerBits:Int):Int
		return target == IrValueLaneTarget.HashLink ? pointerBits : 32;

	/** Scalar bit width of `NativeCallback` for a value-lane target, or null when stored as a reference. */
	public static inline function nativeCallbackScalarBitsForLane(target:IrValueLaneTarget):Null<Int>
		return target == IrValueLaneTarget.HashLink ? null : 32;

	/** The non-null value-array lane target; throws if this target configuration has no value lanes. */
	public function lanes():IrValueLaneTarget {
		var target = laneTarget;
		if (target == null)
			throw new InternalError("The target stages need the value-array lane layout");
		return target;
	}
}
