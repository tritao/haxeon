package compiler.semantic;

import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.types.analysis.PurityInference.PurityDependencyEntry;

/** One function or class-construction node of `ProgramPurity`, persisted per module in `StoredPurity`. */
class StoredPurityNode {
	public final name:String;
	public final role:Int;
	public final entry:PurityDependencyEntry;

	public function new(name:String, role:Int, entry:PurityDependencyEntry) {
		this.name = name;
		this.role = role;
		this.entry = entry;
	}
}

/**
 * Persists `ProgramPurity`'s per-module dependency edges and recorded fact reads in the query store (`program-purity`,
 * ADR 0025 §9). Loaded lazily on first use so settled and lazy body-only restarts pay nothing; on a restarted signature,
 * add-module or remove-module edit, unchanged modules' nodes are verified via `DeclarationFacts.currentSince` and reused
 * without re-walking their AST bodies.
 */
@:nullSafety(Strict)
class StoredPurity extends compiler.query.QueryKind.QueryKindBase {
	public static inline final KIND = "program-purity";

	/** By module, the persisted purity nodes, sorted by node name. */
	final byModule:Map<String, Array<StoredPurityNode>> = [];

	/** By module, the database revision at which its purity nodes last changed. */
	final moduleChangedAt:Map<String, Int> = [];

	/** Modules whose purity nodes were retracted since the last save. */
	final removedModules:Map<String, Bool> = [];

	public function new() {
		super(KIND);
		keyIdentity = QueryKeyIdentity.unnamed();
	}

	override function supportsLazyLoad():Bool
		return true;

	/** All persisted purity nodes by node name, loading from the store lazily on first call. */
	public function restoredByName():Map<String, StoredPurityNode> {
		ensureLoaded();
		var result:Map<String, StoredPurityNode> = [];
		for (nodes in byModule)
			for (node in nodes)
				result.set(node.name, node);
		return result;
	}

	/**
	 * Updates the per-module purity nodes to `currentByModule` at `revision`. Unchanged modules keep their previous
	 * `changedAt` so delta saves write only modules whose purity nodes actually changed, and retracted modules are marked
	 * for removal.
	 */
	public function recordModules(currentByModule:Map<String, Array<StoredPurityNode>>, revision:Int):Void {
		ensureLoaded();
		for (module => nodes in currentByModule)
			recordModule(module, nodes, revision);
		var gone = [for (module in byModule.keys()) if (!currentByModule.exists(module)) module];
		for (module in gone)
			removeModule(module);
	}

	/**
	 * Updates the purity nodes of the modules `changedByModule` names, and of those only, at `revision`; a module given no nodes
	 * is retracted, as `recordModules` retracts one it is not given.
	 */
	public function recordChangedModules(changedByModule:Map<String, Array<StoredPurityNode>>, revision:Int):Void {
		ensureLoaded();
		for (module => nodes in changedByModule)
			if (nodes.length == 0)
				removeModule(module);
			else
				recordModule(module, nodes, revision);
	}

	/** `--check-reuse`: the first module whose nodes differ from those `currentByModule` gives it, or null when none does. */
	public function differentModule(currentByModule:Map<String, Array<StoredPurityNode>>):Null<String> {
		ensureLoaded();
		for (module => nodes in currentByModule) {
			nodes.sort((left, right) -> Reflect.compare(left.name, right.name));
			var existing = byModule.get(module);
			if (existing == null || !sameModuleNodes(existing, nodes))
				return module;
		}
		for (module in byModule.keys())
			if (!currentByModule.exists(module))
				return module;
		return null;
	}

	function recordModule(module:String, nodes:Array<StoredPurityNode>, revision:Int):Void {
		nodes.sort((left, right) -> Reflect.compare(left.name, right.name));
		var existing = byModule.get(module);
		if (existing != null && sameModuleNodes(existing, nodes))
			return;
		byModule.set(module, nodes);
		moduleChangedAt.set(module, revision);
		removedModules.remove(module);
	}

	function removeModule(module:String):Void {
		if (!byModule.exists(module))
			return;
		byModule.remove(module);
		moduleChangedAt.remove(module);
		removedModules.set(module, true);
	}

	/**
	 * A rejected build can publish dependency nodes before typing fails. Its revision may
	 * cover the restored source facts, so currentSince alone cannot validate those nodes.
	 * Drop affected modules and let ProgramPurity rebuild them from the accepted sources.
	 */
	override function forgetStateAfter(since:Int):Void {
		var stale = [for (module => at in moduleChangedAt) if (at > since) module];
		for (module in stale)
			removeModule(module);
	}

	override function changedSince(since:Int):Bool {
		for (at in moduleChangedAt)
			if (at > since)
				return true;
		return removedModules.iterator().hasNext();
	}

	override function save(output:QueryStoreWriter, since:Int):Void {
		var written = [for (module => at in moduleChangedAt) if (since == 0 || at > since) module];
		written.sort(Reflect.compare);
		var removed = since == 0 ? [] : [for (module in removedModules.keys()) module];
		removed.sort(Reflect.compare);
		output.count(written.length + removed.length);
		for (module in written) {
			var nodes = byModule.get(module) ?? [];
			output.text(module);
			output.flag(true);
			output.int(moduleChangedAt.get(module) ?? 0);
			output.count(nodes.length);
			for (node in nodes) {
				output.text(node.name);
				output.int(node.role);
				output.int(node.entry.revision);
				output.count(node.entry.reads.length);
				output.ints(node.entry.reads, 0, node.entry.reads.length);
				var deps = node.entry.dependencies;
				output.flag(deps != null);
				if (deps != null) {
					var depKeys = [for (key in deps.keys()) key];
					depKeys.sort(Reflect.compare);
					output.count(depKeys.length);
					for (key in depKeys)
						output.text(key);
				}
			}
		}
		for (module in removed) {
			output.text(module);
			output.flag(false);
		}
		removedModules.clear();
	}

	override function loadKeys(input:QueryStoreReader):Void
		loadedMemosAt = input.tell();

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		for (_ in 0...input.count()) {
			var module = input.text();
			if (!input.flag()) {
				byModule.remove(module);
				moduleChangedAt.remove(module);
				continue;
			}
			var changedAt = input.int();
			var nodes:Array<StoredPurityNode> = [];
			for (_ in 0...input.count()) {
				var name = input.text();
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
					nodes.push(new StoredPurityNode(name, role, new PurityDependencyEntry(revision, reads, deps)));
			}
			byModule.set(module, nodes);
			moduleChangedAt.set(module, changedAt);
		}
	}

	static function sameModuleNodes(left:Array<StoredPurityNode>, right:Array<StoredPurityNode>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var a = left[index], b = right[index];
			if (a.name != b.name || a.role != b.role)
				return false;
			if (a.entry == b.entry)
				continue;
			if (a.entry.revision != b.entry.revision || !sameInts(a.entry.reads, b.entry.reads)
				|| !sameDeps(a.entry.dependencies, b.entry.dependencies))
				return false;
		}
		return true;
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
