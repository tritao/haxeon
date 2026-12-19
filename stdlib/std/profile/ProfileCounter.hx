package std.profile;

/** Program-defined counters recorded in a HashLink diagnostics profiler capture; each name becomes its own counter track. */
class ProfileCounter {
	/**
	 * Records `value` for the counter `name` at this moment. Without a capture running, and on Wasm, it does nothing.
	 */
	public static function set(name:String, value:Float):Void {
		nativeProfileCounter(name, value);
	}
}

#if wasm
// Browser builds have no HashLink profiler to record counters.
internal function nativeProfileCounter(name:String, value:Float):Void {}
#else
@:hlNative("haxeon_runtime", "__sys_profile_counter")
internal extern function nativeProfileCounter(name:String, value:Float):Void;
#end
