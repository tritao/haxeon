package compiler.compilation;

import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.pipeline.ProgramFacts;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;

/**
 * Whether each structure shape is open (ADR 0040 decision 4): a fact per shape in the session's database, keyed by the symbol of
 * the shape's name. The typing phase puts the facts once the program's openings are known (`publish`). Whatever the IR generator
 * makes reads the facts of the shapes it lowered (`IrGenerator.takeStructureReads`): a unit's IR, a structure's printer, a boot
 * function, an object. A shape that flips changes its fact alone, so only what read it is made again.
 */
class StructureOpenness {
	// A fact's value: an object, as a computed kind's values are, where a Bool's null would read as false.
	static inline final OPEN = "open";
	static inline final CLOSED = "closed";

	public final kind:ComputedQueryKind<String>;

	/**
	 * The revision at which a fact last flipped, 0 for none: a build scans its units for IR made over a flipped fact only when this
	 * is after what its state last saw (`SessionState.structureFlipsSeen`).
	 */
	public var flippedAt(default, null) = 0;

	public function new(queries:QueryDatabase, keys:compiler.query.QueryStore.QueryKeyIdentity) {
		kind = queries.register(new ComputedQueryKind<String>("structure-openness", (left, right) -> left == right,
			null,
			id -> IrSymbol.at(id).name)
			.persistAs(keys,
			new compiler.query.QueryStore.QueryValueCodec<String>((value, _,
			output) -> output.int(value == OPEN ? 1 : 0),
			(input, _) -> input.int() != 0 ? OPEN : CLOSED)));
	}

	/**
	 * Puts the fact of every shape read so far and of every open shape, as `facts` decides it (live builds keep every shape open).
	 * Returns whether one flipped.
	 */
	public function publish(queries:QueryDatabase, facts:ProgramFacts):Bool {
		var flipped = false;
		for (shape in facts.openStructures.keys())
			if (put(queries, IrSymbol.of(shape).id, true))
				flipped = true;
		for (slot in 0...kind.capacity()) {
			var key = kind.keyOf(slot);
			if (key >= 0 && kind.kept(key) != null
				&& put(queries, key, facts.isOpenStructure(IrSymbol.at(key).name)))
				flipped = true;
		}
		if (flipped)
			flippedAt = queries.revision;
		return flipped;
	}

	/** Puts `open` as the fact of `key`; whether it flipped a fact the kind held. */
	function put(queries:QueryDatabase, key:Int, open:Bool):Bool {
		var before = kind.kept(key), value = open ? OPEN : CLOSED;
		kind.put(queries, key, value);
		return before != null && before != value;
	}

	/** The slot of `shape`'s fact, put now from `facts` when nothing read it yet. */
	function slotOf(queries:QueryDatabase, shape:String, facts:ProgramFacts):Int {
		var key = IrSymbol.of(shape).id;
		if (kind.kept(key) == null)
			kind.put(queries, key, facts.isOpenStructure(shape) ? OPEN : CLOSED);
		return kind.slotOf(key);
	}

	/** The reads (`QueryRead`) of the facts of `shapes`, in slot order, for a memo put with them (`ComputedQueryKind.put`). */
	public function readsOf(queries:QueryDatabase, shapes:Null<Map<String, Bool>>, facts:ProgramFacts):Array<Int> {
		var reads:Array<Int> = [];
		if (shapes != null)
			for (shape in shapes.keys())
				reads.push(QueryRead.of(kind.index, slotOf(queries, shape, facts)));
		reads.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		return reads;
	}

	/** Records the facts of `shapes` as read by the query being computed (`ComputedQueryKind.begin`). */
	public function read(queries:QueryDatabase, shapes:Null<Map<String, Bool>>, facts:ProgramFacts):Void
		if (shapes != null)
			for (shape in shapes.keys()) {
				slotOf(queries, shape, facts);
				kind.get(queries, IrSymbol.of(shape).id);
			}

	/**
	 * Whether a fact the generation memo of `key` read changed after the memo was made, or the memo is not `ir` (a state a rollback
	 * returned to holds IR an abandoned build replaced): the IR is made again. A memo that is gone tells nothing, so it counts too.
	 */
	public function staleIr(queries:QueryDatabase, generation:ComputedQueryKind<IrFunction>, key:Int,
			ir:IrFunction):Bool {
		var slot = generation.slotOf(key);
		if (slot < 0 || generation.kept(key) != ir)
			return true;
		var made = generation.computedIn(slot), index = kind.index;
		for (position in 0...generation.readsMade(slot)) {
			var read = generation.readMade(slot, position);
			if (QueryRead.kind(read) == index && kind.changedAt(queries, QueryRead.key(read)) > made)
				return true;
		}
		return false;
	}
}
