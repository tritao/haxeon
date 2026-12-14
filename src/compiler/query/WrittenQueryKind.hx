package compiler.query;

import compiler.query.QueryKind.QueryKindBase;

/**
 * A kind whose values a build writes as what it made, for the next build to start from, and that no memo reads: what the inliner
 * published (`compiler.ir.passes.IrInliner.IrInlineQueries.runs`), which the next build compares its forms with, and what the session
 * scope keeps for the next build as a whole (`compiler.compilation.SessionScope`: the pipeline snapshot, the type uses, the
 * reachability, the HashLink function indices, the assembly snapshot, the program units, ...). A value is written
 * by key in the transaction of the build in progress (`write`), as a recorded kind's results are (`RecordedQueryKind`): the database
 * keeps it when the build is taken (`QueryDatabase.commit`) and undoes it when the session returns to a state before it
 * (`QueryDatabase.rollBack`). So a failed or rejected build leaves the values the state it started from had, without a copy of them
 * per state.
 *
 * No memo reads these values, so undoing one leaves every memo holding (`undoAfter`). They are not persisted: a new process starts
 * without them.
 *
 * `@:generic`: one per value type, whose values are a typed column.
 */
@:generic
@:nullSafety(Strict)
class WrittenQueryKind<V> extends QueryKindBase {
	/** By key, its value as written so far, committed or not; null for none. */
	var values:Array<Null<V>> = [];

	// What undoes each write, oldest first: the commit that took it (`open` while none has), its key and the value it replaced.
	var undoCommits:Array<Int> = [];
	var undoKeys:Array<Int> = [];
	var undoValues:Array<Null<V>> = [];

	/** The commit of a write no commit took yet (`commitWrites`). */
	final open = 0x7FFFFFFF;

	public function new(name:String)
		super(name);

	/** `key`'s value, or null for none. */
	public inline function value(key:Int):Null<V>
		return key < values.length ? values[key] : null;

	/** Sets `key`'s value, or removes it (null), in the transaction of the build in progress. */
	public function write(key:Int, value:Null<V>):Void {
		while (values.length <= key)
			values.push(null);
		var before = values[key];
		if (before == value)
			return;
		undoCommits.push(open);
		undoKeys.push(key);
		undoValues.push(before);
		values[key] = value;
	}

	/** Drops every value and what undoes them, for a compile that keeps no session: the values would stay alive. */
	public function clear():Void {
		values = [];
		undoCommits = [];
		undoKeys = [];
		undoValues = [];
	}

	override function commitWrites(commit:Int):Void {
		var index = undoCommits.length - 1;
		while (index >= 0 && undoCommits[index] == open) {
			undoCommits[index] = commit;
			index--;
		}
	}

	/** Undoes the writes after `commit`; returns false whatever it undid, as no memo read a written value. */
	override function undoAfter(commit:Int):Bool {
		var index = undoCommits.length;
		while (index > 0 && undoCommits[index - 1] > commit) {
			index--;
			values[undoKeys[index]] = undoValues[index];
		}
		if (index < undoCommits.length) {
			undoCommits.resize(index);
			undoKeys.resize(index);
			undoValues.resize(index);
		}
		return false;
	}

	override function forgetUndo(through:Int):Void {
		var count = 0;
		while (count < undoCommits.length && undoCommits[count] <= through)
			count++;
		if (count == 0)
			return;
		// A plain session forgets every undo at each commit: emptied in place, without the arrays a splice returns.
		if (count == undoCommits.length) {
			undoCommits.truncate(0);
			undoKeys.truncate(0);
			undoValues.truncate(0);
			return;
		}
		undoCommits.splice(0, count);
		undoKeys.splice(0, count);
		undoValues.splice(0, count);
	}
}
