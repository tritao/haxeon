package compiler.modules;

import compiler.semantic.UnitKind;
import compiler.compilation.ModuleStructures;
import compiler.compilation.SessionState;
import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.ir.Ir.IrObject;
import compiler.ir.IrSymbol;
import compiler.ir.pipeline.IrProgramInitializers.UnitInitializers;
import compiler.modules.ModuleRecordCodec.ModuleRecordReader;
import compiler.modules.ModuleRecordCodec.ModuleRecordWriter;
import compiler.modules.ModuleRecordCodec.StaleRecord;
import compiler.modules.StoredModuleCodec.MergedDeclarations;
import compiler.modules.StoredModuleCodec.StoredDeclarations;
import compiler.modules.StoredModuleCodec.StoredParse;
import compiler.modules.UnitSelector.RequiredFunctions;
import compiler.modules.UnitSelector.UnitSelection;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.core.WideDigest;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationFacts.LostUnit;
import compiler.semantic.GeneratedNames;
import compiler.semantic.ScannedDependencies.StoredReferences;
import compiler.types.DeclarationTypes.InferredSignature;
import compiler.types.TypedAst.LintFact;
import compiler.types.TypedAst.TypedAnonymous;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedDeclarations;
import compiler.types.TypedDeclarations.ModuleTypedDeclarations;

/**
 * What typing made of each module, kept in the query store (ADR 0025, F3 c): the module's units (`ModuleUnits`) as released
 * functions, their IR being the store's (`ir-generation`, by name), and the module's other products (inferred signatures,
 * declaration type digests, warnings, body references, structures), with the generated declarations retention takes from the last
 * build (`TypedDeclarations`). A restarted session restores a module the first time a build reads it, when its file is the one the
 * record was made from and every unit that had a record still has one (`DeclarationFacts.unitRecord`), so it types the unit again
 * only when what it read changed, as the session it restarts from would have.
 *
 * What a store holds is the committed state when it was written (`capture`); a module is written again once its state is another
 * object, which a build makes whenever it changes the module (`SessionState.writableState`), whose record differs from the one the
 * store holds (each record is stored with its digest).
 */
class StoredModules extends compiler.query.QueryKind.QueryKindBase {
	/** The state to write at the next save (`capture`). */
	var modules:Null<Map<String, ModuleState>> = null;

	/** Every module of the session `capture` took: those `modules` leaves out can own a file a record names. */
	var loaded:Null<Map<String, ModuleState>> = null;

	var declarations:Null<TypedDeclarations> = null;
	var capturedDeclarations:Null<StoredDeclarations> = null;
	var facts:Null<compiler.semantic.DeclarationFacts> = null;

	/** True when the generated declarations were restored and every source they name still matches. */
	var restoredSourcesMatch = false;

	/** The declarations `restore` read: the generated ones alone, each module's own being restored onto the module. */
	var restoredDeclarations:Null<TypedDeclarations> = null;

	/** The units a save leaves out of their modules (`UnitSelection.foreign`); null for a store that holds the session. */
	var leftOut:Null<Map<String, Bool>> = null;

	/**
	 * What the loaded compilation units' code uses of modules outside its own unit (`UnitSelection.required`), which `Compiler`
	 * gives a session such units start; null for any other session.
	 */
	public var required:Null<Array<RequiredFunctions>> = null;

	/** Whether the build in progress restored a unit's module whose code may use what nothing typed (`mayReachUntyped`). */
	var unresolved = false;

	/** By module, what the store holds of it: the digest of its record, and the state it was written from. */
	var written:Map<String, WrittenRecord<ModuleState>> = [];

	/** What the store holds of the declarations: the digest of their record, and what it was written from. */
	var writtenDeclarations:Null<WrittenRecord<StoredDeclarations>> = null;

	/** By module, the record a load found, until a build restores it. */
	final pending:Map<String, StoredRecord> = [];

	var pendingDeclarations:Null<StoredRecord> = null;

	/** The declarations of each compilation unit loaded, of its own code alone (`StoredDeclarations.ofUnit`): a build takes them together. */
	var pendingParts:Array<StoredRecord> = [];

	/** The shared helpers of each compilation unit loaded, of which `pending` holds the last (`UnitSelection.leftOut`). */
	var pendingHelpers:Array<StoredRecord> = [];

	static inline final DECLARATIONS_KEPT = 0;
	static inline final DECLARATIONS_WHOLE = 1;
	static inline final DECLARATIONS_PART = 2;

	/** How many module records the loaded store held, and how many of them builds restored. */
	var loadedRecords = 0;

	var restoredRecords = 0;

	/** Lets go of what the loaded store holds and no build restored, for a session that ends (`SessionState.endSession`). */
	public function releaseLoaded():Void {
		pending.clear();
		pendingDeclarations = null;
		pendingParts = [];
		pendingHelpers = [];
		restoredDeclarations = null;
		written.clear();
		writtenDeclarations = null;
		required = null;
	}

	/** Whether this session took any module from the loaded store. */
	public function restoredAny():Bool
		return restoredRecords > 0;

	/** "restored of loaded", or null for a session no store started. */
	public function restoredReport():Null<String>
		return loadedRecords == 0 ? null : restoredRecords + " of " + loadedRecords;

	/** Whether the last build the store was written from had generated declarations this store cannot hold: then nothing is restored. */
	var restorable = true;

	public function new() {
		super("module-units");
		keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
	}

	/**
	 * Gives the state the next save writes: the session's committed state. A module whose state is another object than the one the
	 * store was written from, or one restored from the store, whose record is the one the store holds (a build typed its units again
	 * to what they were, or left them as restored) is kept as written.
	 *
	 * A module no build took at its current text is left out: a restored one stands as built, and typing then takes what its
	 * static initializers name for typed too (`DemandedBodies.settledModule`).
	 */
	public function capture(state:SessionState):Void {
		var current = [
			for (name => module in state.modules)
				if (module.lastGoodRevision == module.revision) name => module
		];
		modules = current;
		loaded = state.modules;
		declarations = state.typedDeclarations;
		facts = state.declarationFacts;
		var sources:Null<Map<String, SourceFile>> = null;
		function held():Map<String, SourceFile> {
			var known = sources;
			if (known == null)
				sources = known = [for (other in state.modules) other.source.path => other.source];
			return known;
		}
		for (name => module in current) {
			var stored = written.get(name);
			if (stored == null || stored.state == module)
				continue;
			var files = held();
			if (digestOf(output -> writeModule(output, path -> files.get(path), module, facts, declarations))
				.same(stored.digest))
				stored.state = module;
		}
		var declared = StoredDeclarations.of(declarations, state), stored = writtenDeclarations;
		capturedDeclarations = declared;
		if (stored != null && !declarationsWritten(declared)) {
			var files = held();
			if (digestOf(output -> StoredModuleCodec.writeDeclarations(new ModuleRecordWriter(output,
				path -> files.get(path)), declared))
				.same(stored.digest))
				stored.state = declared;
		}
	}

	/**
	 * Serializes a whole query-store segment holding only what `selection` takes of `state` (its modules, their IR functions and
	 * declaration facts, and the generated declarations its code names) for a persistent `CompilationUnitArtifact` (ADR 0005), without disturbing
	 * this `StoredModules` instance's incremental capture state.
	 */
	public function saveUnitSegment(state:SessionState, storeIdentity:String,
			selection:UnitSelection):std.bytes.SegmentedBytes {
		var boot = new UnitInitializers(state.typedDeclarations);
		var unit = new StoredModules(), subset = selection.modules, functions = selection.functions;
		unit.leftOut = selection.leftOut;
		unit.modules = subset;
		unit.declarations = state.typedDeclarations;
		unit.facts = state.declarationFacts;
		unit.capturedDeclarations = StoredDeclarations.ofUnit(unit.declarations, state, selection);
		// Module records depend on declaration facts and the IR of their typed functions. Generation
		// reads structure openness, owner aliases and observable layouts. Pipeline and backend results belong to the project.
		function inUnit(name:String):Bool
			return subset.exists(name);
		function holdsIr(key:Int):Bool
			return functions.exists(key) || boot.needs(IrSymbol.at(key));
		var sections:Array<compiler.query.QueryDatabase.QuerySnapshotSection> = [
			state.declarationFacts.snapshotModules(inUnit, selection.leftOut, state.purity.stored),
			state.purity.stored.snapshotModules(inUnit),
			state.declarationFacts.prints.snapshotModules(inUnit),
			state.declarationFacts.prints.snapshotValidation(name -> selection.compared.exists(name)),
			// Collect required initializers from the actual headers written before selecting generated IR.
			{kind: this, write: output -> unit.writeModules(output, 0, boot)},
			state.irGeneration.snapshotKeys(holdsIr)
		];
		return state.queries.snapshot(storeIdentity,
			sections.concat(state.loweringFacts.snapshotReadBy(state.irGeneration, holdsIr))).segments;
	}

	/** The digest of what `write` writes (`QueryStoreWriter.digesting`). */
	static function digestOf(write:(QueryStoreWriter) -> Void):RecordDigest {
		var output = QueryStoreWriter.digesting();
		write(output);
		return RecordDigest.of(output.takeDigest());
	}

	/** Writes a record in a section of its own, then its digest, which a later session compares without reading the record. */
	static function writeRecord(output:QueryStoreWriter, write:() -> Void):RecordDigest {
		var start = output.beginSection();
		output.startDigest();
		write();
		var digest = RecordDigest.of(output.takeDigest());
		output.endSection(start);
		output.scalar(digest.first);
		output.scalar(digest.second);
		output.scalar(digest.third);
		output.scalar(digest.fourth);
		return digest;
	}

	/** The record `writeRecord` wrote at the reader's position, which steps over it. */
	static function readRecord(input:QueryStoreReader):StoredRecord {
		var at = input.skipSection();
		var first = input.scalar(), second = input.scalar(), third = input.scalar(), fourth = input.scalar();
		return new StoredRecord(input, at, new RecordDigest(first, second, third, fourth));
	}

	/** Whether the store holds the declarations `declared` as they are. */
	function declarationsWritten(declared:StoredDeclarations):Bool {
		var stored = writtenDeclarations;
		if (stored == null)
			return false;
		var state = stored.state;
		return state != null && declared.same(state);
	}

	/** The state the store's record of module `name` was written from: null for none, or for one restored. */
	function writtenState(name:String):Null<ModuleState> {
		var stored = written.get(name);
		return stored == null ? null : stored.state;
	}

	override function changedSince(since:Int):Bool {
		var current = modules;
		if (current == null)
			return false;
		var declared = capturedDeclarations ?? StoredDeclarations.of(declarations, null);
		if (!declarationsWritten(declared))
			return true;
		for (name => state in current)
			if (writtenState(name) != state)
				return true;
		for (name in written.keys())
			if (!current.exists(name))
				return true;
		return false;
	}

	override function save(output:QueryStoreWriter, since:Int):Void
		writeModules(output, since, null);

	function writeModules(output:QueryStoreWriter, since:Int, boot:Null<UnitInitializers>):Void {
		var current = modules ?? new Map<String, ModuleState>();
		if (since == 0)
			written.clear();
		var changed = [for (name => state in current) if (writtenState(name) != state) name],
			removed = [for (name in written.keys()) if (!current.exists(name)) name];
		changed.sort(Reflect.compare);
		removed.sort(Reflect.compare);
		var sources:Map<String, SourceFile> = [for (state in loaded ?? current) state.source.path => state.source];
		function held(path:String):Null<SourceFile>
			return sources.get(path);
		output.count(changed.length + removed.length);
		for (name in changed) {
			var state = current.get(name);
			if (state == null)
				continue;
			final moduleState = state;
			output.text(name);
			output.flag(true);
			var digest = writeRecord(output,
				() -> writeModule(output, held, moduleState, facts, declarations, boot, leftOut));
			written.set(name, new WrittenRecord(moduleState, digest));
		}
		for (name in removed) {
			output.text(name);
			output.flag(false);
			written.remove(name);
		}
		var declared = capturedDeclarations ?? StoredDeclarations.of(declarations, null),
			writes = since == 0 || !declarationsWritten(declared);
		if (boot != null && writes)
			boot.include(declared.classes);
		output.scalar(!writes ? DECLARATIONS_KEPT : boot != null ? DECLARATIONS_PART : DECLARATIONS_WHOLE);
		if (writes)
			writtenDeclarations = new WrittenRecord(declared,
				writeRecord(output,
				() -> StoredModuleCodec.writeDeclarations(new ModuleRecordWriter(output, held), declared)));
	}

	override function finishLoad():Void
		for (_ in pending)
			loadedRecords++;

	override function loadMemos(input:QueryStoreReader, load:compiler.query.QueryStore.QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		for (_ in 0...input.count()) {
			var name = input.text();
			if (input.flag()) {
				var record = readRecord(input);
				pending.set(name, record);
				if (name == SharedHelperModule.NAME)
					pendingHelpers.push(record);
			} else
				pending.remove(name);
		}
		switch input.scalar() {
			case DECLARATIONS_KEPT:
			case DECLARATIONS_WHOLE:
				pendingDeclarations = readRecord(input);
				pendingParts = [];
				pendingHelpers = [];
			case DECLARATIONS_PART:
				pendingParts.push(readRecord(input));
			default:
				throw new compiler.core.InternalError("invalid declarations record in query store");
		}
	}

	override function loadKeys(input:QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Loaded records of modules restored during the build in progress, dropped once the build commits (`commitWrites`). */
	var restoredInBuild:Array<String> = [];

	var restoredDeclarationsInBuild = false;

	override function commitWrites(commit:Int):Void {
		if (restoredDeclarationsInBuild) {
			pendingDeclarations = null;
			pendingParts = [];
			restoredDeclarationsInBuild = false;
			if (!restorable)
				pending.clear();
		}
		if (restoredInBuild.length > 0) {
			for (name in restoredInBuild)
				pending.remove(name);
			restoredInBuild = [];
		}
	}

	override function undoAfter(commit:Int):Void {
		restoredInBuild = [];
		restoredDeclarationsInBuild = false;
	}

	/**
	 * Whether the session's typed declarations are still those `restore` read: the generated declarations alone, with each module's
	 * own on the module (`ModuleState.typedDeclarations`), rather than the whole program a build typed.
	 */
	public function holdsRestoredDeclarations(state:SessionState):Bool {
		var restored = restoredDeclarations;
		return restored != null && state.typedDeclarations == restored;
	}

	/**
	 * Whether the loaded store's `ProgramNames` alias universe and entry module match this build, so unchanged restored
	 * modules already have current declaration prints (`DeclarationFacts.prints`, ADR 0025, F5.3).
	 */
	public function sameRestoredUniverse(state:SessionState, entryModule:String, universeDigest:String):Bool
		return restoredSourcesMatch && restorable && state.lastBuild.entryModule == entryModule
			&& state.lastBuild.aliasUniverseDigest != "" && state.lastBuild.aliasUniverseDigest == universeDigest;

	/**
	 * Whether a restarted build that did not settle whole can reuse restored `ModuleTypedDeclarations` for unchanged modules
	 * when no declaration fact moves in this build (ADR 0025, F5.3).
	 */
	public function canReuseDeclarationsOnRestart(state:SessionState, names:Array<String>, entryModule:String,
			nativeAbiTarget:String, universeDigest:String):Bool {
		if (!sameRestoredUniverse(state, entryModule, universeDigest) || state.typedDeclarations == null)
			return false;
		var semanticProgram = state.semanticProgram;
		if (semanticProgram != null) {
			if (!semanticProgram.isLazy)
				return false;
		}
		if (state.lastBuild.nativeAbiTarget != nativeAbiTarget)
			return false;
		if (!SessionState.sameDependencies(state.lastBuild.moduleOrder, names))
			return false;
		return restoredRecords > 0;
	}

	/**
	 * Whether the build in progress restored code that uses a function nothing holds typed: the units of a session are saved apart,
	 * so a unit's code can name one of a module no unit holds, whose text changed, or whose unit was saved by a build that never
	 * reached it. The build then follows all the program reaches, as a restored body is otherwise taken as settled with everything
	 * it names.
	 */
	public function mayReachUntyped():Bool
		return unresolved;

	/** Whether every function the loaded units' code uses is typed in `state`. */
	static function resolved(required:Array<RequiredFunctions>, state:SessionState):Bool {
		for (needed in required) {
			var module = state.modules.get(needed.module);
			if (module == null)
				return false;
			for (name in needed.functions)
				if (!module.units.hasTyped(name))
					return false;
		}
		return true;
	}

	/** Whether the loaded store holds a record for module `name` that has not yet been committed away. */
	public function hadStoredModule(name:String):Bool
		return pending.exists(name);

	/** Whether the loaded store has any pending module records whose outlines can be restored. */
	public function hasPendingOutlines():Bool
		return loadedRecords > 0 && pending.iterator().hasNext();

	/** The persisted outline of `module` (`storedOutline`), or null. */
	public function restoreOutline(module:ModuleState):Null<ModuleOutline> {
		var stored = storedOutline(module);
		return stored == null ? null : stored.outline;
	}

	/**
	 * The persisted outline of `module` from the loaded store when its source matches, with what its parse told the session
	 * (`StoredParse`), or null: lets `resolveGraph` discover dependencies and declared classes without parsing the file. Does not
	 * consume the pending record, which `restore` still reads for the module's typed units and products.
	 */
	public function storedOutline(module:ModuleState):Null<StoredOutline> {
		var record = pending.get(module.name);
		if (record == null)
			return null;
		var input = record.open();
		if (input.scalar() != module.source.contentHash() || input.scalar() != module.source.secondContentHash()
			|| input.count() != module.source.bytes.length)
			return null;
		// The module's static extension key, which `restore` reads.
		input.text();
		input.enterSection();
		var outline = ModuleOutline.read(input);
		return outline == null ? null : new StoredOutline(outline, StoredParse.read(input));
	}

	/**
	 * Restores, into the build's state, the stored modules among `names` that this process has not typed yet: their units, IR and
	 * products. A module whose file changed since, or whose record names a file that did, or one of whose units lost what it read,
	 * is left to be typed.
	 */
	public function restore(state:SessionState, names:Array<String>, rollback:Map<String, ModuleState>,
			missing:Map<Int, LostUnit>, ?forceDemandUnits:Map<String, Bool>):Void {
		unresolved = false;
		restoredInBuild = [];
		restoredDeclarationsInBuild = false;
		var declared = pendingDeclarations;
		if (declared == null && pendingParts.length == 0 && !pending.iterator().hasNext())
			return;
		var byPath:Map<String, SourceFile> = [for (module in state.modules) module.source.path => module.source];
		var byAbsolutePath:Null<Map<String, SourceFile>> = null;
		function fileOf(path:String):Null<SourceFile> {
			var found = byPath.get(path);
			if (found != null)
				return found;
			var absolute = byAbsolutePath;
			if (absolute == null) {
				absolute = [];
				for (module in state.modules) {
					var sourcePath = module.source.path;
					if (sourcePath != "")
						try {
							absolute.set(compiler.core.Paths.key(sys.FileSystem.absolutePath(sourcePath)),
								module.source);
						} catch (_:Exception) {}
				}
				byAbsolutePath = absolute;
			}
			return try absolute.get(compiler.core.Paths.key(sys.FileSystem.absolutePath(path)))
				catch (_:Exception) null;
		}
		if (declared != null) {
			restoredDeclarationsInBuild = true;
			// The store holds the record, restored or not: a save compares the build's declarations with its digest (`capture`).
			writtenDeclarations = new WrittenRecord(null, declared.digest);
			if (state.typedDeclarations == null) {
				var input = declared.open();
				restorable = input.flag();
				if (restorable)
					try {
						var reader = ModuleRecordReader.forPreviousDeclarations(input, fileOf);
						var restored = StoredModuleCodec.readDeclarations(reader);
						state.typedDeclarations = restored.declarations;
						restoredDeclarations = restored.declarations;
						state.purity.restoreFromStore(restored.pure, restored.noReturn,
							restored.outsidePure, restored.outsideNoReturn, restored.annotatedPure,
							restored.purityTables);
						state.lastBuild.restore(restored);
						state.lifetimeGroups = restored.lifetimeGroups;
						// Keep history for retention, but check declarations again if any origin changed.
						restoredSourcesMatch = reader.sourcesMatch;
					} catch (_:StaleRecord) {
						restorable = false;
					}
			}
		}
		if (pendingParts.length > 0) {
			restoredDeclarationsInBuild = true;
			if (state.typedDeclarations == null)
				restoreParts(state, fileOf);
		}
		if (!restorable || state.typedDeclarations == null)
			return;
		var facts = state.declarationFacts;
		var skipped:Map<String, Bool> = [], restoredGenerated:Map<String, Bool> = [];
		for (name in names) {
			var record = pending.get(name), module = state.modules.get(name);
			if (record == null || module == null)
				continue;
			restoredInBuild.push(name);
			if (module.units.all.iterator().hasNext())
				continue;
			var input = record.open();
			var contentHash = input.scalar(),
				secondContentHash = input.scalar(),
				length = input.count(),
				staticExtensionKey = input.text();
			// The units the store holds were typed under the module's static extensions: a module whose text changed keeps those its
			// edit does not reach (through the facts), so it takes the key they were typed under, or each of its functions would be
			// typed again as though its static extensions changed.
			if (module.staticExtensionKey() == "" && staticExtensionKey != "")
				state.writableState(name, rollback).writableSessionRecord().staticExtensionKey = staticExtensionKey;
			var stored:Null<RestoredModule> = null;
			if (contentHash == module.source.contentHash() && secondContentHash == module.source.secondContentHash()
				&& length == module.source.bytes.length)
				try {
					var read = readModule(input, fileOf, staticExtensionKey, module.outline);
					// The units also read the files `@:embed` read, which the source hash does not cover.
					if (!read.parse.embeddedChanged())
						stored = name == SharedHelperModule.NAME && pendingHelpers.length > 1
							? sharedHelpers(state, fileOf) : read;
				} catch (_:StaleRecord) {}
				else {
					// The shared helpers a module holds for a declaration in it do not depend on its text, only on what their
					// records read. Specializations additionally validate their declaration span. Facts still govern reuse.
					var helpers:Array<RestoredUnit> = [];
					try {
						input.skipSection(); // the outline
						StoredParse.read(input);
						input.text(); // canonical scope
						var reader = new ModuleRecordReader(input, fileOf);
						// What the bodies named before the edit: one that names less now may have been the last to reach a library body.
						state.writableState(name, rollback).writableSessionRecord().bodyReferences =
							readBodyReferences(input, reader);
						readUnits(input, reader, helpers, true);
					} catch (_:StaleRecord) {
						// The first source-bound header may be stale. Earlier complete units are still usable.
					}
					for (unit in helpers) {
						if (unit.madeFor != null)
							continue;
						var record = facts.unitRecord(facts.existing(FactAspect.Unit, unit.name));
						if (!unit.recorded || record == null || record.module != name
							|| (!record.standalone && !specialization(unit.name))
							|| state.irGeneration.kept(IrSymbol.of(unit.name).id) == null
							|| unit.dependents.exists(dependent -> !completeUnit(dependent, state, facts)))
							continue;
						applyUnit(unit, state.writableState(name, rollback), state, forceDemandUnits);
						restoredGenerated.set(unit.name, true);
						for (dependent in unit.dependents)
							applyUnit(dependent, state.writableState(name, rollback), state, forceDemandUnits);
					}
				}
			if (stored == null || !complete(stored, state, facts)) {
				skipped.set(name, true);
				continue;
			}
			apply(stored, state.writableState(name, rollback), state, forceDemandUnits);
			// The store holds the record as restored. The build may still change the module it goes on with, so the state is not
			// taken as written: a save compares the module's record with this digest (`capture`).
			written.set(name, new WrittenRecord(null, record.digest));
			restoredRecords++;
		}
		var needed = required;
		if (needed != null && restoredInBuild.length > 0) {
			unresolved = !resolved(needed, state);
			facts.invalidateMissingUnits((name, unit) -> {
				var module = state.modules.get(name);
				return UnitSelector.generated(unit) && (module == null || !module.units.hasTyped(unit));
			}, missing);
		} else if (!compiler.core.Maps.isEmpty(skipped))
			facts.invalidateMissingUnits((name, unit) -> skipped.exists(name) && !restoredGenerated.exists(unit)
				&& UnitSelector.generated(unit), missing);
	}

	/** The shared helpers of the loaded units as one module: each helper once, of those whose record and code were loaded. */
	function sharedHelpers(state:SessionState, @:escaping fileOf:(String) -> Null<SourceFile>):RestoredModule {
		var facts = state.declarationFacts, taken:Map<String, Bool> = [], merged:Null<RestoredModule> = null;
		for (record in pendingHelpers) {
			var input = record.open();
			input.scalar();
			input.scalar();
			input.count();
			var part = readModule(input, fileOf, input.text(), null),
				units = part.units.filter(unit -> !taken.exists(unit.name) && completeUnit(unit, state, facts)),
				into = merged ?? part.withoutUnits();
			merged = into;
			for (unit in units)
				taken.set(unit.name, true);
			into.addUnits(part, units);
		}
		if (merged == null)
			throw new compiler.core.InternalError("no shared helpers to restore");
		return merged;
	}

	/**
	 * Takes the declarations of the loaded units together. They stand for no build: a unit was saved by whichever program compiled
	 * it first, so what one build alone says (its modules, entry and order) is in none of them (`StoredDeclarations.ofUnit`).
	 */
	function restoreParts(state:SessionState, @:escaping fileOf:(String) -> Null<SourceFile>):Void {
		var merged = new MergedDeclarations();
		try {
			for (part in pendingParts) {
				var input = part.open();
				if (!input.flag()) {
					restorable = false;
					return;
				}
				merged.add(StoredModuleCodec.readDeclarations(ModuleRecordReader.forPreviousDeclarations(input,
					fileOf)));
			}
		} catch (_:StaleRecord) {
			restorable = false;
			return;
		}
		var declarations = merged.declarations();
		restorable = true;
		state.typedDeclarations = declarations;
		restoredDeclarations = declarations;
		restoredSourcesMatch = false;
		state.purity.restoreFromStore(merged.pure, merged.noReturn, [], [], merged.annotatedPure);
	}

	// A generic function lives with its declaration. A shared helper lives with its subject, which can be in a different
	// module from every caller, or in the shared helper module for a type no declaration owns (`SharedHelperModule`).
	static function specialization(name:String):Bool
		return GeneratedNames.isSpecialization(name) && !GeneratedNames.inOwnerSpecialization(name);

	static function complete(stored:RestoredModule, state:SessionState,
			facts:compiler.semantic.DeclarationFacts):Bool {
		for (unit in stored.units)
			if (!completeUnit(unit, state, facts))
				return false;
		return true;
	}

	static function completeUnit(unit:RestoredUnit, state:SessionState,
			facts:compiler.semantic.DeclarationFacts):Bool
		return !(unit.recorded && facts.unitRecord(facts.existing(FactAspect.Unit, unit.name)) == null)
			&& !(unit.typed != null && !unit.irDeferred && state.irGeneration.kept(IrSymbol.of(unit.name).id) == null);

	static function applyUnit(unit:RestoredUnit, module:ModuleState, state:SessionState,
			?forceDemandUnits:Map<String, Bool>):Void {
		// A unit asked for again may have its IR: it is typed for what is made with it, a dispatch entry the store holds the header of.
		if (forceDemandUnits != null && forceDemandUnits.exists(unit.name)) {
			if (unit.openedStructures != null)
				module.units.setOpenedStructures(unit.name, unit.openedStructures);
			if (unit.lintFacts != null)
				module.units.setLintFacts(unit.name, unit.lintFacts);
			module.units.setIrPending(unit.name, true);
			return;
		}
		var typed = unit.typed;
		if (typed != null) {
			module.units.setTyped(unit.name, typed, module.revision, unit.openedStructures);
			if (!unit.irDeferred)
				module.units.setIr(unit.name, state.irGeneration.kept(IrSymbol.of(unit.name).id));
			module.units.setMade(unit.name, unit.made);
		} else if (unit.openedStructures != null)
			module.units.setOpenedStructures(unit.name, unit.openedStructures);
		if (unit.lintFacts != null)
			module.units.setLintFacts(unit.name, unit.lintFacts);
		if (unit.typedBody)
			module.units.setTypedBody(unit.name, true);
		if (unit.irPending)
			module.units.setIrPending(unit.name, true);
		if (unit.irDeferred)
			module.units.setIrDeferred(unit.name, true);
		if (unit.deferredMentions != null)
			module.units.setDeferredMentions(unit.name, unit.deferredMentions);
	}

	static function apply(stored:RestoredModule, module:ModuleState, state:SessionState,
			?forceDemandUnits:Map<String, Bool>):Void {
		for (unit in stored.units)
			applyUnit(unit, module, state, forceDemandUnits);
		// The module was built at this text in the session the store was written from, as if this one had built it.
		module.commitLastGood();
		if (module.outline == null)
			module.outline = stored.outline;
		stored.parse.applyTo(module);
		if (stored.anchorKeys.length > 0)
			module.source.declareAnchors(stored.anchorStarts, stored.anchorEnds, stored.anchorKeys);
		module.typedDeclarations = stored.declarations;
		var record = module.writableSessionRecord();
		record.canonicalScope = stored.canonicalScope;
		record.staticExtensionKey = stored.staticExtensionKey;
		record.inferredSignatures = stored.inferredSignatures;
		record.declarationTypeDigests = stored.declarationTypeDigests;
		record.bodyReferences = stored.bodyReferences;
		record.structures = stored.structures;
		module.typingWarnings = stored.typingWarnings;
		module.parseWarnings = stored.parseWarnings;
	}

	/** Structural equality on persisted source-declaration headers (forwards to `StoredModuleCodec.sameModuleDeclarations`). */
	public static function sameModuleDeclarations(left:ModuleTypedDeclarations, right:ModuleTypedDeclarations):Bool
		return StoredModuleCodec.sameModuleDeclarations(left, right);

	/**
	 * The units written are those with IR (a unit without, typed by a build that did not lower it, is typed again), the bodies
	 * typed and dropped since (`ModuleUnit.typedBody` alone), and the units with structure openings or lint facts, such as a field
	 * initializer.
	 */
	static function writeModule(output:QueryStoreWriter, @:escaping held:(String) -> Null<SourceFile>,
			state:ModuleState,
			facts:Null<compiler.semantic.DeclarationFacts>,
			declarations:Null<TypedDeclarations>, ?boot:UnitInitializers, ?leftOut:Map<String, Bool>):Void {
		var writer = new ModuleRecordWriter(output, held);
		output.scalar(state.source.contentHash());
		output.scalar(state.source.secondContentHash());
		output.count(state.source.byteLength);
		output.text(state.staticExtensionKey());
		// In a section of its own: the module graph reads it, and what restores the module then steps over it.
		var outlineStart = output.beginSection();
		ModuleOutline.write(output, state.outline);
		output.endSection(outlineStart);
		StoredParse.write(output, state);
		output.text(state.canonicalScope());
		// Before the units, whose spans an edited module's record may no longer give.
		writeBodyReferences(output, writer, state.sessionRecord);
		// Put compiler-owned helpers first so an edited module can read them before any stale source span.
		var helpers:Array<String> = [], specializations:Array<String> = [], names:Array<String> = [];
		for (name => unit in state.units.all) {
			if (leftOut != null && leftOut.exists(name))
				continue;
			var typed = unit.typed;
			if (unit.ir != null && typed != null && !unit.irPending && independentHelper(typed))
				helpers.push(name);
			else if (unit.ir != null && typed != null && !unit.irPending && specialization(name))
				specializations.push(name);
			else if ((unit.ir != null && typed != null) || unit.irDeferred || unit.typedBody
				|| unit.openedStructures != null || unit.lintFacts != null)
				names.push(name);
		}
		names.sort(Reflect.compare);
		// The functions made for a helper or a specialization are written with it: their objects are what its IR constructs.
		var made = takeMadeFor(state, helpers.concat(specializations), names);
		if (specializations.length > 0) {
			specializations.sort(Reflect.compare);
			names = specializations.concat(names);
		}
		if (helpers.length > 0) {
			helpers.sort(Reflect.compare);
			names = helpers.concat(names);
		}
		output.count(names.length);
		for (name in names) {
			writeUnit(output, writer, state, name, facts, declarations);
			var dependents = made.get(name);
			output.count(dependents == null ? 0 : dependents.length);
			if (dependents != null)
				for (dependent in dependents)
					writeUnit(output, writer, state, dependent, facts, declarations);
		}
		// A module the session never wrote a record for has none to store.
		var record = state.sessionRecord ?? new ModuleSessionRecord(),
			inferredSignatures = record.inferredSignatures,
			declarationTypeDigests = record.declarationTypeDigests;
		var signatures = [for (key in inferredSignatures.keys()) key];
		signatures.sort(Reflect.compare);
		output.count(signatures.length);
		for (key in signatures) {
			var signature = inferredSignatures.get(key);
			if (signature == null)
				continue;
			output.text(key);
			output.count(signature.arguments.length);
			for (argument in signature.arguments) {
				output.flag(argument != null);
				if (argument != null)
					writer.types.type(argument);
			}
			var result = signature.result;
			output.flag(result != null);
			if (result != null)
				writer.types.type(result);
		}
		var digests = [for (key in declarationTypeDigests.keys()) key];
		digests.sort(Reflect.compare);
		output.count(digests.length);
		for (key in digests) {
			output.text(key);
			output.text(declarationTypeDigests.get(key) ?? "");
		}
		var warned = [for (key in state.typingWarnings.keys()) key];
		warned.sort(Reflect.compare);
		output.count(warned.length);
		for (key in warned) {
			output.text(key);
			writer.diagnostics(state.typingWarnings.get(key));
		}
		writer.diagnostics(state.parseWarnings);
		var structures = state.structures();
		output.flag(structures != null);
		if (structures != null) {
			var held = [
				for (index in 0...structures.units.length)
					if (leftOut == null || !leftOut.exists(structures.units[index])) index
			];
			writer.texts([for (index in held) structures.units[index]]);
			for (index in held) {
				var types = structures.types[index];
				output.count(types.length);
				for (entry in types) {
					output.text(entry.name);
					output.count(entry.fields.length);
					for (field in entry.fields)
						writer.types.anonymousField(field);
				}
			}
		}
		var moduleDeclarations:Null<ModuleTypedDeclarations> = ModuleTypedDeclarations.forModule(state.name,
			state.outline, declarations);
		if (moduleDeclarations == null)
			moduleDeclarations = state.typedDeclarations;
		if (boot != null && moduleDeclarations != null)
			boot.include(moduleDeclarations.classes);
		// Separate writer so anonymous-type back-references do not depend on whether `units` were restored or freshly typed.
		StoredModuleCodec.writeModuleDeclarations(new ModuleRecordWriter(output, held), moduleDeclarations);
		var anchors = state.source.anchorDeclarations();
		output.count(anchors.keys.length);
		for (index in 0...anchors.keys.length) {
			output.count(anchors.starts[index]);
			output.count(anchors.ends[index]);
			output.text(anchors.keys[index]);
		}
	}

	/**
	 * Takes out of `names` the functions typing made for one of `roots` (lambdas, function adapters and the rest, by their
	 * `origin` chain), and returns them by root. A module whose text changed gives back only its helpers and specializations
	 * (`readUnits`), with their IR, which constructs objects these functions own: they come back with their root, or not at all.
	 */
	static function takeMadeFor(state:ModuleState, roots:Array<String>,
			names:Array<String>):Map<String, Array<String>> {
		var made:Map<String, Array<String>> = [];
		if (roots.length == 0)
			return made;
		var isRoot:Map<String, Bool> = [for (root in roots) root => true], rest:Array<String> = [];
		for (name in names) {
			var unit = state.units.get(name),
				typed = unit == null || unit.irPending || (unit.ir == null && !unit.irDeferred) ? null : unit.typed,
				origin = typed == null ? null : typed.origin,
				// A lambda in a lambda has its enclosing lambda as origin: no chain is longer than the module's functions.
				steps = names.length;
			while (origin != null && !isRoot.exists(origin) && steps-- > 0) {
				var outer = state.units.typed(origin);
				origin = outer == null ? null : outer.origin;
			}
			if (origin == null || !isRoot.exists(origin)) {
				rest.push(name);
				continue;
			}
			var group = made.get(origin);
			if (group == null)
				made.set(origin, group = []);
			group.push(name);
		}
		names.truncate(0);
		for (name in rest)
			names.push(name);
		return made;
	}

	static function writeUnit(output:QueryStoreWriter, writer:ModuleRecordWriter, state:ModuleState, name:String,
			facts:Null<compiler.semantic.DeclarationFacts>, declarations:Null<TypedDeclarations>):Void {
		var unit = state.units.get(name);
		if (unit == null)
			throw new compiler.core.InternalError('the stored unit "$name" is not the module\'s');
		var persistDeferred = unit.irDeferred;
		output.text(name);
		output.flag(unit.typedBody);
		output.flag(unit.irPending);
		output.flag(persistDeferred);
		// A unit's openings are kept without a typed function too: a field initializer's (`publishOpenedStructures`).
		var opened = unit.openedStructures;
		output.flag(opened != null);
		if (opened != null) {
			var keys = [for (key in opened.keys()) key];
			keys.sort(Reflect.compare);
			writer.texts(keys);
		}
		writeLintFacts(output, writer, unit.lintFacts);
		var typed = (unit.ir == null && !persistDeferred) || unit.irPending ? null : unit.typed;
		output.flag(typed != null);
		if (typed == null)
			return;
		output.flag(facts != null && facts.unitRecord(facts.existing(FactAspect.Unit, name)) != null);
		writer.header(typed);
		var made = unit.made ?? [];
		output.count(made.length);
		for (object in made)
			output.bytes(compiler.ir.codec.CanonicalIrCodec.encodeObject(object));
		if (persistDeferred) {
			var dm = typed.releasedReaches == null
				? compiler.compilation.ModuleFunctionEdges.deferredMentionsOf(typed,
				unit.enumSpecializations, declarations == null ? null : declarations.genericOwnerAliases)
				: unit.deferredMentions;
			output.flag(dm != null);
			if (dm != null) {
				writer.texts(dm.classes);
				writer.texts(dm.enums);
			}
		}
	}

	/** A unit's lint facts (`ModuleUnit.lintFacts`): each a tag and its fields, the unit being the one they are written with. */
	static function writeBodyReferences(output:QueryStoreWriter, writer:ModuleRecordWriter,
			record:Null<ModuleSessionRecord>):Void {
		if (record == null) {
			output.count(0);
			return;
		}
		var bodyReferences = record.bodyReferences,
			referencing = [for (key in bodyReferences.keys()) key];
		referencing.sort(Reflect.compare);
		output.count(referencing.length);
		for (key in referencing) {
			var references = bodyReferences.get(key) ?? StoredReferences.EMPTY;
			output.text(key);
			writer.texts(references.values);
			output.count(references.typesStart);
			output.count(references.methodsStart);
		}
	}

	static function readBodyReferences(input:QueryStoreReader,
			reader:ModuleRecordReader):Map<String, StoredReferences> {
		var bodyReferences:Map<String, StoredReferences> = [];
		for (_ in 0...input.count()) {
			var key = input.text(), values = reader.texts(), typesStart = input.count();
			bodyReferences.set(key, new StoredReferences(values, typesStart, input.count()));
		}
		return bodyReferences;
	}

	static function writeLintFacts(output:QueryStoreWriter, writer:ModuleRecordWriter,
			facts:Null<Array<LintFact>>):Void {
		output.flag(facts != null);
		if (facts == null)
			return;
		output.count(facts.length);
		for (fact in facts)
			switch fact {
				case Unbound(local):
					output.count(0);
					writer.span(local.span);
					output.text(local.name);
					output.text(local.what);
				case NonExceptionThrown(thrown):
					output.count(1);
					writer.span(thrown.span);
					output.text(thrown.thrown);
				case TrailingValue(lambda):
					output.count(2);
					writer.span(lambda.span);
					output.flag(lambda.arrowAgrees);
				case IntegerText(use):
					output.count(3);
					writer.span(use.span);
					output.text(use.operation);
				case TypedefMutated(mutation):
					output.count(4);
					writer.span(mutation.span);
					output.text(mutation.typeName);
					output.text(mutation.field);
				case ResultDiscarded(result):
					output.count(5);
					writer.span(result.span);
					output.text(result.typeName);
				case DisposableUnclosed(disposable):
					output.count(6);
					writer.span(disposable.span);
					output.text(disposable.name);
					output.text(disposable.typeName);
				case MutexWithoutDefer(release):
					output.count(7);
					writer.span(release.span);
					output.text(release.receiver);
			}
	}

	static function readLintFacts(input:QueryStoreReader, reader:ModuleRecordReader,
			unit:String):Null<Array<LintFact>> {
		if (!input.flag())
			return null;
		return [for (_ in 0...input.count()) {
			var tag = input.count(), span = reader.span();
			switch tag {
				case 0:
					var name = input.text();
					Unbound({name: name, span: span, what: input.text(), unit: unit});
				case 1: NonExceptionThrown({span: span, thrown: input.text(), unit: unit});
				case 2: TrailingValue({span: span, arrowAgrees: input.flag(), unit: unit});
				case 3: IntegerText({span: span, operation: input.text(), unit: unit});
				case 4:
					var typeName = input.text();
					TypedefMutated({span: span, typeName: typeName, field: input.text(), unit: unit});
				case 5:
					ResultDiscarded({span: span, typeName: input.text(), unit: unit});
				case 6:
					var name = input.text();
					DisposableUnclosed({span: span, name: name, typeName: input.text(), unit: unit});
				case 7:
					MutexWithoutDefer({span: span, receiver: input.text(), unit: unit});
				case _: throw new compiler.core.InternalError("invalid lint fact in a module record");
			}
		}];
	}

	static function independentHelper(fn:TypedFunction):Bool
		return fn.span.generatedReason != null && compiler.types.typing.HelperRequests.originSubject(fn.origin) == ""
			&& UnitKind.sharedHelper(fn.name);

	/**
	 * Reads each unit with the functions made for it (`takeMadeFor`), a group only as a whole. With `generatedOnly`, for a
	 * module whose text changed, stops at the first unit that is no helper or specialization.
	 */
	static function readUnits(input:QueryStoreReader, reader:ModuleRecordReader, units:Array<RestoredUnit>,
			generatedOnly:Bool):Void {
		for (_ in 0...input.count()) {
			var name = input.text();
			if (generatedOnly && !UnitSelector.generated(name))
				break;
			var unit = readUnit(input, reader, name, generatedOnly);
			if (unit == null)
				break;
			var dependents:Array<RestoredUnit> = [];
			for (_ in 0...input.count()) {
				var dependent = readUnit(input, reader, input.text(), false);
				if (dependent == null)
					throw new compiler.core.InternalError('a unit stored with "$name" was not read');
				dependent.madeFor = name;
				dependents.push(dependent);
			}
			units.push(unit);
			for (dependent in dependents) {
				unit.dependents.push(dependent);
				units.push(dependent);
			}
		}
	}

	/** The unit `name`; null for one `generatedOnly` does not take, whose record is then not read past. */
	static function readUnit(input:QueryStoreReader, reader:ModuleRecordReader, name:String,
			generatedOnly:Bool):Null<RestoredUnit> {
		var typedBody = input.flag(), irPending = input.flag(), irDeferred = input.flag();
		var opened:Null<Map<String, Bool>> = input.flag() ? [for (key in reader.texts()) key => true] : null;
		var lintFacts = readLintFacts(input, reader, name);
		if (!input.flag()) {
			if (generatedOnly)
				return null;
			var unit = new RestoredUnit(name, typedBody, null, opened, null);
			unit.irPending = irPending;
			unit.irDeferred = irDeferred;
			unit.lintFacts = lintFacts;
			return unit;
		}
		var recorded = input.flag(), typed = reader.header();
		if (generatedOnly && !independentHelper(typed) && !specialization(name))
			return null;
		var made:Array<IrObject> = [
			for (_ in 0...input.count()) compiler.ir.codec.CanonicalIrCodec.decodeObject(input.bytes())
		];
		var dm:Null<compiler.compilation.FrontendCompilation.TypeMentions> = irDeferred && input.flag()
			? {classes: reader.texts(), enums: reader.texts()} : null;
		var unit = new RestoredUnit(name, typedBody, typed, opened, made.length == 0 ? null : made);
		unit.irPending = irPending;
		unit.irDeferred = irDeferred;
		unit.deferredMentions = dm;
		unit.recorded = recorded;
		unit.lintFacts = lintFacts;
		return unit;
	}

	/** The module's record; `outline` when the build already has it, else read from the record. */
	static function readModule(input:QueryStoreReader, @:escaping fileOf:(String) -> Null<SourceFile>,
			staticExtensionKey:String, outline:Null<ModuleOutline>):RestoredModule {
		if (outline != null)
			input.skipSection();
		else {
			input.enterSection();
			outline = ModuleOutline.read(input);
		}
		var reader = new ModuleRecordReader(input, fileOf),
			parse = StoredParse.read(input),
			canonicalScope = input.text(),
			bodyReferences = readBodyReferences(input, reader);
		var units:Array<RestoredUnit> = [];
		readUnits(input, reader, units, false);
		var inferredSignatures:Map<String, InferredSignature> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			var arguments:Array<Null<compiler.types.Type.CompilerType>> = [
				for (_ in 0...input.count()) input.flag() ? reader.types.type() : null
			];
			var result = input.flag() ? reader.types.type() : null;
			inferredSignatures.set(key, {arguments: arguments, result: result});
		}
		var declarationTypeDigests:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			declarationTypeDigests.set(key, input.text());
		}
		var typingWarnings:Map<String, Array<Diagnostic>> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			typingWarnings.set(key, reader.diagnostics() ?? []);
		}
		var parseWarnings = reader.diagnostics() ?? [];
		var structures:Null<ModuleStructures> = null;
		if (input.flag()) {
			var structureUnits = reader.texts();
			var types:Array<Array<TypedAnonymous>> = [for (_ in structureUnits) [for (_ in 0...input.count()) {
				var structureName = input.text();
				var fields:Array<compiler.types.Type.AnonymousField> = [for (_ in 0...input.count())
					reader.types.anonymousField()];
				{
					name: structureName, fields: fields
				};
			}]];
			structures = new ModuleStructures(structureUnits, types);
		}
		var moduleDeclarations = StoredModuleCodec.readModuleDeclarations(new ModuleRecordReader(input, fileOf));
		var anchorCount = input.count(),
			anchorStarts:Array<Int> = [],
			anchorEnds:Array<Int> = [],
			anchorKeys:Array<String> = [];
		for (_ in 0...anchorCount) {
			anchorStarts.push(input.count());
			anchorEnds.push(input.count());
			anchorKeys.push(input.text());
		}
		return new RestoredModule(outline, parse, moduleDeclarations, canonicalScope, staticExtensionKey, units,
			inferredSignatures, declarationTypeDigests, typingWarnings, parseWarnings, bodyReferences, structures,
			anchorStarts,
			anchorEnds, anchorKeys);
	}
}

/** A module's persisted outline with what its parse told the session (`StoredModules.storedOutline`). */
class StoredOutline {
	public final outline:ModuleOutline;
	public final parse:StoredParse;

	public function new(outline:ModuleOutline, parse:StoredParse) {
		this.outline = outline;
		this.parse = parse;
	}
}

/** Where a stored record starts in the segment a load found it in. */
private class StoredRecord {
	final input:QueryStoreReader;
	final at:Int;

	/** The digest of the record as written (`writeRecord`). */
	public final digest:RecordDigest;

	public function new(input:QueryStoreReader, at:Int, digest:RecordDigest) {
		this.input = input;
		this.at = at;
		this.digest = digest;
	}

	public function open():QueryStoreReader {
		input.seek(at);
		return input;
	}
}

/**
 * What a store holds of a module or the declarations: their record's digest, and what it was written from, or what a build made that
 * writes the same record; null for a record restored, which the build may still change.
 */
private class WrittenRecord<T> {
	public var state:Null<T>;
	public final digest:RecordDigest;

	public function new(state:Null<T>, digest:RecordDigest) {
		this.state = state;
		this.digest = digest;
	}
}

/** The four lanes of a record's digest (`QueryStoreWriter.takeDigest`). */
private class RecordDigest {
	public final first:Int;
	public final second:Int;
	public final third:Int;
	public final fourth:Int;

	public function new(first:Int, second:Int, third:Int, fourth:Int) {
		this.first = first;
		this.second = second;
		this.third = third;
		this.fourth = fourth;
	}

	public static function of(digest:WideDigest):RecordDigest
		return new RecordDigest(digest.first, digest.second, digest.third, digest.fourth);

	public function same(other:RecordDigest):Bool
		return first == other.first && second == other.second && third == other.third && fourth == other.fourth;
}

private class RestoredUnit {
	public final name:String;
	public final typedBody:Bool;
	public final typed:Null<TypedFunction>;
	public final openedStructures:Null<Map<String, Bool>>;
	public final made:Null<Array<IrObject>>;

	/** The functions typing made for the unit, stored with it (`StoredModules.takeMadeFor`), and on those, that unit. */
	public final dependents:Array<RestoredUnit> = [];

	public var madeFor:Null<String> = null;

	/** Whether the unit had a record of what it read when the store was written, which restoring it requires again. */
	public var recorded = false;

	/** What the unit's typing told lint (`ModuleUnit.lintFacts`). */
	public var lintFacts:Null<Array<LintFact>> = null;

	/** Whether the unit was checked without lowering (`haxeon check --no-output`) and still needs IR on a lowering build. */
	public var irPending = false;

	/** Whether IR generation was deferred on demand because the unit was unreached in the stored build. */
	public var irDeferred = false;

	/** Generated classes and enum specializations named by a deferred unit (`ModuleUnit.deferredMentions`). */
	public var deferredMentions:Null<compiler.compilation.FrontendCompilation.TypeMentions> = null;

	public function new(name:String, typedBody:Bool, typed:Null<TypedFunction>,
			openedStructures:Null<Map<String, Bool>>, made:Null<Array<IrObject>>) {
		this.name = name;
		this.typedBody = typedBody;
		this.typed = typed;
		this.openedStructures = openedStructures;
		this.made = made;
	}
}

private class RestoredModule {
	public final outline:Null<ModuleOutline>;
	public final parse:StoredParse;
	public final declarations:Null<ModuleTypedDeclarations>;
	public final canonicalScope:String;
	public final staticExtensionKey:String;
	public final units:Array<RestoredUnit>;
	public final inferredSignatures:Map<String, InferredSignature>;
	public final declarationTypeDigests:Map<String, String>;
	public final typingWarnings:Map<String, Array<Diagnostic>>;
	public final parseWarnings:Array<Diagnostic>;
	public final bodyReferences:Map<String, StoredReferences>;
	public var structures(default, null):Null<ModuleStructures>;
	public final anchorStarts:Array<Int>;
	public final anchorEnds:Array<Int>;
	public final anchorKeys:Array<String>;

	public function new(outline:Null<ModuleOutline>, parse:StoredParse, declarations:Null<ModuleTypedDeclarations>,
			canonicalScope:String, staticExtensionKey:String, units:Array<RestoredUnit>,
			inferredSignatures:Map<String, InferredSignature>,
			declarationTypeDigests:Map<String, String>, typingWarnings:Map<String, Array<Diagnostic>>,
			parseWarnings:Array<Diagnostic>,
			bodyReferences:Map<String, StoredReferences>, structures:Null<ModuleStructures>,
			anchorStarts:Array<Int>, anchorEnds:Array<Int>, anchorKeys:Array<String>) {
		this.outline = outline;
		this.parse = parse;
		this.declarations = declarations;
		this.canonicalScope = canonicalScope;
		this.staticExtensionKey = staticExtensionKey;
		this.units = units;
		this.inferredSignatures = inferredSignatures;
		this.declarationTypeDigests = declarationTypeDigests;
		this.typingWarnings = typingWarnings;
		this.parseWarnings = parseWarnings;
		this.bodyReferences = bodyReferences;
		this.structures = structures;
		this.anchorStarts = anchorStarts;
		this.anchorEnds = anchorEnds;
		this.anchorKeys = anchorKeys;
	}

	/** This module as it is before any unit is taken (`addUnits`). */
	public function withoutUnits():RestoredModule
		return new RestoredModule(outline, parse, declarations, canonicalScope, staticExtensionKey, [], [], [], [],
			parseWarnings, [], null, anchorStarts, anchorEnds, anchorKeys);

	/** Takes `added` of the units of `part`, another record of the module, with what `part` keeps of each. */
	public function addUnits(part:RestoredModule, added:Array<RestoredUnit>):Void {
		for (unit in added)
			units.push(unit);
		for (key => value in part.inferredSignatures)
			inferredSignatures.set(key, value);
		for (key => value in part.declarationTypeDigests)
			declarationTypeDigests.set(key, value);
		for (key => value in part.typingWarnings)
			typingWarnings.set(key, value);
		for (key => value in part.bodyReferences)
			bodyReferences.set(key, value);
		var met = part.structures;
		if (met != null)
			structures = ModuleStructures.joined(structures, met);
	}
}
