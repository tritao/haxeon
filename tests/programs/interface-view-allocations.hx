// An interface value is its object (docs/design/INTERFACE_VALUES.md): converting an instance to an interface, storing it,
// calling through it, testing it and casting it back allocate nothing, the first time an instance is converted too. The Wasm
// parity suite counts `Mounts.perform`'s allocations on both Wasm targets.
interface Mountable {
	function mount(depth:Int):Int;
}

interface Labelled {
	function label():Int;
}

interface Named extends Labelled {
	function name():Int;
}

class Widget implements Mountable implements Named {
	public var id:Int;

	public function new(id:Int)
		this.id = id;

	public function mount(depth:Int):Int
		return id + depth;

	public function label():Int
		return id * 2;

	public function name():Int
		return id * 3;
}

class Panel extends Widget {
	override public function mount(depth:Int):Int
		return id - depth;
}

class Spacer implements Mountable implements Labelled {
	public function new() {}

	public function mount(depth:Int):Int
		return depth;

	public function label():Int
		return 0;
}

class Mounts {
	static var widgets:Array<Widget> = [];
	static var mountables:Array<Mountable> = [];
	static var labels:Array<Labelled> = [];
	static var spacer:Spacer = new Spacer();

	public static function prepare(count:Int):Void {
		spacer = new Spacer();
		widgets = [];
		mountables = [];
		labels = [];
		for (i in 0...count) {
			widgets.push(i % 2 == 0 ? new Widget(i) : new Panel(i));
			mountables.push(spacer);
			labels.push(spacer);
		}
	}

	public static function perform():Int {
		var total = 0;
		for (i in 0...widgets.length) {
			var widget = widgets[i];
			var mountable:Mountable = widget;
			mountables[i] = mountable;
			var named:Named = widget;
			labels[i] = named;
			total += mountable.mount(1) + named.name() + labels[i].label();
			var view:Dynamic = mountable;
			if (Std.isOfType(view, Named) && Std.isOfType(view, Labelled) && !Std.isOfType(view, Spacer))
				total += (cast view:Mountable).mount(0);
			if (Std.downcast(widget, Panel) != null)
				total++;
		}
		return total;
	}

	/** What `perform` gives, without an interface. */
	public static function expected():Int {
		var total = 0;
		for (i in 0...widgets.length) {
			var panel = i % 2 == 1;
			var mount = panel ? i - 1 : i + 1, mountZero = i;
			total += mount + i * 3 + i * 2 + mountZero + (panel ? 1 : 0);
		}
		return total;
	}
}

function main():Int {
	// No widget has been an interface value yet: the measured pass converts each one for the first time.
	Mounts.prepare(1024);
	var expected = Mounts.expected();
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	#end
	var result = Mounts.perform();
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before)
		return 2;
	#end
	return result == expected && result > 0 ? 42 : 1;
}
