import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;

/**
 * A test's root component whose one input is `key`. Submitted again with the key of the last submission it is kept, and
 * the frame reused, while nothing its body read changed; another key runs its body again. The body builds the view
 * `make` returns, so a test can rebuild on purpose by changing the key, or hold the frame by keeping it.
 */
class KeyedRoot implements Component {
	public final key:String;

	final make:Void->View;

	public function new(key:String, @:escaping make:Void->View) {
		this.key = key;
		this.make = make;
	}

	public function scopeKey():String
		return "keyed-root";

	public function inputsEqual(previous:View):Bool
		return previous is KeyedRoot && (cast previous:KeyedRoot).key == key;

	public function body(context:BuildContext):ViewRoot
		return make().build(context);
}
