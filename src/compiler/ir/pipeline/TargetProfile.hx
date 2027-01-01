package compiler.ir.pipeline;

import compiler.core.StdlibNames;
import compiler.ir.Ir.IrType;
import runtime.ValueText;

/** The targets the IR passes tell apart. C joins when one of its values first differs from HashLink's. */
enum TargetKind {
	HashLink;
	Wasm;
}

/**
 * What the IR passes need to know about the target, as one immutable value that is passed to them. A build holds one; there is
 * no ambient target state. IR generation reads none of it (ADR 0003 layer 4): what a target makes of generated IR is the target
 * lowering's (`IrTargetLowering`), the first of the passes.
 */
class TargetProfile {
	public final kind:TargetKind;

	/** The target stores a value class field inline in its parent and hands out a pointer into it (HashLink). */
	public final packedValueFields:Bool;

	/** HashLink stores value classes as headerless structs; Wasm represents them as ordinary references. */
	public final headerlessValueClasses:Bool;

	/** Native runtime dynamic objects for `{}` literals; otherwise they allocate `runtime.DynamicObject`. */
	public final dynamicObjectLiterals:Bool;

	/**
	 * Arrays record their element type (ADR 0034), so an array of Dynamic elements may be a view of another: its reads and
	 * writes dispatch on its storage, a cast to an array of other elements checks them, and an array of references is allocated
	 * typed. Off, the runtime natives do it elsewhere.
	 */
	public final nativeArrayChecks:Bool;

	/**
	 * Every array of references keeps them as one kind of reference whatever element type its storage records (HashLink's
	 * pointers), so an array of a `@:generic` class's shared references (`IrType.SharedRef`) is read, written and changed in
	 * place, by the natives of reference arrays. Off (Wasm GC, whose storage is typed by its element, and wasm32, which shares
	 * Wasm's profile), such an array dispatches on its storage, as an array of Dynamic elements does.
	 */
	public final uniformReferenceStorage:Bool;

	/** HashLink runtime natives that concatenate several strings with one allocation and format an Int without boxing it. */
	public final nativeStringFastPaths:Bool;

	/**
	 * Wasm: field reflection over object layouts is dispatched by the backend through a table keyed on the class id in every
	 * object's header, so the program carries one function per layout and no dispatcher of its own.
	 */
	public final nativeReflectionDispatch:Bool;

	/**
	 * The target is C, which a C compiler optimizes (`--target=hlc`): the inliner leaves it a call that only saves a call, which
	 * it inlines itself and records as an inline frame (ADR 0026, `IrInliner`).
	 */
	public final cInlinesCalls:Bool;

	/** The function/native name that converts an `I32` to a String without boxing, or null if disabled. */
	public final intToStringName:Null<String>;

	/** The function/native name that converts an `I64` to a String without boxing, or null if disabled. */
	public final int64ToStringName:Null<String>;

	/** The function/native name that converts an `F64` to a String without boxing, or null if disabled. */
	public final floatToStringName:Null<String>;

	function new(kind:TargetKind, packedValueFields:Bool, headerlessValueClasses:Bool, dynamicObjectLiterals:Bool,
			nativeArrayChecks:Bool, uniformReferenceStorage:Bool, nativeStringFastPaths:Bool,
			nativeReflectionDispatch:Bool, intToStringName:Null<String>, int64ToStringName:Null<String>,
			floatToStringName:Null<String>, cInlinesCalls = false) {
		this.kind = kind;
		this.packedValueFields = packedValueFields;
		this.headerlessValueClasses = headerlessValueClasses;
		this.dynamicObjectLiterals = dynamicObjectLiterals;
		this.nativeArrayChecks = nativeArrayChecks;
		this.uniformReferenceStorage = uniformReferenceStorage;
		this.nativeStringFastPaths = nativeStringFastPaths;
		this.nativeReflectionDispatch = nativeReflectionDispatch;
		this.intToStringName = intToStringName;
		this.int64ToStringName = int64ToStringName;
		this.floatToStringName = floatToStringName;
		this.cInlinesCalls = cInlinesCalls;
	}

	public static final hashLink:TargetProfile = new TargetProfile(TargetKind.HashLink, true, true, true, true, true,
		true, false, "__string_from_int", "__int64_to_string", "__string_from_f64");
	/** HashLink's layout and runtime, as C (`--target=hlc`). */
	public static final c:TargetProfile = hashLink.withCInlinedCalls(true);

	public static final wasm:TargetProfile = new TargetProfile(TargetKind.Wasm, false, false, false, true, false, false,
		true, StdlibNames.WASM_STRINGS_INT_TO_STRING, StdlibNames.WASM_STRINGS_INT64_TO_STRING,
		StdlibNames.FLOAT_TEXT_FORMAT);

	/** The portable IR `Frontend.compile` builds for tests that run no backend: HashLink's layout, with the runtime-specific fast paths off. */
	public static final portable:TargetProfile = hashLink.withNativeArrayChecks(false).withNativeStringFastPaths(false);

	public function withNativeArrayChecks(enabled:Bool):TargetProfile
		return new TargetProfile(kind, packedValueFields, headerlessValueClasses, dynamicObjectLiterals, enabled,
			uniformReferenceStorage, nativeStringFastPaths, nativeReflectionDispatch, intToStringName,
			int64ToStringName, floatToStringName, cInlinesCalls);

	public function withCInlinedCalls(enabled:Bool):TargetProfile
		return new TargetProfile(kind, packedValueFields, headerlessValueClasses, dynamicObjectLiterals,
			nativeArrayChecks, uniformReferenceStorage, nativeStringFastPaths, nativeReflectionDispatch,
			intToStringName, int64ToStringName, floatToStringName, enabled);

	public function withNativeStringFastPaths(enabled:Bool):TargetProfile
		return new TargetProfile(kind, packedValueFields, headerlessValueClasses, dynamicObjectLiterals,
			nativeArrayChecks, uniformReferenceStorage, enabled, nativeReflectionDispatch,
			enabled ? intToStringName : null, enabled ? int64ToStringName : null,
			enabled ? floatToStringName : null, cInlinesCalls);

	/** The function/native name that converts a scalar (`I32`, `I64`, `F64`) to a String without boxing, or null if disabled. */
	public function scalarToStringName(type:IrType):Null<String>
		return switch type {
			case I32: intToStringName;
			case I64: int64ToStringName;
			default: floatToStringName;
		};

	/** Every value of the profile as comparable text (part of what a cached result depends on). */
	public function key():String
		return ValueText.of(kind) + ":" + [
			packedValueFields,
			headerlessValueClasses,
			dynamicObjectLiterals,
			nativeArrayChecks,
			uniformReferenceStorage,
			nativeStringFastPaths,
			nativeReflectionDispatch,
			cInlinesCalls
		].map(flag -> flag ? "1" : "0").join("") + ":" + (intToStringName ?? "") + ":" + (int64ToStringName ?? "")
			+ ":" + (floatToStringName ?? "");
}
