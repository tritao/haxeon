package std.collections;

import runtime.NativeHandle;

/**
 * The record a loop over a map walks the entries with, where they are (ADR 0029): the runtime's, the same one its own
 * maps keep. A map takes one at the first loop over it. When the map then moves its entries, by compacting its
 * tombstones or by a clear, it records the move in its record: the positions it dropped, in increasing order, or every
 * position for a clear; and a successor record, which becomes the map's. A loop holding an older record translates its
 * position and its end through it and moves on to the successor.
 */
@:noCompletion extern abstract MapWalkRecord(runtime.NativeHandle<"map_walk">) {
	/** A record no move is recorded in yet. */
	@:hlNative("haxeon_runtime", "__walk_new")
	public static function create():MapWalkRecord;

	/** Records that the map dropped `dropped` positions, which `drop` fills in, in increasing order. Gives the successor. */
	@:hlNative("haxeon_runtime", "__walk_moved")
	public function moved(dropped:Int):MapWalkRecord;

	/** The `index`th position the move recorded by `moved` dropped. */
	@:hlNative("haxeon_runtime", "__walk_drop")
	public function drop(index:Int, position:Int):Void;

	/** Records that the map dropped every position. Gives the successor. */
	@:hlNative("haxeon_runtime", "__walk_cleared")
	public function cleared():MapWalkRecord;

	/** The record the map moved on to when it recorded a move in this one, or null while it has recorded none. */
	@:hlNative("haxeon_runtime", "__walk_successor")
	public function successor():Null<MapWalkRecord>;
}
