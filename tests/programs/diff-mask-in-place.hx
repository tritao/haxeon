struct MaskedInset implements Hashable implements Diffable {
	public var left:Float;
	public var right:Float;
	public function new(left:Float, right:Float) {
		this.left = left;
		this.right = right;
	}
}

struct MaskedStyle implements Diffable {
	public var width:Float;
	public var height:Float;
	public var inset:MaskedInset;
	public var label:String;
	public var visible:Bool;
	public var order:Int;
	public function new(width:Float, label:String) {
		this.width = width;
		height = 2.0;
		inset = MaskedInset(1.0, 1.0);
		this.label = label;
		visible = true;
		order = 0;
	}
}

class MaskedOwner {
	public var before:MaskedStyle;
	public var after:MaskedStyle;
	public function new() {
		before = MaskedStyle(1.0, "one");
		after = MaskedStyle(1.0, "one");
	}

	/** Changes the left value while the right one is evaluated: the mask compares the left value as it was before. */
	public function changeBefore():MaskedStyle {
		before.width = 9.0;
		return after;
	}
}

/**
 * `Diff.mask` and `Diff.fingerprint` read a local or its stored fields where they are, rather than through a copy, and
 * still compare the left value as it was when the right one changes it.
 */
function main():Int {
	var owner = new MaskedOwner();
	owner.after.inset.right = 3.0;
	owner.after.order = 4;
	var expected = std.Diff.bit(\MaskedStyle.inset) | std.Diff.bit(\MaskedStyle.order);
	if (std.Diff.mask(owner.before, owner.after) != expected) return 1;
	var copied = owner.after;
	if (std.Diff.fingerprint(owner.after) != std.Diff.fingerprint(copied)) return 2;
	if (std.Diff.mask(owner.before, owner.changeBefore()) != expected) return 3;
	if (std.Diff.mask(owner.before, owner.after) != (expected | std.Diff.bit(\MaskedStyle.width))) return 4;
	return 42;
}
