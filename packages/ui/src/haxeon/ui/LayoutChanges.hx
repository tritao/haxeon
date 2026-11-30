package haxeon.ui;

/** Native inputs and child lists invalidated by the retained tree comparison or announced geometry feedback. */
internal class LayoutChanges {
	final inputSet:IntIndex = new IntIndex();
	final childSet:IntIndex = new IntIndex();
	/** The nodes whose own layout inputs changed, in the order first marked. */
	public final inputIds:Array<Int> = [];
	/** The nodes whose list of children changed, in the order first marked. */
	public final childIds:Array<Int> = [];

	public function new() {}

	public function markInputs(id:Int):Void {
		if (inputSet.get(id) >= 0) return;
		inputSet.set(id, 0);
		inputIds.push(id);
	}

	public function markChildren(id:Int):Void {
		if (childSet.get(id) >= 0) return;
		childSet.set(id, 0);
		childIds.push(id);
	}

	public inline function inputsChanged(id:Int):Bool return inputSet.get(id) >= 0;

	public inline function childrenChanged(id:Int):Bool return childSet.get(id) >= 0;

	public function clear():Void {
		inputSet.clear();
		childSet.clear();
		inputIds.resize(0);
		childIds.resize(0);
	}
}
