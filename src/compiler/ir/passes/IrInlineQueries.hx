package compiler.ir.passes;

import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable.IrObject;
import compiler.ir.IrSymbol;
import compiler.ir.passes.IrInliner.IrCallEdges;
import compiler.ir.passes.IrInliner.IrInlineCallee;
import compiler.ir.passes.IrInliner.IrInlineLayout;
import compiler.ir.passes.IrInliner.IrInlineRun;
import compiler.ir.passes.IrInliner.IrInlinedForm;
import compiler.ir.passes.IrInliner.IrObjectFact;
import compiler.ir.reuse.IrStageFacts;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;
import compiler.query.WrittenQueryKind;

/**
 * The inliner's memo in a session (docs/design/QUERY_ENGINE.md, slice 5): by the number of a function's name, its inlined form
 * (`forms`), a computed kind of the session's database whose reads are the facts the inlining read (`IrStageFacts`, the stage's
 * space) and the forms of the callees it looked at; and, by the kind's slot, the version of the function the memo was made from
 * (`IrFunction.version`) and the function's cleaned form. A memo holds while it was made from the same function object and nothing it
 * read changed, so a callee inlined again to the same form holds its callers (early cutoff, `IrInlinedForm.same`).
 *
 * What a caller reads of a function before its form is a kind of its own (`callees`), put for every function each build, and what
 * the last build's run published is a written value (`runs`).
 *
 * The copies of the session state share it, as they share the stage memos: what a rolled-back build computed is dropped with its
 * memos (`QueryDatabase.rollBack`), and a column of a slot is read only while the slot's memo is the one it was kept with; what it
 * published is undone with its transaction, so the next build starts from the run of the state it is copied from.
 */
class IrInlineQueries {
	public final forms:ComputedQueryKind<IrInlinedForm>;

	/** By the number of a function's name, what a caller reads of it before its form (`IrInlineCallee`), put each build. */
	public final callees:ComputedQueryKind<IrInlineCallee>;

	/** What the last run published, at key 0 (`IrInlineRun`): written in the build's transaction, so undone with a build not taken. */
	public final runs:WrittenQueryKind<IrInlineRun>;

	/** By slot, the version of the function the memo was made from; 0 while it is being made or for none. */
	var inputs:Array<Int> = [];

	/** By slot, the cleaned form of the function the memo was made from (`IrInliner.run`), null until the build kept it. */
	var cleaned:Array<Null<IrFunction>> = [];

	/**
	 * By slot, whether the inlining the memo was made by left the function's source as it was, so that its cleaned form is the
	 * cleanup of the source alone (`cleanedSource`). Kept apart from the form: early cutoff (`IrInlinedForm.same`) keeps an older
	 * build's form for one that is the same to callers, though its body is not this build's.
	 */
	var asIs:Array<Bool> = [];

	/**
	 * By object name, the object (null for one not in the program) and direct subclasses an object fact (`IrInliner.OBJECT`) last
	 * worked its value out from, and that value: an object that compares the same part by part has it again, without its text. A
	 * value is the number the session's facts interned for the text (`IrStageFacts.intern`), which no other text is ever given.
	 */
	public final objectFacts:Map<String, IrObjectFact> = [];

	/** How many times the inliner ran full Tarjan SCC (`IrInliner.strongComponents`) in this session, for tests. */
	public var tarjanRuns:Int = 0;

	/** `forms.drops` and `callees.drops` together when `pruneDropped` last ran. */
	var prunedDrops = 0;

	/** The kinds' database: with `--check-reuse` a skipped scan still reads the slots, and fails on metadata it would clear. */
	final database:QueryDatabase;

	/**
	 * The inliner's kinds in `database`, persisted (ADR 0025, the step 3 plan's slice 3.4): a function's form as the number of its
	 * body in `table`, with the function it was made from (as a version, and whether the inlining left it as it was) and its cleaned
	 * form beside it; what a caller reads of a callee as its two numbers.
	 */
	public function new(database:QueryDatabase, table:compiler.ir.codec.IrFunctionTable) {
		this.database = database;
		var name = (key:Int) -> IrSymbol.ofFunctionKey(key).name,
			identity = compiler.ir.reuse.IrStageMemos.functionKeyIdentity;
		forms = database.register(new ComputedQueryKind<IrInlinedForm>("inliner", IrInlinedForm.same, null, name),
			Recomputable);
		runs = database.register(new WrittenQueryKind<IrInlineRun>("inliner-runs", false, true), Recomputable);
		callees = database.register(new ComputedQueryKind<IrInlineCallee>("inliner-callees", IrInlineCallee.same, null,
			name)
			.persistAs(identity, new compiler.query.QueryStore.QueryValueCodec<IrInlineCallee>((callee, _,
			output) -> IrInlineCallee.write(table, callee, output),
			(input, _) -> IrInlineCallee.read(table, input)), table), Decides);
		forms.persistAs(identity,
			new compiler.query.QueryStore.QueryValueCodec<IrInlinedForm>((form, slot, output) -> writeForm(table, form,
			slot, output),
			(input, slot) -> readForm(table, input, slot)), table);
	}

	function writeForm(table:compiler.ir.codec.IrFunctionTable, form:IrInlinedForm, slot:Int,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(form.numberIn(table));
		output.int(form.splices ? 1 : 0);
		output.int(form.allocationMask);
		var input = slot < inputs.length ? inputs[slot] : 0;
		output.int(input == 0 ? 0 : asIs[slot] ? 2 : 1);
		if (input != 0)
			table.version(input, output);
		var kept = cleanedOf(slot);
		output.int(kept == null ? -1 : table.numberOf(kept));
	}

	function readForm(table:compiler.ir.codec.IrFunctionTable, input:compiler.query.QueryStore.QueryStoreReader,
			slot:Int):IrInlinedForm {
		var body = input.int(),
			splices = input.int() != 0,
			allocationMask = input.int(),
			form = body < 0 ? IrInlinedForm.NONE : IrInlinedForm.ofStored(table.loadedBodyLater(body), splices,
				allocationMask),
			made = input.int(),
			from = made == 0 ? 0 : table.loadedVersion(input),
			kept = input.int();
		if (slot >= 0) {
			if (slot >= inputs.length)
				extend();
			inputs[slot] = from;
			asIs[slot] = made == 2;
			cleaned[slot] = kept < 0 ? null : table.loadedAt(kept);
		}
		return form;
	}

	/**
	 * Whether the memo in `slot` was made from the function of version `input`, and its cleaned form is kept. A memo the database
	 * dropped (swept, or computed over what a rollback undid) leaves its columns behind until its slot is computed again.
	 */
	public inline function madeFrom(slot:Int, input:Int):Bool
		return slot < inputs.length && inputs[slot] == input && cleaned[slot] != null && forms.verifiedIn(slot) != 0;

	/** Starts computing the memo in `slot`: until `end` and `keepCleaned`, it is made from no function. */
	public function begin(database:QueryDatabase, slot:Int):Void {
		forms.begin(database, slot);
		if (slot < inputs.length) {
			inputs[slot] = 0;
			asIs[slot] = false;
			cleaned[slot] = null;
		}
	}

	/**
	 * Ends computing the memo in `slot` (`begin`), made from the function of version `input`, which the inlining left as it was when
	 * `unchanged`, with `form`, and returns the form kept: the memo's when it is the same (early cutoff); with `walked`, a form that
	 * depends on where the walk made it, `form`, changed now.
	 */
	public function end(database:QueryDatabase, slot:Int, input:Int, unchanged:Bool, form:IrInlinedForm,
			walked:Bool):IrInlinedForm {
		if (slot >= inputs.length)
			extend();
		inputs[slot] = input;
		asIs[slot] = unchanged;
		var kept = walked ? forms.endChanged(database, slot, form) : forms.end(database, slot, form);
		if (kept.hasUnpackedBody())
			formsToPack.push(kept);
		return kept;
	}

	/**
	 * Appends the bodies of the forms kept since the last pack, and the key of each one's function, to what the session packs
	 * between builds (`IrStageMemos.pack`): packed with what the stages made of the same function.
	 */
	public function addToPack(bodies:Array<Null<IrBody>>, keys:Array<Int>):Void
		for (form in formsToPack) {
			var body = form.bodyToPack();
			bodies.push(body);
			keys.push(body == null ? -1 : compiler.ir.IrSymbol.of(body.name).functionKey());
		}

	/** Holds each form `addToPack` gave as its packed form, those of `packed` from `first`. */
	public function holdPacked(packed:Array<Null<compiler.ir.IrPackedBody>>, first:Int):Void {
		for (index in 0...formsToPack.length)
			formsToPack[index].holdPacked(packed[first + index]);
		formsToPack.truncate(0);
	}

	/** Gives the slot columns the capacity of the kind. */
	function extend():Void {
		QueryRead.extend(inputs, forms.capacity());
		asIs.resize(forms.capacity());
		cleaned.resize(forms.capacity());
	}

	/** The cleaned form kept with the memo in `slot`, made from the function it was made from (`madeFrom`). */
	public inline function cleanedOf(slot:Int):Null<IrFunction>
		return slot < cleaned.length ? cleaned[slot] : null;

	/**
	 * The cleaned form kept with the memo in `slot` when the memo was made from the function of version `input` and its inlining
	 * left that source as it was: the cleanup of the source alone, which an inlining that leaves it as it is again has too.
	 */
	public inline function cleanedSource(slot:Int, input:Int):Null<IrFunction>
		return madeFrom(slot, input) && asIs[slot] ? cleaned[slot] : null;

	/** Keeps `fn` as the cleaned form of the memo in `slot`, ended in this build or held. */
	public inline function keepCleaned(slot:Int, fn:IrFunction):Void
		cleaned[slot] = fn;

	/** Whether `fn` has a body that is not frozen, without decoding a packed or stored body. */
	public static inline function thawed(fn:IrFunction):Bool
		return !fn.bodyFrozen();

	/** Discards failed-build unpacked forms queued for packing, restores uncommitted in-place edge/source edits, and prunes rolled-back slots (`IrStageMemos.onRollback`). */
	public function onRollback():Void {
		formsToPack.truncate(0);
		undoEdgeEdits();
		pruneDropped(true);
	}

	/** Undoes uncommitted in-place edits made by `IrInliner.runFast` to `last.edges` and `last.sources`. */
	public function undoEdgeEdits():Void {
		var run = undoEdgeRun;
		if (run != null) {
			if (database.lastCommit == undoEdgeCommit) {
				var ids = undoEdgeIds, oldEdges = undoOldEdges, oldSources = undoOldSources;
				for (i in 0...ids.length) {
					var id = ids[i];
					run.edges[id] = oldEdges[i];
					run.sources[id] = oldSources[i];
				}
			}
			undoEdgeRun = null;
			undoEdgeIds.truncate(0);
			undoOldEdges.truncate(0);
			undoOldSources.truncate(0);
		}
	}

	/** Records the uncommitted in-place update of `last.edges[id]` and `last.sources[id]` so `onRollback` restores it. */
	public function beginEdgeEdits(last:IrInlineRun):Void {
		undoEdgeRun = last;
		undoEdgeCommit = database.lastCommit;
		undoEdgeIds.truncate(0);
		undoOldEdges.truncate(0);
		undoOldSources.truncate(0);
	}

	public inline function recordEdgeEdit(id:Int, oldEdge:Null<IrCallEdges>, oldSource:IrFunction):Void {
		undoEdgeIds.push(id);
		undoOldEdges.push(oldEdge);
		undoOldSources.push(oldSource);
	}

	var undoEdgeRun:Null<IrInlineRun> = null;
	var undoEdgeCommit = -1;
	final undoEdgeIds:Array<Int> = [];
	final undoOldEdges:Array<Null<IrCallEdges>> = [];
	final undoOldSources:Array<IrFunction> = [];

	/** How many unpacked inlined forms are currently queued for packing. */
	public inline function pendingPackCount():Int
		return formsToPack.length;

	/**
	 * Clears slot columns (`inputs`, `asIs`, `cleaned`) and reverse-dependency entries for any slot that `forms` or `callees`
	 * dropped during `QueryDatabase.sweep()` or rollback so swept slots never retain dead `IrFunction`s between builds. It
	 * reads every slot, so it does nothing when neither kind dropped a memo since it last ran; a rollback asks for the scan
	 * whatever was dropped (`rolledBack`).
	 */
	public function pruneDropped(rolledBack = false):Void {
		// Kinds still pending lazy load from a query store have no in-memory slot metadata or reverse indexes to prune.
		var formsPending = forms.hasPendingLoad(), calleesPending = callees.hasPendingLoad();
		if (formsPending && calleesPending)
			return;
		var cap = formsPending ? 0 : forms.capacity(),
			calleeCap = calleesPending ? 0 : callees.capacity(),
			drops = (formsPending ? 0 : forms.drops) + (calleesPending ? 0 : callees.drops);
		if (drops == prunedDrops && !rolledBack) {
			if (database.checkReuse && !formsPending)
				for (slot in 0...(cleaned.length > cap ? cap : cleaned.length))
					if ((cleaned[slot] != null || inputs[slot] != 0) && forms.verifiedIn(slot) == 0)
						throw new InternalError('--check-reuse: the inliner holds metadata of slot $slot, which has no memo and was not dropped');
			return;
		}
		prunedDrops = drops;
		if (!formsPending) {
			var limit = cleaned.length;
			if (limit > cap)
				limit = cap;
			for (slot in 0...limit)
				if ((cleaned[slot] != null || inputs[slot] != 0) && forms.verifiedIn(slot) == 0) {
					inputs[slot] = 0;
					asIs[slot] = false;
					cleaned[slot] = null;
				}
			var formRevLimit = formCallers.slotLimit();
			if (formRevLimit > cap)
				formRevLimit = cap;
			for (slot in 0...formRevLimit)
				if (formCallers.hasSlot(slot) && forms.verifiedIn(slot) == 0)
					formCallers.clearSlot(slot);
		}
		if (!calleesPending) {
			var calleeRevLimit = calleeCallers.slotLimit();
			if (calleeRevLimit > calleeCap)
				calleeRevLimit = calleeCap;
			for (slot in 0...calleeRevLimit)
				if (calleeCallers.hasSlot(slot) && callees.verifiedIn(slot) == 0)
					calleeCallers.clearSlot(slot);
		}
	}

	/** Removes retired object entries from `objectFacts` when the program's object table changes. */
	public function pruneDeadObjects(liveObjects:Map<String, IrObject>):Void {
		var dead:Null<Array<String>> = null;
		for (key => fact in objectFacts)
			if (fact.object != null && !liveObjects.exists(key)) {
				if (dead == null)
					dead = [];
				dead.push(key);
			}
		if (dead != null)
			for (key in dead)
				objectFacts.remove(key);
	}

	/** Where the memo keeps a body that is not frozen, or null when everything it keeps is (`--check-reuse`). */
	public function unfrozen():Null<String> {
		var run = lastRun(), published = run == null ? null : run.unfrozen();
		if (published != null)
			return published;
		for (slot in 0...cleaned.length) {
			var fn = cleaned[slot];
			if (fn != null && thawed(fn))
				return 'cleaned ${fn.name}';
			if (fn != null && forms.verifiedIn(slot) != 0 && !forms.value(slot).bodyFrozen())
				return 'inlined form ${fn.name}';
		}
		return null;
	}

	/** Forms with own unpacked bodies kept in `forms` during this build, packed between builds (`pack`). */
	final formsToPack:Array<IrInlinedForm> = [];

	/** Reusable per-run scratch arrays for `IrInliner` (object-holding arrays are truncated at run end). */
	public final scratch = new IrInlinerScratch();

	/** What the last run published (`runs`), or null before one. */
	public inline function lastRun():Null<IrInlineRun>
		return runs.value(0);

	/**
	 * Who read what, for the runs of one layout (`IrInliner.runFast`): by slot of `forms` and of `callees`, the ids of the functions
	 * whose memos read it; by fact of the stage's space, the ids whose memos read the source it names; and the ids whose memos read
	 * the fact of a walk-dependent form (`outImpure`, `callersOfImpure`). Made from the memos' reads, and kept up to date as a run
	 * computes memos again, while `indexed` is the layout it was made for; null while a run changes it, so a run that stops leaves
	 * none.
	 */
	public var indexed(default, null):Null<IrInlineLayout> = null;

	public final formCallers = new ReverseDepTable();
	public final calleeCallers = new ReverseDepTable();
	public var callersOfSource:Array<Null<Array<Int>>> = [];
	public var outImpure:Array<Bool> = [];
	public var callersOfImpure:Array<Int> = [];

	/** Releases transient inliner scratch buffers and committed rollback logs between requests. */
	public function releaseScratch():Void {
		scratch.release();
		formCallers.keepCold();
		calleeCallers.keepCold();
		undoEdgeRun = null;
		undoEdgeIds.truncate(0);
		undoOldEdges.truncate(0);
		undoOldSources.truncate(0);
	}

	/** Estimated transient scratch bytes retained by `IrInlineQueries` outside `QueryDatabase`. */
	public function scratchBytes():Int
		return formsToPack.length * 8 + scratch.transientBytes()
			+ (undoOldEdges.length + undoOldSources.length) * 8;

	/** Lets go of every memo (`IrStageMemos.clear`). */
	public function clear():Void {
		forms.clear();
		callees.clear();
		runs.clear();
		inputs = [];
		asIs = [];
		cleaned = [];
		formsToPack.truncate(0);
		undoEdgeRun = null;
		undoEdgeIds.truncate(0);
		undoOldEdges.truncate(0);
		undoOldSources.truncate(0);
		objectFacts.clear();
		scratch.release();
		scratch.releaseFast();
		forgetIndex();
	}

	/** Lets go of who read what (`indexed`). */
	public function forgetIndex():Void {
		indexed = null;
		formCallers.clear();
		calleeCallers.clear();
		callersOfSource = [];
		outImpure = [];
		callersOfImpure = [];
	}

	/** Takes who read what as kept up to date for `layout` again, once a run has changed it (`changingIndex`). */
	public inline function indexFor(layout:IrInlineLayout):Void
		indexed = layout;

	/** Says that a run changes who read what: until it ends (`indexFor`), the index is for no layout. */
	public inline function changingIndex():Void
		indexed = null;

	static function addReverseEdge(table:Array<Null<Array<Int>>>, targetSlot:Int, callerId:Int, ordered:Bool):Void {
		if (targetSlot >= table.length)
			table.resize(targetSlot + 1 + (targetSlot >> 1));
		var list = table[targetSlot];
		if (list == null) {
			table[targetSlot] = [callerId];
			return;
		}
		var len = list.length;
		if (len > 0 && list[len - 1] == callerId)
			return;
		if (ordered || list.indexOf(callerId) < 0)
			list.push(callerId);
	}

	static function removeReverseEdge(table:Array<Null<Array<Int>>>, targetSlot:Int, callerId:Int):Void {
		if (targetSlot < 0 || targetSlot >= table.length)
			return;
		var list = table[targetSlot];
		if (list != null)
			list.remove(callerId);
	}

	/** Makes who read what (`indexed`) for `layout`, from the reads of its functions' memos, using flat CSR arrays. */
	public function buildReverseDeps(layout:IrInlineLayout, facts:Null<IrStageFacts>, sourceKind:Int,
			impureKind:Int):Void {
		var count = layout.slots.length, slots = layout.slots;
		callersOfSource = [];
		outImpure = [];
		outImpure.resize(count);
		callersOfImpure = [];
		for (i in 0...count)
			outImpure[i] = false;
		// Form and callee slots are dense: build CSR offsets and flat edge arrays in 2 passes (4 allocations total).
		var formCap = forms.capacity(),
			calleeCap = callees.capacity(),
			formIdx = forms.index,
			calleeIdx = callees.index,
			factsIdx = facts == null ? -1 : facts.index;
		var formOffsets = new IntColumn();
		formOffsets.resize(formCap + 1);
		var calleeOffsets = new IntColumn();
		calleeOffsets.resize(calleeCap + 1);
		for (callerId in 0...count) {
			var slot = slots[callerId];
			var n = forms.readsMade(slot);
			for (pos in 0...n) {
				var read = forms.readMade(slot, pos), kind = QueryRead.kind(read), target = QueryRead.key(read);
				if (kind == formIdx)
					formOffsets[target + 1]++;
				else if (kind == calleeIdx)
					calleeOffsets[target + 1]++;
				else if (facts != null && kind == factsIdx) {
					var k = facts.kindOf(target);
					if (k == sourceKind)
						addReverseEdge(callersOfSource, target, callerId, true);
					else if (k == impureKind && !outImpure[callerId]) {
						outImpure[callerId] = true;
						callersOfImpure.push(callerId);
					}
				}
			}
		}
		var formTotal = 0;
		for (s in 0...formCap) {
			formTotal += formOffsets[s + 1];
			formOffsets[s + 1] = formTotal;
		}
		var calleeTotal = 0;
		for (s in 0...calleeCap) {
			calleeTotal += calleeOffsets[s + 1];
			calleeOffsets[s + 1] = calleeTotal;
		}
		var formEdges = new IntColumn();
		formEdges.resize(formTotal);
		var calleeEdges = new IntColumn();
		calleeEdges.resize(calleeTotal);
		var formCursor:Array<Int> = [];
		formCursor.resize(formCap + 1);
		for (i in 0...formCap + 1)
			formCursor[i] = formOffsets[i];
		var calleeCursor:Array<Int> = [];
		calleeCursor.resize(calleeCap + 1);
		for (i in 0...calleeCap + 1)
			calleeCursor[i] = calleeOffsets[i];
		for (callerId in 0...count) {
			var slot = slots[callerId];
			var n = forms.readsMade(slot);
			for (pos in 0...n) {
				var read = forms.readMade(slot, pos), kind = QueryRead.kind(read), target = QueryRead.key(read);
				if (kind == formIdx) {
					var p = formCursor[target];
					formEdges[p] = callerId;
					formCursor[target] = p + 1;
				} else if (kind == calleeIdx) {
					var p = calleeCursor[target];
					calleeEdges[p] = callerId;
					calleeCursor[target] = p + 1;
				}
			}
		}
		formCallers.setCsr(formOffsets, formEdges);
		calleeCallers.setCsr(calleeOffsets, calleeEdges);
		indexed = layout;
	}

	public function removeCallerDeps(callerId:Int, slot:Int, facts:Null<IrStageFacts>, sourceKind:Int,
			impureKind:Int):Void {
		var formIdx = forms.index, calleeIdx = callees.index, factsIdx = facts == null ? -1 : facts.index;
		var n = forms.readsMade(slot);
		for (pos in 0...n) {
			var read = forms.readMade(slot, pos), of = QueryRead.kind(read), target = QueryRead.key(read);
			if (of == formIdx)
				formCallers.remove(target, callerId);
			else if (of == calleeIdx)
				calleeCallers.remove(target, callerId);
			else if (facts != null && of == factsIdx && facts.kindOf(target) == sourceKind)
				removeReverseEdge(callersOfSource, target, callerId);
		}
		if (outImpure[callerId]) {
			outImpure[callerId] = false;
			callersOfImpure.remove(callerId);
		}
	}

	public function addCallerDeps(callerId:Int, slot:Int, facts:Null<IrStageFacts>, sourceKind:Int, impureKind:Int,
			ordered:Bool):Void {
		var formIdx = forms.index, calleeIdx = callees.index, factsIdx = facts == null ? -1 : facts.index;
		var n = forms.readsMade(slot);
		if (n == 0)
			return;
		for (pos in 0...n) {
			var read = forms.readMade(slot, pos), of = QueryRead.kind(read), target = QueryRead.key(read);
			if (of == formIdx)
				formCallers.add(target, callerId, ordered);
			else if (of == calleeIdx)
				calleeCallers.add(target, callerId, ordered);
			else if (facts != null && of == factsIdx) {
				var k = facts.kindOf(target);
				if (k == sourceKind)
					addReverseEdge(callersOfSource, target, callerId, ordered);
				else if (k == impureKind && !outImpure[callerId]) {
					outImpure[callerId] = true;
					callersOfImpure.push(callerId);
				}
			}
		}
	}
}

/**
 * Compact reverse-dependency adjacency table backed by flat CSR arrays (`offsets` + `edges`) built once per layout, with
 * lazy per-slot mutable overrides for the few slots touched by `IrInliner.runFast`.
 */
private class ReverseDepTable {
	var offsets = new IntColumn();
	var edges = new IntColumn();
	var overrides:Null<Map<Int, Array<Int>>> = null;

	public function new() {}

	public function setCsr(offsets:IntColumn, edges:IntColumn):Void {
		this.offsets = offsets;
		this.edges = edges;
		this.overrides = null;
	}

	public function keepCold():Void {
		offsets.keepCold();
		edges.keepCold();
	}

	public function clear():Void {
		offsets = new IntColumn();
		edges = new IntColumn();
		overrides = null;
	}

	public inline function slotLimit():Int
		return offsets.length > 0 ? offsets.length - 1 : 0;

	public inline function hasSlot(slot:Int):Bool {
		var ov = overrides;
		if (ov != null && ov.exists(slot)) {
			var list = ov.get(slot);
			return list != null && list.length > 0;
		}
		return slot >= 0 && slot + 1 < offsets.length && offsets[slot + 1] > offsets[slot];
	}

	public function clearSlot(slot:Int):Void {
		var ov = overrides;
		if (ov == null) {
			ov = new Map<Int, Array<Int>>();
			overrides = ov;
		}
		ov.set(slot, []);
	}

	function ensureMutable(slot:Int):Array<Int> {
		var ov = overrides;
		if (ov == null) {
			ov = new Map<Int, Array<Int>>();
			overrides = ov;
		}
		var existing = ov.get(slot);
		if (existing != null)
			return existing;
		var list:Array<Int> = [];
		if (slot >= 0 && slot + 1 < offsets.length) {
			var start = offsets[slot], end = offsets[slot + 1], prev = -1;
			for (i in start...end) {
				var v = edges[i];
				if (v != prev) {
					prev = v;
					list.push(v);
				}
			}
		}
		ov.set(slot, list);
		return list;
	}

	public function add(slot:Int, callerId:Int, ordered:Bool):Void {
		var list = ensureMutable(slot), len = list.length;
		if (len > 0 && list[len - 1] == callerId)
			return;
		if (ordered || list.indexOf(callerId) < 0)
			list.push(callerId);
	}

	public function remove(slot:Int, callerId:Int):Void {
		if (!hasSlot(slot))
			return;
		var list = ensureMutable(slot);
		while (list.remove(callerId)) {}
	}

	public inline function forEach(slot:Int, @:escaping fn:(Int) -> Void):Void {
		var ov = overrides;
		if (ov != null) {
			var list = ov.get(slot);
			if (list != null) {
				for (caller in list)
					fn(caller);
				return;
			}
		}
		if (slot >= 0 && slot + 1 < offsets.length) {
			var start = offsets[slot], end = offsets[slot + 1], prev = -1;
			for (i in start...end) {
				var v = edges[i];
				if (v != prev) {
					prev = v;
					fn(v);
				}
			}
		}
	}
}

/** Per-run scratch arrays reused across warm `IrInliner.run` calls on a session's `IrInlineQueries`. */
class IrInlinerScratch {
	public final idsByKey:Array<Int> = [];
	public final functions:Array<IrFunction> = [];
	public final done:Array<Null<IrBody>> = [];
	public final heldForms:Array<Null<IrInlinedForm>> = [];
	public final finished:Array<Bool> = [];
	public final splices:Array<Int> = [];
	public final slots:Array<Int> = [];
	public final calleeSlots:Array<Int> = [];
	public final sourceUnchanged:Array<Bool> = [];
	public final cleanedForms:Array<Null<IrFunction>> = [];
	public final edges:Array<Null<IrCallEdges>> = [];
	public final visiting:Array<Bool> = [];
	public final potential:Array<Bool> = [];

	public function new() {}

	/** Empties object-holding arrays at the end of `IrInliner.run` so no `IrFunction`/`IrBody` stays reachable. */
	public function release():Void {
		functions.truncate(0);
		done.truncate(0);
		heldForms.truncate(0);
		cleanedForms.truncate(0);
		edges.truncate(0);
	}

	public function transientBytes():Int
		return (functions.length + done.length + heldForms.length + cleanedForms.length + edges.length) * 8;

	public function releaseFast():Void {
		idsByKey.truncate(0);
		finished.truncate(0);
		splices.truncate(0);
		slots.truncate(0);
		calleeSlots.truncate(0);
		sourceUnchanged.truncate(0);
		visiting.truncate(0);
		potential.truncate(0);
	}

	/** `resize` fills what it adds with null, false or 0, so nothing is written again. */
	public function ensureFastCapacity(count:Int):Void {
		if (done.length < count) {
			done.resize(count);
			heldForms.resize(count);
			cleanedForms.resize(count);
		}
		if (finished.length < count) {
			finished.resize(count);
			splices.resize(count);
			sourceUnchanged.resize(count);
			visiting.resize(count);
			potential.resize(count);
		}
	}
}
