package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrIdentities.IrIdentityReader;
import compiler.ir.codec.IrIdentities.IrIdentityWriter;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * The functions a query store holds, each written once however many kinds hold it (ADR 0025, the step 3 plan's function table):
 * a kind's codec writes a function as its number (`numberOf`) and reads it back by number (`loadedAt`). A function is its body
 * (`IrFunction.ofBody`), and the bodies are numbered too, each written once however many functions and inlined forms hold it
 * (`numberOfBody`): a load gives two functions that shared a body one body again, as a stage that compares bodies by identity
 * expects. A segment's bodies are encoded by `IrBodyCodec` with one identity table for all of them, written after them, and loaded
 * frozen.
 */
class IrFunctionTable extends QueryObjectTable {
	public static inline final NAME = "ir-functions";

	/**
	 * The number (+ 1, 0 for unset) of every function the store holds, indexed by `IrFunction.version` (unique per `IrFunction`
	 * instance in this process). Kept until the store is written whole. A body's number is with the body (`epoch`).
	 */
	final numbersByVersion:Array<Int> = [];

	/**
	 * What the numbers of this table's bodies hold in (`IrBody.storeEpoch`): a number no other table of the process has, and a
	 * new one whenever this table starts over (`restart`). A body numbered for another store, or for this one before it started
	 * over, then reads as not numbered, and the table need hold no body to know its number: a session that keeps a body packed
	 * would otherwise keep, through the table, each body a write decoded.
	 */
	var epoch = IrFunction.newVersion();

	/**
	 * The versions the kinds wrote into the segment being written (`version`), which it maps to numbers once every kind numbered its
	 * functions; while a segment loads, the number of each version it maps.
	 */
	var versions:Array<Int> = [];

	/** Stamped by `versionStamp` to deduplicate `versions` in O(1) per segment without clearing. */
	final versionSeen:Array<Int> = [];

	var versionStamp = 1;

	/** While a segment loads: by saved `IrFunction.version`, its loaded function number + 1 (0 for unset). */
	var loadedVersions:Array<Int> = [];

	var next = 0;
	var nextBody = 0;

	/** The functions and bodies numbered since the last segment, which it writes. */
	var pending:Array<IrFunction> = [];

	var pendingBodies:Array<compiler.ir.IrBody> = [];

	/** While loading, the functions (materialized lazily on first `loadedAt`) and bodies by number. */
	var loaded:Array<Null<IrFunction>> = [];

	var loadedBodyIds:Array<Int> = [];

	var loadedBodies:Array<Null<IrStoredBody>> = [];

	/** How many bodies the store held when loaded, and how many of them were read since (`IrStoredBody`). */
	public var storedBodies(default, null) = 0;

	public var decodedBodies(default, null) = 0;

	/** What is reading now, which a decode is counted by (`decodedBy`): the stage running, else the phase of the build. */
	var reader = "";

	/** By reader, how many stored bodies it was the first to read. */
	final decodedBy:Map<String, Int> = [];

	/** Counts the decodes from here on by `name`, and returns the reader before it, for the caller to restore. */
	public function readBy(name:String):String {
		var before = reader;
		reader = name;
		return before;
	}

	/** The readers that decoded stored bodies, `name=count` by name, comma separated; empty when none did. */
	public function decodedByReader():String {
		var names = [for (name in decodedBy.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) name + "=" + decodedBy.get(name)].join(", ");
	}

	/**
	 * The identities the segment being written names, its bodies' and those the kinds' codecs write (`typeIndex`); and, while a
	 * segment is loaded, the segment's.
	 */
	var writing:Null<IrIdentityWriter> = null;

	var reading:Null<IrIdentityReader> = null;
	var loadedFuncBase:Int = 0;
	var loadedBodyBase:Int = 0;

	public function new()
		super(NAME);

	inline function setFunctionNumber(version:Int, number:Int):Void {
		if (version >= numbersByVersion.length) {
			var old = numbersByVersion.length;
			numbersByVersion.resize(version + 1 + (version >> 2));
			for (i in old...numbersByVersion.length)
				numbersByVersion[i] = 0;
		}
		numbersByVersion[version] = number + 1;
	}

	/** The number of `fn` in the store, given now when the store does not hold it yet; the next segment writes it. */
	public function numberOf(fn:IrFunction):Int {
		var version = fn.version;
		if (version >= 0 && version < numbersByVersion.length) {
			var known = numbersByVersion[version];
			if (known != 0)
				return known - 1;
		}
		var number = next++;
		setFunctionNumber(version, number);
		pending.push(fn);
		return number;
	}

	/**
	 * The number of `body` in the store, given now when the store does not hold it yet; the next segment writes it as it is then, and
	 * a load gives it back frozen.
	 */
	public function numberOfBody(body:compiler.ir.IrBody):Int {
		if (body.storeEpoch == epoch)
			return body.storeNumber;
		var number = nextBody++;
		body.storeEpoch = epoch;
		body.storeNumber = number;
		pendingBodies.push(body);
		return number;
	}

	/**
	 * The number of `fn`'s body, as `numberOfBody` gives it. The function is asked first, so one that holds a body the store has
	 * packed or stored is not decoded for it; a body decoded to be written is not the one a later read gives, so its number is
	 * noted with the form the function holds too.
	 */
	function numberOfBodyOf(fn:IrFunction):Int {
		var known = fn.bodyNumberIn(epoch);
		if (known >= 0)
			return known;
		var number = numberOfBody(fn.encodedBody());
		fn.bodyNumberedIn(epoch, number);
		return number;
	}

	/**
	 * Writes `version`, of a function of this process a memo refers to without holding it (what it was made from): the segment maps
	 * it to the function's number once every kind numbered the functions it holds, so a kind need not be written after those that
	 * hold the functions it refers to. `loadedVersion` reads it back. A value that is not positive names no function (versions
	 * start at 1), such as a fact's mark for none, and reads back as it is.
	 */
	public function version(version:Int, output:QueryStoreWriter):Void {
		if (version > 0) {
			if (version >= versionSeen.length) {
				var old = versionSeen.length;
				versionSeen.resize(version + 1 + (version >> 2));
				for (i in old...versionSeen.length)
					versionSeen[i] = 0;
			}
			if (versionSeen[version] != versionStamp) {
				versionSeen[version] = versionStamp;
				versions.push(version);
			}
		}
		output.int(version);
	}

	inline function setLoadedVersion(version:Int, number:Int):Void {
		if (version >= loadedVersions.length) {
			var old = loadedVersions.length;
			loadedVersions.resize(version + 1 + (version >> 2));
			for (i in old...loadedVersions.length)
				loadedVersions[i] = 0;
		}
		loadedVersions[version] = number + 1;
	}

	inline function loadedVersionNumber(version:Int):Int
		return version > 0 && version < loadedVersions.length ? loadedVersions[version] - 1 : -1;

	/**
	 * The version of the loaded function `version` (written by `version`) named in the segment being loaded, or 0 when the store
	 * does not hold that function.
	 */
	public function loadedVersion(input:QueryStoreReader):Int {
		var version = input.int();
		if (version <= 0)
			return version;
		var number = loadedVersionNumber(version);
		return number < 0 ? 0 : loadedAtRaw(number).version;
	}

	/** The loaded function `version` (written by `version`) names in the segment being loaded, or null when the store does not hold it. */
	public function loadedFunction(input:QueryStoreReader):Null<IrFunction> {
		var version = input.int();
		if (version <= 0)
			return null;
		var number = loadedVersionNumber(version);
		return number < 0 ? null : loadedAtRaw(number);
	}

	/** The function numbered `number` in the store being loaded, from this segment or an earlier one. */
	public function loadedAt(number:Int):IrFunction
		return loadedAtRaw(loadedFuncBase + number);

	function loadedAtRaw(number:Int):IrFunction {
		if (number < 0 || number >= loaded.length)
			throw new InternalError('invalid function $number in query store');
		var fn = loaded[number];
		if (fn == null) {
			var stored = storedBodyAt(loadedBodyIds[number]);
			fn = stored.loadFunction();
			setFunctionNumber(fn.version, number);
			loaded[number] = fn;
		}
		return fn;
	}

	/** The body numbered `number` in the store being loaded (`numberOfBody`), decoded now. */
	public function loadedBodyAt(number:Int):compiler.ir.IrBody
		return storedBodyAt(loadedBodyBase + number).body();

	/** How to read the body numbered `number` in the store being loaded, decoded when first called and then shared. */
	public function loadedBodyLater(number:Int):() -> compiler.ir.IrBody
		return storedBodyAt(loadedBodyBase + number).body;

	function storedBodyAt(number:Int):IrStoredBody {
		if (number < 0 || number >= loadedBodies.length)
			throw new InternalError('invalid body $number in query store');
		var stored = loadedBodies[number];
		if (stored == null)
			throw new InternalError('invalid body $number in query store');
		return stored;
	}

	/** Numbers `body`, decoded from the store's body `number` at its first read (`IrStoredBody`), as the body the store holds. */
	public function bodyDecoded(body:compiler.ir.IrBody, number:Int, bodyEpoch:Int):Void {
		decodedBodies++;
		decodedBy.set(reader, (decodedBy.get(reader) ?? 0) + 1);
		if (bodyEpoch == epoch) {
			body.storeEpoch = epoch;
			body.storeNumber = number;
		}
	}

	/** The index of `type` in the identities of the segment being written, which `typeAt` reads back. */
	public function typeIndex(type:compiler.ir.Ir.IrType):Int
		return identities().type(compiler.ir.IrTypeIds.id(type));

	/** The identity and function tables of the segment currently being loaded, for lazy value decoders to capture. */
	public function currentSegment():IrFunctionSegment return {
		identities: reading,
		loaded: loaded,
		loadedBodyIds: loadedBodyIds,
		loadedBodies: loadedBodies,
		funcBase: loadedFuncBase,
		bodyBase: loadedBodyBase
	};

	/** Runs `decode` with `segment`'s identity and loaded-function tables bound, then restores the previous ones. */
	public function withSegment<T>(segment:Null<IrFunctionSegment>, decode:() -> T):T {
		var previousReading = reading,
			previousLoaded = loaded,
			previousBodyIds = loadedBodyIds,
			previousBodies = loadedBodies,
			previousFuncBase = loadedFuncBase,
			previousBodyBase = loadedBodyBase;
		if (segment != null) {
			reading = segment.identities;
			loaded = segment.loaded;
			loadedBodyIds = segment.loadedBodyIds;
			loadedBodies = segment.loadedBodies;
			loadedFuncBase = segment.funcBase;
			loadedBodyBase = segment.bodyBase;
		}
		try {
			var result = decode();
			reading = previousReading;
			loaded = previousLoaded;
			loadedBodyIds = previousBodyIds;
			loadedBodies = previousBodies;
			loadedFuncBase = previousFuncBase;
			loadedBodyBase = previousBodyBase;
			return result;
		} catch (error:haxe.Exception) {
			reading = previousReading;
			loaded = previousLoaded;
			loadedBodyIds = previousBodyIds;
			loadedBodies = previousBodies;
			loadedFuncBase = previousFuncBase;
			loadedBodyBase = previousBodyBase;
			throw error;
		}
	}

	/** The type at `index` in the identities of the segment being loaded (`typeIndex`). */
	public function typeAt(index:Int):compiler.ir.Ir.IrType {
		var table = reading;
		if (table == null)
			throw new InternalError("a query store's types are read while its segment loads");
		return compiler.ir.IrTypeIds.type(table.type(index));
	}

	function identities():IrIdentityWriter {
		var known = writing;
		if (known == null)
			writing = known = IrIdentityWriter.shared();
		return known;
	}

	function save(output:QueryStoreWriter):Void {
		// The functions' bodies are numbered first: a function is written as the number of its body.
		// The identities follow the bodies, whose writing names them.
		var functionBodies = [for (fn in pending) numberOfBodyOf(fn)], identities = identities();
		output.int(nextBody - pendingBodies.length);
		output.int(pendingBodies.length);
		output.int(next - pending.length);
		output.int(pending.length);
		IrBodyCodec.writeSharedCompressed(pendingBodies, identities, output);
		var idBytes = identities.toBytes();
		#if hl
		if (idBytes.length >= 128) {
			var maxPacked = portable.Lz4.maxCompressedSize(idBytes.length);
			var packed = haxe.io.Bytes.alloc((maxPacked + 3) & ~3);
			var packedSize = portable.Lz4.compressInto(idBytes, idBytes.length, packed, portable.Lz4.FAST);
			if (packedSize > 0 && packedSize < idBytes.length) {
				output.int(idBytes.length);
				output.ownedBytes(packed, packedSize);
			} else {
				output.int(0);
				output.ownedBytes(idBytes, idBytes.length);
			}
		} else {
			output.int(0);
			output.ownedBytes(idBytes, idBytes.length);
		}
		#else
		output.int(0);
		output.ownedBytes(idBytes, idBytes.length);
		#end
		output.ints(functionBodies, 0, functionBodies.length);
		var mapped:Array<Int> = [];
		for (version in versions)
			if (version >= 0 && version < numbersByVersion.length && numbersByVersion[version] != 0)
				mapped.push(version);
		output.int(mapped.length);
		for (version in mapped) {
			output.int(version);
			output.int(numbersByVersion[version] - 1);
		}
		pending = [];
		pendingBodies = [];
		versions = [];
		versionStamp++;
		writing = null;
	}

	function load(input:QueryStoreReader):Void {
		var firstBody = input.int(), bodyCount = input.int(), first = input.int(), count = input.int();
		var bodyBase:Int, funcBase:Int;
		if (independentLoad && firstBody == 0 && first == 0 && bodyCount >= 0 && count >= 0) {
			bodyBase = loadedBodies.length;
			funcBase = loaded.length;
			loadedBodyBase = bodyBase;
			loadedFuncBase = funcBase;
		} else {
			if (firstBody != loadedBodies.length || first != loaded.length || bodyCount < 0 || count < 0)
				throw new InternalError("the functions of a query store segment do not follow the segment before");
			bodyBase = firstBody;
			funcBase = first;
			loadedBodyBase = 0;
			loadedFuncBase = 0;
		}
		var uncompressedSizes:Array<Int> = [];
		var bodies:Array<Null<haxe.io.Bytes>> = [];
		uncompressedSizes.resize(bodyCount);
		bodies.resize(bodyCount);
		for (index in 0...bodyCount) {
			var uncompressedSize = input.int();
			if (uncompressedSize < 0)
				throw new InternalError("invalid uncompressed IR body size in query store");
			uncompressedSizes[index] = uncompressedSize;
			bodies[index] = input.bytesInPlace();
		}
		var headersBytes = input.bytesInPlace();
		var idUncompressedSize = input.int();
		if (idUncompressedSize < 0)
			throw new InternalError("invalid uncompressed IR identity table size in query store");
		var idRaw = input.bytesInPlace();
		var idBytes = if (idUncompressedSize > 0) {
			#if hl
			portable.Lz4.decompress(idRaw, 0, idRaw.length, idUncompressedSize);
			#else
			throw new InternalError("cannot decompress LZ4 IR identity table on this target");
			#end
		} else {
			idRaw;
		};
		var identities = IrIdentityReader.of(idBytes);
		reading = identities;
		var headerPos = 0, headersLength = headersBytes.length;
		loadedBodies.resize(bodyBase + bodyCount);
		for (index in 0...bodyCount) {
			if (headerPos + 24 > headersLength)
				throw new InternalError("truncated IR body header in query store");
			var kindLen = headersBytes.getInt32(headerPos + 20);
			if (kindLen < 0 || kindLen > (headersLength - headerPos - 24) >> 2)
				throw new InternalError("invalid IR body header kind length in query store");
			var argCountAt = headerPos + 24 + kindLen * 4;
			if (argCountAt + 4 > headersLength)
				throw new InternalError("truncated IR body header in query store");
			var argCount = headersBytes.getInt32(argCountAt);
			if (argCount < 0 || argCount > Std.int((headersLength - argCountAt - 4) / 12))
				throw new InternalError("invalid IR body header argument count in query store");
			var opcodeOffset = argCountAt + 4 + argCount * 12,
				nextPos = opcodeOffset + IrBodyCodec.OPCODE_SET_BYTES;
			if (nextPos > headersLength)
				throw new InternalError("truncated IR body header in query store");
			var bodyNumber = bodyBase + index;
			loadedBodies[bodyNumber] = new IrStoredBody(this, epoch, bodyNumber, cast bodies[index],
				uncompressedSizes[index], headersBytes, headerPos, opcodeOffset, identities);
			headerPos = nextPos;
		}
		if (headerPos != headersLength)
			throw new InternalError("trailing IR body header data in query store");
		storedBodies += bodyCount;
		nextBody = loadedBodies.length;
		loaded.resize(funcBase + count);
		loadedBodyIds.resize(funcBase + count);
		for (index in 0...count) {
			var bodyId = input.int();
			var resolvedBodyId = loadedBodyBase + bodyId;
			if (resolvedBodyId < 0 || resolvedBodyId >= loadedBodies.length)
				throw new InternalError('invalid body $bodyId in query store');
			loadedBodyIds[funcBase + index] = resolvedBodyId;
		}
		next = loaded.length;
		loadedVersions = [];
		var versionCount = input.int();
		if (versionCount > 0)
			compiler.query.QueryKind.QueryRead.extend(loadedVersions, versionCount + (versionCount >> 2));
		for (_ in 0...versionCount) {
			var version = input.int(), number = input.int();
			var resolvedNumber = loadedFuncBase + number;
			if (version <= 0 || resolvedNumber < 0
				|| resolvedNumber >= loaded.length)
				throw new InternalError("a query store segment maps a version to a function it does not hold");
			setLoadedVersion(version, resolvedNumber);
		}
	}

	function restart():Void {
		numbersByVersion.truncate(0);
		next = 0;
		nextBody = 0;
		epoch = IrFunction.newVersion();
		pending = [];
		pendingBodies = [];
		versions = [];
		versionStamp++;
		writing = null;
	}

	override function captureSegmentState():Null<compiler.query.QueryStore.QueryTableState>
		return new IrFunctionTableState(this, reading, loadedVersions, loadedFuncBase, loadedBodyBase);

	function finishLoad():Void {
		loaded = [];
		loadedBodyIds = [];
		loadedBodies = [];
		loadedVersions = [];
		loadedFuncBase = 0;
		loadedBodyBase = 0;
		reading = null;
	}
}

typedef IrFunctionSegment = {
	final identities:Null<IrIdentityReader>;
	final loaded:Array<Null<IrFunction>>;
	final loadedBodyIds:Array<Int>;
	final loadedBodies:Array<Null<IrStoredBody>>;
	final funcBase:Int;
	final bodyBase:Int;
}

/** The identities and versions loading one segment left in a function table, which a later segment's load overwrites. */
@:access(compiler.ir.codec.IrFunctionTable)
private class IrFunctionTableState implements compiler.query.QueryStore.QueryTableState {
	final table:IrFunctionTable;
	final identities:Null<IrIdentityReader>;
	final versions:Array<Int>;
	final funcBase:Int;
	final bodyBase:Int;

	public function new(table:IrFunctionTable, identities:Null<IrIdentityReader>, versions:Array<Int>, funcBase:Int,
			bodyBase:Int) {
		this.table = table;
		this.identities = identities;
		this.versions = versions;
		this.funcBase = funcBase;
		this.bodyBase = bodyBase;
	}

	public function restore():Void {
		table.reading = identities;
		table.loadedVersions = versions;
		table.loadedFuncBase = funcBase;
		table.loadedBodyBase = bodyBase;
	}
}

/**
 * A body a query store holds, as the store wrote it until it is first read: a restarted build decodes the bodies it works on, not
 * every body it holds. The functions that share it share one decoded body, which the table numbers as the store's (`decoded`).
 */
private class IrStoredBody implements compiler.ir.IrFunction.IrBodySource {
	final table:IrFunctionTable;

	/** The table's epoch when this body was loaded (`IrFunctionTable.epoch`), in which `number` is its number. */
	final epoch:Int;

	final number:Int;
	var bytes:Null<haxe.io.Bytes>;
	final uncompressedSize:Int;
	var headers:Null<haxe.io.Bytes>;
	final headerOffset:Int;
	final opcodeOffset:Int;
	var identities:Null<IrIdentityReader>;
	var decoded:Null<compiler.ir.IrBody> = null;

	public function new(table:IrFunctionTable, epoch:Int, number:Int, bytes:haxe.io.Bytes,
			uncompressedSize:Int, headers:haxe.io.Bytes, headerOffset:Int, opcodeOffset:Int,
			identities:IrIdentityReader) {
		this.table = table;
		this.epoch = epoch;
		this.number = number;
		this.bytes = bytes;
		this.uncompressedSize = uncompressedSize;
		this.headers = headers;
		this.headerOffset = headerOffset;
		this.opcodeOffset = opcodeOffset;
		this.identities = identities;
	}

	/** A function of this body, made from its compact header without decompressing the body; reading its body decodes this one. */
	public function loadFunction():IrFunction {
		var known = decoded;
		if (known != null)
			return IrFunction.ofBody(known);
		var headers = this.headers, identities = this.identities;
		if (headers == null || identities == null)
			throw new InternalError('query store body $number has neither its header nor a decoded form');
		return IrBodyCodec.decodeSharedHeader(headers, headerOffset, identities, this);
	}

	public function mayContain(opcode:compiler.ir.IrOpcode):Bool {
		var bytes = headers;
		// Another reference to this body may already have decoded it and released the header.
		if (bytes == null)
			return body().mayContain(opcode);
		return bytes.getInt32(opcodeOffset + opcode.setWord() * 4) & opcode.setBit() != 0;
	}

	public function body():compiler.ir.IrBody {
		var known = decoded;
		if (known != null)
			return known;
		var bytes = this.bytes, identities = this.identities;
		if (bytes == null || identities == null)
			throw new InternalError('query store body $number has neither its bytes nor a decoded form');
		var raw = uncompressedSize > 0 ? portable.Lz4.decompress(bytes, 0, bytes.length, uncompressedSize) : bytes;
		var made = IrBodyCodec.decodeShared(raw, identities);
		decoded = made;
		this.bytes = null;
		this.headers = null;
		this.identities = null;
		table.bodyDecoded(made, number, epoch);
		return made;
	}

	public function numberIn(epoch:Int):Int {
		if (epoch == this.epoch)
			return number;
		var known = decoded;
		return known != null && known.storeEpoch == epoch ? known.storeNumber : -1;
	}

	/** Nothing to note: every read gives the one decoded body, which carries its number. */
	public function numberedIn(epoch:Int, number:Int):Void {}

	public function matchesHeader(other:compiler.ir.IrBody):Bool
		return true;
}
