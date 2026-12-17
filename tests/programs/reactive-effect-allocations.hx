import std.reactive.Effect;
import std.reactive.ReactiveRuntime;

class EffectAllocationBase implements Observable {
	public var value:Int = 0;
	public function new() {}
}
class EffectAllocationModel extends EffectAllocationBase {
	public var extra:Int = 1;
	public function new() super();
}
class EffectAllocationNoise implements Observable {
	public var a:Int = 0;
	public var b:Int = 0;
	public var c:Int = 0;
	public var d:Int = 0;
	public var e:Int = 0;
	public var f:Int = 0;
	public var g:Int = 0;
	public function new() {}
}
class EffectAllocationCensus {
	static var model:EffectAllocationModel = new EffectAllocationModel();
	static var effect:Null<Effect> = null;
	static var observed:Int = 0;
	public static function prepare():Void {
		var noise = new EffectAllocationNoise();
		model = new EffectAllocationModel();
		var base:EffectAllocationBase = model;
		effect = new Effect(() -> observed = base.value + model.extra + noise.a);
		// Warm the runtime's empty pendingEffects queue once before the steady-state zero-allocation census.
		model.value = -1;
		ReactiveRuntime.flushEffects();
		model.value = 0;
		ReactiveRuntime.flushEffects();
	}
	public static function perform(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			model.value = i + 1;
			ReactiveRuntime.flushEffects();
			total += observed;
		}
		return total;
	}
}
function main():Int {
	EffectAllocationCensus.prepare();
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	#end
	var result = EffectAllocationCensus.perform(1024);
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before) return 2;
	#end
	return result == 525824 ? 42 : 1;
}
