package compiler.modules;

import compiler.compilation.ModuleStructures;
import compiler.compilation.SessionState;
import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.modules.ModuleRecordCodec.ModuleRecordReader;
import compiler.modules.ModuleRecordCodec.ModuleRecordWriter;
import compiler.modules.ModuleRecordCodec.StaleRecord;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.WideDigest;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.ScannedDependencies.StoredReferences;
import compiler.types.DeclarationTypes.InferredSignature;
import compiler.types.TypedAst.NativeConvention;
import compiler.types.TypedAst.TypedAnonymous;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedInterfaceMethod;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedAst.TypedNativeFieldLayout;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.types.TypeDescriptorContents.StoredTypeDescriptor;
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

	var declarations:Null<TypedDeclarations> = null;
	var capturedDeclarations:Null<StoredDeclarations> = null;
	var facts:Null<compiler.semantic.DeclarationFacts> = null;

	/** True when `restore` populated `SessionState`'s purity and build metadata from the loaded store. */
	var restoredSessionMeta = false;

	/** By module, what the store holds of it: the digest of its record, and the state it was written from. */
	var written:Map<String, WrittenRecord<ModuleState>> = [];

	/** What the store holds of the declarations: the digest of their record, and what it was written from. */
	var writtenDeclarations:Null<WrittenRecord<StoredDeclarations>> = null;

	/** By module, the record a load found, until a build restores it. */
	final pending:Map<String, StoredRecord> = [];

	var pendingDeclarations:Null<StoredRecord> = null;

	/** How many module records the loaded store held, and how many of them builds restored. */
	var loadedRecords = 0;

	var restoredRecords = 0;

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
	 */
	public function capture(state:SessionState):Void {
		var current = state.modules;
		modules = current;
		declarations = state.typedDeclarations;
		facts = state.declarationFacts;
		var sources:Null<Map<String, SourceFile>> = null;
		function held():Map<String, SourceFile> {
			var known = sources;
			if (known == null)
				sources = known = [for (other in current) other.source.path => other.source];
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
			if (digestOf(output -> writeDeclarations(new ModuleRecordWriter(output, path -> files.get(path)), declared))
				.same(stored.digest))
				stored.state = declared;
		}
	}

	/** The digest of what `write` writes (`QueryStoreWriter.digesting`). */
	static function digestOf(write:QueryStoreWriter->Void):RecordDigest {
		var output = QueryStoreWriter.digesting();
		write(output);
		return RecordDigest.of(output.takeDigest());
	}

	/** Writes a record in a section of its own, then its digest, which a later session compares without reading the record. */
	static function writeRecord(output:QueryStoreWriter, write:Void->Void):RecordDigest {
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

	override function save(output:QueryStoreWriter, since:Int):Void {
		var current = modules ?? new Map<String, ModuleState>();
		if (since == 0)
			written.clear();
		var changed = [for (name => state in current) if (writtenState(name) != state) name],
			removed = [for (name in written.keys()) if (!current.exists(name)) name];
		changed.sort(Reflect.compare);
		removed.sort(Reflect.compare);
		var sources:Map<String, SourceFile> = [for (state in current) state.source.path => state.source];
		function held(path:String):Null<SourceFile>
			return sources.get(path);
		output.count(changed.length + removed.length);
		for (name in changed) {
			var state = current.get(name);
			if (state == null)
				continue;
			output.text(name);
			output.flag(true);
			var digest = writeRecord(output, () -> writeModule(output, held, state, facts, declarations));
			written.set(name, new WrittenRecord(state, digest));
		}
		for (name in removed) {
			output.text(name);
			output.flag(false);
			written.remove(name);
		}
		var declared = capturedDeclarations ?? StoredDeclarations.of(declarations, null),
			writes = since == 0 || !declarationsWritten(declared);
		output.flag(writes);
		if (writes)
			writtenDeclarations = new WrittenRecord(declared,
				writeRecord(output, () -> writeDeclarations(new ModuleRecordWriter(output, held), declared)));
	}

	override function finishLoad():Void
		for (_ in pending)
			loadedRecords++;

	override function loadMemos(input:QueryStoreReader, load:compiler.query.QueryStore.QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		for (_ in 0...input.count()) {
			var name = input.text();
			if (input.flag())
				pending.set(name, readRecord(input));
			else
				pending.remove(name);
		}
		if (input.flag())
			pendingDeclarations = readRecord(input);
	}

	override function loadKeys(input:QueryStoreReader):Void
		loadedMemosAt = input.tell();

	/** Loaded records of modules restored during the build in progress, dropped once the build commits (`commitWrites`). */
	var restoredInBuild:Array<String> = [];

	var restoredDeclarationsInBuild = false;

	override function commitWrites(commit:Int):Void {
		if (restoredDeclarationsInBuild) {
			pendingDeclarations = null;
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

	/**
	 * Whether every module in `names` was restored unchanged from the query store at the exact same build configuration
	 * (`moduleOrder`, `entryModule`, `nativeAbiTarget`, `demandRoots`, `staticExtensions`), with no declaration fact moved and
	 * no pending invalidated unit, so semantic assembly and typing can skip parsing and re-typing completely (ADR 0025, F5.2).
	 */
	public function canSettleWithoutParse(state:SessionState, names:Array<String>, entryModule:String,
			nativeAbiTarget:String, demandRoots:String, staticExtensions:compiler.semantic.StaticExtensionTable,
			facts:compiler.semantic.DeclarationFacts):Bool {
		if (!restoredSessionMeta || !restorable || state.typedDeclarations == null)
			return false;
		if (state.semanticProgram != null)
			return false;
		if (facts.changedInBuild() || state.unitsPending.length > 0)
			return false;
		if (state.lastBuildEntryModule != entryModule || state.lastBuildNativeAbiTarget != nativeAbiTarget
			|| state.demandRoots != demandRoots)
			return false;
		var previousOrder = state.lastBuildModuleOrder;
		if (previousOrder.length != names.length)
			return false;
		for (i in 0...names.length)
			if (previousOrder[i] != names[i])
				return false;
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null || module.lastGoodRevision != module.revision || module.outline == null
				|| module.typedDeclarations == null)
				return false;
			if (module.staticExtensionKey != staticExtensions.keyOfModule(name))
				return false;
		}
		return true;
	}

	/**
	 * Whether the loaded store's `ProgramNames` alias universe and entry module match this build, so unchanged restored
	 * modules already have current declaration prints in `DeclarationFacts` (ADR 0025, F5.3).
	 */
	public function sameRestoredUniverse(state:SessionState, entryModule:String, universeDigest:String):Bool
		return restoredSessionMeta && restorable && state.lastBuildEntryModule == entryModule
			&& state.lastBuildAliasUniverseDigest != "" && state.lastBuildAliasUniverseDigest == universeDigest;

	/**
	 * Whether a restarted build that did not settle whole can reuse restored `ModuleTypedDeclarations` for unchanged modules
	 * when no declaration fact moves in this build (ADR 0025, F5.3).
	 */
	public function canReuseDeclarationsOnRestart(state:SessionState, names:Array<String>, entryModule:String,
			nativeAbiTarget:String, universeDigest:String):Bool {
		if (!sameRestoredUniverse(state, entryModule, universeDigest) || state.typedDeclarations == null)
			return false;
		if (state.semanticProgram != null || state.lastBuildNativeAbiTarget != nativeAbiTarget)
			return false;
		var previousOrder = state.lastBuildModuleOrder;
		if (previousOrder.length != names.length)
			return false;
		for (i in 0...names.length)
			if (previousOrder[i] != names[i])
				return false;
		return restoredRecords > 0;
	}

	/** Whether the loaded store holds a record for module `name` that has not yet been committed away. */
	public function hadStoredModule(name:String):Bool
		return pending.exists(name);

	/** Whether the loaded store has any pending module records whose outlines can be restored. */
	public function hasPendingOutlines():Bool
		return loadedRecords > 0 && pending.iterator().hasNext();

	/**
	 * The persisted outline of `module` from the loaded store when its source matches, or null: lets `resolveGraph` discover
	 * dependencies and declared classes without parsing the file. Does not consume the pending record, which `restore` still
	 * reads for the module's typed units and products.
	 */
	public function restoreOutline(module:ModuleState):Null<ModuleOutline> {
		var record = pending.get(module.name);
		if (record == null)
			return null;
		var input = record.open();
		if (input.scalar() != module.source.contentHash() || input.scalar() != module.source.secondContentHash()
			|| input.count() != module.source.bytes.length)
			return null;
		return ModuleOutline.read(input);
	}

	/**
	 * Restores, into the build's state, the stored modules among `names` that this process has not typed yet: their units, IR and
	 * products. A module whose file changed since, or whose record names a file that did, or one of whose units lost what it read,
	 * is left to be typed.
	 */
	public function restore(state:SessionState, names:Array<String>, rollback:Map<String, ModuleState>):Void {
		restoredInBuild = [];
		restoredDeclarationsInBuild = false;
		var declared = pendingDeclarations;
		if (declared == null && !pending.iterator().hasNext())
			return;
		var byPath:Map<String, SourceFile> = [for (module in state.modules) module.source.path => module.source];
		function fileOf(path:String):Null<SourceFile>
			return byPath.get(path);
		if (declared != null) {
			restoredDeclarationsInBuild = true;
			// The store holds the record, restored or not: a save compares the build's declarations with its digest (`capture`).
			writtenDeclarations = new WrittenRecord(null, declared.digest);
			if (state.typedDeclarations == null) {
				var input = declared.open();
				restorable = input.flag();
				if (restorable)
					try {
						var restored = readDeclarations(new ModuleRecordReader(input, fileOf));
						state.typedDeclarations = restored.declarations;
						state.purity.restoreFromStore(restored.pure, restored.noReturn);
						state.lastBuildModuleOrder = restored.moduleOrder;
						state.lastBuildEntryModule = restored.entryModule;
						state.lastBuildAliasUniverseDigest = restored.aliasUniverseDigest;
						state.lastBuildNativeAbiTarget = restored.nativeAbiTarget;
						state.lastBuildNativeOrder = restored.nativeOrder;
						state.demandRoots = restored.demandRoots;
						state.lastBuildTypeDescriptors = restored.typeDescriptors;
						state.lastBuildAnonymousTypes = restored.anonymousTypes;
						state.lifetimeGroups = restored.lifetimeGroups;
						restoredSessionMeta = true;
					} catch (_:StaleRecord) {
						restorable = false;
					}
			}
		}
		if (!restorable || state.typedDeclarations == null)
			return;
		var facts = state.declarationFacts;
		for (name in names) {
			var record = pending.get(name), module = state.modules.get(name);
			if (record == null || module == null)
				continue;
			restoredInBuild.push(name);
			if (module.units.all.iterator().hasNext())
				continue;
			var input = record.open();
			if (input.scalar() != module.source.contentHash() || input.scalar() != module.source.secondContentHash()
				|| input.count() != module.source.bytes.length)
				continue;
			var stored:Null<RestoredModule> = null;
			try {
				stored = readModule(input, fileOf);
			} catch (_:StaleRecord) {}
			if (stored == null || !complete(stored, state, facts))
				continue;
			apply(stored, state.writableState(name, rollback), state);
			// The store holds the record as restored. The build may still change the module it goes on with, so the state is not
			// taken as written: a save compares the module's record with this digest (`capture`).
			written.set(name, new WrittenRecord(null, record.digest));
			restoredRecords++;
		}
	}

	static function complete(stored:RestoredModule, state:SessionState,
			facts:compiler.semantic.DeclarationFacts):Bool {
		for (unit in stored.units) {
			if (unit.recorded && facts.unitRecord(facts.existing(FactAspect.Unit, unit.name)) == null)
				return false;
			if (unit.typed != null && state.irGeneration.kept(IrSymbol.of(unit.name).id) == null)
				return false;
		}
		return true;
	}

	static function apply(stored:RestoredModule, module:ModuleState, state:SessionState):Void {
		for (unit in stored.units) {
			var typed = unit.typed;
			if (typed != null) {
				module.units.setTyped(unit.name, typed, module.revision, unit.keyPathUses);
				module.units.setIr(unit.name, state.irGeneration.kept(IrSymbol.of(unit.name).id));
				module.units.setMade(unit.name, unit.made);
			}
			if (unit.typedBody)
				module.units.setTypedBody(unit.name, true);
		}
		// The module was built at this text in the session the store was written from, as if this one had built it.
		module.lastGoodTokens = module.tokens;
		module.lastGoodAst = module.ast;
		module.lastGoodSemanticModel = module.semanticModel;
		module.lastGoodSource = module.source;
		module.lastGoodRevision = module.revision;
		if (module.outline == null)
			module.outline = stored.outline;
		if (stored.anchorKeys.length > 0)
			module.source.declareAnchors(stored.anchorStarts, stored.anchorEnds, stored.anchorKeys);
		module.typedDeclarations = stored.declarations;
		module.staticExtensionKey = stored.staticExtensionKey;
		module.inferredSignatures = stored.inferredSignatures;
		module.declarationTypeDigests = stored.declarationTypeDigests;
		module.typingWarnings = stored.typingWarnings;
		module.bodyReferences = stored.bodyReferences;
		module.structures = stored.structures;
		module.functionEdges = null;
	}

	/** `--check-reuse`: whether two `ModuleTypedDeclarations` encode identically under `files`. */
	/** Structural equality on persisted source-declaration headers (independent of `Array<AnonymousField>` object sharing). */
	public static function sameModuleDeclarations(left:ModuleTypedDeclarations, right:ModuleTypedDeclarations):Bool {
		if (left.classes.length != right.classes.length || left.enums.length != right.enums.length
			|| left.interfaces.length != right.interfaces.length || left.natives.length != right.natives.length)
			return false;
		for (i in 0...left.classes.length)
			if (!sameSourceClass(left.classes[i], right.classes[i]))
				return false;
		for (i in 0...left.enums.length)
			if (!sameSourceEnum(left.enums[i], right.enums[i]))
				return false;
		for (i in 0...left.interfaces.length)
			if (!sameSourceInterface(left.interfaces[i], right.interfaces[i]))
				return false;
		for (i in 0...left.natives.length)
			if (!sameSourceNative(left.natives[i], right.natives[i]))
				return false;
		return true;
	}

	static function sameTexts(left:Null<Array<String>>, right:Null<Array<String>>):Bool {
		if (left == null || right == null)
			return left == null && right == null;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	static function sameTypes(left:Array<compiler.types.Type.CompilerType>,
			right:Array<compiler.types.Type.CompilerType>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (!compiler.types.TypeRelations.equals(left[i], right[i]))
				return false;
		return true;
	}

	static function sameSpan(left:compiler.core.Source.SourceSpan, right:compiler.core.Source.SourceSpan):Bool
		return left.start == right.start && left.end == right.end && left.file.path == right.file.path;

	static function sameSourceClass(left:TypedClass, right:TypedClass):Bool {
		if (left.name != right.name || !sameTexts(left.genericParameters, right.genericParameters)
			|| left.isValue != right.isValue || left.isFlat != right.isFlat || left.isPortable != right.isPortable
			|| left.isNativeValue != right.isNativeValue || left.base != right.base
			|| !sameTexts(left.interfaces, right.interfaces) || left.fields.length != right.fields.length
			|| left.nativeLayouts.length != right.nativeLayouts.length || !sameSpan(left.span, right.span))
			return false;
		for (i in 0...left.fields.length) {
			var lf = left.fields[i], rf = right.fields[i];
			if (lf.name != rf.name || !compiler.types.TypeRelations.equals(lf.type, rf.type)
				|| lf.isDynamicMethod != rf.isDynamicMethod || lf.readAccess != rf.readAccess
				|| lf.writeAccess != rf.writeAccess || lf.isStatic != rf.isStatic || lf.isInline != rf.isInline
				|| lf.isFinal != rf.isFinal || !sameSpan(lf.span, rf.span))
				return false;
		}
		var lm = [for (m in left.methods) if (!isSynthesizedFieldConstructor(left, m)) m],
			rm = [for (m in right.methods) if (!isSynthesizedFieldConstructor(right, m)) m];
		if (lm.length != rm.length)
			return false;
		for (i in 0...lm.length) {
			var a = lm[i], b = rm[i];
			if (a.name != b.name || a.owner != b.owner || a.isStatic != b.isStatic || a.isConstructor != b.isConstructor
				|| a.dispatchEntry != b.dispatchEntry || a.arguments.length != b.arguments.length
				|| !compiler.types.TypeRelations.equals(a.result, b.result) || !sameSpan(a.span, b.span))
				return false;
			for (ai in 0...a.arguments.length) {
				var la = a.arguments[ai], ra = b.arguments[ai];
				if ((la.local.sourceName ?? la.local.text) != (ra.local.sourceName ?? ra.local.text)
					|| !compiler.types.TypeRelations.equals(la.type, ra.type))
					return false;
			}
		}
		return true;
	}

	static function sameSourceEnum(left:TypedEnum, right:TypedEnum):Bool {
		if (left.name != right.name || (left.isRecursive ?? false) != (right.isRecursive ?? false)
			|| (left.equatable ?? false) != (right.equatable ?? false)
			|| (left.hashable ?? false) != (right.hashable ?? false) || left.cases.length != right.cases.length
			|| !sameSpan(left.span, right.span))
			return false;
		for (i in 0...left.cases.length) {
			var lc = left.cases[i], rc = right.cases[i];
			if (lc.name != rc.name || !sameTypes(lc.params, rc.params) || !sameSpan(lc.span, rc.span))
				return false;
		}
		return true;
	}

	static function sameSourceInterface(left:TypedInterface, right:TypedInterface):Bool {
		if (left.name != right.name || !sameTexts(left.bases, right.bases)
			|| left.methods.length != right.methods.length)
			return false;
		for (i in 0...left.methods.length) {
			var lm = left.methods[i], rm = right.methods[i];
			if (lm.name != rm.name || !sameTypes(lm.arguments, rm.arguments)
				|| !compiler.types.TypeRelations.equals(lm.result, rm.result))
				return false;
		}
		return true;
	}

	static function sameSourceNative(left:TypedNative, right:TypedNative):Bool
		return left.name == right.name && left.library == right.library && left.symbol == right.symbol
			&& sameTypes(left.arguments, right.arguments)
			&& compiler.types.TypeRelations.equals(left.result, right.result) && switch [
				left.convention,
				right.convention
			] {
				case [HashLinkNative, HashLinkNative]: true;
				case [CNative(ls, lb), CNative(rs, rb)]: ls == rs && lb == rb;
				default: false;
			};

	/**
	 * The units written are those with IR (a unit without, typed by a build that did not lower it, is typed again), and the bodies
	 * typed and dropped since (`ModuleUnit.typedBody` alone).
	 */
	static function writeModule(output:QueryStoreWriter, @:escaping held:String->Null<SourceFile>, state:ModuleState,
			facts:Null<compiler.semantic.DeclarationFacts>,
			declarations:Null<TypedDeclarations>):Void {
		var writer = new ModuleRecordWriter(output, held);
		output.scalar(state.source.contentHash());
		output.scalar(state.source.secondContentHash());
		output.count(state.source.bytes.length);
		ModuleOutline.write(output, state.outline);
		output.text(state.staticExtensionKey);
		var names =
			[for (name => unit in state.units.all) if (unit.ir != null && unit.typed != null || unit.typedBody) name];
		names.sort(Reflect.compare);
		output.count(names.length);
		for (name in names) {
			var unit = state.units.get(name);
			if (unit == null)
				continue;
			output.text(name);
			output.flag(unit.typedBody);
			var typed = unit.ir == null || unit.irPending ? null : unit.typed;
			output.flag(typed != null);
			if (typed == null)
				continue;
			output.flag(facts != null && facts.unitRecord(facts.existing(FactAspect.Unit, name)) != null);
			writer.header(typed);
			var uses = unit.keyPathUses;
			output.flag(uses != null);
			if (uses != null) {
				var keys = [for (key in uses.keys()) key];
				keys.sort(Reflect.compare);
				writer.texts(keys);
			}
			var made = unit.made ?? [];
			output.count(made.length);
			for (object in made)
				output.bytes(compiler.ir.codec.CanonicalIrCodec.encodeObject(object));
		}
		var signatures = [for (key in state.inferredSignatures.keys()) key];
		signatures.sort(Reflect.compare);
		output.count(signatures.length);
		for (key in signatures) {
			var signature = state.inferredSignatures.get(key);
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
		var digests = [for (key in state.declarationTypeDigests.keys()) key];
		digests.sort(Reflect.compare);
		output.count(digests.length);
		for (key in digests) {
			output.text(key);
			output.text(state.declarationTypeDigests.get(key) ?? "");
		}
		var warned = [for (key in state.typingWarnings.keys()) key];
		warned.sort(Reflect.compare);
		output.count(warned.length);
		for (key in warned) {
			output.text(key);
			writer.diagnostics(state.typingWarnings.get(key));
		}
		var referencing = [for (key in state.bodyReferences.keys()) key];
		referencing.sort(Reflect.compare);
		output.count(referencing.length);
		for (key in referencing) {
			var references = state.bodyReferences.get(key);
			if (references == null)
				continue;
			output.text(key);
			writer.texts(references.values);
			output.count(references.typesStart);
			output.count(references.methodsStart);
		}
		var structures = state.structures;
		output.flag(structures != null);
		if (structures != null) {
			writer.texts(structures.units);
			for (types in structures.types) {
				output.count(types.length);
				for (entry in types) {
					output.text(entry.name);
					output.count(entry.fields.length);
					for (field in entry.fields) {
						output.text(field.name);
						writer.types.type(field.type);
						output.flag(field.optional);
						output.flag(field.isFinal);
					}
				}
			}
		}
		var moduleDeclarations = ModuleTypedDeclarations.forModule(state.name, state.outline, declarations)
			?? state.typedDeclarations;
		// Separate writer so anonymous-type back-references do not depend on whether `units` were restored or freshly typed.
		writeModuleDeclarations(new ModuleRecordWriter(output, held), moduleDeclarations);
		var anchors = state.source.anchorDeclarations();
		output.count(anchors.keys.length);
		for (index in 0...anchors.keys.length) {
			output.count(anchors.starts[index]);
			output.count(anchors.ends[index]);
			output.text(anchors.keys[index]);
		}
	}

	static function readModule(input:QueryStoreReader, @:escaping fileOf:String->Null<SourceFile>):RestoredModule {
		var reader = new ModuleRecordReader(input, fileOf),
			outline = ModuleOutline.read(input),
			staticExtensionKey = input.text();
		var units:Array<RestoredUnit> = [];
		for (_ in 0...input.count()) {
			var name = input.text(), typedBody = input.flag();
			if (!input.flag()) {
				units.push(new RestoredUnit(name, typedBody, null, null, null));
				continue;
			}
			var recorded = input.flag(), typed = reader.header();
			var uses:Null<Map<String, Bool>> = input.flag() ? [for (key in reader.texts()) key => true] : null;
			var made:Array<IrObject> = [
				for (_ in 0...input.count()) compiler.ir.codec.CanonicalIrCodec.decodeObject(input.bytes())
			];
			var unit = new RestoredUnit(name, typedBody, typed, uses, made.length == 0 ? null : made);
			unit.recorded = recorded;
			units.push(unit);
		}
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
		var bodyReferences:Map<String, StoredReferences> = [];
		for (_ in 0...input.count()) {
			var key = input.text(), values = reader.texts(), typesStart = input.count();
			bodyReferences.set(key, new StoredReferences(values, typesStart, input.count()));
		}
		var structures:Null<ModuleStructures> = null;
		if (input.flag()) {
			var structureUnits = reader.texts();
			var types:Array<Array<TypedAnonymous>> = [for (_ in structureUnits)[for (_ in 0...input.count()) {
				var structureName = input.text();
				var fields:Array<compiler.types.Type.AnonymousField> = [for (_ in 0...input.count()) {
					var fieldName = input.text(), type = reader.types.type(), optional = input.flag();
					{
						name:fieldName,
							type:type,
							optional:optional,
							isFinal:input.flag()
					};
				}];
				{
					name:structureName, fields:fields
				};
			}]];
			structures = new ModuleStructures(structureUnits, types);
		}
		var moduleDeclarations = readModuleDeclarations(new ModuleRecordReader(input, fileOf));
		var anchorCount = input.count(),
			anchorStarts:Array<Int> = [],
			anchorEnds:Array<Int> = [],
			anchorKeys:Array<String> = [];
		for (_ in 0...anchorCount) {
			anchorStarts.push(input.count());
			anchorEnds.push(input.count());
			anchorKeys.push(input.text());
		}
		return new RestoredModule(outline, moduleDeclarations, staticExtensionKey, units, inferredSignatures,
			declarationTypeDigests, typingWarnings, bodyReferences, structures, anchorStarts, anchorEnds, anchorKeys);
	}

	static function writeModuleDeclarations(writer:ModuleRecordWriter,
			declarations:Null<ModuleTypedDeclarations>):Void {
		var output = writer.output;
		output.flag(declarations != null);
		if (declarations == null)
			return;
		output.count(declarations.classes.length);
		for (entry in declarations.classes)
			writeSourceClass(writer, entry);
		output.count(declarations.enums.length);
		for (entry in declarations.enums)
			writeSourceEnum(writer, entry);
		output.count(declarations.interfaces.length);
		for (entry in declarations.interfaces)
			writeSourceInterface(writer, entry);
		output.count(declarations.natives.length);
		for (entry in declarations.natives)
			writeSourceNative(writer, entry);
	}

	static function readModuleDeclarations(reader:ModuleRecordReader):Null<ModuleTypedDeclarations> {
		var input = reader.input;
		if (!input.flag())
			return null;
		var classes = [for (_ in 0...input.count()) readSourceClass(reader)];
		var enums = [for (_ in 0...input.count()) readSourceEnum(reader)];
		var interfaces = [for (_ in 0...input.count()) readSourceInterface(reader)];
		var natives = [for (_ in 0...input.count()) readSourceNative(reader)];
		return new ModuleTypedDeclarations(classes, enums, interfaces, natives);
	}

	static function isSynthesizedFieldConstructor(entry:TypedClass, method:TypedFunction):Bool
		return method.isConstructor && method.arguments.length == 0 && method.span.start == entry.span.start
			&& method.span.end == entry.span.end && method.span.file.origin == entry.span.file.origin;

	static function writeSourceClass(writer:ModuleRecordWriter, entry:TypedClass):Void {
		var output = writer.output;
		output.text(entry.name);
		var parameters = entry.genericParameters;
		output.flag(parameters != null);
		if (parameters != null)
			writer.texts(parameters);
		output.flag(entry.isValue);
		output.flag(entry.isFlat);
		output.flag(entry.isPortable);
		output.flag(entry.isNativeValue);
		output.count(entry.nativeLayouts.length);
		for (layout in entry.nativeLayouts) {
			output.text(layout.target);
			output.count(layout.size);
			output.count(layout.alignment);
			output.count(layout.fields.length);
			for (field in layout.fields) {
				output.text(field.name);
				output.count(field.offset);
				output.count(field.size);
				output.count(field.alignment);
			}
		}
		writer.optionalText(entry.base);
		writer.texts(entry.interfaces);
		output.count(entry.fields.length);
		for (field in entry.fields) {
			output.text(field.name);
			writer.types.type(field.type);
			writeOptionalFlag(output, field.isDynamicMethod);
			writeAccess(output, field.readAccess);
			writeAccess(output, field.writeAccess);
			output.flag(field.isStatic);
			output.flag(field.isInline);
			output.flag(field.isFinal);
			writer.texts([for (meta in field.metadata) meta.name]);
			output.flag(field.initializer != null || field.hasStoredInitializer == true);
			writer.span(field.span);
			var fieldWarnings = field.warnings;
			writer.diagnostics(fieldWarnings == null || fieldWarnings.length == 0 ? null : fieldWarnings);
		}
		var methods = [
			for (method in entry.methods)
				if (!isSynthesizedFieldConstructor(entry, method)) method
		];
		output.count(methods.length);
		for (method in methods)
			writeMethodSignature(writer, method);
		writer.span(entry.span);
	}

	static function readSourceClass(reader:ModuleRecordReader):TypedClass {
		var input = reader.input;
		var name = input.text(),
			parameters = input.flag() ? reader.texts() : null,
			isValue = input.flag(),
			isFlat = input.flag(),
			isPortable = input.flag(),
			isNativeValue = input.flag();
		var nativeLayouts:Array<TypedNativeLayout> = [for (_ in 0...input.count()) {
			var target = input.text(), size = input.count(), alignment = input.count();
			var layoutFields:Array<TypedNativeFieldLayout> = [for (_ in 0...input.count()) {
				var fieldName = input.text(), offset = input.count(), fieldSize = input.count();
				{
					name:fieldName,
						offset:offset,
						size:fieldSize,
						alignment:input.count()
				};
			}];
			{
				target:target,
					size:size,
					alignment:alignment,
					fields:layoutFields
			};
		}];
		var base = reader.optionalText(), interfaces = reader.texts();
		var fields:Array<TypedField> = [for (_ in 0...input.count()) {
			var fieldName = input.text(),
				type = reader.types.type(),
				isDynamicMethod = readOptionalFlag(input),
				readMode = readAccess(input),
				writeMode = readAccess(input),
				isStatic = input.flag(),
				isInline = input.flag(),
				isFinal = input.flag(),
				metaNames = reader.texts(),
				hasInit = input.flag(),
				at = reader.span(),
				warnings = reader.diagnostics();
			{
				name:fieldName,
					metadata:[for (metaName in metaNames) {name: metaName, arguments: [], span: at}],
					type:type,
					initializer:null,
					inlineValue:null,
					isDynamicMethod:isDynamicMethod,
					readAccess:readMode,
					writeAccess:writeMode,
					isStatic:isStatic,
					isInline:isInline,
					isFinal:isFinal,
					span:at,
					warnings:warnings,
					hasStoredInitializer:hasInit
			};
		}];
		var methods = [for (_ in 0...input.count()) readMethodSignature(reader)];
		return {
			name: name,
			genericParameters: parameters,
			isValue: isValue,
			isFlat: isFlat,
			isPortable: isPortable,
			isNativeValue: isNativeValue,
			nativeLayouts: nativeLayouts,
			base: base,
			interfaces: interfaces,
			fields: fields,
			methods: methods,
			span: reader.span()
		};
	}

	static function writeMethodSignature(writer:ModuleRecordWriter, fn:TypedFunction):Void {
		var output = writer.output;
		output.text(fn.name);
		writer.optionalText(fn.owner);
		output.flag(fn.isStatic);
		output.flag(fn.isConstructor);
		output.count(fn.arguments.length);
		for (argument in fn.arguments) {
			output.text(argument.local.sourceName ?? argument.local.text);
			writer.types.type(argument.type);
		}
		writer.types.type(fn.result);
		writer.optionalText(fn.dispatchEntry);
		writer.span(fn.span);
	}

	static function readMethodSignature(reader:ModuleRecordReader):TypedFunction {
		var input = reader.input;
		var name = input.text(),
			owner = reader.optionalText(),
			isStatic = input.flag(),
			isConstructor = input.flag();
		var arguments:Array<compiler.types.TypedAst.TypedArgument> = [for (_ in 0...input.count()) {
			var text = input.text();
			{
				local:new TypedLocal(text), type:reader.types.type()
			};
		}];
		var result = reader.types.type(), dispatchEntry = reader.optionalText(), at = reader.span();
		return {
			name: name,
			role: UserFunction,
			owner: owner,
			isStatic: isStatic,
			isConstructor: isConstructor,
			arguments: arguments,
			result: result,
			dispatchEntry: dispatchEntry,
			statements: [],
			cells: [],
			cellCaptures: [],
			span: at
		};
	}

	static function writeSourceEnum(writer:ModuleRecordWriter, entry:TypedEnum):Void {
		var output = writer.output;
		output.text(entry.name);
		output.flag(entry.isRecursive ?? false);
		output.flag(entry.equatable ?? false);
		output.flag(entry.hashable ?? false);
		output.count(entry.cases.length);
		for (caseDecl in entry.cases) {
			output.text(caseDecl.name);
			writer.types.types(caseDecl.params);
			writer.span(caseDecl.span);
		}
		writer.span(entry.span);
	}

	static function readSourceEnum(reader:ModuleRecordReader):TypedEnum {
		var input = reader.input;
		var name = input.text(),
			isRecursive = input.flag(),
			equatable = input.flag(),
			hashable = input.flag();
		var cases:Array<compiler.types.TypedAst.TypedEnumCase> = [for (_ in 0...input.count()) {
			var caseName = input.text(), params = reader.types.types();
			{
				name:caseName,
					metadata:[],
					params:params,
					span:reader.span()
			};
		}];
		return {
			name: name,
			isRecursive: isRecursive,
			equatable: equatable,
			hashable: hashable,
			metadata: [],
			cases: cases,
			span: reader.span()
		};
	}

	static function writeSourceInterface(writer:ModuleRecordWriter, entry:TypedInterface):Void {
		var output = writer.output;
		output.text(entry.name);
		writer.texts(entry.bases);
		output.count(entry.methods.length);
		for (method in entry.methods) {
			output.text(method.name);
			writer.types.types(method.arguments);
			writer.types.type(method.result);
		}
	}

	static function readSourceInterface(reader:ModuleRecordReader):TypedInterface {
		var input = reader.input;
		var name = input.text(), bases = reader.texts();
		var methods:Array<TypedInterfaceMethod> = [for (_ in 0...input.count()) {
			var methodName = input.text(), arguments = reader.types.types();
			{
				name:methodName,
					arguments:arguments,
					result:reader.types.type()
			};
		}];
		return {
			name: name,
			bases: bases,
			methods: methods
		};
	}

	static function writeSourceNative(writer:ModuleRecordWriter, entry:TypedNative):Void {
		var output = writer.output;
		output.text(entry.name);
		output.text(entry.library);
		output.text(entry.symbol);
		writer.types.types(entry.arguments);
		writer.types.type(entry.result);
		switch entry.convention {
			case HashLinkNative:
				output.flag(false);
			case CNative(signature, blocking):
				output.flag(true);
				output.text(signature);
				output.flag(blocking);
		}
	}

	static function readSourceNative(reader:ModuleRecordReader):TypedNative {
		var input = reader.input;
		var name = input.text(),
			library = input.text(),
			symbol = input.text(),
			arguments = reader.types.types(),
			result = reader.types.type();
		var convention = input.flag() ? {
			var signature = input.text();
			NativeConvention.CNative(signature, input.flag());
		} : NativeConvention.HashLinkNative;
		return {
			name: name,
			library: library,
			symbol: symbol,
			arguments: arguments,
			result: result,
			convention: convention
		};
	}

	static function writeOptionalFlag(output:QueryStoreWriter, value:Null<Bool>):Void
		output.scalar(value == null ? 2 : value ? 1 : 0);

	static function readOptionalFlag(input:QueryStoreReader):Null<Bool>
		return switch input.scalar() {
			case 0: false;
			case 1: true;
			case _: null;
		};

	static function writeAccess(output:QueryStoreWriter, value:Null<compiler.syntax.Ast.AstFieldAccess>):Void
		output.scalar(value == null ? -1 : switch value {
			case DefaultAccess: 0;
			case NullAccess: 1;
			case NeverAccess: 2;
			case GetAccess: 3;
			case SetAccess: 4;
			case DynamicAccess: 5;
		});

	static function readAccess(input:QueryStoreReader):Null<compiler.syntax.Ast.AstFieldAccess>
		return switch input.scalar() {
			case -1: null;
			case 0: DefaultAccess;
			case 1: NullAccess;
			case 2: NeverAccess;
			case 3: GetAccess;
			case 4: SetAccess;
			case 5: DynamicAccess;
			case _: throw new compiler.core.InternalError("invalid field access in a module declaration record");
		};

	/**
	 * The declarations retention takes from the last build (`FrontendCompilation.retainedFromPrevious`): the classes and enums no
	 * source declares, and the generic instances mapped to their owners. A source declaration is typed again after a restart, which
	 * the reuse of the last build's declarations (`ProgramTyper.declarationsKept`) never does, as the semantic program it needs is
	 * not stored.
	 */
	static function writeDeclarations(writer:ModuleRecordWriter, declarations:StoredDeclarations):Void {
		var output = writer.output;
		var storable = declarations.present;
		for (entry in declarations.classes)
			if (!ModuleRecordWriter.storable(entry))
				storable = false;
		output.flag(storable);
		if (!storable)
			return;
		output.count(declarations.classes.length);
		for (entry in declarations.classes) {
			var origin = entry.specializationOrigin, arguments = entry.specializationArguments;
			output.flag(origin != null && arguments != null);
			if (origin != null && arguments != null) {
				output.text(origin);
				writer.types.types(arguments);
				writeSourceClass(writer, entry);
			} else
				writer.generatedClass(entry);
		}
		output.count(declarations.enums.length);
		for (entry in declarations.enums) {
			output.text(entry.specializationOrigin ?? "");
			writer.types.types(entry.specializationArguments ?? []);
			writeSourceEnum(writer, entry);
		}
		var pairs = declarations.aliases.length >> 1;
		output.count(pairs);
		for (index in 0...pairs) {
			output.text(declarations.aliases[index * 2]);
			output.text(declarations.aliases[index * 2 + 1]);
		}
		writer.texts(declarations.pure);
		writer.texts(declarations.noReturn);
		writer.texts(declarations.moduleOrder);
		output.text(declarations.entryModule);
		output.text(declarations.aliasUniverseDigest);
		output.text(declarations.nativeAbiTarget);
		writer.texts(declarations.nativeOrder);
		output.text(declarations.demandRoots);
		output.count(declarations.typeDescriptors.length);
		for (desc in declarations.typeDescriptors) {
			output.text(desc.name);
			writer.optionalText(desc.base);
			writer.texts(desc.ownInstanceFields);
			writer.texts(desc.classFields);
			writer.texts(desc.cases);
			output.count(desc.runtimeKind);
			output.count(desc.runtimeArity);
		}
		var lifetimePairs = declarations.lifetimeGroups.length >> 1;
		output.count(lifetimePairs);
		for (index in 0...lifetimePairs) {
			output.text(declarations.lifetimeGroups[index * 2]);
			output.text(declarations.lifetimeGroups[index * 2 + 1]);
		}
		output.count(declarations.anonymousTypes.length);
		for (structure in declarations.anonymousTypes) {
			output.text(structure.name);
			output.count(structure.fields.length);
			for (field in structure.fields) {
				output.text(field.name);
				writer.types.type(field.type);
				output.flag(field.optional);
				output.flag(field.isFinal);
			}
		}
	}

	static function readDeclarations(reader:ModuleRecordReader):{
		declarations:TypedDeclarations,
		pure:Array<String>,
		noReturn:Array<String>,
		moduleOrder:Array<String>,
		entryModule:String,
		aliasUniverseDigest:String,
		nativeAbiTarget:String,
		nativeOrder:Array<String>,
		demandRoots:String,
		typeDescriptors:Array<StoredTypeDescriptor>,
		anonymousTypes:Array<TypedAnonymous>,
		lifetimeGroups:Map<String, String>
	} {
		var input = reader.input;
		var classes:Array<TypedClass> = [for (_ in 0...input.count()) {
			if (input.flag()) {
				var origin = input.text(), arguments = reader.types.types(), baseClass = readSourceClass(reader);
				{
					name:baseClass.name,
						genericParameters:baseClass.genericParameters,
						specializationOrigin:origin,
						specializationArguments:arguments,
						isValue:baseClass.isValue,
						isFlat:baseClass.isFlat,
						isPortable:baseClass.isPortable,
						isNativeValue:baseClass.isNativeValue,
						nativeLayouts:baseClass.nativeLayouts,
						base:baseClass.base,
						interfaces:baseClass.interfaces,
						fields:baseClass.fields,
						methods:baseClass.methods,
						span:baseClass.span
				};
			} else
				reader.generatedClass();
		}];
		var enums:Array<compiler.types.TypedAst.TypedEnum> = [for (_ in 0...input.count()) {
			var origin = input.text(), arguments = reader.types.types(), baseEnum = readSourceEnum(reader);
			{
				name:baseEnum.name,
					specializationOrigin:origin,
					specializationArguments:arguments,
					isRecursive:baseEnum.isRecursive,
					equatable:baseEnum.equatable,
					hashable:baseEnum.hashable,
					metadata:baseEnum.metadata,
					cases:baseEnum.cases,
					span:baseEnum.span
			};
		}];
		var aliases:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			aliases.set(key, input.text());
		}
		var pure = reader.texts(),
			noReturn = reader.texts(),
			moduleOrder = reader.texts(),
			entryModule = input.text(),
			aliasUniverseDigest = input.text(),
			nativeAbiTarget = input.text(),
			nativeOrder = reader.texts(),
			demandRoots = input.text();
		var typeDescriptors:Array<StoredTypeDescriptor> = [for (_ in 0...input.count()) {
			var name = input.text(),
				base = reader.optionalText(),
				ownInstanceFields = reader.texts(),
				classFields = reader.texts(),
				cases = reader.texts(),
				runtimeKind = input.count(),
				runtimeArity = input.count();
			{
				name:name,
					base:base,
					ownInstanceFields:ownInstanceFields,
					classFields:classFields,
					cases:cases,
					runtimeKind:runtimeKind,
					runtimeArity:runtimeArity
			};
		}];
		var lifetimeGroups:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			lifetimeGroups.set(key, input.text());
		}
		var anonymousTypes:Array<TypedAnonymous> = [for (_ in 0...input.count()) {
			var structureName = input.text();
			var fields:Array<compiler.types.Type.AnonymousField> = [for (_ in 0...input.count()) {
				var fieldName = input.text(), type = reader.types.type(), optional = input.flag();
				{
					name:fieldName,
						type:type,
						optional:optional,
						isFinal:input.flag()
				};
			}];
			{
				name:structureName, fields:fields
			};
		}];
		return {
			declarations: new TypedDeclarations(classes, enums, [], [], aliases),
			pure: pure,
			noReturn: noReturn,
			moduleOrder: moduleOrder,
			entryModule: entryModule,
			aliasUniverseDigest: aliasUniverseDigest,
			nativeAbiTarget: nativeAbiTarget,
			nativeOrder: nativeOrder,
			demandRoots: demandRoots,
			typeDescriptors: typeDescriptors,
			anonymousTypes: anonymousTypes,
			lifetimeGroups: lifetimeGroups
		};
	}
}

/**
 * What a store holds of a build's declarations (`StoredModules.writeDeclarations`): the classes no source declares, the enum
 * specializations, the owner aliases, purity answers, runtime type descriptors, and session build metadata.
 */
private class StoredDeclarations {
	/** Whether a build had declarations at all. */
	public final present:Bool;

	public final classes:Array<TypedClass>;
	public final enums:Array<compiler.types.TypedAst.TypedEnum>;

	/** The aliases as key, owner pairs, by key. */
	public final aliases:Array<String>;

	public final pure:Array<String>;
	public final noReturn:Array<String>;
	public final moduleOrder:Array<String>;
	public final entryModule:String;
	public final aliasUniverseDigest:String;
	public final nativeAbiTarget:String;
	public final nativeOrder:Array<String>;
	public final demandRoots:String;
	public final typeDescriptors:Array<StoredTypeDescriptor>;
	public final anonymousTypes:Array<TypedAnonymous>;

	/** Lifetime groups as key, group pairs, by key. */
	public final lifetimeGroups:Array<String>;

	function new(present:Bool, classes:Array<TypedClass>, enums:Array<compiler.types.TypedAst.TypedEnum>,
			aliases:Array<String>, pure:Array<String>, noReturn:Array<String>, moduleOrder:Array<String>,
			entryModule:String, aliasUniverseDigest:String, nativeAbiTarget:String, nativeOrder:Array<String>,
			demandRoots:String, typeDescriptors:Array<StoredTypeDescriptor>, anonymousTypes:Array<TypedAnonymous>,
			lifetimeGroups:Array<String>) {
		this.present = present;
		this.classes = classes;
		this.enums = enums;
		this.aliases = aliases;
		this.pure = pure;
		this.noReturn = noReturn;
		this.moduleOrder = moduleOrder;
		this.entryModule = entryModule;
		this.aliasUniverseDigest = aliasUniverseDigest;
		this.nativeAbiTarget = nativeAbiTarget;
		this.nativeOrder = nativeOrder;
		this.demandRoots = demandRoots;
		this.typeDescriptors = typeDescriptors;
		this.anonymousTypes = anonymousTypes;
		this.lifetimeGroups = lifetimeGroups;
	}

	public static function of(declarations:Null<TypedDeclarations>, state:Null<SessionState>):StoredDeclarations {
		if (declarations == null)
			return new StoredDeclarations(false, [], [], [], [], [], [], "", "", "", [], "", [], [], []);
		var keys = [for (key in declarations.genericOwnerAliases.keys()) key], aliases:Array<String> = [];
		keys.sort(Reflect.compare);
		for (key in keys) {
			aliases.push(key);
			aliases.push(declarations.genericOwnerAliases.get(key) ?? "");
		}
		// By name: a build makes specializations in the order they are asked for, which another build of the same program may not.
		var classes = [
			for (entry in declarations.classes)
				if (entry.specializationOrigin != null
				|| compiler.compilation.ModuleFunctionEdges.generatedTypeName(entry.name)) entry
		],
			enums = [for (entry in declarations.enums) if (entry.specializationOrigin != null) entry];
		var pure = state == null ? [] : state.purity.sortedPureKeys(),
			noReturn = state == null ? [] : state.purity.sortedNoReturnKeys(),
			moduleOrder = state == null ? [] : state.lastBuildModuleOrder,
			entryModule = state == null ? "" : state.lastBuildEntryModule,
			aliasUniverseDigest = state == null ? "" : state.lastBuildAliasUniverseDigest,
			nativeAbiTarget = state == null ? "" : state.lastBuildNativeAbiTarget,
			nativeOrder = [for (entry in declarations.natives) entry.name],
			demandRoots = state == null ? "" : state.demandRoots,
			typeDescriptors = state == null ? [] : state.lastBuildTypeDescriptors;
		var anonymousTypes:Array<TypedAnonymous> = [];
		if (state != null && state.lastBuildAnonymousTypes.length > 0) {
			var inModules:Map<String, Bool> = [];
			for (module in state.modules)
				if (module.structures != null)
					for (unitName in module.units.all.keys()) {
						var list = module.structures.get(unitName);
						if (list != null)
							for (s in list)
								inModules.set(s.name, true);
					}
			for (s in state.lastBuildAnonymousTypes)
				if (!inModules.exists(s.name))
					anonymousTypes.push(s);
			anonymousTypes.sort((left, right) -> Reflect.compare(left.name, right.name));
		}
		var lifetimeGroups:Array<String> = [];
		if (state != null) {
			var groupKeys = [for (key in state.lifetimeGroups.keys()) key];
			groupKeys.sort(Reflect.compare);
			for (key in groupKeys) {
				lifetimeGroups.push(key);
				lifetimeGroups.push(state.lifetimeGroups.get(key) ?? "");
			}
		}
		return new StoredDeclarations(true, classes, enums, aliases, pure, noReturn, moduleOrder, entryModule,
			aliasUniverseDigest, nativeAbiTarget, nativeOrder, demandRoots, typeDescriptors, anonymousTypes,
			lifetimeGroups);
	}

	static function sameArray(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	public function same(other:Null<StoredDeclarations>):Bool {
		if (other == null || other.present != present || other.classes.length != classes.length
			|| other.enums.length != enums.length || other.aliases.length != aliases.length
			|| other.entryModule != entryModule || other.aliasUniverseDigest != aliasUniverseDigest
			|| other.nativeAbiTarget != nativeAbiTarget
			|| other.demandRoots != demandRoots || other.typeDescriptors.length != typeDescriptors.length
			|| other.anonymousTypes.length != anonymousTypes.length
			|| !sameArray(pure, other.pure) || !sameArray(noReturn, other.noReturn)
			|| !sameArray(moduleOrder, other.moduleOrder)
			|| !sameArray(nativeOrder, other.nativeOrder)
			|| !sameArray(lifetimeGroups, other.lifetimeGroups))
			return false;
		for (index in 0...classes.length)
			if (other.classes[index] != classes[index])
				return false;
		for (index in 0...enums.length)
			if (other.enums[index].name != enums[index].name)
				return false;
		for (index in 0...aliases.length)
			if (other.aliases[index] != aliases[index])
				return false;
		for (index in 0...typeDescriptors.length) {
			var a = typeDescriptors[index], b = other.typeDescriptors[index];
			if (a.name != b.name || a.base != b.base || a.runtimeKind != b.runtimeKind
				|| a.runtimeArity != b.runtimeArity || !sameArray(a.ownInstanceFields, b.ownInstanceFields)
				|| !sameArray(a.classFields, b.classFields) || !sameArray(a.cases, b.cases))
				return false;
		}
		for (index in 0...anonymousTypes.length)
			if (other.anonymousTypes[index].name != anonymousTypes[index].name)
				return false;
		return true;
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
	public final keyPathUses:Null<Map<String, Bool>>;
	public final made:Null<Array<IrObject>>;

	/** Whether the unit had a record of what it read when the store was written, which restoring it requires again. */
	public var recorded = false;

	public function new(name:String, typedBody:Bool, typed:Null<TypedFunction>, keyPathUses:Null<Map<String, Bool>>,
			made:Null<Array<IrObject>>) {
		this.name = name;
		this.typedBody = typedBody;
		this.typed = typed;
		this.keyPathUses = keyPathUses;
		this.made = made;
	}
}

private class RestoredModule {
	public final outline:Null<ModuleOutline>;
	public final declarations:Null<ModuleTypedDeclarations>;
	public final staticExtensionKey:String;
	public final units:Array<RestoredUnit>;
	public final inferredSignatures:Map<String, InferredSignature>;
	public final declarationTypeDigests:Map<String, String>;
	public final typingWarnings:Map<String, Array<Diagnostic>>;
	public final bodyReferences:Map<String, StoredReferences>;
	public final structures:Null<ModuleStructures>;
	public final anchorStarts:Array<Int>;
	public final anchorEnds:Array<Int>;
	public final anchorKeys:Array<String>;

	public function new(outline:Null<ModuleOutline>, declarations:Null<ModuleTypedDeclarations>,
			staticExtensionKey:String, units:Array<RestoredUnit>,
			inferredSignatures:Map<String, InferredSignature>,
			declarationTypeDigests:Map<String, String>, typingWarnings:Map<String, Array<Diagnostic>>,
			bodyReferences:Map<String, StoredReferences>, structures:Null<ModuleStructures>,
			anchorStarts:Array<Int>, anchorEnds:Array<Int>, anchorKeys:Array<String>) {
		this.outline = outline;
		this.declarations = declarations;
		this.staticExtensionKey = staticExtensionKey;
		this.units = units;
		this.inferredSignatures = inferredSignatures;
		this.declarationTypeDigests = declarationTypeDigests;
		this.typingWarnings = typingWarnings;
		this.bodyReferences = bodyReferences;
		this.structures = structures;
		this.anchorStarts = anchorStarts;
		this.anchorEnds = anchorEnds;
		this.anchorKeys = anchorKeys;
	}
}
