package compiler.backend.hl;

import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlSectionWriter.HlSectionEntry;
import compiler.backend.hl.HlSectionWriter.HlSectionFingerprint;
import compiler.backend.hl.HlWriter.HlSectionIndices;
import compiler.backend.hl.incremental.HlRelocations;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.core.InternalError;
import compiler.core.SourceAnchor;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.WideDigest;
import std.bytes.Bytes;
import std.compression.Lz4Block;

typedef EncodedSectionResult = {
	final entry:HlSectionEntry;
	final encoded:Bool;
	final changed:Bool;
	final relinked:Bool;
}

/**
 * Per-worker encoder holding all mutable scratch state needed to check, collect, and encode one section at a time so
 * `HlSectionWriter.encode` can process disjoint section ids concurrently.
 */
@:allow(compiler.backend.hl)
class HlSectionEncoder {
	/** In `local`, an entry the section names, whose index `settleIndices` gives. */
	static inline final NAMED = -2;

	/** The scratch of an encoder that has encoded nothing compressed, or has released it: empty, so never written. */
	static final NO_SCRATCH = Bytes.alloc(0);

	final writer:HlSectionWriter;
	final code:HlCode;
	final relocations:HlRelocations;

	/**
	 * What a section is written in, each grown to the largest section this encoder writes and then used again: its payload, the
	 * heads that go into it once they are complete, and the header before a compressed one.
	 */
	final bodyWriter = new HlWriter();

	final headsWriter = new HlWriter();
	final sectionWriter = new HlWriter();

	/**
	 * The writer of a section's debug payloads (`writeDebugSections`), each written here first because its length goes before it,
	 * and the lists a section's payloads are written from: kept for every section, so that their buffers are grown once.
	 */
	final debugWriter = new HlWriter();
	final inlineFramesWriter = new HlWriter();

	final spanGroups:Array<compiler.backend.hl.HlWriter.HlOpcodeSourceSpanGroup> = [];
	final lifetimeGroups:Array<compiler.backend.hl.HlCode.HlTypeLifetimes> = [];

	/**
	 * A compressed section's LZ4 block while it is encoded (`sectionBytes`), grown to the largest section this encoder writes;
	 * the encoder, and with it this, lasts one `HlSectionWriter.encode`.
	 */
	var blockScratch:Bytes = NO_SCRATCH;

	/** Where this build's tables hold what the function being collected names. */
	final remap = new HlRemap();

	/** By index of a function's code, the section's index of what it names: the indices the function is written with. */
	final functionLocal = new HlSectionIndices();

	/** The section being written. */
	var section = 0;
	var globalUseStamp = 0;
	var lazyUses:Array<String> = [];
	final lastGlobalUse:Array<Int>;

	/** By function index of a native: its position in the section's natives. */
	final nativeSlots:Array<Int> = [];

	/**
	 * By anchor id, its index in the section being written (`placeAnchor`), -1 for one it does not name: `forget` takes back the
	 * last section's.
	 */
	final anchorIndices:Array<Int> = [];

	final local:HlSectionIndices;
	final sharedScratch:Null<HlSectionEncoderScratch>;
	final tables = new HlSectionTables();

	/** By index of a string, whether it was checked for a string table: an encoder of several sections checks each once. */
	final checkedStrings:Null<Array<Bool>>;

	/** Reusable 128-bit digester and zero-allocation reader for section fingerprints (`StoredHlSections`). */
	final sectionDigest = new WideDigest();
	final ownDigest = new WideDigest();

	final digestReads = new HlSectionReads();

	public function new(writer:HlSectionWriter, severalSections:Bool, ?reused:HlSectionEncoderScratch) {
		checkedStrings = severalSections ? [] : null;
		this.writer = writer;
		code = writer.code;
		relocations = writer.relocations;
		sharedScratch = reused;
		if (reused != null) {
			local = reused.local;
			lastGlobalUse = reused.lastGlobalUse;
		} else {
			local = new HlSectionIndices();
			lastGlobalUse = [for (_ in 0...code.globals.length) -1];
			HlSectionWriter.fill(local.ints, code.ints.length);
			HlSectionWriter.fill(local.floats, code.floats.length);
			HlSectionWriter.fill(local.strings, code.strings.length);
			HlSectionWriter.fill(local.types, code.types.length);
			HlSectionWriter.fill(local.globals, code.globals.length);
			HlSectionWriter.fill(local.functions, writer.functionPositions.length);
		}
	}

	public function encodeSection(id:Int, kept:Null<HlSectionEntry>, held:Bool, sameHomes:Bool,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>, checkReuse:Bool, memoize:Bool,
			laidOut:Bool):EncodedSectionResult {
		var owned = writer.ownedFunctions[id],
			ownedTypes = writer.ownedTypes[id],
			ownedGlobals = writer.ownedGlobals[id];
		if (kept != null && (held || unchanged(kept, sameHomes, owned, ownedTypes, ownedGlobals, snapshots))) {
			var known:HlSectionEntry = kept;
			var entry = held || !laidOut ? known : known.placed(writer.filesOf(owned));
			if (checkReuse) {
				if (held && kept.ownFingerprint != null
					&& !unchanged(kept, sameHomes, owned, ownedTypes, ownedGlobals, snapshots, true))
					throw new InternalError('--check-reuse: section ${writer.paths[id]} was held, but what its encoding reads changed');
				collect(id, owned, ownedGlobals, ownedTypes);
				settleIndices();
				var keptFp = kept.fingerprint;
				if (held && kept.ownFingerprint == null
					&& (keptFp == null || !sameFingerprint(computeFingerprints(owned, snapshots).full, keptFp)))
					throw new InternalError('--check-reuse: section ${writer.paths[id]} was held, but what its encoding reads changed');
				if (sectionBytes(snapshots).compare(kept.bytes) != 0)
					throw new InternalError('--check-reuse: section ${writer.paths[id]} kept from the last build differs from one encoded afresh');
			}
			return {
				entry: entry,
				encoded: false,
				changed: false,
				relinked: false
			};
		}
		// Collecting, digesting and encoding each read every function of the section, so a packed one (`HlFunction.pack`) is decoded
		// once. They are this section's alone: no other encoder touches them.
		for (position in owned)
			code.functions[position].unpack();
		collect(id, owned, ownedGlobals, ownedTypes);
		settleIndices();
		var ownedFns:Null<Array<HlFunction>> = null,
			ownFingerprint:Null<HlSectionFingerprint> = null,
			fingerprint:Null<HlSectionFingerprint> = null,
			bytes:Null<Bytes> = null;
		var matchedKept = false;
		if (memoize && kept != null && kept.fingerprint != null) {
			var computed = computeFingerprints(owned, snapshots);
			ownFingerprint = computed.own;
			fingerprint = computed.full;
			if (sameFingerprint(computed.full, kept.fingerprint))
				matchedKept = true;
		}
		var wasEncoded = false;
		if (matchedKept && kept != null) {
			var known:HlSectionEntry = kept;
			ownedFns = reuseOwnedFunctions(known.ownedFunctions, owned);
			bytes = known.bytes;
			if (checkReuse && sectionBytes(snapshots).compare(bytes) != 0)
				throw new InternalError('--check-reuse: section ${writer.paths[id]} kept from the last build differs from one encoded afresh');
		} else {
			if (memoize) {
				if (fingerprint == null) {
					var computed = computeFingerprints(owned, snapshots);
					ownFingerprint = computed.own;
					fingerprint = computed.full;
				}
				ownedFns = reuseOwnedFunctions(kept == null ? null : kept.ownedFunctions, owned);
			}
			bytes = sectionBytes(snapshots);
			wasEncoded = true;
		}
		var same = kept != null && (bytes == kept.bytes || bytes.compare(kept.bytes) == 0);
		var keptCollected = kept == null ? null : kept.collected;
		var sameNativeOrder = keptCollected != null
			&& HlSectionWriter.sameStrings(tables.nativeOrder, keptCollected.nativeOrder),
			imports = keptCollected != null && HlSectionWriter.sameInts(tables.functionImports, keptCollected.imports)
				? keptCollected.imports : tables.functionImports.copy(),
			nativeOrder = sameNativeOrder && keptCollected != null ? keptCollected.nativeOrder
				: tables.nativeOrder.copy();
		if (lazyUses.length > 1)
			std.Comparison.sort(lazyUses);
		var lazyGlobals = keptCollected != null && HlSectionWriter.sameStrings(lazyUses, keptCollected.lazyGlobals)
			? keptCollected.lazyGlobals : (lazyUses.length == 0 ? writer.noFilePaths : lazyUses);
		var entry = HlSectionEntry.of(ownedFns, ownFingerprint, fingerprint, {
			chain: relocations.chain,
			ownedTypes: ownedTypes,
			ownedDefinitions: [for (type in ownedTypes) code.types[type]],
			ownedGroups: ownedGroupsOf(ownedTypes),
			sharedGroups: writer.sharedGroups,
			ownedGlobals: ownedGlobals,
			imports: imports,
			importTypes: [for (functionIndex in tables.functionImports)
				writer.functionType(writer.functionPositions[functionIndex])],
			nativeOrder: nativeOrder,
			lazyGlobals: lazyGlobals
		}, laidOut ? writer.filesOf(owned) : writer.noFiles, bytes, same ? kept : null);
		return {
			entry: entry,
			encoded: wasEncoded,
			changed: !same,
			relinked: !sameNativeOrder
		};
	}

	function reuseOwnedFunctions(previous:Null<Array<HlFunction>>, owned:Array<Int>):Array<HlFunction> {
		if (previous != null && previous.length == owned.length) {
			var same = true;
			for (i in 0...owned.length)
				if (previous[i] != code.functions[owned[i]]) {
					same = false;
					break;
				}
			if (same)
				return previous;
		}
		return [for (position in owned) code.functions[position]];
	}

	function computeOwnFingerprint(owned:Array<Int>,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):HlSectionFingerprint {
		ownDigest.reset();
		digestReads.digestOnlyWith(ownDigest);
		readOwn(digestReads, owned, snapshots);
		digestReads.recordWith(null);
		ownDigest.finish();
		return {
			first: ownDigest.first,
			second: ownDigest.second,
			third: ownDigest.third,
			fourth: ownDigest.fourth
		};
	}

	function computeFingerprints(owned:Array<Int>,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):{
				own:HlSectionFingerprint,
				full:HlSectionFingerprint
			} {
		sectionDigest.reset();
		digestReads.digestOnlyWith(sectionDigest);
		readOwn(digestReads, owned, snapshots);
		sectionDigest.copyInto(ownDigest);
		ownDigest.finish();
		readNamed(digestReads);
		digestReads.recordWith(null);
		sectionDigest.finish();
		return {
			own: {
				first: ownDigest.first,
				second: ownDigest.second,
				third: ownDigest.third,
				fourth: ownDigest.fourth
			},
			full: {
				first: sectionDigest.first,
				second: sectionDigest.second,
				third: sectionDigest.third,
				fourth: sectionDigest.fourth
			}
		};
	}

	static inline function sameFingerprint(left:HlSectionFingerprint, right:HlSectionFingerprint):Bool
		return left.first == right.first && left.second == right.second && left.third == right.third
			&& left.fourth == right.fourth;

	// ---- what a section names

	// What the section being written names has its index in `local` once named: an int, float or string at once, a type, global
	// or function `NAMED` until `settleIndices` gives it one. Every other entry is -1 (`forget`).

	function useInt(index:Int):Void
		if (local.ints[index] < 0) {
			local.ints[index] = tables.ints.length;
			tables.ints.push(index);
		}

	function useFloat(index:Int):Void
		if (local.floats[index] < 0) {
			local.floats[index] = tables.floats.length;
			tables.floats.push(index);
		}

	function useString(index:Int):Void
		if (local.strings[index] < 0) {
			local.strings[index] = tables.strings.length;
			tables.strings.push(index);
		}

	/** A structural type comes after the structural types it is made of; a nominal one is defined here, shared or imported. */
	function useType(index:Int):Void {
		if (local.types[index] != -1)
			return;
		var home = writer.typeHomes[index];
		if (home == HlSectionWriter.STRUCTURAL) {
			switch code.types[index] {
				case Parameterized(_, parameter):
					useType(parameter);
				case Abstract(name):
					useString(name);
				case Function(arguments, result) | Method(arguments, result):
					for (argument in arguments)
						useType(argument);
					useType(result);
				default:
			}
			local.types[index] = NAMED;
			tables.types.push(index);
			return;
		}
		local.types[index] = NAMED;
		if (home == section || home == HlSectionWriter.SHARED_DEFINITION) {
			tables.types.push(index);
			tables.definitions.push(index);
		} else
			tables.typeImports.push(index);
	}

	function useGlobal(index:Int):Void {
		// Local definitions are already named before collection. Record demand before that early return.
		if (lastGlobalUse[index] != globalUseStamp) {
			lastGlobalUse[index] = globalUseStamp;
			var name = index < code.globalNames.length ? code.globalNames[index] : null;
			if (name != null && compiler.backend.hl.lower.HlLoweringDecisions.lazyGlobalType(name) != null)
				lazyUses.push(name);
		}
		if (local.globals[index] != -1)
			return;
		var constant = writer.constantOfGlobal[index];
		if (constant >= 0) {
			useConstant(constant);
			local.globals[index] = NAMED;
			tables.constants.push(constant);
			return;
		}
		local.globals[index] = NAMED;
		useType(code.globals[index]);
		if (writer.globalHomes[index] == section)
			tables.globals.push(index);
		else
			tables.globalImports.push(index);
	}

	/** What a constant's fields name, by the kind of each field: it refers only to the constants before it. */
	function useConstant(constant:Int):Void {
		var entry = code.constants[constant], fields = constantFields(code.globals[entry.global]);
		useType(code.globals[entry.global]);
		for (index in 0...entry.fields.length) {
			var value = entry.fields[index];
			switch fieldKind(fields[index].type) {
				case HlType.I32: useInt(value);
				case HlType.Bool:
				case HlType.F64: useFloat(value);
				case HlType.Bytes: useString(value);
				case HlType.Type: useType(value);
				default: useGlobal(value);
			}
		}
	}

	function constantFields(type:Int):Array<compiler.backend.hl.HlCode.HlObjectField>
		return switch code.types[type] {
			case Object(_, _, _, fields, _, _, _, _) | Structure(_, _, fields, _, _, _): fields;
			default: throw new InternalError('A HashLink constant of type $type is not an object');
		};

	function fieldKind(type:Int):Int
		return HlSectionWriter.kindOf(code.types[type]);

	function useFunction(functionIndex:Int):Void {
		if (local.functions[functionIndex] != -1)
			return;
		local.functions[functionIndex] = NAMED;
		var position = writer.functionPositions[functionIndex];
		if (position < 0) {
			var native = code.natives[writer.nativePositions[functionIndex]],
				key = code.strings[native.library] + "\n" + code.strings[native.name],
				keyId = SymbolTable.intern(key),
				known = tables.nativeKeys.get(keyId);
			if (known == null) {
				known = tables.natives.length;
				tables.nativeKeys.set(keyId, known);
				tables.natives.push(writer.nativePositions[functionIndex]);
				tables.nativeOrder.push(key);
				useType(native.type);
			}
			tables.nativeFunctions.push(functionIndex);
			HlSectionWriter.setAt(nativeSlots, functionIndex, known);
			return;
		}
		useType(writer.functionType(position));
		tables.functionImports.push(functionIndex);
	}

	/**
	 * Adds to `uses` what `fn`'s code names, in the order the encoding meets it: its type, its registers', its instructions', its
	 * debug names.
	 */
	static function usesOf(fn:HlFunction, uses:Array<Int>):Void {
		uses.push(HlSectionWriter.USE_TYPE);
		uses.push(fn.type);
		for (register in fn.registers) {
			uses.push(HlSectionWriter.USE_TYPE);
			uses.push(register);
		}
		HlBody.forEachTableRef(fn.body, (kind, value) -> {
			uses.push(switch kind {
				case HlBody.REF_INT: HlSectionWriter.USE_INT;
				case HlBody.REF_FLOAT: HlSectionWriter.USE_FLOAT;
				case HlBody.REF_STRING: HlSectionWriter.USE_STRING;
				case HlBody.REF_TYPE: HlSectionWriter.USE_TYPE;
				case HlBody.REF_GLOBAL: HlSectionWriter.USE_GLOBAL;
				default: HlSectionWriter.USE_FUNCTION;
			});
			uses.push(value);
		});
		var packed = fn.packedDebugAssignments, at = 0;
		while (at < packed.length) {
			uses.push(HlSectionWriter.USE_DEBUG_NAME);
			uses.push(packed[at]);
			at += 3;
		}
	}

	/** Computes what the function at `position` names directly; only dirty sections are collected on warm rebuilds. */
	function usesAt(position:Int):Array<Int> {
		var lowered = relocations.lowered, uses = tables.nextFunctionUses();
		usesOf(lowered == null ? code.functions[position] : lowered[position].fn, uses);
		return uses;
	}

	/** What a type this section defines names. */
	function useDefinition(index:Int):Void
		switch code.types[index] {
			case Object(name, base, global, fields, methods, bindings, _, interfaces):
				if (base >= 0)
					useType(base);
				useObject(name, global, fields, methods, bindings);
				for (type in interfaces)
					useType(type);
			case Structure(name, global, fields, methods, bindings, interfaces):
				useObject(name, global, fields, methods, bindings);
				for (type in interfaces)
					useType(type);
			case Virtual(name, fields):
				useString(name);
				for (field in fields) {
					useString(field.name);
					useType(field.type);
				}
			case Enum(name, global, constructors):
				useString(name);
				if (global > 0)
					useGlobal(global - 1);
				for (constructor in constructors) {
					useString(constructor.name);
					for (param in constructor.params)
						useType(param);
				}
			case EnumTag(boxed, cacheGlobals):
				useType(boxed);
				for (global in cacheGlobals)
					useGlobal(global);
			default:
		}

	function useObject(name:Int, global:Int, fields:Array<compiler.backend.hl.HlCode.HlObjectField>,
			methods:Array<compiler.backend.hl.HlCode.HlObjectMethod>, bindings:Array<Int>):Void {
		useString(name);
		if (global > 0)
			useGlobal(global - 1);
		for (field in fields) {
			useString(field.name);
			useType(field.type);
		}
		for (method in methods) {
			useString(method.name);
			useFunction(method.functionIndex);
		}
		var at = 1;
		while (at < bindings.length) {
			useFunction(bindings[at]);
			at += 2;
		}
	}

	/**
	 * Everything section `id` names, in order of first use: its functions in declaration order, its globals, then its types. The
	 * section's tables are complete after it, their section indices after `settleIndices`.
	 */
	function collect(id:Int, owned:Array<Int>, ownedGlobals:Array<Int>, ownedTypes:Array<Int>):Void {
		forget();
		section = id;
		var reused = sharedScratch;
		if (reused != null)
			globalUseStamp = ++reused.globalUseEpoch;
		else
			globalUseStamp = id;
		lazyUses = [];
		tables.reset();
		for (position in owned) {
			local.functions[relocations.functionIndices[position]] = NAMED;
			tables.functions.push(position);
		}
		for (global in ownedGlobals) {
			local.globals[global] = NAMED;
			tables.globals.push(global);
		}
		for (type in ownedTypes)
			useType(type);
		if (writer.patchable && writer.paths[id] == HlSectionWriter.SHARED_SECTION) {
			if (writer.definedString >= 0)
				useType(writer.definedString);
			for (native in code.natives)
				useFunction(native.functionIndex);
		}
		for (global in ownedGlobals)
			useType(code.globals[global]);
		// Only a relocated function needs a second set of indices. Otherwise its uses
		// already name the dense tables and the writer can use the section map directly.
		var found = tables.uses;
		for (position in owned) {
			var uses = usesAt(position), at = 0;
			// A function whose requests have the answers its code names needs no remap.
			var moves = relocations.moves[position];
			if (moves)
				relocations.fill(position, remap);
			var start = moves ? found.length : -1;
			tables.useStarts.push(start);
			while (at < uses.length) {
				var kind = uses[at],
					index = moves
						? remap.get(kind == HlSectionWriter.USE_DEBUG_NAME ? HlSectionWriter.USE_STRING : kind,
						uses[at + 1]) : uses[at + 1];
				at += 2;
				if (index < 0)
					throw new InternalError('HashLink sections: ${code.functionNames[position]} names an entry its requests did not ask for');
				if (moves)
					found.push(index);
				switch kind {
					case HlSectionWriter.USE_INT: useInt(index);
					case HlSectionWriter.USE_FLOAT: useFloat(index);
					case HlSectionWriter.USE_STRING: useString(index);
					case HlSectionWriter.USE_TYPE: useType(index);
					case HlSectionWriter.USE_GLOBAL: useGlobal(index);
					case HlSectionWriter.USE_FUNCTION: useFunction(index);
					default:
				}
			}
			if (writer.hasDebug) {
				var fn = code.functions[position];
				if (!fn.hasDebugLocations())
					placeAnchor(HlWriter.generatedLocation.anchor);
				// Its anchors in order of first use, as its lines name them.
				for (anchor in fn.anchors())
					placeAnchor(anchor);
				// The debug names last, as the encoding writes them.
				at = 0;
				while (at < uses.length) {
					if (uses[at] == HlSectionWriter.USE_DEBUG_NAME)
						useString(moves ? found[start + (at >> 1)] : uses[at + 1]);
					at += 2;
				}
			}
		}
		var next = 0;
		while (next < tables.definitions.length)
			useDefinition(tables.definitions[next++]);
	}

	/** Adds `anchor` to the section's anchors when new. */
	function placeAnchor(anchor:Int):Void
		if (anchor >= anchorIndices.length || anchorIndices[anchor] < 0) {
			HlSectionWriter.setAt(anchorIndices, anchor, tables.anchors.length);
			tables.anchors.push(anchor);
		}

	/** Takes back the indices in `local` of what the last section collected named: every entry is -1 again. */
	function forget():Void {
		var t = tables;
		for (index in t.ints)
			local.ints[index] = -1;
		for (index in t.floats)
			local.floats[index] = -1;
		for (index in t.strings)
			local.strings[index] = -1;
		for (index in t.types)
			local.types[index] = -1;
		for (index in t.typeImports)
			local.types[index] = -1;
		for (global in t.globals)
			local.globals[global] = -1;
		for (global in t.globalImports)
			local.globals[global] = -1;
		for (constant in t.constants)
			local.globals[code.constants[constant].global] = -1;
		for (functionIndex in t.functionImports)
			local.functions[functionIndex] = -1;
		for (position in t.functions)
			local.functions[relocations.functionIndices[position]] = -1;
		for (functionIndex in t.nativeFunctions)
			local.functions[functionIndex] = -1;
		for (anchor in t.anchors)
			anchorIndices[anchor] = -1;
	}

	/** The section's index of entry `index` of the dense table `kind` names, once `settleIndices` gave them. */
	inline function localIndex(kind:Int, index:Int):Int
		return switch kind {
			case HlSectionWriter.USE_INT: local.ints[index];
			case HlSectionWriter.USE_FLOAT: local.floats[index];
			case HlSectionWriter.USE_TYPE: local.types[index];
			case HlSectionWriter.USE_GLOBAL: local.globals[index];
			case HlSectionWriter.USE_FUNCTION: local.functions[index];
			default: local.strings[index];
		};

	/** Gives `functionLocal` the section's index of everything the function at `functions[index]` of the section names. */
	function localizeFunction(index:Int):Void {
		var t = tables, uses = t.functionUses[index], start = t.useStarts[index], at = 0, target = functionLocal;
		while (at < uses.length) {
			var kind = uses[at], from = uses[at + 1], to = localIndex(kind, t.uses[start + (at >> 1)]);
			at += 2;
			HlSectionWriter.setAt(switch kind {
				case HlSectionWriter.USE_INT: target.ints;
				case HlSectionWriter.USE_FLOAT: target.floats;
				case HlSectionWriter.USE_TYPE: target.types;
				case HlSectionWriter.USE_GLOBAL: target.globals;
				case HlSectionWriter.USE_FUNCTION: target.functions;
				default: target.strings;
			}, from, to);
		}
	}

	// ---- what a section's encoding reads

	/**
	 * Records into `reads`, or checks against them, what the encoding of the section owning the functions at `owned` reads of
	 * them and of the sources: the functions, their names, the anchors their lines count from with the places of those the
	 * build's texts do not place, and the texts whose declarations it places. Returns whether they still read the same (always, when recording).
	 */
	function readOwn(reads:HlSectionReads, owned:Array<Int>,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Bool {
		var sources = code.sources;
		reads.int(owned.length);
		for (position in owned) {
			var fn = code.functions[position];
			reads.object(fn, writer.spans);
			reads.string(code.functionNames[position]);
			// Positions count from their anchor, which the section of its file places, or this one for an anchor no text has any more.
			if (writer.hasDebug)
				for (anchor in fn.anchors()) {
					var place = SourceAnchor.at(anchor), current = writer.anchorNamed(anchor);
					reads.string(place.path);
					reads.int(current ? 1 : 0);
					if (current)
						reads.string(place.key);
					else {
						reads.int(sources.line(anchor));
						if (writer.spans) {
							reads.int(sources.offset(anchor));
							reads.int(sources.hash(anchor));
						}
					}
				}
			if (!reads.same)
				return false;
		}
		reads.int(snapshots.length);
		for (snapshot in snapshots) {
			reads.int(snapshot.sourceHash);
			reads.int(snapshot.paths.length);
			for (path in snapshot.paths)
				reads.string(path);
		}
		return reads.same;
	}

	/**
	 * Records into `reads`, or checks against them, everything else the encoding of the section `collect` and `settleIndices`
	 * just made tables for reads: the section's index of everything each of its functions names, then each entry of its tables
	 * with what it is, its key and its home where the encoding writes them, in the section's indices. None of these depends on
	 * how the dense tables are numbered; with `readOwn`, whatever reads the same encodes the same. Returns whether they still
	 * read the same (always, when recording).
	 */
	function readNamed(reads:HlSectionReads):Bool {
		var t = tables, types = code.types, strings = code.strings, globals = code.globals;
		for (index in 0...t.functions.length) {
			var uses = t.functionUses[index], start = t.useStarts[index], at = 0;
			while (at < uses.length) {
				reads.int(localIndex(uses[at], start < 0 ? uses[at + 1] : t.uses[start + (at >> 1)]));
				at += 2;
			}
			if (!reads.same)
				return false;
		}
		reads.int(t.ints.length);
		reads.int(t.floats.length);
		reads.int(t.strings.length);
		reads.int(t.anchors.length);
		reads.int(t.types.length);
		reads.int(t.typeImports.length);
		reads.int(t.globals.length);
		reads.int(t.globalImports.length);
		reads.int(t.constants.length);
		reads.int(t.functionImports.length);
		reads.int(t.natives.length);
		if (!reads.same)
			return false;
		for (index in t.ints)
			reads.int(code.ints[index]);
		if (!reads.same)
			return false;
		for (index in t.floats)
			reads.float(code.floats[index]);
		if (!reads.same)
			return false;
		for (index in t.strings)
			reads.string(strings[index]);
		if (!reads.same)
			return false;
		var defined = reads.isChecking() ? null : sectionTypes();
		for (position in 0...t.types.length) {
			var index = t.types[position], home = writer.typeHomes[index];
			reads.int(home == HlSectionWriter.STRUCTURAL ? HlSectionWriter.ROLE_STRUCTURAL
				: home == HlSectionWriter.SHARED_DEFINITION ? HlSectionWriter.ROLE_SHARED : HlSectionWriter.ROLE_OWNED);
			if (home != HlSectionWriter.STRUCTURAL)
				reads.string(writer.typeKey(index));
			if (defined != null)
				reads.type(defined[position]);
			else
				reads.localType(types[index], local);
			if (!reads.same)
				return false;
		}
		for (index in t.typeImports) {
			reads.int(HlSectionWriter.kindOf(types[index]));
			reads.string(writer.typeKey(index));
			reads.string(writer.paths[writer.typeHomes[index]]);
			if (!reads.same)
				return false;
		}
		for (global in t.globals) {
			reads.int(local.types[globals[global]]);
			reads.string(writer.globalKey(global));
			if (!reads.same)
				return false;
		}
		for (global in t.globalImports) {
			reads.int(local.types[globals[global]]);
			reads.string(writer.globalKey(global));
			reads.string(writer.paths[writer.globalHomes[global]]);
			if (!reads.same)
				return false;
		}
		for (constant in t.constants) {
			var entry = code.constants[constant], fields = constantFields(globals[entry.global]);
			reads.int(local.types[globals[entry.global]]);
			reads.int(entry.fields.length);
			for (index in 0...entry.fields.length)
				reads.int(localField(fieldKind(fields[index].type), entry.fields[index]));
			if (!reads.same)
				return false;
		}
		for (functionIndex in t.functionImports) {
			var position = writer.functionPositions[functionIndex];
			reads.int(local.types[writer.functionType(position)]);
			reads.string(code.functionNames[position]);
			reads.string(writer.paths[writer.functionHomes[position]]);
			if (!reads.same)
				return false;
		}
		for (position in t.natives) {
			var native = code.natives[position];
			reads.string(strings[native.library]);
			reads.string(strings[native.name]);
			reads.int(local.types[native.type]);
			if (!reads.same)
				return false;
		}
		if (code.typeLifetimes.length > 0) {
			var typeImports = t.typeImports.length;
			for (entry in code.typeLifetimes) {
				var count = 0;
				for (type in entry.types)
					if (local.types[type] >= typeImports)
						count++;
				if (count > 0) {
					reads.string(entry.group);
					reads.int(count);
					for (type in entry.types) {
						var loc = local.types[type];
						if (loc >= typeImports)
							reads.int(loc);
					}
					if (!reads.same)
						return false;
				}
			}
			reads.int(-1);
		} else
			reads.int(0);
		return reads.same;
	}

	/** A constant's field value in the section's indices, by the kind of the field. */
	function localField(kind:Int, value:Int):Int
		return switch kind {
			case HlType.I32: local.ints[value];
			case HlType.Bool: value;
			case HlType.F64: local.floats[value];
			case HlType.Bytes: local.strings[value];
			case HlType.Type: local.types[value];
			default: local.globals[value];
		};

	/**
	 * Whether the section owning the functions at `owned` is `kept` without collecting it: this build's tables extend the ones it
	 * was collected from (`HlRelocations.chain`), so every index it named names the same entry, its functions are the same
	 * objects naming their entries by those indices, it owns the same types and globals (a build of the run can add an enum
	 * tag or a global that a home puts here), the functions it imports have the types they had, the homes are the same, and its
	 * functions and snapshots read the same (`readOwn`), and the types it defines name the lifetime groups they named. A function whose indices move is relocated afresh, so it keeps the section
	 * only with `relocatedAlike`: when its lowering says it relocates as it did (`HlRelocations.changed`).
	 */
	function unchanged(kept:HlSectionEntry, sameHomes:Bool, owned:Array<Int>, ownedTypes:Array<Int>,
			ownedGlobals:Array<Int>, snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>,
			relocatedAlike = false):Bool {
		var collected = kept.collected, ownedFns = kept.ownedFunctions, ownFp = kept.ownFingerprint;
		if (collected == null || ownedFns == null || ownFp == null)
			return false;
		if (collected.chain != relocations.chain || writer.sharedRedefined || !sameHomes
			|| ownedFns.length != owned.length
			|| !HlSectionWriter.sameInts(collected.ownedTypes, ownedTypes)
			|| !HlSectionWriter.sameInts(collected.ownedGlobals, ownedGlobals)
			|| collected.sharedGroups != writer.sharedGroups)
			return false;
		var groups = collected.ownedGroups;
		for (index in 0...ownedTypes.length)
			if (writer.groupOf(ownedTypes[index]) != (groups == null ? null : groups[index]))
				return false;
		for (index in 0...owned.length) {
			var position = owned[index];
			if (code.functions[position] != ownedFns[index] || (relocations.moves[position] && !relocatedAlike))
				return false;
		}
		// A build can define a type of its own otherwise (`HlRelocations.redefined`).
		var definitions = collected.ownedDefinitions;
		for (index in 0...ownedTypes.length)
			if (!HlSymbolTable.sameType(code.types[ownedTypes[index]], definitions[index]))
				return false;
		for (index in 0...collected.imports.length) {
			var position = writer.functionPositions[collected.imports[index]];
			if (position < 0 || writer.functionType(position) != collected.importTypes[index])
				return false;
		}
		return sameFingerprint(computeOwnFingerprint(owned, snapshots), ownFp);
	}

	/** The lifetime groups of `ownedTypes`, by position: null when none names one. */
	function ownedGroupsOf(ownedTypes:Array<Int>):Null<Array<Null<String>>> {
		for (type in ownedTypes)
			if (writer.groupOf(type) != null)
				return [for (owned in ownedTypes) writer.groupOf(owned)];
		return null;
	}

	/** The section's index of each entry it names: in every index space the imports come first. */
	function settleIndices():Void {
		var typeImports = tables.typeImports.length;
		for (position in 0...tables.typeImports.length)
			local.types[tables.typeImports[position]] = position;
		for (position in 0...tables.types.length)
			local.types[tables.types[position]] = typeImports + position;
		var globalImports = tables.globalImports.length, owned = tables.globals.length;
		for (position in 0...tables.globalImports.length)
			local.globals[tables.globalImports[position]] = position;
		for (position in 0...tables.globals.length)
			local.globals[tables.globals[position]] = globalImports + position;
		for (position in 0...tables.constants.length)
			local.globals[code.constants[tables.constants[position]].global] = globalImports + owned + position;
		var functionImports = tables.functionImports.length, natives = tables.natives.length;
		for (position in 0...tables.functionImports.length)
			local.functions[tables.functionImports[position]] = position;
		for (position in 0...tables.functions.length)
			local.functions[relocations.functionIndices[tables.functions[position]]] = functionImports + natives
				+ position;
		for (functionIndex in tables.nativeFunctions)
			local.functions[functionIndex] = functionImports + nativeSlots[functionIndex];
	}

	function sectionBytes(snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Bytes {
		var t = tables, w = bodyWriter, out = w.output, path = writer.paths[section];
		w.hasDebug = writer.hasDebug;
		w.sources = code.sources;
		w.anchorFiles = anchorIndices;
		w.local = local;
		if (writer.compression == null) {
			w.writeUnsignedIndex(HlSectionWriter.SECTION_CODE);
			w.writeUnsignedIndex(HlSectionWriter.SECTION_CODE_VERSION);
			w.writeUnsignedIndex(0);
		}
		// The names are known once the heads are: the heads are written aside first, then the counts and the pool before them.
		var heads = headsWriter;
		for (functionIndex in t.functionImports) {
			var position = writer.functionPositions[functionIndex];
			heads.writeUnsignedIndex(t.name(writer.paths[writer.functionHomes[position]]));
			heads.writeUnsignedIndex(t.name(writer.functionKey(position)));
			heads.writeUnsignedIndex(local.types[writer.functionType(position)]);
		}
		for (global in t.globalImports) {
			heads.writeUnsignedIndex(t.name(writer.paths[writer.globalHomes[global]]));
			heads.writeUnsignedIndex(t.name(writer.globalKey(global)));
			heads.writeUnsignedIndex(local.types[code.globals[global]]);
		}
		for (type in t.typeImports) {
			heads.writeUnsignedIndex(t.name(writer.paths[writer.typeHomes[type]]));
			heads.writeUnsignedIndex(t.name(writer.typeKey(type)));
			heads.output.writeByte(HlSectionWriter.kindOf(code.types[type]));
		}
		for (position in t.natives) {
			var native = code.natives[position];
			heads.writeUnsignedIndex(t.name(code.strings[native.library]));
			heads.writeUnsignedIndex(t.name(code.strings[native.name]));
			heads.writeUnsignedIndex(local.types[native.type]);
		}
		for (type in t.types) {
			var home = writer.typeHomes[type];
			heads.output.writeByte(home == HlSectionWriter.STRUCTURAL ? HlSectionWriter.ROLE_STRUCTURAL
				: home == HlSectionWriter.SHARED_DEFINITION ? HlSectionWriter.ROLE_SHARED : HlSectionWriter.ROLE_OWNED);
			heads.output.writeByte(HlSectionWriter.kindOf(code.types[type]));
			if (home != HlSectionWriter.STRUCTURAL)
				heads.writeUnsignedIndex(t.name(writer.typeKey(type)));
		}
		for (global in t.globals) {
			heads.writeUnsignedIndex(t.name(writer.globalKey(global)));
			heads.writeUnsignedIndex(local.types[code.globals[global]]);
		}
		for (position in t.functions) {
			heads.writeUnsignedIndex(t.name(writer.functionKey(position)));
			heads.writeUnsignedIndex(local.types[writer.functionType(position)]);
		}
		var places = writeAnchors(heads, snapshots);
		for (count in [
			t.names.length, t.functionImports.length, t.globalImports.length, t.typeImports.length, t.natives.length,
			t.types.length, t.globals.length, t.functions.length, t.ints.length, t.floats.length, t.strings.length, 0,
			t.constants.length, t.anchors.length, places
		])
			w.writeUnsignedIndex(count);
		w.writeStrings(t.names);
		heads.moveInto(w);
		for (index in t.ints)
			out.writeInt32(code.ints[index]);
		for (index in t.floats)
			out.writeDouble(code.floats[index]);
		w.writeStringsAt(code.strings, t.strings, checkedStrings);
		for (type in sectionTypes())
			w.writeType(type);
		for (constant in t.constants) {
			var entry = code.constants[constant], fields = constantFields(code.globals[entry.global]);
			w.writeIndex(local.types[code.globals[entry.global]]);
			w.writeUnsignedIndex(entry.fields.length);
			for (index in 0...entry.fields.length)
				w.writeUnsignedIndex(localField(fieldKind(fields[index].type), entry.fields[index]));
		}
		// Each function with its own indices, as the build that lowered it numbered what it names.
		for (index in 0...t.functions.length) {
			if (t.useStarts[index] < 0)
				w.local = local;
			else {
				localizeFunction(index);
				w.local = functionLocal;
			}
			w.writeFunction(code.functions[t.functions[index]]);
		}
		w.local = local;
		writeDebugSections(w, snapshots);
		if (path == "")
			throw new InternalError("A module section without a path");
		var compression = writer.compression;
		if (compression == null)
			return out.takeBytes();
		// The payload and its block are this worker's scratch; the section is the one buffer that outlives the encoding.
		var size = out.length, payload = out.rawBytes();
		blockScratch = grownScratch(blockScratch, Lz4Block.maxCompressedSize(size));
		var packed = Lz4Block.compressInto(payload, size, blockScratch, compression), header = sectionWriter;
		header.writeUnsignedIndex(HlSectionWriter.SECTION_CODE);
		header.writeUnsignedIndex(HlSectionWriter.SECTION_CODE_VERSION);
		if (packed > 0) {
			header.writeUnsignedIndex(HlSectionWriter.SECTION_LZ4);
			header.writeUnsignedIndex(size);
		} else
			header.writeUnsignedIndex(0);
		var headerLength = header.output.length,
			body = packed > 0 ? blockScratch : payload,
			bodyLength = packed > 0 ? packed : size,
			encoded = Bytes.alloc(headerLength + bodyLength);
		encoded.blit(0, header.output.rawBytes(), 0, headerLength);
		header.output.reset();
		encoded.blit(headerLength, body, 0, bodyLength);
		out.reset();
		return encoded;
	}

	/**
	 * The anchors the section's positions count from: each by its file and its name in it, which the section of the file places, or
	 * placed here when the build's texts do not. Then the declarations of the `texts` the section places, each counted from the one
	 * before it. Offsets, and the hashes of texts, serve opcode spans alone: without them each hash is 0 and no offset is written.
	 * Returns how many files it places.
	 */
	function writeAnchors(heads:HlWriter, texts:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Int {
		var t = tables, sources = code.sources, spans = writer.spans, files = 0;
		for (anchor in t.anchors) {
			var place = SourceAnchor.at(anchor), current = writer.anchorNamed(anchor);
			heads.writeUnsignedIndex(current ? HlSectionWriter.ANCHOR_NAMED : HlSectionWriter.ANCHOR_PLACED);
			heads.writeUnsignedIndex(t.name(place.path));
			if (current)
				heads.writeUnsignedIndex(t.name(place.key));
			else {
				var hash = spans ? sources.hash(anchor) : 0;
				heads.output.writeInt32(hash);
				heads.writeUnsignedIndex(sources.line(anchor));
				if (hash != 0)
					heads.writeUnsignedIndex(sources.offset(anchor));
			}
		}
		for (text in texts)
			for (path in text.paths) {
				var declarations = sources.declarations(path), line = 1, offset = 0;
				files++;
				heads.writeUnsignedIndex(t.name(path));
				heads.output.writeInt32(spans ? text.sourceHash : 0);
				heads.writeUnsignedIndex(declarations.length);
				for (declaration in declarations) {
					heads.writeUnsignedIndex(t.name(declaration.key));
					heads.writeUnsignedIndex(declaration.line - line);
					if (spans)
						heads.writeUnsignedIndex(declaration.offset - offset);
					line = declaration.line;
					offset = declaration.offset;
				}
			}
		return files;
	}

	/** Drops the scratch `sectionBytes` grew. */
	public function releaseScratch():Void {
		if (sharedScratch != null) {
			forget();
			tables.reset();
		}
		for (written in [bodyWriter, headsWriter, sectionWriter, debugWriter]) {
			written.output.reset();
			written.output.trim(0);
		}
		blockScratch = NO_SCRATCH;
	}

	/** `scratch`, or a buffer a quarter larger than `length` when it is shorter: a run of growing sections reallocates rarely. */
	static function grownScratch(scratch:Bytes, length:Int):Bytes
		return scratch.length >= length ? scratch : Bytes.alloc(length + (length >> 2));

	/** The section's opcode source spans, by its function index, the lifetime groups of its types, and the snapshots it carries. */
	function writeDebugSections(w:HlWriter, snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Void {
		var spans = spanGroups, lifetimes = lifetimeGroups;
		spans.truncate(0);
		if (writer.spans)
			for (position in 0...tables.functions.length) {
				var fn = code.functions[tables.functions[position]];
				if (fn.hasDebugLocations())
					spans.push({
						index: position,
						locations: fn.debugLocations,
						body: fn.body,
						inlineVariables: fn.inlineVariables
					});
			}
		// The groups of the types the section defines, by their local indices.
		lifetimes.truncate(0);
		var typeImports = tables.typeImports.length;
		for (entry in code.typeLifetimes) {
			var types:Null<Array<Int>> = null;
			for (type in entry.types)
				if (local.types[type] >= typeImports) {
					if (types == null)
						types = [];
					types.push(type);
				}
			if (types != null) {
				var nonNullTypes:Array<Int> = types;
				lifetimes.push({group: entry.group, types: nonNullTypes});
			}
		}
		var carried = writer.spans && snapshots.length > 0;
		var payload = debugWriter;
		var hasFrames = false;
		if (spans.length > 0) {
			payload.anchorFiles = anchorIndices;
			hasFrames = payload.writeAnchoredSpanGroupsAndInlineFrames(spans, inlineFramesWriter);
		}
		w.writeUnsignedIndex((spans.length > 0 ? 1 : 0) + (hasFrames ? 1 : 0) + (lifetimes.length > 0 ? 1 : 0)
			+ (carried ? 1 : 0));
		if (spans.length > 0)
			writeDebugSection(w, HlWriter.OPCODE_SOURCE_SPANS, 4);
		if (hasFrames)
			writeDebugSectionFrom(w, inlineFramesWriter, HlWriter.INLINE_FRAMES, 2);
		if (lifetimes.length > 0) {
			payload.writeLifetimes(lifetimes, type -> local.types[type]);
			writeDebugSection(w, HlWriter.LIFETIME_GROUPS, 1);
		}
		if (carried) {
			payload.writeSourceSnapshots(snapshots);
			writeDebugSection(w, HlWriter.SOURCE_SNAPSHOTS, 1);
		}
		// The functions' locations and bodies are the module's: the lists name them only while the section is written.
		spans.truncate(0);
		lifetimes.truncate(0);
	}

	/** One debug section of `w`: its kind and version, then the payload `debugWriter` holds, which is left empty for the next. */
	function writeDebugSection(w:HlWriter, kind:Int, version:Int):Void
		writeDebugSectionFrom(w, debugWriter, kind, version);

	function writeDebugSectionFrom(w:HlWriter, source:HlWriter, kind:Int, version:Int):Void {
		var payload = source.output;
		w.writeUnsignedIndex(kind);
		w.writeUnsignedIndex(version);
		w.writeUnsignedIndex(0);
		w.writeUnsignedIndex(payload.length);
		source.moveInto(w);
	}

	/** The types of the section (`HlSectionTables.types`) with its indices, made once for its reads and its encoding. */
	function sectionTypes():Array<HlTypeDef> {
		var t = tables, known = t.localTypes;
		if (known == null) {
			known = [for (type in t.types) localType(code.types[type])];
			t.localTypes = known;
		}
		return known;
	}

	/** `type` with the section's indices. */
	function localType(type:HlTypeDef):HlTypeDef {
		var types = local.types, strings = local.strings;
		inline function global(value:Int):Int
			return value > 0 ? local.globals[value - 1] + 1 : 0;
		inline function fields(list:Array<compiler.backend.hl.HlCode.HlObjectField>):Array<compiler.backend.hl.HlCode.HlObjectField>
			return [for (field in list) {name: strings[field.name], type: types[field.type]}];
		inline function methods(list:Array<compiler.backend.hl.HlCode.HlObjectMethod>):Array<compiler.backend.hl.HlCode.HlObjectMethod>
			return [for (method in list) {
				name: strings[method.name],
				functionIndex: local.functions[method.functionIndex],
				prototype: method.prototype
			}];
		inline function bindings(list:Array<Int>):Array<Int>
			return [for (index in 0...list.length) index % 2 == 1 ? local.functions[list[index]] : list[index]];
		return switch type {
			case Simple(_) | Flavored(_, _): type;
			case EnumTag(boxed, cacheGlobals): EnumTag(types[boxed],
				[for (value in cacheGlobals) local.globals[value]]);
			case Parameterized(kind, parameter): Parameterized(kind, types[parameter]);
			case Abstract(name): Abstract(strings[name]);
			case Function(arguments, result): Function([for (argument in arguments) types[argument]], types[result]);
			case Method(arguments, result): Method([for (argument in arguments) types[argument]], types[result]);
			case Object(name, base, value, list, methodList, bindingList, classId, interfaces):
				Object(strings[name], base < 0 ? -1 : types[base], global(value), fields(list), methods(methodList),
					bindings(bindingList), classId, [for (type in interfaces) types[type]]);
			case Structure(name, value, list, methodList, bindingList, interfaces):
				Structure(strings[name], global(value), fields(list), methods(methodList), bindings(bindingList),
					[for (type in interfaces) types[type]]);
			case Virtual(name, list): Virtual(strings[name], fields(list));
			case Enum(name, value, constructors): Enum(strings[name], global(value),
				[for (constructor in constructors) {
					name: strings[constructor.name],
					params: [for (param in constructor.params) types[param]]
				}]);
		};
	}
}

/** The tables of the section being written, each by index in this build's dense table, in the section's order. */
@:allow(compiler.backend.hl)
class HlSectionTables {
	public final names:Array<String> = [];
	/** Function indices. */
	public final functionImports:Array<Int> = [];
	public final globalImports:Array<Int> = [];
	public final typeImports:Array<Int> = [];

	/** Positions in `HlCode.natives`, one per library and name. */
	public final natives:Array<Int> = [];

	public final nativeKeys = new SymbolMap<Int>();

	/** The keys of `natives`, in order. */
	public final nativeOrder:Array<String> = [];

	/** The function index of each native the section calls, in order of first use: several can share one of `natives`. */
	public final nativeFunctions:Array<Int> = [];
	public final types:Array<Int> = [];

	/** `types` with the section's indices (`HlSectionWriter.sectionTypes`), once made. */
	public var localTypes:Null<Array<HlTypeDef>> = null;

	/** The types the section defines, owned or shared, whose definitions are still to be walked. */
	public final definitions:Array<Int> = [];

	public final globals:Array<Int> = [];

	/** Positions in `HlCode.functions`. */
	public final functions:Array<Int> = [];

	/** Positions in `HlCode.constants`. */
	public final constants:Array<Int> = [];

	public final ints:Array<Int> = [];
	public final floats:Array<Int> = [];
	public final strings:Array<Int> = [];

	/** The anchors its functions' positions count from, by id, in order of first use. */
	public final anchors:Array<Int> = [];

	/** The use pairs of each of `functions`, in lists the next section fills again (`nextFunctionUses`); more than it has may follow. */
	public final functionUses:Array<Array<Int>> = [];

	var functionUseCount = 0;

	/** For each of `functions`, where its relocated indices in `uses` start, or -1 for identity. */
	public final useStarts:Array<Int> = [];

	/** Dense indices in use order for functions whose references moved. */
	public final uses:Array<Int> = [];

	final nameIndices = new SymbolMap<Int>();

	public function new() {}

	/** The empty list of the next function's use pairs. */
	public function nextFunctionUses():Array<Int> {
		var index = functionUseCount++;
		if (index < functionUses.length) {
			var uses = functionUses[index];
			uses.truncate(0);
			return uses;
		}
		var made:Array<Int> = [];
		functionUses.push(made);
		return made;
	}

	/** Clears every scratch table for the next section, keeping their backing buffers. */
	public function reset():Void {
		names.truncate(0);
		functionImports.truncate(0);
		globalImports.truncate(0);
		typeImports.truncate(0);
		natives.truncate(0);
		nativeKeys.clear();
		nativeOrder.truncate(0);
		nativeFunctions.truncate(0);
		types.truncate(0);
		localTypes = null;
		definitions.truncate(0);
		globals.truncate(0);
		functions.truncate(0);
		constants.truncate(0);
		ints.truncate(0);
		floats.truncate(0);
		strings.truncate(0);
		anchors.truncate(0);
		functionUseCount = 0;
		useStarts.truncate(0);
		uses.truncate(0);
		nameIndices.clear();
	}

	public function name(text:String):Int {
		var textId = SymbolTable.intern(text);
		var known = nameIndices.get(textId);
		if (known == null) {
			known = names.length;
			names.push(text);
			nameIndices.set(textId, known);
		}
		return known;
	}
}

/** Reusable dense scratch arrays for single-section warm encodes, avoiding per-edit 200k-int allocations. */
@:allow(compiler.backend.hl)
class HlSectionEncoderScratch {
	public final local = new HlSectionIndices();
	public final lastGlobalUse:Array<Int> = [];
	public var globalUseEpoch = 0;

	public function new() {}

	static function grow(values:Array<Int>, length:Int):Void {
		if (values.length >= length)
			return;
		var start = values.length;
		values.resize(length);
		for (i in start...length)
			values[i] = -1;
	}

	public function ensure(ints:Int, floats:Int, strings:Int, types:Int, globals:Int, functions:Int):Void {
		grow(local.ints, ints);
		grow(local.floats, floats);
		grow(local.strings, strings);
		grow(local.types, types);
		grow(local.globals, globals);
		grow(local.functions, functions);
		if (globalUseEpoch >= 0x3fffffff) {
			globalUseEpoch = 0;
			for (i in 0...lastGlobalUse.length)
				lastGlobalUse[i] = -1;
		}
		grow(lastGlobalUse, globals);
	}
}
