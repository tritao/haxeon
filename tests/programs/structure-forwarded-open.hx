// ADR 0040: a shape is open however the foreign value reaches it: through a type parameter another generic forwards, one
// that `extends` or an interface fixes, or a call of a function value held as Dynamic.
typedef Forwarded = {x:Int, ?y:Int};
typedef Built = {x:Int, ?built:Int};
typedef Inherited = {x:Int, ?inherited:Int};
typedef Defaulted = {x:Int, ?defaulted:Int};
typedef Called = {x:Int, ?called:Int};

@:nullSafety(Off)
function inner<U>(d:Dynamic):U
	return d;

@:nullSafety(Off)
function outer<T>(d:Dynamic):T
	return inner(d);

class Conversion<T> {
	public function new() {}

	@:nullSafety(Off)
	public function take(d:Dynamic):T
		return d;
}

function make<V>():Conversion<V>
	return new Conversion<V>();

class Fixed extends Conversion<Inherited> {
	public function new()
		super();
}

interface Taking<T> {
	@:nullSafety(Off) public function take(d:Dynamic):T {
		return d;
	}
}

class TakingDefaulted implements Taking<Defaulted> {
	public function new() {}
}

function main():Int {
	var source:{x:Int, z:Int} = {x: 7, z: 9};
	var foreign:Dynamic = source;
	var forwarded:Forwarded = outer(foreign);
	var built:Conversion<Built> = make();
	var fixed = new Fixed();
	var defaulted = new TakingDefaulted();
	var held:Dynamic = (value:Called) -> value.x;
	var called:Int = held(foreign);
	return forwarded.x + built.take(foreign).x + fixed.take(foreign).x + defaulted.take(foreign).x + called + 7;
}
