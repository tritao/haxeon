package compiler.compilation;

import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.gen.IrGenerator.LoweringReads;
import compiler.ir.pipeline.ProgramFacts;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;

/**
 * The facts of the program the IR generator reads besides the typed code it lowers, each a fact of its own in the session's
 * database, keyed by a symbol:
 *
 * - whether each structure shape is open (ADR 0040 decision 4), keyed by the shape's name;
 * - the owner specialization each generic instance type lowers to (`ProgramFacts.genericOwnerAliases`), keyed by the type's
 *   signature, none for an erased instance. Which owner a type has follows from its class's declaration and, for a generic class,
 *   its instance methods' bodies (`TypeRepresentation.genericOwner`), which code that only names the type does not read: an
 *   edit of such a body can move `Cell<String>` between the erased `Cell` and an owner of its own, and the code that lowers it
 *   reads the fact.
 *
 * The typing phase puts the facts once the program's facts are known (`publish`). Whatever the IR generator makes reads the facts
 * it asked for (`IrGenerator.takeReads`): a unit's IR, a structure's printer, a boot function, an object. A fact that changes
 * changes alone, so only what read it is made again.
 */
class LoweringFacts {
	// A fact's value: an object, as a computed kind's values are, where a Bool's null would read as false.
	static inline final OPEN = "open";
	static inline final CLOSED = "closed";

	/** An owner fact's value for a type that lowers to no owner of its own. */
	static inline final NO_OWNER = "";

	public final openness:ComputedQueryKind<String>;

	public final owners:ComputedQueryKind<String>;

	/**
	 * Each class's layout as lowering reads it (`ProgramFacts.classLayout`), by name: a read or write of an observable field is
	 * lowered with the field's bit, and an instance is made with the element types of its erased arrays, both of which an edit of the
	 * class or a class it extends moves.
	 */
	public final layouts:ComputedQueryKind<String>;

	/**
	 * The revision at which a fact last changed, 0 for none: a build scans its units for IR made over a changed fact only when this
	 * is after what its state last saw (`SessionState.loweringChangesSeen`).
	 */
	public var changedAt(default, null) = 0;

	/** The facts the last `publish` put, and the memos the kinds had dropped by then. */
	var published:Null<ProgramFacts> = null;

	var publishedDrops = 0;

	public function new(queries:QueryDatabase, keys:compiler.query.QueryStore.QueryKeyIdentity) {
		var symbolName = (id:Int) -> IrSymbol.at(id).name;
		openness = queries.register(new ComputedQueryKind<String>("structure-openness", (left, right) -> left == right,
			null, symbolName)
			.persistAs(keys,
			new compiler.query.QueryStore.QueryValueCodec<String>((value, _,
			output) -> output.int(value == OPEN ? 1 : 0),
			(input, _) -> input.int() != 0 ? OPEN : CLOSED)), Decides);
		owners = queries.register(new ComputedQueryKind<String>("owner-aliases", (left, right) -> left == right, null,
			symbolName)
			.persistAs(keys,
			new compiler.query.QueryStore.QueryValueCodec<String>((value, _, output) -> output.text(value),
			(input, _) -> input.text())), Decides);
		layouts = queries.register(new ComputedQueryKind<String>("class-layouts", (left, right) -> left == right,
			null, symbolName)
			.persistAs(keys,
			new compiler.query.QueryStore.QueryValueCodec<String>((value, _, output) -> output.text(value),
			(input, _) -> input.text())), Decides);
	}

	/**
	 * Puts the fact of every shape read so far and of every open shape, and the owner of every type read so far, as `facts` decides
	 * them (live builds keep every shape open). Returns whether one changed.
	 *
	 * The facts published last, which a body edit that leaves the declarations as they were keeps (`ProgramFacts.holdsFor`), put
	 * over the same memos give the values they hold: a memo added since was put from the facts of its build, which are these, and
	 * one a rollback replaced is dropped with it. Its memos are then verified without spelling each value again; `check`
	 * (`--check-reuse`) spells them and fails when one differs.
	 */
	public function publish(queries:QueryDatabase, facts:ProgramFacts, check:Bool = false):Bool {
		// Units saved by different programs can have been lowered over different facts.
		var changed = false;
		for (kind in [openness, owners, layouts])
			if (kind.takeDisagreement())
				changed = true;
		var same = !changed && published == facts && publishedDrops == drops();
		if (same && !check) {
			for (kind in [openness, owners, layouts])
				kind.verifyKept(queries);
			return false;
		}
		for (shape in facts.openStructures.keys())
			if (put(openness, queries, IrSymbol.of(shape).id, OPEN))
				changed = true;
		for (slot in 0...openness.capacity()) {
			var key = openness.keyOf(slot);
			if (key >= 0 && openness.kept(key) != null
				&& put(openness, queries, key, facts.isOpenStructure(IrSymbol.at(key).name) ? OPEN : CLOSED))
				changed = true;
		}
		var aliases = facts.genericOwnerAliases;
		for (slot in 0...owners.capacity()) {
			var key = owners.keyOf(slot);
			if (key >= 0 && owners.kept(key) != null
				&& put(owners, queries, key, aliases.get(IrSymbol.at(key).name) ?? NO_OWNER))
				changed = true;
		}
		for (slot in 0...layouts.capacity()) {
			var key = layouts.keyOf(slot);
			if (key >= 0 && layouts.kept(key) != null
				&& put(layouts, queries, key, facts.classLayoutOf(IrSymbol.at(key).symbolId())))
				changed = true;
		}
		if (same && changed)
			throw new compiler.core.InternalError("--check-reuse: republished lowering facts differ");
		if (changed)
			changedAt = queries.revision;
		published = facts;
		publishedDrops = drops();
		return changed;
	}

	inline function drops():Int
		return openness.drops + owners.drops + layouts.drops;

	/**
	 * The facts the memos of `generation` whose keys `include` takes read, for a snapshot that holds those memos. The selection is
	 * made when the first is written, as what `include` takes may be known only then.
	 */
	public function snapshotReadBy(generation:ComputedQueryKind<IrFunction>,
			@:escaping include:(Int) -> Bool):Array<compiler.query.QueryDatabase.QuerySnapshotSection> {
		var read:Null<Map<Int, Bool>> = null;
		function taken():Map<Int, Bool> {
			var known = read;
			if (known == null)
				read = known = generation.readsOfKeys(include);
			return known;
		}
		return [for (kind in [openness, owners, layouts])
			kind.snapshotKeys(key -> taken().exists(QueryRead.of(kind.index, kind.slotOf(key))))];
	}

	/**
	 * The types whose owner only IR that is made again read: the memos of `generation` whose keys `reader` says are `Remade`, and
	 * of the members of a specialization released so, which `aliases` (a type's owner specialization, by the type) names. A build
	 * does not restore the alias of such a type from the last one (`TypeRepresentation.restoreGenericOwnerAliases`): its readers
	 * ask for it again when they are typed, and one the edit no longer names would stay in the program for the life of the
	 * session. A type kept IR read, or that no IR read, is not among them.
	 */
	public function releasedOwners(generation:ComputedQueryKind<IrFunction>, aliases:Map<String, String>,
			reader:(Int) -> OwnerReader):Map<String, Bool> {
		// No IR read an owner when no owner fact has a slot.
		if (owners.capacity() == 0)
			return [];
		var released:Map<Int, Bool> = [], kept:Map<Int, Bool> = [];
		var ofMembers:Map<String, Array<Int>> = [], pending:Array<Int> = [];
		function release(read:Int):Void
			if (!released.exists(read)) {
				released.set(read, true);
				pending.push(read);
			}
		for (slot in 0...generation.capacity()) {
			var key = generation.keyOf(slot);
			if (key < 0)
				continue;
			var made = generation.readsMade(slot);
			if (made == 0)
				continue;
			// Asked for a memo that read an owner alone, as most read none.
			var by:Null<OwnerReader> = null;
			for (position in 0...made) {
				var read = generation.readMade(slot, position);
				if (QueryRead.kind(read) != owners.index)
					continue;
				var type = QueryRead.key(read);
				if (by == null)
					by = reader(key);
				switch by {
					case Remade:
						release(type);
					case Kept:
						kept.set(type, true);
					case MemberOf(owner):
						var reads = ofMembers.get(owner);
						if (reads == null) {
							reads = [];
							ofMembers.set(owner, reads);
						}
						reads.push(type);
				}
			}
		}
		var result:Map<String, Bool> = [];
		var head = 0;
		while (head < pending.length) {
			var read = pending[head++], key = owners.keyOf(read);
			if (kept.exists(read) || key < 0)
				continue;
			var type = IrSymbol.at(key).name;
			result.set(type, true);
			var specialization = aliases.get(type),
				reads = specialization == null ? null : ofMembers.get(specialization);
			if (reads != null)
				for (next in reads)
					release(next);
		}
		return result;
	}

	/** Drops the facts of type `name`, whose module left the session: `publish` puts every fact it finds again, needed or not. */
	public function forget(name:String):Void {
		var key = IrSymbol.of(name).id;
		for (kind in [openness, owners, layouts])
			kind.forget(key);
	}

	/** Puts `value` as the fact of `key` in `kind`; whether it changed a fact the kind held. */
	static function put(kind:ComputedQueryKind<String>, queries:QueryDatabase, key:Int, value:String):Bool {
		var before = kind.kept(key);
		kind.put(queries, key, value);
		return before != null && before != value;
	}

	/** The slot of `shape`'s openness fact, put now from `facts` when nothing read it yet. */
	function shapeSlot(queries:QueryDatabase, shape:String, facts:ProgramFacts):Int {
		var key = IrSymbol.of(shape).id;
		if (openness.kept(key) == null)
			openness.put(queries, key, facts.isOpenStructure(shape) ? OPEN : CLOSED);
		return openness.slotOf(key);
	}

	/** The slot of the owner fact of the type `signature` spells, put now from `facts` when nothing read it yet. */
	function ownerSlot(queries:QueryDatabase, signature:String, facts:ProgramFacts):Int {
		var key = IrSymbol.of(signature).id;
		if (owners.kept(key) == null)
			owners.put(queries, key, facts.genericOwnerAliases.get(signature) ?? NO_OWNER);
		return owners.slotOf(key);
	}

	/** The slot of class `className`'s layout fact, put now from `facts` when nothing read it yet. */
	function layoutSlot(queries:QueryDatabase, className:String, facts:ProgramFacts):Int {
		var key = IrSymbol.of(className).id;
		if (layouts.kept(key) == null)
			layouts.put(queries, key, facts.classLayout(className));
		return layouts.slotOf(key);
	}

	/** The reads (`QueryRead`) of the facts `reads` names, in order, for a memo put with them (`ComputedQueryKind.put`). */
	public function readsOf(queries:QueryDatabase, reads:Null<LoweringReads>, facts:ProgramFacts):Array<Int> {
		var result:Array<Int> = [];
		if (reads != null) {
			var shapes = reads.shapes, types = reads.owners, classes = reads.layouts;
			if (shapes != null)
				for (shape in shapes.keys())
					result.push(QueryRead.of(openness.index, shapeSlot(queries, shape, facts)));
			if (types != null)
				for (signature in types.keys())
					result.push(QueryRead.of(owners.index, ownerSlot(queries, signature, facts)));
			if (classes != null)
				for (className in classes.keys())
					result.push(QueryRead.of(layouts.index, layoutSlot(queries, className, facts)));
		}
		result.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		return result;
	}

	/** Records the facts `reads` names as read by the query being computed (`ComputedQueryKind.begin`). */
	public function read(queries:QueryDatabase, reads:Null<LoweringReads>, facts:ProgramFacts):Void {
		if (reads == null)
			return;
		var shapes = reads.shapes, types = reads.owners, classes = reads.layouts;
		if (shapes != null)
			for (shape in shapes.keys()) {
				shapeSlot(queries, shape, facts);
				openness.get(queries, IrSymbol.of(shape).id);
			}
		if (types != null)
			for (signature in types.keys()) {
				ownerSlot(queries, signature, facts);
				owners.get(queries, IrSymbol.of(signature).id);
			}
		if (classes != null)
			for (className in classes.keys()) {
				layoutSlot(queries, className, facts);
				layouts.get(queries, IrSymbol.of(className).id);
			}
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
		var made = generation.computedIn(slot),
			shapes = openness.index,
			types = owners.index,
			classes = layouts.index;
		for (position in 0...generation.readsMade(slot)) {
			var read = generation.readMade(slot, position), kind = QueryRead.kind(read);
			if ((kind == shapes && openness.changedAt(queries, QueryRead.key(read)) > made)
				|| (kind == types && owners.changedAt(queries, QueryRead.key(read)) > made)
				|| (kind == classes && layouts.changedAt(queries, QueryRead.key(read)) > made))
				return true;
		}
		return false;
	}
}

/** Which memo read a type's owner (`LoweringFacts.releasedOwners`). */
enum OwnerReader {
	/** IR the build makes again. */
	Remade;

	/** IR the build keeps. */
	Kept;

	/** A member of the owner specialization of this name, which retention does not name. */
	MemberOf(owner:String);
}
