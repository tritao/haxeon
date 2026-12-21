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
 * The `Diff` operations read a local or its stored fields where they are, rather than through a copy, and still read an
 * operand as it was when one evaluated after it changes it.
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

	// `apply` compares `before` as it was when `after` changes it, and may be given its target as an operand.
	var target = MaskedStyle(5.0, "five"), changed = new MaskedOwner();
	changed.after.order = 7;
	if (std.Diff.apply(target, changed.before, changed.changeBefore()) != std.Diff.bit(\MaskedStyle.order)
		|| target.order != 7 || target.width != 5.0) return 5;
	var aliased = new MaskedOwner();
	aliased.after.label = "two";
	aliased.after.width = 3.0;
	if (std.Diff.apply(aliased.before, aliased.before, aliased.after)
		!= (std.Diff.bit(\MaskedStyle.label) | std.Diff.bit(\MaskedStyle.width))
		|| aliased.before.label != "two" || aliased.before.width != 3.0) return 6;

	// `assign` copies the selected fields of a source read in place, which may be the target itself.
	var assigned = new MaskedOwner();
	assigned.after.order = 8;
	assigned.after.visible = false;
	var selected = std.Diff.bit(\MaskedStyle.order);
	if (std.Diff.assign(assigned.before, assigned.after, selected) != selected || assigned.before.order != 8
		|| !assigned.before.visible) return 7;
	if (std.Diff.assign(assigned.before, assigned.before, selected) != selected || assigned.before.order != 8) return 8;
	return 42;
}
