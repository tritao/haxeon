package compiler.semantic;

import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.RecordedQueryKind;
import compiler.query.RecordedQueryKind.RecordedResult;
import compiler.types.analysis.PurityInference.PurityDependencyEntry;

/**
 * One function or class-construction node of `ProgramPurity`, stored as a transactional `RecordedResult` in `StoredPurity`:
 * its purity role, owning module (for `ReadFilter` grouping), recorded `DeclarationFacts` reads, and call dependencies.
 */
class PurityNodeRecord extends PurityDependencyEntry {
	public final role:Int;
	public final module:String;
	public final group:Int;

	public function new(role:Int, module:String, group:Int, revision:Int, reads:Array<Int>,
			dependencies:Null<Map<String, Bool>>) {
		super(revision, reads, dependencies);
		this.role = role;
		this.module = module;
		this.group = group;
	}
}

/**
 * Transactional per-node purity dependency records and `ReadFilter` index on `QueryDatabase` (`program-purity`, ADR 0025 §9).
 *
 * Extends `RecordedQueryKind` so node writes, removals, and rollbacks (`undoUntaken` / `QueryDatabase.rollBack`) participate
 * directly in the database's transaction log, and stale-reader queries reuse `RecordedQueryKind`'s built-in `ReadFilter`
 * grouped by module. Loaded lazily on first use so settled and lazy body-only restarts pay nothing; on a restarted signature,
 * add-module or remove-module edit, unchanged nodes are verified via `DeclarationFacts.currentSince` and reused without
 * re-walking their AST bodies.
 */
class StoredPurity extends RecordedQueryKind {
	public static inline final KIND = "program-purity";

	final facts:DeclarationFacts;

	/** Interned node name -> dense key id. */
	final ids:Map<String, Int> = [];

	/** Dense key id -> node name. */
	final names:Array<String> = [];

	/** Owning module name -> dense `ReadFilter` group id. */
	final groups:Map<String, Int> = [];

	/** Dense `ReadFilter` group id -> owning module name. */
	final groupNames:Array<String> = [];

	public function new(database:QueryDatabase, facts:DeclarationFacts) {
		super(KIND, database);
		this.facts = facts;
		keyIdentity = QueryKeyIdentity.unnamed();
	}

	override function supportsLazyLoad():Bool
		return true;

	/** No computed query reads `StoredPurity`, so undoing purity node writes does not invalidate unrelated computed memos. */
	override function undoesResultsAfter(commit:Int):Bool
		return false;

	override function ownChange(key:Int):Int
		return writtenRevision(key);

	override function readerGroup(result:RecordedResult):Int {
		var record:PurityNodeRecord = cast result;
		return record.group;
	}

	override function keyLimit():Int {
		var factCount = facts.size();
		return factCount > names.length ? factCount : names.length;
	}

	override function sameStored(before:RecordedResult, after:RecordedResult):Bool {
		if (before == after)
			return true;
		var a:PurityNodeRecord = cast before, b:PurityNodeRecord = cast after;
		return a.role == b.role && a.module == b.module && a.revision == b.revision
			&& sameInts(a.reads, b.reads) && sameDeps(a.dependencies, b.dependencies);
	}

	/** Interns node `name` to a dense key id. */
	public function idOf(name:String):Int {
		var id = ids.get(name);
		if (id == null) {
			id = names.length;
			ids.set(name, id);
			names.push(name);
		}
		return id;
	}

	/** Node name for dense key `id`. */
	public inline function nameOf(id:Int):String
		return names[id];

	/** Dense `ReadFilter` group id for owning module `module`. */
	public function groupOf(module:Null<String>):Int {
		var key = module ?? "", known = groups.get(key);
		if (known == null) {
			known = groupNames.length;
			groups.set(key, known);
			groupNames.push(key);
		}
		return known;
	}

	/** Current purity node record at dense key `id`, or null if absent. */
	public inline function nodeAt(id:Int):Null<PurityNodeRecord> {
		var held = result(id);
		return held == null ? null : cast held;
	}

	/** Whether the store or this session holds a node. */
	public function hasNodes():Bool {
		ensureLoaded();
		for (id in 0...names.length)
			if (nodeAt(id) != null)
				return true;
		return false;
	}

	/** Current purity node record for `name`, loading lazily from the store on first access. */
	public function nodeByName(name:String):Null<PurityNodeRecord> {
		ensureLoaded();
		var id = ids.get(name);
		return id == null ? null : nodeAt(id);
	}

	/**
	 * Records or updates node `name` in the current transaction. A node walked again that found what is stored, every read of it
	 * unchanged since it was stored, keeps its stored record: that record is as current as the walk, and an unchanged restart
	 * that walks it writes nothing.
	 */
	public function setNode(name:String, role:Int, module:Null<String>, entry:PurityDependencyEntry):Int {
		var id = idOf(name);
		var modName = module ?? "";
		var before = nodeAt(id);
		if (before != null && before.role == role && before.module == modName && sameInts(before.reads, entry.reads)
			&& sameDeps(before.dependencies, entry.dependencies) && facts.currentSince(before.reads, before.revision))
			return id;
		var record = new PurityNodeRecord(role, modName, groupOf(modName), entry.revision, entry.reads,
			entry.dependencies);
		write(id, record);
		return id;
	}

	/** Removes node `name` in the current transaction if present. */
	public function removeNode(name:String):Void {
		ensureLoaded();
		var id = ids.get(name);
		if (id != null && result(id) != null)
			write(id, null);
	}

	/**
	 * Dense keys of live purity nodes whose recorded `DeclarationFacts` reads may include any fact id in `changes`
	 * and are no longer current (`facts.currentSince`). Uses `RecordedQueryKind`'s built-in `ReadFilter`.
	 */
	public function staleReadersOf(changes:Array<Int>):Array<Int> {
		ensureLoaded();
		if (changes.length == 0)
			return [];
		if (readers.full)
			readers.rebuild(keyLimit(), visit -> forEachResult((key, held) -> {
				var group = readerGroup(held);
				if (group >= 0)
					visit(group, key, held.reads);
			}));
		var factKind = facts.index;
		var readIds = factKind == 0 ? changes : [for (id in changes) QueryRead.of(factKind, id)];
		var found:Map<Int, Bool> = [];
		var stale:Array<Int> = [];
		for (group in 0...readers.groups) {
			var hit = false;
			for (read in readIds)
				if (readers.mayRead(group, read)) {
					hit = true;
					break;
				}
			if (!hit)
				continue;
			for (id in readers.membersOf(group)) {
				if (found.exists(id))
					continue;
				found.set(id, true);
				var rec = nodeAt(id);
				if (rec != null && !facts.currentSince(rec.reads, rec.revision))
					stale.push(id);
			}
		}
		return stale;
	}

	/** Drops all records and interned keys, for a compile that keeps no session. */
	public function clear():Void {
		cancelPendingLoad();
		clearKeys();
		ids.clear();
		names.truncate(0);
		groups.clear();
		groupNames.truncate(0);
	}

	override function changedSince(since:Int):Bool
		return pendingDatabase == null && writtenSince(since);

	override function save(output:QueryStoreWriter, since:Int):Void
		writeNodes(output, storedSince(since));

	/** The nodes of the modules `include` takes, for a snapshot of them. */
	public function snapshotModules(@:escaping include:(String) -> Bool):compiler.query.QueryDatabase.QuerySnapshotSection
		return {
			kind: this,
			write: output -> writeNodes(output, nodesOf(include))
		};

	/** Calls `visit` with each declaration fact the nodes of the modules `include` takes read. */
	public function visitReads(include:(String) -> Bool, visit:(Int) -> Void):Void
		for (id in nodesOf(include)) {
			var record = nodeAt(id);
			if (record != null)
				for (read in record.reads)
					if (QueryRead.kind(read) == facts.index)
						visit(QueryRead.key(read));
		}

	function nodesOf(include:(String) -> Bool):Array<Int> {
		ensureLoaded();
		return [for (id in 0...names.length) {
			var record = nodeAt(id);
			if (record != null && include(record.module)) id;
		}];
	}

	function writeNodes(output:QueryStoreWriter, keys:Array<Int>):Void {
		keys.sort((left, right) -> Reflect.compare(names[left], names[right]));
		output.count(keys.length);
		for (key in keys) {
			output.text(names[key]);
			var rec = nodeAt(key);
			output.flag(rec != null);
			if (rec == null)
				continue;
			output.text(rec.module);
			output.int(rec.role);
			output.int(rec.revision);
			output.count(rec.reads.length);
			output.ints(rec.reads, 0, rec.reads.length);
			var deps = rec.dependencies;
			output.flag(deps != null);
			if (deps != null) {
				var depKeys = [for (dep in deps.keys()) dep];
				depKeys.sort(Reflect.compare);
				output.count(depKeys.length);
				for (dep in depKeys)
					output.text(dep);
			}
		}
	}

	override function loadKeys(input:QueryStoreReader):Void
		loadedMemosAt = input.tell();

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		for (_ in 0...input.count()) {
			var name = input.text();
			var id = idOf(name);
			if (!input.flag()) {
				restoreResult(id, null);
				continue;
			}
			var module = input.text();
			var role = input.int();
			var revision = input.int();
			var readCount = input.count();
			var reads:Array<Int> = [];
			var known = true;
			for (_ in 0...readCount) {
				var read = load.read(input.int());
				if (read < 0)
					known = false;
				reads.push(read);
			}
			var deps:Null<Map<String, Bool>> = null;
			if (input.flag()) {
				var map:Map<String, Bool> = [];
				for (_ in 0...input.count())
					map.set(input.text(), true);
				deps = map;
			}
			if (known)
				restoreResult(id, new PurityNodeRecord(role, module, groupOf(module), revision, reads, deps));
			else
				restoreResult(id, null);
		}
	}

	static function sameInts(left:Array<Int>, right:Array<Int>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameDeps(left:Null<Map<String, Bool>>, right:Null<Map<String, Bool>>):Bool {
		if (left == null || right == null)
			return left == right;
		var count = 0;
		for (key in left.keys()) {
			if (!right.exists(key))
				return false;
			count++;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}
}
