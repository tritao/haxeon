import compiler.core.InternalError;
import compiler.query.ComputedQueryKind;
import compiler.query.Digest;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryValueCodec;

/** A boxed value: identity tells a value kept by early cutoff from an equal one computed again. */
private class Total {
	public final value:Int;

	public function new(value:Int)
		this.value = value;

	public static function same(left:Total, right:Total):Bool
		return left.value == right.value;
}

/**
 * One process's database over the same synthetic queries: total(k) = magnitude(k) + magnitude(k + 1), magnitude(k) =
 * |source(k)|, and hidden(k), a kind no process persists, read by viaHidden(k). A process numbers its keys from `offset`, so
 * the same name is another key in each, and registers its kinds in its own order behind `padding` kinds of its own.
 */
private class Process {
	public final database = new QueryDatabase();
	public final offset:Int;
	public var source:QueryKind<Int>;
	public var magnitude:QueryKind<Int>;
	public var hidden:QueryKind<Int>;
	public var total:ComputedQueryKind<Total>;
	public var viaHidden:ComputedQueryKind<Total>;
	public final calls = new Map<String, Int>();

	public function new(offset:Int, padding:Int, reversed:Bool) {
		this.offset = offset;
		var identity = new QueryKeyIdentity(key -> "n" + (key - offset), name -> Std.parseInt(name.substr(1)) + offset),
			codec = new QueryValueCodec<Total>((value, output) -> output.int(value.value),
				input -> new Total(input.int()));
		for (index in 0...padding)
			database.register(QueryKind.input("padding" + index, digestInt, sameInt));
		function registerSource()
			source = database.register(QueryKind.input("source", digestInt, sameInt).persistAs(identity));
		function registerMagnitude()
			magnitude = database.register(QueryKind.derived("magnitude", (db, key) -> {
				count("magnitude");
				var value = db.get(source, key);
				return value < 0 ? -value : value;
			}, digestInt, sameInt).persistAs(identity));
		if (reversed) {
			registerMagnitude();
			registerSource();
		} else {
			registerSource();
			registerMagnitude();
		}
		hidden = database.register(QueryKind.derived("hidden", (db, key) -> {
			count("hidden");
			return db.get(source, key) * 2;
		}, digestInt, sameInt));
		total = database.register(new ComputedQueryKind<Total>("total", Total.same, (db, key) -> {
			count("total");
			return new Total(db.get(magnitude, key) + db.get(magnitude, key + 1));
		}).persistAs(identity, codec));
		viaHidden = database.register(new ComputedQueryKind<Total>("via-hidden", Total.same, (db, key) -> {
			count("via-hidden");
			return new Total(db.get(hidden, key));
		}).persistAs(identity, codec));
	}

	function count(name:String):Void
		calls.set(name, (calls.get(name) ?? 0) + 1);

	public function callsOf(name:String):Int
		return calls.get(name) ?? 0;

	/** Starts a build and sets the sources, numbered by name. */
	public function build(values:Array<Int>):Void {
		database.newRevision(false);
		for (index in 0...values.length)
			database.set(source, index + offset, values[index]);
	}

	public function totalAt(name:Int):Int
		return total.get(database, name + offset).value;

	static function digestInt(value:Int, digest:Digest):Void
		digest.int(value);

	static function sameInt(left:Int, right:Int):Bool
		return left == right;
}

/** The query store on synthetic queries (ADR 0025): a restart reuses what a live session would, and drops what it cannot verify. */
class QueryStoreMain {
	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;

	static function main():Void {
		var first = new Process(0, 0, false);
		first.build([2, 3, 4]);
		expect(first.totalAt(0) == 5 && first.totalAt(1) == 7, "first totals");
		expect(first.viaHidden.get(first.database, 0).value == 4, "first via hidden");
		var store = first.database.save();

		// A restart with nothing changed computes nothing: the totals' values come from the store, their reads verify against the
		// magnitudes' and sources' digests, and no magnitude is computed, as no reader needs its value.
		var restarted = new Process(100, 3, true);
		expect(restarted.database.load(store), "the store loads");
		restarted.build([2, 3, 4]);
		var computed = restarted.database.computations;
		expect(restarted.totalAt(0) == 5 && restarted.totalAt(1) == 7, "restarted totals");
		expect(restarted.database.computations == computed, "a restart with nothing changed computes nothing: "
			+ [for (name => n in restarted.calls) name + "=" + n].join(","));

		// A memo that read a kind no process persists is dropped: nothing says whether what it read changed.
		expect(restarted.viaHidden.get(restarted.database, 100).value == 4, "via hidden after a restart");
		expect(restarted.callsOf("via-hidden") == 1 && restarted.callsOf("hidden") == 1,
			"what read an unpersisted kind is computed");

		// An edit after a restart computes what the same edit computes in the live session: the magnitude of the changed source,
		// which comes out the same, so the totals over it are not computed (early cutoff by its digest).
		first.build([-2, 3, 4]);
		var liveBefore = first.database.computations;
		expect(first.totalAt(0) == 5, "live total after the edit");
		var live = first.database.computations - liveBefore;

		var edited = new Process(50, 1, false);
		expect(edited.database.load(store), "the store loads again");
		edited.build([-2, 3, 4]);
		var before = edited.database.computations;
		expect(edited.totalAt(0) == 5, "restarted total after the edit");
		expect(edited.database.computations - before == live,
			"an edit after a restart computes as much as in the live session ("
			+ (edited.database.computations - before) + " against " + live + ")");
		expect(edited.callsOf("magnitude") == 1 && edited.callsOf("total") == 0, "only the edited magnitude");

		// A changed magnitude recomputes the totals that read it, and only those.
		edited.database.newRevision(false);
		edited.database.set(edited.source, 52, 9);
		expect(edited.totalAt(1) == 12 && edited.totalAt(0) == 5, "a changed source recomputes its total");
		expect(edited.callsOf("total") == 1, "only the total that read it");

		// A loaded input is read only once this process set it: the store holds its digest, not its value.
		var unset = new Process(0, 0, false);
		expect(unset.database.load(store), "the store loads a third time");
		unset.database.newRevision(false);
		var refused = false;
		try
			unset.database.get(unset.source, 0)
		catch (_:InternalError)
			refused = true;
		expect(refused, "an input loaded but not set is not read");

		// Another store, or none, loads nothing.
		var other = new Process(0, 0, false);
		expect(!other.database.load(haxe.io.Bytes.ofString("not a query store")),
			"bytes that are not a store load nothing");

		// A store written after a restart reads the same: what was loaded is written again.
		var again = edited.database.save();
		var third = new Process(7, 2, true);
		expect(third.database.load(again), "a store written after a restart loads");
		third.build([-2, 3, 9]);
		var thirdBefore = third.database.computations;
		expect(third.totalAt(0) == 5 && third.totalAt(1) == 12, "totals after a second restart");
		expect(third.database.computations == thirdBefore, "a second restart with nothing changed computes nothing");

		Sys.println("query store: ok");
	}
}
