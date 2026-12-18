// An abstract's constructor is called as a function is: a lambda argument learns its parameters' types from the
// constructor's, and arguments may be named, skipping optional parameters before them, which take their defaults.
class Impl {
	public final onChange:Null<Bool->Void>;
	public final label:String;
	public final weight:Int;
	public final enabled:Bool;

	public function new(label:String, ?onChange:Bool->Void, weight:Int, enabled:Bool) {
		this.label = label;
		this.onChange = onChange;
		this.weight = weight;
		this.enabled = enabled;
	}
}

abstract Wrap(Impl) {
	public function new(label:String, ?onChange:Bool->Void, weight:Int = 3, enabled:Bool = true)
		this = new Impl(label, onChange, weight, enabled);

	public function fire(value:Bool):Int {
		var handler = this.onChange;
		if (handler != null && this.enabled)
			handler(value);
		return this.weight;
	}
}

function main():Int {
	var seen = false;
	var wrap = new Wrap("x", next -> seen = next);
	if (wrap.fire(true) != 3 || !seen)
		return 1;
	seen = false;
	var named = new Wrap("y", next -> seen = next, enabled: false);
	if (named.fire(true) != 3 || seen)
		return 2;
	var skipped = new Wrap("z", weight: 7);
	if (skipped.fire(true) != 7)
		return 3;
	return 42;
}
