package std.code;

#if wasm
#error "std.code loads and patches HashLink modules: it is not available on Wasm"
#end
import runtime.NativeHandle;
// The runtime's module natives (native/runtime/module_runtime.c): load, call, patch and retire a module. Each answers a
// status (`NativeStatus`), a value, or null.

/** A loaded module as the runtime holds it. */
internal typedef ModuleHandle = runtime.NativeHandle<"hx_module">;

/** The status codes the module natives answer. */
internal enum abstract NativeStatus(Int) from Int to Int {
	var Ok = 0;
	var BadArgument = 1;
	var BadFormat = 2;
	var StalePatch = 3;
	var Incompatible = 4;
	var JitFailed = 5;
	var BadFunction = 6;
	var Exception = 7;
	var RetirementBlocked = 8;
	var MigrationFailed = 9;
	var ClosuresHeld = 10;
}

@:hlNative("haxeon_runtime", "load")
internal extern function load(bytes:runtime.RawBytes, length:Int, identity:runtime.RawBytes,
		identityLength:Int):Null<ModuleHandle>;

@:hlNative("haxeon_runtime", "function_id")
internal extern function functionId(module:ModuleHandle, name:String):Int;

@:hlNative("haxeon_runtime", "call_i32")
internal extern function callI32(module:ModuleHandle, index:Int):Int;

@:hlNative("haxeon_runtime", "call_void")
internal extern function callVoid(module:ModuleHandle, index:Int):Void;

@:hlNative("haxeon_runtime", "call_string")
internal extern function callString(module:ModuleHandle, index:Int):Null<String>;

@:hlNative("haxeon_runtime", "call_managed_bytes")
internal extern function callManagedBytes(module:ModuleHandle, index:Int):runtime.NativeHandle<"hx_bytes">;

@:hlNative("haxeon_runtime", "call_string1")
internal extern function callString1(module:ModuleHandle, index:Int, argument:Null<String>):Void;

@:hlNative("haxeon_runtime", "call_closure")
internal extern function callClosure(module:ModuleHandle, index:Int):Dynamic;

@:hlNative("haxeon_runtime", "call_closure_i32")
internal extern function callClosureI32(module:ModuleHandle, closure:Dynamic):Int;

@:hlNative("haxeon_runtime", "call_object")
internal extern function callObject(module:ModuleHandle, index:Int):Dynamic;

@:hlNative("haxeon_runtime", "call_i32_object")
internal extern function callI32Object(module:ModuleHandle, index:Int, argument:Dynamic):Int;

@:hlNative("haxeon_runtime", "validate_call")
internal extern function validateCall(module:ModuleHandle, index:Int, shape:Int):Int;

@:hlNative("haxeon_runtime", "patch")
internal extern function patch(module:ModuleHandle, bytes:runtime.RawBytes, length:Int):Int;

@:hlNative("haxeon_runtime", "patch_message")
internal extern function patchMessage(module:ModuleHandle):Null<String>;

@:hlNative("haxeon_runtime", "describe_borrowers")
internal extern function describeBorrowers(module:ModuleHandle):Null<String>;

@:hlNative("haxeon_runtime", "allocation_count")
internal extern function allocationCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "patch_jit_count")
internal extern function patchJitCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "jit_location")
internal extern function jitLocation(module:ModuleHandle, index:Int):Null<String>;

@:hlNative("haxeon_runtime", "entry_state")
internal extern function entryState(module:ModuleHandle, index:Int):Int;

@:hlNative("haxeon_runtime", "calls_directly")
internal extern function callsDirectly(module:ModuleHandle, caller:Int, callee:Int):Int;

@:hlNative("haxeon_runtime", "debug_region_count")
internal extern function debugRegionCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "retired_allocation_count")
internal extern function retiredAllocationCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "type_count")
internal extern function typeCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "type_capacity")
internal extern function typeCapacity(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "live_allocation_count")
internal extern function liveAllocationCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "native_root_count")
internal extern function nativeRootCount(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "retirement_status")
internal extern function retirementStatus(module:ModuleHandle, out:runtime.RawBytes):Void;

@:hlNative("haxeon_runtime", "revision")
internal extern function revision(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "set_patch_failure_stage")
internal extern function setPatchFailureStage(module:ModuleHandle, stage:Int):Void;

@:hlNative("haxeon_runtime", "dispose")
internal extern function dispose(module:ModuleHandle):Int;

@:hlNative("haxeon_runtime", "retry_failed_retirements")
internal extern function retryFailedRetirements():Int;

@:hlNative("haxeon_runtime", "clear_unused_stack")
internal extern function clearUnusedStack():Void;

@:hlNative("haxeon_runtime", "failed_retirement_count")
internal extern function failedRetirementCount():Int;

@:hlNative("haxeon_runtime", "inspect_patch")
internal extern function inspectPatch(bytes:runtime.RawBytes, length:Int):Int;

@:hlNative("haxeon_runtime", "patch_has_guards")
internal extern function patchHasGuards(bytes:runtime.RawBytes, length:Int):Int;
