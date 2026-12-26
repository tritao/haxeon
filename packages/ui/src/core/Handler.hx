package haxeon.ui.core;

/**
 * An event callback a description holds. Two are equal whatever function they hold, so a description built again with a
 * new closure for the same callback still equals the last one and keeps its body; a missing callback (`Null<Handler<F>>`)
 * differs from a present one.
 *
 * That is sound because a handler always calls the newest function: when a body is kept, the comparison that kept it
 * paired each handler of the kept description with the new description's, and each kept handler takes the new function
 * (`HandlerPairs`). Whatever holds a handler of the kept description, its body, a child's description under it, a row
 * or a controller, so calls the caller's newest callback. A callback a body calls while it builds, to compute what it
 * shows, is not an event callback: it is a `Builder`, which compares by identity.
 */
struct Handler<F> implements Equatable {
	final cell:HandlerCell<F>;

	/** The callback: the newest function given for it. */
	public var call:F {
		get return cell.target;
	}

	/** A handler holding `call`. */
	public function new(call:F)
		cell = HandlerCell(call);

	/** Present on both sides: equal (see above). A keep comparison records the pair. */
	public function equals(other:Handler<F>):Bool {
		var pairs = HandlerPairs.recording;
		if (pairs != null && cell != other.cell) pairs.add(cell, other.cell);
		return true;
	}
}

/** Non-generic base for `HandlerCell<F>` so `HandlerPairs` tracks and updates cells without `Dynamic`. */
internal class HandlerCellBase {
	/** The handler whose function this one took last, in which build, and for which kept body (`HandlerPairs.adopt`). */
	public var adoptedFrom:Null<HandlerCellBase> = null;
	public var adoptedBuild:Int = -1;
	public var adoptedBy:Int = 0;

	function new() {}

	public function adoptTarget(next:HandlerCellBase):Void
		throw Exception("HandlerCellBase.adoptTarget must be overridden");
}

/** The function a handler calls, shared by every copy of the handler, so a kept one can take a newer function. */
internal class HandlerCell<F> extends HandlerCellBase {
	public var target:F;

	public function new(target:F) {
		super();
		this.target = target;
	}

	override public function adoptTarget(next:HandlerCellBase):Void
		target = (cast next:HandlerCell<F>).target;
}

/**
 * The handler pairs one keep comparison met (`BuildContext.keepBlocker`): each handler of the description that built the
 * body beside the new description's. Kept, each old handler takes the new one's function (`adopt`); rebuilt, the pairs
 * are dropped. Recording is on only during that comparison, so `==` elsewhere has no effect.
 *
 * One handler given to two places is one cell. A later build that gives them different callbacks cannot keep both with it:
 * the second place to pair it with another handler in that build is not kept (`consistent`). One place described again
 * in the same build takes the newer callback.
 */
internal class HandlerPairs {
	/** The pairs the running keep comparison records into, or null outside one. */
	public static var recording:Null<HandlerPairs> = null;

	final kept:Array<HandlerCellBase> = [];
	final newer:Array<HandlerCellBase> = [];

	public function new() {}

	public function add(old:HandlerCellBase, next:HandlerCellBase):Void {
		kept.push(old);
		newer.push(next);
	}

	/**
	 * Whether no kept handler took, earlier in `build` and for a body other than `scope`, another function than the one
	 * paired with it now.
	 */
	public function consistent(build:Int, scope:Int):Bool {
		for (index in 0...kept.length) {
			var cell = kept[index];
			if (cell.adoptedBuild == build && cell.adoptedBy != scope && cell.adoptedFrom != newer[index]) return false;
		}
		return true;
	}

	/** Each kept handler takes its new function, in `build`, for the body of `scope`. */
	public function adopt(build:Int, scope:Int):Void {
		for (index in 0...kept.length) {
			var cell = kept[index], next = newer[index];
			cell.adoptTarget(next);
			cell.adoptedFrom = next;
			cell.adoptedBuild = build;
			cell.adoptedBy = scope;
		}
		clear();
	}

	public function clear():Void {
		kept.truncate(0);
		newer.truncate(0);
	}
}
