package compiler.syntax;

import compiler.core.AtomicSlab;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast;
import runtime.memory.MemoryFence;
import std.collections.ReadonlyArray;

/** Index into an `AstBody`'s expression rows, or `NONE` (-1). */
enum abstract AstExprId(Int) from Int to Int {
	public static inline final NONE:AstExprId = -1;
}

/** Index into an `AstBody`'s statement rows, or `NONE` (-1). */
enum abstract AstStmtId(Int) from Int to Int {
	public static inline final NONE:AstStmtId = -1;
}

/** Compact 1-byte discriminant for `AstExpression`. */
enum abstract AstExprKind(Int) from Int to Int {
	var KAnnotatedExpression = 0;
	var KIntegerLiteral = 1;
	var KHexBitsLiteral = 2;
	var KInt64Literal = 3;
	var KFloatLiteral = 4;
	var KStringLiteral = 5;
	var KBoolLiteral = 6;
	var KNullLiteral = 7;
	var KUnreachable = 8;
	var KEmptyExpression = 9;
	var KErrorExpression = 10;
	var KVariable = 11;
	var KTemporaryVariable = 12;
	var KDeclaredVariable = 13;
	var KMember = 14;
	var KAdd = 15;
	var KSub = 16;
	var KMul = 17;
	var KDiv = 18;
	var KMod = 19;
	var KBitAnd = 20;
	var KBitXor = 21;
	var KBitOr = 22;
	var KShiftLeft = 23;
	var KShiftRight = 24;
	var KUnsignedShiftRight = 25;
	var KNegate = 26;
	var KLess = 27;
	var KLessEqual = 28;
	var KGreater = 29;
	var KGreaterEqual = 30;
	var KEqual = 31;
	var KNotEqual = 32;
	var KNot = 33;
	var KAnd = 34;
	var KOr = 35;
	var KConditional = 36;
	var KBlockExpression = 37;
	var KCapture = 38;
	var KExtractor = 39;
	var KSpread = 40;
	var KNamedArgument = 41;
	var KDefaultArgument = 42;
	var KThrowExpression = 43;
	var KPropagate = 44;
	var KBreakExpression = 45;
	var KContinueExpression = 46;
	var KCast = 47;
	var KCheckType = 48;
	var KIsType = 49;
	var KTextOf = 50;
	var KSwitchExpression = 51;
	var KObjectLiteral = 52;
	var KArrayLiteral = 53;
	var KMapLiteral = 54;
	var KArrayComprehension = 55;
	var KMapComprehension = 56;
	var KRange = 57;
	var KCall = 58;
	var KNativeLayoutQuery = 59;
	var KKeyPathLiteral = 60;
	var KClosureCall = 61;
	var KMethodCall = 62;
	var KGenericCall = 63;
	var KNew = 64;
	var KNewGeneric = 65;
	var KNewArray = 66;
	var KNewMap = 67;
	var KIndex = 68;
	var KPostfixIncrement = 69;
	var KAssignmentValue = 70;
	var KLambda = 71;
	var KObjectInitializer = 72;
	var KAwait = 73;

	/** `target with { ... }`: the columns of a `KObjectInitializer`. */
	var KRecordUpdate = 74;

	/** `value as? Type`: the columns of a `KIsType`. */
	var KSafeCast = 75;

	/** `14mm`: `arg0` = interned numeric spelling string, `arg1` = interned unit suffix string. */
	var KQuantityLiteral = 76;
}

/** Compact 1-byte discriminant for `AstStatement`. */
enum abstract AstStmtKind(Int) from Int to Int {
	var SAnnotatedStatement = 0;
	var SErrorStatement = 1;
	var SUninitializedDeclaration = 2;
	var SVarDeclaration = 3;
	var SScopedDeclaration = 4;
	var SAssignment = 5;
	var STemporaryDeclaration = 6;
	var STemporaryAssignment = 7;
	var SDeclaredAssignment = 8;
	var SIndexAssignment = 9;
	var SFieldAssignment = 10;
	var SReturn = 11;
	var SReturnVoid = 12;
	var SThrow = 13;
	var SDefer = 14;
	var STry = 15;
	var SIf = 16;
	var SWhile = 17;
	var SDoWhile = 18;
	var SForIn = 19;
	var SBreak = 20;
	var SContinue = 21;
	var SSwitch = 22;
	var SIncrement = 23;
	var SExpression = 24;
}

/** Columnar catch arm belonging to an `STry` statement. */
@:lifetime(syntax)
final class AstBodyCatch {
	public final name:Int;
	public final nameSpan:Int;
	public final type:Int;
	public final stmtsStart:Int;
	public final stmtsCount:Int;
	public final span:Int;

	public function new(name:Int, nameSpan:Int, type:Int, stmtsStart:Int, stmtsCount:Int, span:Int) {
		this.name = name;
		this.nameSpan = nameSpan;
		this.type = type;
		this.stmtsStart = stmtsStart;
		this.stmtsCount = stmtsCount;
		this.span = span;
	}
}

/** Columnar switch statement case belonging to an `SSwitch` statement. */
@:lifetime(syntax)
final class AstBodySwitchCase {
	public final patternsStart:Int;
	public final patternsCount:Int;
	public final guardExpr:AstExprId;
	public final stmtsStart:Int;
	public final stmtsCount:Int;
	public final span:Int;

	public function new(patternsStart:Int, patternsCount:Int, guardExpr:AstExprId, stmtsStart:Int, stmtsCount:Int,
			span:Int) {
		this.patternsStart = patternsStart;
		this.patternsCount = patternsCount;
		this.guardExpr = guardExpr;
		this.stmtsStart = stmtsStart;
		this.stmtsCount = stmtsCount;
		this.span = span;
	}
}

/** Columnar switch expression case belonging to a `KSwitchExpression`. */
@:lifetime(syntax)
final class AstBodySwitchExprCase {
	public final patternsStart:Int;
	public final patternsCount:Int;
	public final guardExpr:AstExprId;
	public final resultExpr:AstExprId;
	public final span:Int;

	public function new(patternsStart:Int, patternsCount:Int, guardExpr:AstExprId, resultExpr:AstExprId, span:Int) {
		this.patternsStart = patternsStart;
		this.patternsCount = patternsCount;
		this.guardExpr = guardExpr;
		this.resultExpr = resultExpr;
		this.span = span;
	}
}

/** Columnar parameter of a `KLambda` expression. */
@:lifetime(syntax)
final class AstBodyArgument {
	public final name:Int;
	public final type:Int;
	public final span:Int;
	public final nameSpan:Int;
	public final optional:Bool;
	public final defaultValue:AstExprId;
	public final defaultValueSpan:Int;
	public final local:Null<TemporaryLocal>;
	public final metadata:Null<Array<AstMetadata>>;
	public final escapesByDefault:Int;

	public function new(name:Int, type:Int, span:Int, nameSpan:Int, optional:Bool, defaultValue:AstExprId,
			defaultValueSpan:Int, local:Null<TemporaryLocal>, metadata:Null<Array<AstMetadata>>,
			escapesByDefault:Int) {
		this.name = name;
		this.type = type;
		this.span = span;
		this.nameSpan = nameSpan;
		this.optional = optional;
		this.defaultValue = defaultValue;
		this.defaultValueSpan = defaultValueSpan;
		this.local = local;
		this.metadata = metadata;
		this.escapesByDefault = escapesByDefault;
	}
}

/** Columnar metadata for a `KLambda` expression. */
@:lifetime(syntax)
final class AstBodyLambda {
	public final arguments:Array<AstBodyArgument>;
	public final identity:Int;
	public final isInline:Int;
	public final isNamed:Int;
	public final generic:Null<AstLocalGenerics>;
	public final isAsync:Int;

	public function new(arguments:Array<AstBodyArgument>, identity:Int, isInline:Int, isNamed:Int,
			generic:Null<AstLocalGenerics>, isAsync:Int = -1) {
		this.arguments = arguments;
		this.identity = identity;
		this.isInline = isInline;
		this.isNamed = isNamed;
		this.generic = generic;
		this.isAsync = isAsync;
	}
}

/** Cold side-tables allocated only for bodies that contain types, temporaries, catches, switches, or lambdas. */
@:lifetime(syntax)
final class AstBodyCold {
	public final types:Null<Array<AstType>>;
	public final temporaries:Null<Array<TemporaryLocal>>;
	public final catches:Null<Array<AstBodyCatch>>;
	public final switchCases:Null<Array<AstBodySwitchCase>>;
	public final switchExprCases:Null<Array<AstBodySwitchExprCase>>;
	public final lambdas:Null<Array<AstBodyLambda>>;

	public function new(types:Null<Array<AstType>>, temporaries:Null<Array<TemporaryLocal>>,
			catches:Null<Array<AstBodyCatch>>, switchCases:Null<Array<AstBodySwitchCase>>,
			switchExprCases:Null<Array<AstBodySwitchExprCase>>, lambdas:Null<Array<AstBodyLambda>>) {
		this.types = types;
		this.temporaries = temporaries;
		this.catches = catches;
		this.switchCases = switchCases;
		this.switchExprCases = switchExprCases;
		this.lambdas = lambdas;
	}
}

/**
 * Shared holder for an `AstBody`'s 64-bit `SourceSpan` column, shared copy-on-write between a parsed body and its canonical
 * copy so packing compresses and releases the raw slab once for both.
 */
@:lifetime(syntax)
@:allow(compiler.syntax.AstBody)
final class AstSpanSlab {
	/** Pack span slabs from 16 spans (128 bytes) up; smaller slabs save less than the `Bytes` wrapper costs. */
	static inline final PACK_MIN = 128;

	@:processWide("one span slab is unpacked at a time, by whichever thread reads it first")
	static final unpacking = new std.thread.Mutex();

	static inline final PACK_NONE = 0;
	static inline final PACK_POOR = 1;
	static inline final PACK_COLD_RAW = 2;

	var raw:AtomicSlab;
	var packed:Null<std.bytes.Bytes>;
	final count:Int;
	var packState:Int;

	public function new(raw:AtomicSlab, count:Int) {
		this.raw = raw;
		this.packed = null;
		this.count = count;
		this.packState = PACK_NONE;
	}

	/** Holds the span slab packed (8-byte plane transpose + LZ4) and frees the raw slab; returns bytes freed. */
	public function pack(scratch:compiler.core.Lz4Scratch):Int {
		var freed = packSlab(scratch);
		if (packState == PACK_COLD_RAW)
			return freed;
		if (packed != null)
			compiler.core.ColdArena.keep(packed);
		else
			keepRawCold();
		return freed;
	}

	function keepRawCold():Void {
		var arena = compiler.core.ColdArena.active();
		if (arena == null || packState == PACK_COLD_RAW || raw.isNull())
			return;
		var size = count << 3, at = arena.place(size), chunk = arena.chunk;
		if (at < 0 || chunk == null)
			return;
		var to = AtomicSlab.ofBytesAt(chunk, at), old = raw;
		to.copyFrom(0, old, 0, size);
		raw = to;
		old.free();
		packed = chunk;
		packState = PACK_COLD_RAW;
	}

	function packSlab(scratch:compiler.core.Lz4Scratch):Int {
		if (!compiler.core.HostCompression.available || packState == PACK_COLD_RAW)
			return 0;
		var at = raw;
		if (at.isNull())
			return 0;
		var size = count << 3;
		if (packed == null) {
			if (size < PACK_MIN || packState == PACK_POOR)
				return 0;
			var rawBytes = scratch.raw(size);
			at.copyToBytes(rawBytes, 0, 0, size);
			var transposed = scratch.extra(size);
			compiler.core.HostCompression.transpose8(rawBytes, 0, transposed, 0, count);
			var target = scratch.compressed(compiler.core.HostCompression.maxCompressedSize(size)),
				made = compiler.core.HostCompression.compressInto(transposed, size, target,
					compiler.core.HostCompression.COMPACT);
			if (made <= 0 || made > size - (size >> 2)) {
				packState = PACK_POOR;
				return 0;
			}
			packed = target.sub(0, made);
		}
		at.free();
		raw = AtomicSlab.nullSlab();
		return size;
	}

	inline function slab():AtomicSlab {
		var at = raw;
		return at.isNull() ? unpacked() : at;
	}

	function unpacked():AtomicSlab {
		var stored = packed;
		if (stored == null)
			throw new InternalError("A function body's span slab was read after release");
		unpacking.acquire();
		var at = raw;
		if (at.isNull())
			try {
				var size = count << 3;
				at = AtomicSlab.alloc(size);
				compiler.core.HostCompression.decompressTranspose8ToSlab(stored, 0, stored.length, at, count);
				MemoryFence.full();
				raw = at;
			} catch (error:Exception) {
				unpacking.release();
				throw error;
			}
		unpacking.release();
		return at;
	}
}

/**
 * A function's body (docs/adr/0038): its statements, shared by the copies of the function by identity. One owner makes
 * it and may release it once nothing reads it again; reading a released body is an internal error, never an empty
 * function.
 *
 * Stored as flat, pointer-free columns (made by `AstBody.encode(statements)` or `AstBodyBuilder.finish()`), which every
 * reader walks directly; `decode` rebuilds the statements for the few that need them:
 * - The kinds and integers are packed into a single contiguous `NOPTR` collector slab (`slab`), and `spans`
 *   is stored in a flat `NOPTR` `Int64` block (`spans`, shared copy-on-write across canonicalization):
 *   - `slab`: `[exprKind[0..exprCount), stmtKind[0..stmtCount), pad(0..3), exprInts, stmtInts, intPool]`
 *   - `spans`: unboxed 64-bit `SourceSpan` values `[exprSpans[0..exprCount), stmtSpans[0..stmtCount), extraSpans...]`
 * - `strings`: deduplicated string pool
 * - `floats`: deduplicated float pool
 * - `cold`: sparse side-tables allocated only when the body contains types, temporaries, catches, switches, or lambdas.
 *
 * A body a session keeps is read again by few builds, so its keeper holds the slab packed between them (`pack`): compressed, and
 * the slab freed. The readers never see that: the first to read a packed body unpacks it (`columns`), on whichever thread it is.
 */
@:lifetime(syntax)
final class AstBody {
	/**
	 * Distinguishes a header placeholder from a genuinely empty implementation. What a session keeps past the analysis that
	 * skipped a body must not pass for what the body gives, as a later build of the whole text would reuse it: its print keeps no
	 * text (`DeclarationPrints.printOrWalk`), its purity walk reads no `Body` fact (`ProgramPurity.ownReads`), and its scan is
	 * not kept (`StoredReferences.PLACEHOLDER`).
	 */
	public var skipped(default, null) = false;

	public static function placeholder():AstBody {
		var body = empty();
		body.skipped = true;
		return body;
	}

	public static inline final EXPR_STRIDE = 3;
	public static inline final STMT_STRIDE = 3;

	/** Set in the kind byte of an `SVarDeclaration` declared `final` (`AstStatement.VarDeclaration`); `stmtKindAt` leaves it out. */
	public static inline final FINAL_DECLARATION = 0x80;

	static inline final STMT_KIND_MASK = 0x7f;

	/** The code of `AstReference.BARE` among a call's reference codes. */
	public static inline final BARE_REFERENCE = 1;

	@:allow(compiler.syntax.AstBodyBuilder)
	static final EMPTY_STRINGS:ReadonlyArray<String> = [];
	@:allow(compiler.syntax.AstBodyBuilder)
	static final EMPTY_FLOATS:ReadonlyArray<Float> = [];

	var released:Bool;

	/** A slab under this many bytes stays as it is: packing it frees less than its packed form's own object takes. */
	static inline final PACK_MIN = 256;

	@:processWide("one body is unpacked at a time, by whichever thread reads it first")
	static final unpacking = new std.thread.Mutex();

	static inline final BODY_PACK_NONE = 0;
	static inline final BODY_PACK_POOR = 1;
	static inline final BODY_PACK_COLD_RAW = 2;

	/** Null while the body is held packed (`pack`): read it through `columns`. */
	var slab:AtomicSlab;

	/**
	 * The slab as `pack` wrote it, LZ4-compressed (or the `ColdArena` chunk holding `slab` when `packState == BODY_PACK_COLD_RAW`).
	 * Kept once the body is read again, so that packing it once more frees the slab and writes nothing.
	 */
	var packed:Null<std.bytes.Bytes>;

	/** Whether `pack` found the slab packs poorly (`BODY_PACK_POOR`) or moved the raw slab to `ColdArena` (`BODY_PACK_COLD_RAW`). */
	var packState:Int;

	@:allow(compiler.semantic)
	var spans:Null<AstSpanSlab>;
	@:allow(compiler.semantic)
	var intsBase:Int;
	@:allow(compiler.semantic)
	var slabIntsEnd:Int;
	@:allow(compiler.semantic)
	var spanCount:Int;
	public var exprCount:Int;
	public var stmtBase:Int;
	public var poolBase:Int;
	public var extraSpanBase:Int;
	public var rootStart:Int;
	public var rootCount:Int;
	/** Offset in `intPool` of the sparse identifier name-span lookup table, or -1 when absent. */
	public var nameSpanTable:Int;

	public var strings:ReadonlyArray<String>;

	/** Whether `strings` holds the session's shared names (`pack`). */
	var namesShared = false;
	public var floats:ReadonlyArray<Float>;
	public var cold:Null<AstBodyCold>;

	function new() {
		this.released = false;
		this.slab = AtomicSlab.nullSlab();
		this.packed = null;
		this.packState = BODY_PACK_NONE;
		this.spans = null;
		this.intsBase = 0;
		this.slabIntsEnd = 0;
		this.spanCount = 0;
		this.exprCount = 0;
		this.stmtBase = 0;
		this.poolBase = 0;
		this.extraSpanBase = 0;
		this.rootStart = 0;
		this.rootCount = 0;
		this.nameSpanTable = -1;
		this.strings = EMPTY_STRINGS;
		this.floats = EMPTY_FLOATS;
		this.cold = null;
	}

	@:allow(compiler.syntax.AstBodyBuilder)
	@:allow(compiler.semantic)
	static function fromSlab(slab:AtomicSlab, spans:Null<AstSpanSlab>, intsBase:Int, slabIntsEnd:Int,
			spanCount:Int, exprCount:Int, stmtBase:Int, poolBase:Int, extraSpanBase:Int, rootStart:Int, rootCount:Int,
			strings:ReadonlyArray<String>, floats:ReadonlyArray<Float>,
			cold:Null<AstBodyCold>, nameSpanTable:Int = -1):AstBody {
		var body = new AstBody();
		body.slab = slab;
		body.spans = spans;
		body.intsBase = intsBase;
		body.slabIntsEnd = slabIntsEnd;
		body.spanCount = spanCount;
		body.exprCount = exprCount;
		body.stmtBase = stmtBase;
		body.poolBase = poolBase;
		body.extraSpanBase = extraSpanBase;
		body.rootStart = rootStart;
		body.rootCount = rootCount;
		body.strings = strings;
		body.floats = floats;
		body.nameSpanTable = nameSpanTable;
		body.cold = cold;
		return body;
	}

	/** An empty `AstBody`, which allocates no storage. */
	public static inline function empty():AstBody {
		return fromSlab(AtomicSlab.nullSlab(), null, 0, 0, 0, 0, 0, 0, 0, 0, 0, EMPTY_STRINGS, EMPTY_FLOATS, null);
	}

	/** Encodes `statements` into a compact columnar `AstBody`, optionally reusing `builder`'s scratch buffers. */
	public static function encode(statements:Array<AstStatement>, ?builder:AstBodyBuilder):AstBody {
		if (statements.length == 0)
			return empty();
		var active = builder != null ? builder : new AstBodyBuilder();
		return active.encode(statements);
	}

	/** Whether this body has no root statements. */
	public inline function isEmpty():Bool {
		if (released)
			throw new InternalError("A function body was read after its owner released it");
		return rootCount == 0;
	}

	/** Number of root statements in this body. */
	public inline function rootStatementCount():Int {
		if (released)
			throw new InternalError("A function body was read after its owner released it");
		return rootCount;
	}

	/** Whether this body contains any `KLambda` expression. */
	public inline function hasLambdas():Bool
		return cold != null && cold.lambdas != null && cold.lambdas.length > 0;

	/** Drops the body's storage: called by the body's owner once nothing reads it again. */
	public function release():Void {
		var wasReleased = released;
		released = true;
		if (packState == BODY_PACK_COLD_RAW) {
			packState = BODY_PACK_NONE;
			slab = AtomicSlab.nullSlab();
		} else
			slab = wasReleased ? AtomicSlab.nullSlab() : slab.freeIfNonNull();
		packed = null;
		spans = null;
		intsBase = 0;
		slabIntsEnd = 0;
		spanCount = 0;
		exprCount = 0;
		stmtBase = 0;
		poolBase = 0;
		extraSpanBase = 0;
		rootStart = 0;
		rootCount = 0;
		nameSpanTable = -1;
		strings = EMPTY_STRINGS;
		floats = EMPTY_FLOATS;
		cold = null;
	}

	/**
	 * Holds the slab packed and frees it, for the body's keeper between builds, when no thread reads the body: one read again
	 * unpacks itself. Returns the bytes this freed, 0 for a body already packed, a small one, or one that packs poorly.
	 */
	public function pack(scratch:compiler.core.Lz4Scratch, ?names:compiler.core.SharedNames):Int {
		var freed = packColumns(scratch, names);
		if (packState != BODY_PACK_COLD_RAW) {
			if (packed != null)
				compiler.core.ColdArena.keep(packed);
			else
				keepSlabCold();
		}
		if (compiler.core.ColdArena.active() != null)
			for (text in strings)
				compiler.core.ColdArena.keepText(text);
		return freed;
	}

	function keepSlabCold():Void {
		var arena = compiler.core.ColdArena.active();
		if (arena == null || packState == BODY_PACK_COLD_RAW || slab.isNull())
			return;
		var size = slabIntsEnd * 4, at = arena.place(size), chunk = arena.chunk;
		if (at < 0 || chunk == null)
			return;
		var to = AtomicSlab.ofBytesAt(chunk, at), old = slab;
		to.copyFrom(0, old, 0, size);
		slab = to;
		old.free();
		packed = chunk;
		packState = BODY_PACK_COLD_RAW;
	}

	function packColumns(scratch:compiler.core.Lz4Scratch, names:Null<compiler.core.SharedNames>):Int {
		if (names != null && !namesShared) {
			namesShared = true;
			names.within(cast strings);
		}
		var freed = 0;
		var spanBlock = spans;
		if (spanBlock != null)
			freed += spanBlock.pack(scratch);
		var at = slab;
		if (at.isNull() || packState == BODY_PACK_COLD_RAW || !compiler.core.HostCompression.available)
			return freed;
		var size = slabIntsEnd * 4;
		if (packed == null) {
			if (size < PACK_MIN || packState == BODY_PACK_POOR)
				return freed;
			var raw = scratch.raw(size);
			at.copyToBytes(raw, 0, 0, size);
			var prefixBytes = intsBase * 4, wordCount = slabIntsEnd - intsBase;
			var source = raw;
			if (wordCount > 0) {
				var transposed = scratch.extra(size);
				if (prefixBytes > 0)
					transposed.blit(0, raw, 0, prefixBytes);
				compiler.core.HostCompression.transpose4(raw, prefixBytes, transposed, prefixBytes, wordCount, true);
				source = transposed;
			}
			var target = scratch.compressed(compiler.core.HostCompression.maxCompressedSize(size)),
				made = compiler.core.HostCompression.compressInto(source, size, target,
					compiler.core.HostCompression.COMPACT);
			if (made <= 0 || made > size - (size >> 2)) {
				packState = BODY_PACK_POOR;
				return freed;
			}
			packed = target.sub(0, made);
		}
		at.free();
		slab = AtomicSlab.nullSlab();
		return freed + size;
	}

	// Inline column accessors.
	/**
	 * The slab, unpacked first when the body is held packed. Threads that read a packed body at once unpack it one at a time; a
	 * reader that finds the slab takes no lock, so the store that shows the slab comes after a fence: what the block holds is
	 * written before any thread can find it.
	 */
	@:allow(compiler.semantic)
	inline function columns():AtomicSlab {
		var at = slab;
		return at.isNull() ? unpacked() : at;
	}

	inline function spanSlab():AtomicSlab {
		var block = spans;
		if (block == null)
			throw new InternalError(released
				? "A function body was read after its owner released it" : "A function body without spans was read");
		return block.slab();
	}

	function unpacked():AtomicSlab {
		var stored = packed;
		if (stored == null)
			throw new InternalError(released
				? "A function body was read after its owner released it" : "A function body without columns was read");
		unpacking.acquire();
		var at = slab;
		if (at.isNull())
			try {
				var size = slabIntsEnd * 4;
				at = AtomicSlab.alloc(size);
				var prefixBytes = intsBase * 4, wordCount = slabIntsEnd - intsBase;
				if (wordCount > 0)
					compiler.core.HostCompression.decompressTranspose4ToSlab(stored, 0, stored.length, at,
						prefixBytes,
						wordCount, true);
				else
					compiler.core.HostCompression.decompressToSlab(stored, 0, stored.length, at, size);
				MemoryFence.full();
				slab = at;
			} catch (error:Exception) {
				unpacking.release();
				throw error;
			}
		unpacking.release();
		return at;
	}

	public inline function exprKindAt(id:AstExprId):AstExprKind
		return columns().getByte(id);

	public inline function exprSpanAt(id:AstExprId):SourceSpan
		return cast spanSlab().getInt64(id);

	public inline function exprArg0At(id:AstExprId):Int
		return columns().getInt(intsBase + id * EXPR_STRIDE);

	public inline function exprArg1At(id:AstExprId):Int
		return columns().getInt(intsBase + id * EXPR_STRIDE + 1);

	public inline function exprAuxAt(id:AstExprId):Int
		return columns().getInt(intsBase + id * EXPR_STRIDE + 2);

	public inline function stmtCount():Int
		return extraSpanBase - exprCount;

	public inline function stmtKindAt(id:AstStmtId):AstStmtKind
		return columns().getByte(exprCount + id) & STMT_KIND_MASK;

	/** Whether the `SVarDeclaration` `id` is declared `final`. */
	public inline function isFinalDeclaration(id:AstStmtId):Bool
		return columns().getByte(exprCount + id) >= FINAL_DECLARATION;

	public inline function stmtSpanAt(id:AstStmtId):SourceSpan
		return cast spanSlab().getInt64(exprCount + id);

	public inline function stmtArg0At(id:AstStmtId):Int
		return columns().getInt(stmtBase + id * STMT_STRIDE);

	public inline function stmtArg1At(id:AstStmtId):Int
		return columns().getInt(stmtBase + id * STMT_STRIDE + 1);

	public inline function stmtArg2At(id:AstStmtId):Int
		return columns().getInt(stmtBase + id * STMT_STRIDE + 2);

	public inline function poolAt(offset:Int):Int
		return columns().getInt(poolBase + offset);

	public inline function extraSpanAt(offset:Int):SourceSpan
		return cast spanSlab().getInt64(extraSpanBase + offset);

	public inline function typeAt(index:Int):AstType
		return decodeTypeAt(index);

	function findNameSpanInfoSlot(base:Int, count:Int, targetId:Int):Int {
		var lo = 0, hi = count;
		while (lo < hi) {
			var mid = (lo + hi) >>> 1;
			var midId = poolAt(base + (mid << 1));
			if (midId < targetId)
				lo = mid + 1;
			else if (midId > targetId)
				hi = mid;
			else
				return base + (mid << 1) + 1;
		}
		return -1;
	}

	inline function exprNameSpanSlot(id:AstExprId):Int {
		var table = nameSpanTable;
		if (table < 0)
			return -1;
		var count = poolAt(table);
		return count == 0 ? -1 : findNameSpanInfoSlot(table + 2, count, id);
	}

	inline function stmtNameSpanSlot(id:AstStmtId):Int {
		var table = nameSpanTable;
		if (table < 0)
			return -1;
		var exprEntries = poolAt(table);
		var stmtEntries = poolAt(table + 1);
		return stmtEntries == 0 ? -1 : findNameSpanInfoSlot(table + 2 + (exprEntries << 1), stmtEntries, id);
	}

	function resolveLastSpan(info:Int):SourceSpan {
		if (info >= 0)
			return extraSpanAt(info);
		var meta = ~info;
		return extraSpanAt(poolAt(meta) + poolAt(meta + 1) - 1);
	}

	function resolveQualifierSpan(info:Int):Null<SourceSpan> {
		if (info >= 0)
			return null;
		var meta = ~info;
		var count = poolAt(meta + 1);
		return count >= 2 ? extraSpanAt(poolAt(meta) + count - 2) : null;
	}

	public function exprNameSpanAt(id:AstExprId):Null<SourceSpan> {
		var slot = exprNameSpanSlot(id);
		return slot < 0 ? null : resolveLastSpan(poolAt(slot));
	}

	public function exprQualifierSpanAt(id:AstExprId):Null<SourceSpan> {
		var slot = exprNameSpanSlot(id);
		return slot < 0 ? null : resolveQualifierSpan(poolAt(slot));
	}

	public function exprSegmentSpanAt(id:AstExprId, segmentIndex:Int):Null<SourceSpan> {
		if (segmentIndex < 0)
			return null;
		var slot = exprNameSpanSlot(id);
		if (slot < 0)
			return null;
		var info = poolAt(slot);
		if (info >= 0)
			return null;
		var meta = ~info;
		var count = poolAt(meta + 1);
		return segmentIndex < count ? extraSpanAt(poolAt(meta) + segmentIndex) : null;
	}

	public function exprSegmentCountAt(id:AstExprId):Int {
		var slot = exprNameSpanSlot(id);
		if (slot < 0)
			return 0;
		var info = poolAt(slot);
		return info >= 0 ? 1 : poolAt(~info + 1);
	}

	public function stmtNameSpanAt(id:AstStmtId):Null<SourceSpan> {
		var slot = stmtNameSpanSlot(id);
		return slot < 0 ? null : resolveLastSpan(poolAt(slot));
	}

	public function stmtSegmentSpanAt(id:AstStmtId, segmentIndex:Int):Null<SourceSpan> {
		if (segmentIndex < 0)
			return null;
		var slot = stmtNameSpanSlot(id);
		if (slot < 0)
			return null;
		var info = poolAt(slot);
		if (info >= 0)
			return null;
		var meta = ~info;
		var count = poolAt(meta + 1);
		return segmentIndex < count ? extraSpanAt(poolAt(meta) + segmentIndex) : null;
	}

	public inline function rootStmtId(index:Int):AstStmtId
		return poolAt(rootStart + index);

	/** Approximate encoded byte footprint of the flat columns (`bytes` + `ints` + `spans`). */
	public function encodedBytes():Int {
		return extraSpanBase + (slabIntsEnd - intsBase) * 4 + spanCount * 8;
	}

	// Zero-allocation traversal primitives.

	/**
	 * Visits the direct child expressions and statement ranges of statement `id` with zero tree allocation,
	 * descending through `SAnnotatedStatement` (matching `AstChildren.visitStatement`).
	 */
	public function forEachStmtChild(id:AstStmtId, onExpr:(AstExprId) -> Void, onStmts:(Int, Int) -> Void):Void {
		while (stmtKindAt(id) == SAnnotatedStatement)
			id = stmtArg1At(id);
		switch stmtKindAt(id) {
			case SErrorStatement | SUninitializedDeclaration | SReturnVoid | SBreak | SContinue | SIncrement:
			case SVarDeclaration | SScopedDeclaration | SAssignment | STemporaryDeclaration | STemporaryAssignment:
				onExpr(stmtArg1At(id));
			case SDeclaredAssignment:
				onExpr(stmtArg2At(id));
			case SIndexAssignment:
				onExpr(stmtArg0At(id));
				onExpr(stmtArg1At(id));
				onExpr(stmtArg2At(id));
			case SFieldAssignment:
				onExpr(stmtArg0At(id));
				onExpr(stmtArg2At(id));
			case SReturn | SThrow | SExpression:
				onExpr(stmtArg0At(id));
			case SDefer:
				onStmts(stmtArg0At(id), stmtArg1At(id));
			case STry:
				onStmts(stmtArg0At(id), stmtArg1At(id));
				var meta = stmtArg2At(id);
				if (meta >= 0) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					var coldData = cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							onStmts(c.stmtsStart, c.stmtsCount);
						}
				}
			case SIf:
				onExpr(stmtArg0At(id));
				var arg2 = stmtArg2At(id);
				if (arg2 >= 0) {
					onStmts(stmtArg1At(id), arg2);
				} else {
					var meta = stmtArg1At(id);
					onStmts(poolAt(meta), poolAt(meta + 1));
					onStmts(poolAt(meta + 2), poolAt(meta + 3));
				}
			case SWhile:
				onExpr(stmtArg0At(id));
				onStmts(stmtArg1At(id), stmtArg2At(id));
			case SDoWhile:
				onStmts(stmtArg1At(id), stmtArg2At(id));
				onExpr(stmtArg0At(id));
			case SForIn:
				onExpr(stmtArg0At(id));
				var meta = stmtArg1At(id);
				onStmts(poolAt(meta + 4), poolAt(meta + 5));
			case SSwitch:
				onExpr(stmtArg0At(id));
				var meta = stmtArg1At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							onExpr(poolAt(sc.patternsStart + j));
						if (sc.guardExpr != AstExprId.NONE)
							onExpr(sc.guardExpr);
						onStmts(sc.stmtsStart, sc.stmtsCount);
					}
				onStmts(poolAt(meta + 2), poolAt(meta + 3));
			default:
		}
	}

	function forEachStmtChildInternal(id:AstStmtId, onExpr:(AstExprId) -> Void, onStmts:(Int, Int) -> Void,
			onStmt:(AstStmtId) -> Void):Void {
		if (stmtKindAt(id) == SAnnotatedStatement) {
			onStmt(stmtArg1At(id));
			return;
		}
		forEachStmtChild(id, onExpr, onStmts);
	}

	/**
	 * Visits the direct child expressions and statement ranges of expression `id` with zero tree allocation.
	 * Matches `AstChildren.visit` child-for-child when `walkLambdas == false`.
	 */
	public function forEachExprChild(id:AstExprId, onExpr:(AstExprId) -> Void, onStmts:(Int, Int) -> Void,
			walkLambdas:Bool = false):Void {
		if (exprKindAt(id) == KAssignmentValue) {
			forEachStmtChild(exprArg0At(id), onExpr, onStmts);
			return;
		}
		forEachExprChildNonAssign(id, onExpr, onStmts, walkLambdas);
	}

	function forEachExprChildInternal(id:AstExprId, onExpr:(AstExprId) -> Void, onStmts:(Int, Int) -> Void,
			walkLambdas:Bool, onStmt:(AstStmtId) -> Void):Void {
		if (exprKindAt(id) == KAssignmentValue) {
			onStmt(exprArg0At(id));
			return;
		}
		forEachExprChildNonAssign(id, onExpr, onStmts, walkLambdas);
	}

	function forEachExprChildNonAssign(id:AstExprId, onExpr:(AstExprId) -> Void, onStmts:(Int, Int) -> Void,
			walkLambdas:Bool):Void {
		switch exprKindAt(id) {
			case KAnnotatedExpression:
				onExpr(exprArg1At(id));
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KQuantityLiteral
				| KStringLiteral | KBoolLiteral
				| KNullLiteral | KUnreachable | KEmptyExpression | KErrorExpression | KVariable | KTemporaryVariable
				| KDeclaredVariable | KDefaultArgument | KBreakExpression | KContinueExpression | KNativeLayoutQuery
				| KKeyPathLiteral | KNewMap:
			case KMember | KNegate | KNot | KSpread | KThrowExpression | KPropagate | KAwait | KCast | KCheckType
				| KIsType | KSafeCast
				| KTextOf | KGenericCall | KPostfixIncrement:
				onExpr(exprArg0At(id));
			case KCapture | KNamedArgument | KNewArray:
				onExpr(exprArg1At(id));
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KExtractor | KRange | KIndex:
				onExpr(exprArg0At(id));
				onExpr(exprArg1At(id));
			case KConditional:
				onExpr(exprArg0At(id));
				onExpr(exprArg1At(id));
				onExpr(exprAuxAt(id));
			case KBlockExpression:
				onStmts(exprArg0At(id), exprArg1At(id));
				onExpr(exprAuxAt(id));
			case KSwitchExpression:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					var coldData = cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								onExpr(poolAt(sc.patternsStart + j));
							if (sc.guardExpr != AstExprId.NONE)
								onExpr(sc.guardExpr);
							onExpr(sc.resultExpr);
						}
				}
				var def:AstExprId = exprArg1At(id);
				if (def != AstExprId.NONE)
					onExpr(def);
			case KObjectLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count)
					onExpr(poolAt(start + i * 3 + 1));
			case KObjectInitializer | KRecordUpdate:
				onExpr(exprArg0At(id));
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					onExpr(poolAt(start + i * 3 + 1));
			case KArrayLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KMapLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count) {
					onExpr(poolAt(start + i * 3));
					onExpr(poolAt(start + i * 3 + 1));
				}
			case KArrayComprehension:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				var cond:AstExprId = poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					onExpr(cond);
				onExpr(exprArg1At(id));
			case KMapComprehension:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				var cond:AstExprId = poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					onExpr(cond);
				onExpr(exprArg1At(id));
				onExpr(poolAt(meta + 3));
			case KCall:
				var start = exprArg1At(id), aux = exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : poolAt(~aux);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KClosureCall:
				onExpr(exprArg0At(id));
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KMethodCall:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						onExpr(poolAt(start + i));
				}
			case KNew:
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KNewGeneric:
				var meta = exprArg1At(id);
				var start = poolAt(meta + 2), count = poolAt(meta + 3);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KLambda:
				if (walkLambdas) {
					var coldData = cold;
					var lambdaTable = coldData == null ? null : coldData.lambdas;
					if (lambdaTable != null) {
						var lam = lambdaTable[exprArg0At(id)];
						for (arg in lam.arguments)
							if (arg.defaultValue != AstExprId.NONE)
								onExpr(arg.defaultValue);
					}
					onStmts(exprArg1At(id), exprAuxAt(id));
				}
			default:
		}
	}

	/**
	 * Pre-order walk of every reachable statement and expression in this body starting from its root block,
	 * with zero tree materialization.
	 */
	public function walk(onStmt:(AstStmtId) -> Void, onExpr:(AstExprId) -> Void, walkLambdas:Bool = false):Void {
		walkBlock(rootStart, rootCount, onStmt, onExpr, walkLambdas);
	}

	function walkBlock(start:Int, count:Int, onStmt:(AstStmtId) -> Void, onExpr:(AstExprId) -> Void,
			walkLambdas:Bool):Void {
		for (i in 0...count)
			walkStmt(poolAt(start + i), onStmt, onExpr, walkLambdas);
	}

	function walkStmt(id:AstStmtId, onStmt:(AstStmtId) -> Void, onExpr:(AstExprId) -> Void, walkLambdas:Bool):Void {
		onStmt(id);
		forEachStmtChildInternal(id, e -> walkExpr(e, onStmt, onExpr, walkLambdas),
			(s, c) -> walkBlock(s, c, onStmt, onExpr, walkLambdas),
			inner -> walkStmt(inner, onStmt, onExpr, walkLambdas));
	}

	function walkExpr(id:AstExprId, onStmt:(AstStmtId) -> Void, onExpr:(AstExprId) -> Void, walkLambdas:Bool):Void {
		onExpr(id);
		forEachExprChildInternal(id, e -> walkExpr(e, onStmt, onExpr, walkLambdas),
			(s, c) -> walkBlock(s, c, onStmt, onExpr, walkLambdas), walkLambdas,
			inner -> walkStmt(inner, onStmt, onExpr, walkLambdas));
	}

	// Lossless decoding.

	/** Losslessly reconstructs the root statements of this body. */
	public function decode():Array<AstStatement> {
		if (released)
			throw new InternalError("A function body was read after its owner released it");
		return decodeBlock(rootStart, rootCount);
	}

	public function decodeBlock(start:Int, count:Int):Array<AstStatement> {
		if (count == 0)
			return [];
		var out:Array<AstStatement> = [];
		for (i in 0...count)
			out.push(decodeStatement(poolAt(start + i)));
		return out;
	}

	public function decodeExpressions(start:Int, count:Int):Array<AstExpression> {
		if (count == 0)
			return [];
		var out:Array<AstExpression> = [];
		for (i in 0...count)
			out.push(decodeExpression(poolAt(start + i)));
		return out;
	}

	function decodeTypeAt(index:Int):AstType {
		var c = cold;
		if (c == null || c.types == null)
			throw new InternalError('AstBody missing types table for index $index');
		return c.types[index];
	}

	public function decodeTypes(start:Int, count:Int):Array<AstType> {
		if (count == 0)
			return [];
		var out:Array<AstType> = [];
		for (i in 0...count)
			out.push(decodeTypeAt(poolAt(start + i)));
		return out;
	}

	public function decodeTemporaryAt(index:Int):TemporaryLocal {
		var c = cold;
		if (c == null || c.temporaries == null)
			throw new InternalError('AstBody missing temporaries table for index $index');
		return c.temporaries[index];
	}

	public inline function decodeReference(code:Int):Null<AstReference>
		return code == 0 ? null : (code == BARE_REFERENCE ? AstReference.BARE : (code == 2 ? AstReference.QUALIFIED
			: decodeRenamedReference(code)));

	function decodeRenamedReference(code:Int):AstReference {
		var v = code - 3;
		return new AstReference((v & 1) != 0, strings[v >>> 1]);
	}

	/** What `AstReference.bareName` gives for the decoded reference, without building it. */
	public function bareWrittenName(code:Int):Null<String> {
		var v = code - 3;
		return v >= 0 && (v & 1) != 0 ? strings[v >>> 1] : null;
	}

	public static inline function decodeOptBool(code:Int):Null<Bool>
		return code == 0 ? null : code == 2;

	public static function decodeScopeMetadata(code:Int):ScopeMetadata
		return switch code {
			case 0: PrivateAccess;
			case 1: NullSafetyOff;
			case 2: NullableOnly;
			case 3: Generated;
			case 4: Borrowed;
			case 5: Tested;
			case 6: Unsafe;
			default: throw new InternalError('Unknown ScopeMetadata code $code');
		};

	public static function decodeNativeLayoutQueryKind(code:Int):NativeLayoutQueryKind
		return switch code {
			case 0: SizeOf;
			case 1: AlignOf;
			case 2: OffsetOf;
			case 3: TypeInfo;
			default: throw new InternalError('Unknown NativeLayoutQueryKind code $code');
		};

	public function decodeStatement(id:AstStmtId):AstStatement {
		var span = stmtSpanAt(id);
		return switch stmtKindAt(id) {
			case SAnnotatedStatement:
				AnnotatedStatement(decodeScopeMetadata(stmtArg0At(id)), decodeStatement(stmtArg1At(id)), span);
			case SErrorStatement:
				ErrorStatement(span);
			case SUninitializedDeclaration:
				UninitializedDeclaration(strings[stmtArg0At(id)], decodeTypeAt(stmtArg1At(id)), span,
					extraSpanAt(stmtArg2At(id)));
			case SVarDeclaration:
				var isFinal:Null<Bool> = isFinalDeclaration(id) ? true : null;
				var name = strings[stmtArg0At(id)];
				var init = decodeExpression(stmtArg1At(id));
				var arg2 = stmtArg2At(id);
				if (arg2 >= 0)
					VarDeclaration(name, null, init, span, extraSpanAt(arg2), isFinal);
				else {
					var meta = ~arg2;
					VarDeclaration(name, decodeTypeAt(poolAt(meta)), init, span, extraSpanAt(poolAt(meta + 1)),
						isFinal);
				}
			case SScopedDeclaration:
				var name = strings[stmtArg0At(id)];
				var init = decodeExpression(stmtArg1At(id));
				var arg2 = stmtArg2At(id);
				if (arg2 >= 0)
					ScopedDeclaration(name, null, init, span, extraSpanAt(arg2));
				else {
					var meta = ~arg2;
					ScopedDeclaration(name, decodeTypeAt(poolAt(meta)), init, span, extraSpanAt(poolAt(meta + 1)));
				}
			case SAssignment:
				var arg2 = stmtArg2At(id);
				Assignment(strings[stmtArg0At(id)], decodeExpression(stmtArg1At(id)), span, decodeOptBool(arg2 & 3),
					decodeReference(arg2 >>> 2));
			case STemporaryDeclaration:
				var typeId = stmtArg2At(id);
				TemporaryDeclaration(decodeTemporaryAt(stmtArg0At(id)), typeId < 0 ? null : decodeTypeAt(typeId),
					decodeExpression(stmtArg1At(id)), span);
			case STemporaryAssignment:
				TemporaryAssignment(decodeTemporaryAt(stmtArg0At(id)), decodeExpression(stmtArg1At(id)), span);
			case SDeclaredAssignment:
				DeclaredAssignment(strings[stmtArg0At(id)], stmtArg1At(id), decodeExpression(stmtArg2At(id)), span);
			case SIndexAssignment:
				IndexAssignment(decodeExpression(stmtArg0At(id)), decodeExpression(stmtArg1At(id)),
					decodeExpression(stmtArg2At(id)), span);
			case SFieldAssignment:
				FieldAssignment(decodeExpression(stmtArg0At(id)), strings[stmtArg1At(id)],
					decodeExpression(stmtArg2At(id)), span);
			case SReturn:
				Return(decodeExpression(stmtArg0At(id)), span);
			case SReturnVoid:
				ReturnVoid(span);
			case SThrow:
				Throw(decodeExpression(stmtArg0At(id)), span);
			case SDefer:
				Defer(decodeBlock(stmtArg0At(id), stmtArg1At(id)), span);
			case STry:
				var tryBranch = decodeBlock(stmtArg0At(id), stmtArg1At(id));
				var meta = stmtArg2At(id);
				var decodedCatches:Array<AstCatch> = [];
				if (meta >= 0) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					var coldData = cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							decodedCatches.push({
								name: strings[c.name],
								nameSpan: extraSpanAt(c.nameSpan),
								type: decodeTypeAt(c.type),
								statements: decodeBlock(c.stmtsStart, c.stmtsCount),
								span: extraSpanAt(c.span)
							});
						}
				}
				Try(tryBranch, decodedCatches, span);
			case SIf:
				var cond = decodeExpression(stmtArg0At(id));
				var arg2 = stmtArg2At(id);
				if (arg2 >= 0)
					If(cond, decodeBlock(stmtArg1At(id), arg2), [], span);
				else {
					var meta = stmtArg1At(id);
					If(cond, decodeBlock(poolAt(meta), poolAt(meta + 1)),
						decodeBlock(poolAt(meta + 2), poolAt(meta + 3)), span);
				}
			case SWhile:
				While(decodeExpression(stmtArg0At(id)), decodeBlock(stmtArg1At(id), stmtArg2At(id)), span);
			case SDoWhile:
				DoWhile(decodeBlock(stmtArg1At(id), stmtArg2At(id)), decodeExpression(stmtArg0At(id)), span);
			case SForIn:
				var meta = stmtArg1At(id);
				var keyName = strings[poolAt(meta)];
				var valNameId = poolAt(meta + 1);
				var keySpan = extraSpanAt(poolAt(meta + 2));
				var valSpanId = poolAt(meta + 3);
				ForIn(keyName, valNameId < 0 ? null : strings[valNameId], decodeExpression(stmtArg0At(id)),
					decodeBlock(poolAt(meta + 4), poolAt(meta + 5)), span, keySpan,
					valSpanId < 0 ? null : extraSpanAt(valSpanId));
			case SBreak:
				Break(span);
			case SContinue:
				Continue(span);
			case SSwitch:
				var meta = stmtArg1At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var decodedCases:Array<AstSwitchCase> = [];
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						decodedCases.push({
							patterns: decodeExpressions(sc.patternsStart, sc.patternsCount),
							guard: sc.guardExpr == AstExprId.NONE ? null : decodeExpression(sc.guardExpr),
							statements: decodeBlock(sc.stmtsStart, sc.stmtsCount),
							span: extraSpanAt(sc.span)
						});
					}
				Switch(decodeExpression(stmtArg0At(id)), decodedCases, decodeBlock(poolAt(meta + 2), poolAt(meta + 3)),
					stmtArg2At(id) != 0, span);
			case SIncrement:
				Increment(strings[stmtArg0At(id)], stmtArg1At(id), span, decodeReference(stmtArg2At(id)));
			case SExpression:
				Expression(decodeExpression(stmtArg0At(id)), span);
			default:
				throw new InternalError('Unknown AstBody statement kind ${stmtKindAt(id)}');
		};
	}

	/** The lambda of the `KLambda` expression `id`; its statements are the block at `[exprArg1At(id), exprAuxAt(id))`. */
	public function lambdaAt(id:AstExprId):AstBodyLambda {
		var coldData = cold;
		var lambdaTable = coldData == null ? null : coldData.lambdas;
		if (lambdaTable == null)
			throw new InternalError('AstBody missing lambdas table for index ${exprArg0At(id)}');
		return lambdaTable[exprArg0At(id)];
	}

	/** The arguments of the `KLambda` expression `id`, as declared. */
	public function decodeLambdaArguments(id:AstExprId):Array<AstArgument> {
		var args:Array<AstArgument> = [];
		for (a in lambdaAt(id).arguments)
			args.push({
				name: strings[a.name],
				type: decodeTypeAt(a.type),
				span: extraSpanAt(a.span),
				nameSpan: a.nameSpan < 0 ? null : extraSpanAt(a.nameSpan),
				optional: a.optional,
				defaultValue: a.defaultValue == AstExprId.NONE ? null : decodeExpression(a.defaultValue),
				defaultValueSpan: a.defaultValueSpan < 0 ? null : extraSpanAt(a.defaultValueSpan),
				local: a.local,
				metadata: a.metadata,
				escapesByDefault: decodeOptBool(a.escapesByDefault)
			});
		return args;
	}

	public function decodeExpression(id:AstExprId):AstExpression {
		var span = exprSpanAt(id);
		return switch exprKindAt(id) {
			case KAnnotatedExpression:
				AnnotatedExpression(decodeScopeMetadata(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KIntegerLiteral:
				IntegerLiteral(exprArg0At(id), span);
			case KHexBitsLiteral:
				HexBitsLiteral(exprArg0At(id), span);
			case KInt64Literal:
				Int64Literal(std.Int64.make(exprArg0At(id), exprArg1At(id)), span);
			case KFloatLiteral:
				FloatLiteral(floats[exprArg0At(id)], span);
			case KQuantityLiteral:
				QuantityLiteral(strings[exprArg0At(id)], strings[exprArg1At(id)], span);
			case KStringLiteral:
				StringLiteral(strings[exprArg0At(id)], span);
			case KBoolLiteral:
				BoolLiteral(exprArg0At(id) != 0, span);
			case KNullLiteral:
				NullLiteral(span);
			case KUnreachable:
				Unreachable(span);
			case KEmptyExpression:
				EmptyExpression(span);
			case KErrorExpression:
				ErrorExpression(span);
			case KVariable:
				Variable(strings[exprArg0At(id)], span, decodeReference(exprArg1At(id)));
			case KTemporaryVariable:
				TemporaryVariable(decodeTemporaryAt(exprArg0At(id)), span);
			case KDeclaredVariable:
				DeclaredVariable(strings[exprArg0At(id)], exprArg1At(id), span);
			case KMember:
				Member(decodeExpression(exprArg0At(id)), strings[exprArg1At(id)], span);
			case KAdd:
				Add(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KSub:
				Sub(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KMul:
				Mul(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KDiv:
				Div(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KMod:
				Mod(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KBitAnd:
				BitAnd(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KBitXor:
				BitXor(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KBitOr:
				BitOr(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KShiftLeft:
				ShiftLeft(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KShiftRight:
				ShiftRight(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KUnsignedShiftRight:
				UnsignedShiftRight(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KNegate:
				Negate(decodeExpression(exprArg0At(id)), span);
			case KLess:
				Less(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KLessEqual:
				LessEqual(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KGreater:
				Greater(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KGreaterEqual:
				GreaterEqual(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KEqual:
				Equal(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KNotEqual:
				NotEqual(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KNot:
				Not(decodeExpression(exprArg0At(id)), span);
			case KAnd:
				And(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KOr:
				Or(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KConditional:
				Conditional(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)),
					decodeExpression(exprAuxAt(id)), span);
			case KBlockExpression:
				BlockExpression(decodeBlock(exprArg0At(id), exprArg1At(id)), decodeExpression(exprAuxAt(id)), span);
			case KCapture:
				Capture(strings[exprArg0At(id)], decodeExpression(exprArg1At(id)), span);
			case KExtractor:
				Extractor(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KSpread:
				Spread(decodeExpression(exprArg0At(id)), span);
			case KNamedArgument:
				NamedArgument(strings[exprArg0At(id)], decodeExpression(exprArg1At(id)), span);
			case KDefaultArgument:
				DefaultArgument(span);
			case KThrowExpression:
				ThrowExpression(decodeExpression(exprArg0At(id)), span);
			case KPropagate:
				Propagate(decodeExpression(exprArg0At(id)), span);
			case KAwait:
				Await(decodeExpression(exprArg0At(id)), span);
			case KBreakExpression:
				BreakExpression(span);
			case KContinueExpression:
				ContinueExpression(span);
			case KCast:
				var typeId = exprArg1At(id);
				Cast(decodeExpression(exprArg0At(id)), typeId < 0 ? null : decodeTypeAt(typeId), span);
			case KCheckType:
				CheckType(decodeExpression(exprArg0At(id)), decodeTypeAt(exprArg1At(id)), span);
			case KIsType:
				IsType(decodeExpression(exprArg0At(id)), decodeTypeAt(exprArg1At(id)), span, exprNameSpanAt(id));
			case KSafeCast:
				SafeCast(decodeExpression(exprArg0At(id)), decodeTypeAt(exprArg1At(id)), span);
			case KTextOf:
				TextOf(decodeExpression(exprArg0At(id)), span);
			case KSwitchExpression:
				var meta = exprAuxAt(id);
				var decodedCases:Array<AstSwitchExpressionCase> = [];
				if (meta >= 0) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					var coldData = cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							decodedCases.push({
								patterns: decodeExpressions(sc.patternsStart, sc.patternsCount),
								guard: sc.guardExpr == AstExprId.NONE ? null : decodeExpression(sc.guardExpr),
								result: decodeExpression(sc.resultExpr),
								span: extraSpanAt(sc.span)
							});
						}
				}
				var def:AstExprId = exprArg1At(id);
				SwitchExpression(decodeExpression(exprArg0At(id)), decodedCases,
					def == AstExprId.NONE ? null : decodeExpression(def), span);
			case KObjectLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				var fields:Array<AstObjectField> = [];
				for (i in 0...count) {
					var base = start + i * 3;
					fields.push({
						name: strings[poolAt(base)],
						value: decodeExpression(poolAt(base + 1)),
						span: extraSpanAt(poolAt(base + 2))
					});
				}
				ObjectLiteral(fields, span);
			case KObjectInitializer | KRecordUpdate:
				var target = decodeExpression(exprArg0At(id)),
					start = exprArg1At(id),
					count = exprAuxAt(id);
				var fields:Array<AstObjectField> = [];
				for (i in 0...count) {
					var base = start + i * 3;
					fields.push({
						name: strings[poolAt(base)],
						value: decodeExpression(poolAt(base + 1)),
						span: extraSpanAt(poolAt(base + 2))
					});
				}
				ObjectInitializer(target, fields, span, exprKindAt(id) == KRecordUpdate ? true : null);
			case KArrayLiteral:
				ArrayLiteral(decodeExpressions(exprArg0At(id), exprArg1At(id)), span);
			case KMapLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				var entries:Array<AstMapEntry> = [];
				for (i in 0...count) {
					var base = start + i * 3;
					entries.push({
						key: decodeExpression(poolAt(base)),
						value: decodeExpression(poolAt(base + 1)),
						span: extraSpanAt(poolAt(base + 2))
					});
				}
				MapLiteral(entries, span);
			case KArrayComprehension:
				var meta = exprAuxAt(id);
				var valNameId = poolAt(meta + 1);
				var cond:AstExprId = poolAt(meta + 2);
				var valSpanId = poolAt(meta + 5);
				ArrayComprehension(strings[poolAt(meta)], valNameId < 0 ? null : strings[valNameId],
					decodeExpression(exprArg0At(id)), cond == AstExprId.NONE ? null : decodeExpression(cond),
					decodeExpression(exprArg1At(id)), poolAt(meta + 3) != 0, span, extraSpanAt(poolAt(meta + 4)),
					valSpanId < 0 ? null : extraSpanAt(valSpanId));
			case KMapComprehension:
				var meta = exprAuxAt(id);
				var valNameId = poolAt(meta + 1);
				var cond:AstExprId = poolAt(meta + 2);
				var valSpanId = poolAt(meta + 5);
				MapComprehension(strings[poolAt(meta)], valNameId < 0 ? null : strings[valNameId],
					decodeExpression(exprArg0At(id)), cond == AstExprId.NONE ? null : decodeExpression(cond),
					decodeExpression(exprArg1At(id)), decodeExpression(poolAt(meta + 3)), span,
					extraSpanAt(poolAt(meta + 4)), valSpanId < 0 ? null : extraSpanAt(valSpanId));
			case KRange:
				Range(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KCall:
				var start = exprArg1At(id), aux = exprAuxAt(id);
				var count:Int;
				var refCode:Int;
				if (aux >= 0) {
					count = aux >>> 1;
					refCode = aux & 1;
				} else {
					var meta = ~aux;
					count = poolAt(meta);
					refCode = poolAt(meta + 1);
				}
				Call(strings[exprArg0At(id)], decodeExpressions(start, count), span, decodeReference(refCode));
			case KNativeLayoutQuery:
				var fieldId = exprAuxAt(id);
				NativeLayoutQuery(decodeNativeLayoutQueryKind(exprArg0At(id)), decodeTypeAt(exprArg1At(id)),
					fieldId < 0 ? null : strings[fieldId], span);
			case KKeyPathLiteral:
				var start = exprArg1At(id), count = exprAuxAt(id);
				var fields:Array<String> = [];
				for (i in 0...count)
					fields.push(strings[poolAt(start + i)]);
				KeyPathLiteral(decodeTypeAt(exprArg0At(id)), fields, span);
			case KClosureCall:
				ClosureCall(decodeExpression(exprArg0At(id)), decodeExpressions(exprArg1At(id), exprAuxAt(id)), span);
			case KMethodCall:
				var meta = exprAuxAt(id);
				var args = meta < 0 ? [] : decodeExpressions(poolAt(meta), poolAt(meta + 1));
				MethodCall(decodeExpression(exprArg0At(id)), strings[exprArg1At(id)], args, span);
			case KGenericCall:
				GenericCall(decodeExpression(exprArg0At(id)), decodeTypes(exprArg1At(id), exprAuxAt(id)), span);
			case KNew:
				New(strings[exprArg0At(id)], decodeExpressions(exprArg1At(id), exprAuxAt(id)), span);
			case KNewGeneric:
				var meta = exprArg1At(id);
				NewGeneric(strings[exprArg0At(id)], decodeTypes(poolAt(meta), poolAt(meta + 1)),
					decodeExpressions(poolAt(meta + 2), poolAt(meta + 3)), span);
			case KNewArray:
				NewArray(decodeTypeAt(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KNewMap:
				NewMap(decodeTypeAt(exprArg0At(id)), decodeTypeAt(exprArg1At(id)), span);
			case KIndex:
				Index(decodeExpression(exprArg0At(id)), decodeExpression(exprArg1At(id)), span);
			case KPostfixIncrement:
				PostfixIncrement(decodeExpression(exprArg0At(id)), exprArg1At(id), span);
			case KAssignmentValue:
				AssignmentValue(decodeStatement(exprArg0At(id)), span);
			case KLambda:
				var lam = lambdaAt(id);
				Lambda(decodeLambdaArguments(id), decodeBlock(exprArg1At(id), exprAuxAt(id)), strings[lam.identity],
					span,
					decodeOptBool(lam.isInline), decodeOptBool(lam.isNamed), lam.generic, decodeOptBool(lam.isAsync));
			default:
				throw new InternalError('Unknown AstBody expression kind ${exprKindAt(id)}');
		};
	}
}

/** Saved checkpoint of an `AstBodyBuilder` for speculative parsing rewind. */
typedef AstBodyMark = {
	final exprCount:Int;
	final stmtCount:Int;
	final poolLen:Int;
	final extraSpanLen:Int;
	final typeLen:Int;
	final tempLen:Int;
	final catchLen:Int;
	final switchCaseLen:Int;
	final switchExprCaseLen:Int;
	final lambdaLen:Int;
}

/**
 * Reusable scratch builder for encoding `AstStatement` / `AstExpression` trees (or emitting directly) into compact
 * columnar `AstBody` instances.
 */
final class AstBodyBuilder {
	final exprKinds = new AstByteBuffer();
	final stmtKinds = new AstByteBuffer();
	final exprInts = new AstIntBuffer();
	final stmtInts = new AstIntBuffer();
	final intPool = new AstIntBuffer();

	final exprSpans = new AstSpanBuffer();
	final stmtSpans = new AstSpanBuffer();
	final extraSpans = new AstSpanBuffer();

	var scratchStrings:Array<String> = [];
	var stringMap:Map<String, Int> = [];
	var hasStringMap = false;

	var scratchFloats:Array<Float> = [];

	var types:Null<Array<AstType>> = null;
	var temporaries:Null<Array<TemporaryLocal>> = null;
	var catches:Null<Array<AstBodyCatch>> = null;
	var switchCases:Null<Array<AstBodySwitchCase>> = null;
	var switchExprCases:Null<Array<AstBodySwitchExprCase>> = null;
	var lambdas:Null<Array<AstBodyLambda>> = null;
	final markStack:Array<Int> = [];
	public final stmtStack:Array<AstStmtId> = [];
	public final exprStack:Array<AstExprId> = [];

	public function new() {}

	/** Resets scratch buffers for building another `AstBody` while keeping allocated column capacity. */
	public function reset():Void {
		exprKinds.truncate(0);
		stmtKinds.truncate(0);
		exprInts.truncate(0);
		stmtInts.truncate(0);
		intPool.truncate(0);
		exprSpans.truncate(0);
		stmtSpans.truncate(0);
		extraSpans.truncate(0);
		if (scratchStrings.length > 0)
			scratchStrings.truncate(0);
		if (hasStringMap) {
			stringMap.clear();
			hasStringMap = false;
		}
		if (scratchFloats.length > 0)
			scratchFloats.truncate(0);
		types = null;
		temporaries = null;
		catches = null;
		switchCases = null;
		switchExprCases = null;
		lambdas = null;
		if (markStack.length > 0)
			markStack.truncate(0);
		if (stmtStack.length > 0)
			stmtStack.truncate(0);
		if (exprStack.length > 0)
			exprStack.truncate(0);
	}

	/** Frees scratch column buffers immediately. */
	public function release():Void {
		exprKinds.release();
		stmtKinds.release();
		exprInts.release();
		stmtInts.release();
		intPool.release();
		exprSpans.release();
		stmtSpans.release();
		extraSpans.release();
		scratchStrings = [];
		stringMap = [];
		hasStringMap = false;
		scratchFloats = [];
		types = null;
		temporaries = null;
		catches = null;
		switchCases = null;
		switchExprCases = null;
		lambdas = null;
		if (markStack.length > 0)
			markStack.truncate(0);
		if (stmtStack.length > 0)
			stmtStack.truncate(0);
		if (exprStack.length > 0)
			exprStack.truncate(0);
	}

	/** Convenience one-shot encode of `statements` into a fresh `AstBody`. */
	public function encode(statements:Array<AstStatement>):AstBody {
		reset();
		var rootStart = encodeBlock(statements);
		return finish(rootStart, statements.length);
	}

	/** Packs the accumulated columns into an immutable `AstBody` with root block `[rootStart .. rootStart + rootCount)`. */
	public function finish(rootStart:Int, rootCount:Int):AstBody {
		var nameSpanTable = -1;
		if (exprNameSpans.length > 0 || stmtNameSpans.length > 0) {
			nameSpanTable = intPool.length;
			intPool.push(exprNameSpans.length >>> 1);
			intPool.push(stmtNameSpans.length >>> 1);
			for (v in exprNameSpans)
				intPool.push(v);
			for (v in stmtNameSpans)
				intPool.push(v);
			exprNameSpans.resize(0);
			stmtNameSpans.resize(0);
		}
		var eCount = exprKinds.length;
		var sCount = stmtKinds.length;
		if (rootCount == 0 && eCount == 0 && sCount == 0)
			return AstBody.empty();

		var sBase = exprInts.length;
		var pBase = sBase + stmtInts.length;
		var extraBase = eCount + sCount;

		var cold:Null<AstBodyCold> = (types != null || temporaries != null || catches != null || switchCases != null
			|| switchExprCases != null || lambdas != null) ? new AstBodyCold(types, temporaries, catches, switchCases,
			switchExprCases, lambdas) : null;

		// Copies of the exact length: the lists they are gathered in grow by doubling, once for every body the builder makes.
		var outStrings = scratchStrings.length == 0 ? AstBody.EMPTY_STRINGS : scratchStrings.copy();
		var outFloats = scratchFloats.length == 0 ? AstBody.EMPTY_FLOATS : scratchFloats.copy();
		scratchStrings.truncate(0);
		scratchFloats.truncate(0);
		types = null;
		temporaries = null;
		catches = null;
		switchCases = null;
		switchExprCases = null;
		lambdas = null;

		var intsBase = AtomicSlab.intSlotsForBytes(extraBase);
		var totalInts = pBase + intPool.length;
		var slabIntsEnd = intsBase + totalInts;
		var slab = AtomicSlab.alloc(slabIntsEnd * 4);
		if (eCount > 0)
			slab.copyFrom(0, exprKinds.rawSlab(), 0, eCount);
		if (sCount > 0)
			slab.copyFrom(eCount, stmtKinds.rawSlab(), 0, sCount);
		var intsByteBase = intsBase * 4;
		if (sBase > 0)
			slab.copyFrom(intsByteBase, exprInts.rawSlab(), 0, sBase * 4);
		if (stmtInts.length > 0)
			slab.copyFrom(intsByteBase + sBase * 4, stmtInts.rawSlab(), 0, stmtInts.length * 4);
		if (intPool.length > 0)
			slab.copyFrom(intsByteBase + pBase * 4, intPool.rawSlab(), 0, intPool.length * 4);

		var totalSpans = extraBase + extraSpans.length;
		var spanBlock:Null<AstSpanSlab> = null;
		if (totalSpans > 0) {
			var spansRaw = AtomicSlab.alloc(totalSpans * 8);
			if (eCount > 0)
				spansRaw.copyFrom(0, exprSpans.rawSlab(), 0, eCount * 8);
			if (sCount > 0)
				spansRaw.copyFrom(eCount * 8, stmtSpans.rawSlab(), 0, sCount * 8);
			if (extraSpans.length > 0)
				spansRaw.copyFrom(extraBase * 8, extraSpans.rawSlab(), 0, extraSpans.length * 8);
			spanBlock = new AstSpanSlab(spansRaw, totalSpans);
		}

		return AstBody.fromSlab(slab, spanBlock, intsBase, slabIntsEnd, totalSpans, eCount, intsBase + sBase,
			intsBase + pBase, extraBase, rootStart, rootCount, outStrings, outFloats, cold, nameSpanTable);
	}

	// Interning helpers.

	public function internString(value:String):Int {
		if (hasStringMap) {
			var existing = stringMap.get(value);
			if (existing != null)
				return existing;
			var id = scratchStrings.length;
			scratchStrings.push(value);
			stringMap.set(value, id);
			return id;
		}
		var len = scratchStrings.length;
		for (i in 0...len)
			if (scratchStrings[i] == value)
				return i;
		var id = len;
		scratchStrings.push(value);
		if (len >= 8) {
			for (i in 0...scratchStrings.length)
				stringMap.set(scratchStrings[i], i);
			hasStringMap = true;
		}
		return id;
	}

	public function internFloat(value:Float):Int {
		if (!Math.isNaN(value) && value != 0.0) {
			var len = scratchFloats.length;
			for (i in 0...len)
				if (scratchFloats[i] == value)
					return i;
		}
		var id = scratchFloats.length;
		scratchFloats.push(value);
		return id;
	}

	public function internType(type:AstType):Int {
		var list = types;
		if (list == null)
			types = list = [];
		var id = list.length;
		list.push(type);
		return id;
	}

	public function internTemporary(local:TemporaryLocal):Int {
		var list = temporaries;
		if (list == null)
			temporaries = list = [];
		var len = list.length;
		for (i in 0...len)
			if (list[i] == local)
				return i;
		list.push(local);
		return len;
	}

	public inline function pushExtraSpan(span:SourceSpan):Int {
		var id = extraSpans.length;
		extraSpans.push(span);
		return id;
	}

	final exprNameSpans:Array<Int> = [];
	final stmtNameSpans:Array<Int> = [];

	static function findSortedNameSpanSlot(entries:Array<Int>, targetId:Int):Int {
		var lo = 0, hi = entries.length >>> 1;
		while (lo < hi) {
			var mid = (lo + hi) >>> 1;
			var midId = entries[mid << 1];
			if (midId < targetId)
				lo = mid + 1;
			else if (midId > targetId)
				hi = mid;
			else
				return (mid << 1) + 1;
		}
		return -1;
	}

	static function insertSortedNameSpan(entries:Array<Int>, targetId:Int, info:Int):Void {
		var lo = 0, hi = entries.length >>> 1;
		while (lo < hi) {
			var mid = (lo + hi) >>> 1;
			var midId = entries[mid << 1];
			if (midId < targetId)
				lo = mid + 1;
			else if (midId > targetId)
				hi = mid;
			else {
				entries[(mid << 1) + 1] = info;
				return;
			}
		}
		var pos = lo << 1;
		entries.push(0);
		entries.push(0);
		var i = entries.length - 1;
		while (i > pos + 1) {
			entries[i] = entries[i - 2];
			i--;
		}
		entries[pos] = targetId;
		entries[pos + 1] = info;
	}

	public inline function setExprNameSpan(id:AstExprId, span:SourceSpan):Void
		insertSortedNameSpan(exprNameSpans, id, pushExtraSpan(span));

	public inline function setExprNameSpanIndex(id:AstExprId, extraSpanIndex:Int):Void
		insertSortedNameSpan(exprNameSpans, id, extraSpanIndex);

	public function setExprSegmentRange(id:AstExprId, extraSpanStart:Int, count:Int):Void {
		if (count <= 0)
			return;
		if (count == 1)
			insertSortedNameSpan(exprNameSpans, id, extraSpanStart);
		else
			insertSortedNameSpan(exprNameSpans, id, ~pushPool2(extraSpanStart, count));
	}

	public function setExprNameAndQualifierSpan(id:AstExprId, nameSpan:SourceSpan, qualifierSpan:SourceSpan):Void {
		var start = pushExtraSpan(qualifierSpan);
		pushExtraSpan(nameSpan);
		insertSortedNameSpan(exprNameSpans, id, ~pushPool2(start, 2));
	}

	public inline function setStmtNameSpan(id:AstStmtId, span:SourceSpan):Void
		insertSortedNameSpan(stmtNameSpans, id, pushExtraSpan(span));

	public function copyExprNameSpanToExpr(srcId:AstExprId, dstId:AstExprId, fallbackToFullSpan:Bool = false):Void {
		var slot = findSortedNameSpanSlot(exprNameSpans, srcId);
		if (slot >= 0)
			insertSortedNameSpan(exprNameSpans, dstId, exprNameSpans[slot]);
		else if (fallbackToFullSpan)
			setExprNameSpan(dstId, exprSpans[srcId]);
	}

	public function copyExprNameSpanToStmt(srcId:AstExprId, dstId:AstStmtId, fallbackToFullSpan:Bool = false):Void {
		var slot = findSortedNameSpanSlot(exprNameSpans, srcId);
		if (slot >= 0)
			insertSortedNameSpan(stmtNameSpans, dstId, exprNameSpans[slot]);
		else if (fallbackToFullSpan)
			setStmtNameSpan(dstId, exprSpans[srcId]);
	}

	public function encodeReference(ref:Null<AstReference>):Int {
		if (ref == null)
			return 0;
		var written = ref.written;
		if (written == null)
			return ref.isBare ? 1 : 2;
		return 3 + (internString(written) << 1) + (ref.isBare ? 1 : 0);
	}

	public static inline function encodeOptBool(value:Null<Bool>):Int
		return value == null ? 0 : value ? 2 : 1;

	public static function encodeScopeMetadata(meta:ScopeMetadata):Int
		return switch meta {
			case PrivateAccess: 0;
			case NullSafetyOff: 1;
			case NullableOnly: 2;
			case Tested: 5;
			case Unsafe: 6;
			case Generated: 3;
			case Borrowed: 4;
		};

	public static function encodeNativeLayoutQueryKind(kind:NativeLayoutQueryKind):Int
		return switch kind {
			case SizeOf: 0;
			case AlignOf: 1;
			case OffsetOf: 2;
			case TypeInfo: 3;
		};

	public inline function pushPool2(a:Int, b:Int):Int {
		var start = intPool.length;
		intPool.push2(a, b);
		return start;
	}

	public inline function pushPool4(a:Int, b:Int, c:Int, d:Int):Int {
		var start = intPool.length;
		intPool.push4(a, b, c, d);
		return start;
	}

	public inline function pushPool6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Int {
		var start = intPool.length;
		intPool.push6(a, b, c, d, e, f);
		return start;
	}

	public inline function emitExprRow(kind:AstExprKind, span:SourceSpan, arg0:Int, arg1:Int, aux:Int):AstExprId {
		var id = exprKinds.length;
		exprKinds.push(kind);
		exprSpans.push(span);
		exprInts.push3(arg0, arg1, aux);
		return id;
	}

	public inline function emitStmtRow(kind:AstStmtKind, span:SourceSpan, arg0:Int, arg1:Int, arg2:Int):AstStmtId {
		var id = stmtKinds.length;
		stmtKinds.push(kind);
		stmtSpans.push(span);
		stmtInts.push3(arg0, arg1, arg2);
		return id;
	}

	public function addCatches(items:Array<AstBodyCatch>):Int {
		var table = catches;
		if (table == null)
			catches = table = [];
		var start = table.length;
		for (item in items)
			table.push(item);
		return start;
	}

	public function addSwitchCases(items:Array<AstBodySwitchCase>):Int {
		var table = switchCases;
		if (table == null)
			switchCases = table = [];
		var start = table.length;
		for (item in items)
			table.push(item);
		return start;
	}

	public function addSwitchExprCases(items:Array<AstBodySwitchExprCase>):Int {
		var table = switchExprCases;
		if (table == null)
			switchExprCases = table = [];
		var start = table.length;
		for (item in items)
			table.push(item);
		return start;
	}

	public function addLambda(item:AstBodyLambda):Int {
		var table = lambdas;
		if (table == null)
			lambdas = table = [];
		var id = table.length;
		table.push(item);
		return id;
	}

	// Inline read accessors for inspecting already-emitted builder rows (e.g. canonicalized switch patterns).
	public inline function exprKindAt(id:AstExprId):AstExprKind
		return exprKinds[id];

	public inline function exprArg0At(id:AstExprId):Int
		return exprInts[id * AstBody.EXPR_STRIDE];

	public inline function exprArg1At(id:AstExprId):Int
		return exprInts[id * AstBody.EXPR_STRIDE + 1];

	public inline function exprAuxAt(id:AstExprId):Int
		return exprInts[id * AstBody.EXPR_STRIDE + 2];

	public inline function poolAt(offset:Int):Int
		return intPool[offset];

	public inline function stringAt(index:Int):String
		return scratchStrings[index];

	public inline function exprSpanAt(id:AstExprId):SourceSpan
		return exprSpans[id];

	public inline function stmtKindAt(id:AstStmtId):AstStmtKind
		return stmtKinds[id] & 0x7f;

	public inline function stmtSpanAt(id:AstStmtId):SourceSpan
		return stmtSpans[id];

	public inline function stmtArg0At(id:AstStmtId):Int
		return stmtInts[id * AstBody.STMT_STRIDE];

	public inline function stmtArg1At(id:AstStmtId):Int
		return stmtInts[id * AstBody.STMT_STRIDE + 1];

	public inline function stmtArg2At(id:AstStmtId):Int
		return stmtInts[id * AstBody.STMT_STRIDE + 2];

	public inline function extraSpanAt(index:Int):SourceSpan
		return extraSpans[index];

	public inline function setStmtKind(id:AstStmtId, kind:AstStmtKind):Void
		stmtKinds[id] = kind;

	public inline function setStmtArg0(id:AstStmtId, value:Int):Void
		stmtInts[id * AstBody.STMT_STRIDE] = value;

	public inline function setStmtArg1(id:AstStmtId, value:Int):Void
		stmtInts[id * AstBody.STMT_STRIDE + 1] = value;

	public inline function setStmtArg2(id:AstStmtId, value:Int):Void
		stmtInts[id * AstBody.STMT_STRIDE + 2] = value;

	public inline function setStmtSpan(id:AstStmtId, span:SourceSpan):Void
		stmtSpans[id] = span;

	public inline function emitTemporaryVar(local:TemporaryLocal, span:SourceSpan):AstExprId
		return emitExprRow(KTemporaryVariable, span, internTemporary(local), 0, 0);

	public inline function emitTemporaryDecl(local:TemporaryLocal, type:Null<AstType>, initializer:AstExprId,
			span:SourceSpan):AstStmtId
		return emitStmtRow(STemporaryDeclaration, span, internTemporary(local), initializer,
			type == null ? -1 : internType(type));

	public function emitTry(tryStart:Int, tryCount:Int, catchList:Array<AstBodyCatch>, span:SourceSpan):AstStmtId {
		var meta = catchList.length == 0 ? -1 : pushPool2(addCatches(catchList), catchList.length);
		return emitStmtRow(STry, span, tryStart, tryCount, meta);
	}

	public function emitSwitch(subject:AstExprId, cases:Array<AstBodySwitchCase>, defStart:Int, defCount:Int,
			hasDefault:Bool, span:SourceSpan):AstStmtId {
		var cStart = cases.length == 0 ? 0 : addSwitchCases(cases);
		var meta = pushPool4(cStart, cases.length, defStart, defCount);
		return emitStmtRow(SSwitch, span, subject, meta, hasDefault ? 1 : 0);
	}

	public function emitSwitchExpr(subject:AstExprId, cases:Array<AstBodySwitchExprCase>, defExpr:AstExprId,
			span:SourceSpan):AstExprId {
		var meta = cases.length == 0 ? -1 : pushPool2(addSwitchExprCases(cases), cases.length);
		return emitExprRow(KSwitchExpression, span, subject, defExpr, meta);
	}

	public inline function emitObjectLiteral(fieldsStart:Int, fieldsCount:Int, span:SourceSpan):AstExprId
		return emitExprRow(KObjectLiteral, span, fieldsStart, fieldsCount, 0);

	public inline function emitObjectInitializer(target:AstExprId, fieldsStart:Int, fieldsCount:Int,
			span:SourceSpan):AstExprId
		return emitExprRow(KObjectInitializer, span, target, fieldsStart, fieldsCount);

	public inline function emitRecordUpdate(target:AstExprId, fieldsStart:Int, fieldsCount:Int,
			span:SourceSpan):AstExprId
		return emitExprRow(KRecordUpdate, span, target, fieldsStart, fieldsCount);

	public inline function emitMapLiteral(entriesStart:Int, entriesCount:Int, span:SourceSpan):AstExprId
		return emitExprRow(KMapLiteral, span, entriesStart, entriesCount, 0);

	public function emitArrayComprehension(keyName:String, valueName:Null<String>, iterable:AstExprId,
			condition:AstExprId, value:AstExprId, flatten:Bool, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>):AstExprId {
		var meta = pushPool6(internString(keyName), valueName == null ? -1 : internString(valueName), condition,
			flatten ? 1 : 0, pushExtraSpan(keySpan), valueSpan == null ? -1 : pushExtraSpan(valueSpan));
		return emitExprRow(KArrayComprehension, span, iterable, value, meta);
	}

	public function emitMapComprehension(keyName:String, valueName:Null<String>, iterable:AstExprId,
			condition:AstExprId, keyExpr:AstExprId, valueExpr:AstExprId, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>):AstExprId {
		var meta = pushPool6(internString(keyName), valueName == null ? -1 : internString(valueName), condition,
			valueExpr, pushExtraSpan(keySpan), valueSpan == null ? -1 : pushExtraSpan(valueSpan));
		return emitExprRow(KMapComprehension, span, iterable, keyExpr, meta);
	}

	public function emitLambda(arguments:Array<AstBodyArgument>, bodyStart:Int, bodyCount:Int, identity:String,
			span:SourceSpan, ?isInline:Bool, ?isNamed:Bool, ?generic:AstLocalGenerics, ?isAsync:Bool):AstExprId {
		var lamId = addLambda(new AstBodyLambda(arguments, internString(identity), encodeOptBool(isInline),
			encodeOptBool(isNamed), generic, encodeOptBool(isAsync)));
		return emitExprRow(KLambda, span, lamId, bodyStart, bodyCount);
	}

	public inline function pushPool1(a:Int):Int {
		var start = intPool.length;
		intPool.push(a);
		return start;
	}

	public inline function pushPool3(a:Int, b:Int, c:Int):Int {
		var start = intPool.length;
		intPool.push3(a, b, c);
		return start;
	}

	public inline function catchAt(index:Int):AstBodyCatch {
		var list = catches;
		if (list == null)
			throw new InternalError('AstBodyBuilder missing catches table');
		return list[index];
	}

	public inline function switchCaseAt(index:Int):AstBodySwitchCase {
		var list = switchCases;
		if (list == null)
			throw new InternalError('AstBodyBuilder missing switchCases table');
		return list[index];
	}

	public function pushMark():Int {
		var m = markStack.length;
		var t = types, tmp = temporaries, ca = catches, sc = switchCases, sec = switchExprCases, lam = lambdas;
		markStack.push(exprKinds.length);
		markStack.push(stmtKinds.length);
		markStack.push(intPool.length);
		markStack.push(extraSpans.length);
		markStack.push(t == null ? 0 : t.length);
		markStack.push(tmp == null ? 0 : tmp.length);
		markStack.push(ca == null ? 0 : ca.length);
		markStack.push(sc == null ? 0 : sc.length);
		markStack.push(sec == null ? 0 : sec.length);
		markStack.push(lam == null ? 0 : lam.length);
		return m;
	}

	public inline function dropMark(m:Int):Void {
		markStack.truncate(m);
	}

	public function rewindMark(m:Int):Void {
		var ec = markStack[m];
		var sc0 = markStack[m + 1];
		exprKinds.truncate(ec);
		exprInts.truncate(ec * AstBody.EXPR_STRIDE);
		exprSpans.truncate(ec);
		stmtKinds.truncate(sc0);
		stmtInts.truncate(sc0 * AstBody.STMT_STRIDE);
		stmtSpans.truncate(sc0);
		intPool.truncate(markStack[m + 2]);
		extraSpans.truncate(markStack[m + 3]);
		var t = types;
		if (t != null)
			t.truncate(markStack[m + 4]);
		var tmp = temporaries;
		if (tmp != null)
			tmp.truncate(markStack[m + 5]);
		var ca = catches;
		if (ca != null)
			ca.truncate(markStack[m + 6]);
		var sc = switchCases;
		if (sc != null)
			sc.truncate(markStack[m + 7]);
		var sec = switchExprCases;
		if (sec != null)
			sec.truncate(markStack[m + 8]);
		var lam = lambdas;
		if (lam != null)
			lam.truncate(markStack[m + 9]);
		markStack.truncate(m);
	}

	public function mark():AstBodyMark {
		var t = types, tmp = temporaries, ca = catches, sc = switchCases, sec = switchExprCases, lam = lambdas;
		return {
			exprCount: exprKinds.length,
			stmtCount: stmtKinds.length,
			poolLen: intPool.length,
			extraSpanLen: extraSpans.length,
			typeLen: t == null ? 0 : t.length,
			tempLen: tmp == null ? 0 : tmp.length,
			catchLen: ca == null ? 0 : ca.length,
			switchCaseLen: sc == null ? 0 : sc.length,
			switchExprCaseLen: sec == null ? 0 : sec.length,
			lambdaLen: lam == null ? 0 : lam.length
		};
	}

	public function rewind(m:AstBodyMark):Void {
		exprKinds.truncate(m.exprCount);
		exprInts.truncate(m.exprCount * AstBody.EXPR_STRIDE);
		exprSpans.truncate(m.exprCount);
		stmtKinds.truncate(m.stmtCount);
		stmtInts.truncate(m.stmtCount * AstBody.STMT_STRIDE);
		stmtSpans.truncate(m.stmtCount);
		intPool.truncate(m.poolLen);
		extraSpans.truncate(m.extraSpanLen);
		var t = types;
		if (t != null)
			t.truncate(m.typeLen);
		var tmp = temporaries;
		if (tmp != null)
			tmp.truncate(m.tempLen);
		var ca = catches;
		if (ca != null)
			ca.truncate(m.catchLen);
		var sc = switchCases;
		if (sc != null)
			sc.truncate(m.switchCaseLen);
		var sec = switchExprCases;
		if (sec != null)
			sec.truncate(m.switchExprCaseLen);
		var lam = lambdas;
		if (lam != null)
			lam.truncate(m.lambdaLen);
	}

	public function pushPoolStmts(stack:Array<AstStmtId>, markPos:Int):Int {
		var count = stack.length - markPos;
		if (count <= 0)
			return 0;
		var start = intPool.length;
		if (count == 1) {
			intPool.push(stack[markPos]);
			stack.truncate(markPos);
			return start;
		}
		intPool.reserve(start + count);
		for (i in 0...count)
			intPool.push(stack[markPos + i]);
		stack.truncate(markPos);
		return start;
	}

	public function pushPoolExprs(stack:Array<AstExprId>, markPos:Int):Int {
		var count = stack.length - markPos;
		if (count <= 0)
			return 0;
		var start = intPool.length;
		if (count == 1) {
			intPool.push(stack[markPos]);
			stack.truncate(markPos);
			return start;
		}
		intPool.reserve(start + count);
		for (i in 0...count)
			intPool.push(stack[markPos + i]);
		stack.truncate(markPos);
		return start;
	}

	public function pushPoolStrings(names:Array<String>):Int {
		var count = names.length;
		if (count == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = internString(names[i]);
		return start;
	}

	public inline function emitHexBitsLiteral(bits:Int, span:SourceSpan):AstExprId
		return emitExprRow(KHexBitsLiteral, span, bits, 0, 0);

	public inline function emitInt64Literal(high:Int, low:Int, span:SourceSpan):AstExprId
		return emitExprRow(KInt64Literal, span, high, low, 0);

	public inline function emitAnnotatedExpr(meta:ScopeMetadata, inner:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KAnnotatedExpression, span, encodeScopeMetadata(meta), inner, 0);

	public inline function emitUnreachable(span:SourceSpan):AstExprId
		return emitExprRow(KUnreachable, span, 0, 0, 0);

	public inline function emitEmptyExpr(span:SourceSpan):AstExprId
		return emitExprRow(KEmptyExpression, span, 0, 0, 0);

	public inline function emitErrorExpr(span:SourceSpan):AstExprId
		return emitExprRow(KErrorExpression, span, 0, 0, 0);

	public inline function emitCapture(name:String, inner:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KCapture, span, internString(name), inner, 0);

	public inline function emitExtractor(expr:AstExprId, pattern:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KExtractor, span, expr, pattern, 0);

	public inline function emitSpread(inner:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KSpread, span, inner, 0, 0);

	public inline function emitNamedArgument(name:String, value:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KNamedArgument, span, internString(name), value, 0);

	public inline function emitDefaultArgument(span:SourceSpan):AstExprId
		return emitExprRow(KDefaultArgument, span, 0, 0, 0);

	public inline function emitThrowExpr(value:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KThrowExpression, span, value, 0, 0);

	public inline function emitPropagate(value:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KPropagate, span, value, 0, 0);

	public inline function emitAwait(value:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KAwait, span, value, 0, 0);

	public inline function emitBreakExpr(span:SourceSpan):AstExprId
		return emitExprRow(KBreakExpression, span, 0, 0, 0);

	public inline function emitContinueExpr(span:SourceSpan):AstExprId
		return emitExprRow(KContinueExpression, span, 0, 0, 0);

	public inline function emitCast(value:AstExprId, target:Null<AstType>, span:SourceSpan):AstExprId
		return emitExprRow(KCast, span, value, target == null ? -1 : internType(target), 0);

	public inline function emitCheckType(value:AstExprId, type:AstType, span:SourceSpan):AstExprId
		return emitExprRow(KCheckType, span, value, internType(type), 0);

	public inline function emitIsType(value:AstExprId, type:AstType, span:SourceSpan):AstExprId
		return emitExprRow(KIsType, span, value, internType(type), 0);

	public inline function emitSafeCast(value:AstExprId, type:AstType, span:SourceSpan):AstExprId
		return emitExprRow(KSafeCast, span, value, internType(type), 0);

	public inline function emitTextOf(value:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KTextOf, span, value, 0, 0);

	public inline function emitRange(start:AstExprId, end:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KRange, span, start, end, 0);

	public inline function emitNativeLayoutQuery(kind:NativeLayoutQueryKind, type:AstType, field:Null<String>,
			span:SourceSpan):AstExprId
		return emitExprRow(KNativeLayoutQuery, span, encodeNativeLayoutQueryKind(kind), internType(type),
			field == null ? -1 : internString(field));

	public inline function emitKeyPathLiteral(root:AstType, fields:Array<String>, span:SourceSpan):AstExprId
		return emitExprRow(KKeyPathLiteral, span, internType(root), pushPoolStrings(fields), fields.length);

	public inline function emitGenericCall(callee:AstExprId, typeArgs:Array<AstType>, span:SourceSpan):AstExprId
		return emitExprRow(KGenericCall, span, callee, encodeTypes(typeArgs), typeArgs.length);

	public function emitNewGeneric(typeName:String, typeArgs:Array<AstType>, argsStart:Int, argsCount:Int,
			span:SourceSpan):AstExprId {
		var typesStart = encodeTypes(typeArgs);
		var meta = pushPool4(typesStart, typeArgs.length, argsStart, argsCount);
		return emitExprRow(KNewGeneric, span, internString(typeName), meta, 0);
	}

	public inline function emitNewArray(element:AstType, length:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KNewArray, span, internType(element), length, 0);

	public inline function emitNewMap(key:AstType, value:AstType, span:SourceSpan):AstExprId
		return emitExprRow(KNewMap, span, internType(key), internType(value), 0);

	public inline function emitPostfixIncrement(target:AstExprId, delta:Int, span:SourceSpan):AstExprId
		return emitExprRow(KPostfixIncrement, span, target, delta, 0);

	public inline function emitAssignmentValue(store:AstStmtId, span:SourceSpan):AstExprId
		return emitExprRow(KAssignmentValue, span, store, 0, 0);

	public inline function emitAnnotatedStmt(meta:ScopeMetadata, inner:AstStmtId, span:SourceSpan):AstStmtId
		return emitStmtRow(SAnnotatedStatement, span, encodeScopeMetadata(meta), inner, 0);

	public inline function emitErrorStmt(span:SourceSpan):AstStmtId
		return emitStmtRow(SErrorStatement, span, 0, 0, 0);

	public inline function emitUninitializedDecl(name:String, type:AstType, span:SourceSpan,
			nameSpan:SourceSpan):AstStmtId
		return emitStmtRow(SUninitializedDeclaration, span, internString(name), internType(type),
			pushExtraSpan(nameSpan));

	public inline function emitThrow(value:AstExprId, span:SourceSpan):AstStmtId
		return emitStmtRow(SThrow, span, value, 0, 0);

	public inline function emitDefer(bodyStart:Int, bodyCount:Int, span:SourceSpan):AstStmtId
		return emitStmtRow(SDefer, span, bodyStart, bodyCount, 0);

	public inline function emitDoWhile(bodyStart:Int, bodyCount:Int, cond:AstExprId, span:SourceSpan):AstStmtId
		return emitStmtRow(SDoWhile, span, cond, bodyStart, bodyCount);

	public function emitForIn(keyName:String, valueName:Null<String>, iterable:AstExprId, bodyStart:Int, bodyCount:Int,
			span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>):AstStmtId {
		var meta = pushPool6(internString(keyName), valueName == null ? -1 : internString(valueName),
			pushExtraSpan(keySpan), valueSpan == null ? -1 : pushExtraSpan(valueSpan), bodyStart, bodyCount);
		return emitStmtRow(SForIn, span, iterable, meta, 0);
	}

	public function decodeReference(code:Int):Null<AstReference> {
		if (code == 0)
			return null;
		if (code == 1)
			return AstReference.BARE;
		if (code == 2)
			return AstReference.QUALIFIED;
		var v = code - 3;
		return new AstReference((v & 1) != 0, scratchStrings[v >>> 1]);
	}

	/** Allocates a contiguous slice of `count` slots in `intPool` and returns its start offset. */
	public inline function reservePool(count:Int):Int {
		var start = intPool.length;
		if (count > 0)
			intPool.resize(start + count);
		return start;
	}

	/** Sets an entry inside a previously reserved `intPool` slice. */
	public inline function setPool(offset:Int, value:Int):Void {
		intPool[offset] = value;
	}

	// Direct emitters for hot expression kinds.

	public inline function emitIntLiteral(value:Int, span:SourceSpan):AstExprId
		return emitExprRow(KIntegerLiteral, span, value, 0, 0);

	public inline function emitFloatLiteral(value:Float, span:SourceSpan):AstExprId
		return emitExprRow(KFloatLiteral, span, internFloat(value), 0, 0);

	public inline function emitQuantityLiteral(spelling:String, suffix:String, span:SourceSpan):AstExprId
		return emitExprRow(KQuantityLiteral, span, internString(spelling), internString(suffix), 0);

	public inline function emitStringLiteral(value:String, span:SourceSpan):AstExprId
		return emitExprRow(KStringLiteral, span, internString(value), 0, 0);

	public inline function emitBoolLiteral(value:Bool, span:SourceSpan):AstExprId
		return emitExprRow(KBoolLiteral, span, value ? 1 : 0, 0, 0);

	public inline function emitNullLiteral(span:SourceSpan):AstExprId
		return emitExprRow(KNullLiteral, span, 0, 0, 0);

	public inline function emitVariable(name:String, span:SourceSpan, ?reference:AstReference):AstExprId
		return emitExprRow(KVariable, span, internString(name), encodeReference(reference), 0);

	public inline function emitMember(object:AstExprId, name:String, span:SourceSpan):AstExprId
		return emitExprRow(KMember, span, object, internString(name), 0);

	public inline function emitBinary(kind:AstExprKind, left:AstExprId, right:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(kind, span, left, right, 0);

	public inline function emitUnary(kind:AstExprKind, value:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(kind, span, value, 0, 0);

	public inline function emitConditional(condition:AstExprId, whenTrue:AstExprId, whenFalse:AstExprId,
			span:SourceSpan):AstExprId
		return emitExprRow(KConditional, span, condition, whenTrue, whenFalse);

	public inline function emitIndex(array:AstExprId, index:AstExprId, span:SourceSpan):AstExprId
		return emitExprRow(KIndex, span, array, index, 0);

	public function emitCall(name:String, argsStart:Int, argsCount:Int, span:SourceSpan,
			?reference:AstReference):AstExprId {
		var refCode = encodeReference(reference);
		var aux = (refCode <= 1 && argsCount < 0x3FFFFFFF) ? ((argsCount << 1) | refCode) : ~pushPool2(argsCount,
			refCode);
		return emitExprRow(KCall, span, internString(name), argsStart, aux);
	}

	public function emitMethodCall(object:AstExprId, name:String, argsStart:Int, argsCount:Int,
			span:SourceSpan):AstExprId {
		var meta = argsCount == 0 ? -1 : pushPool2(argsStart, argsCount);
		return emitExprRow(KMethodCall, span, object, internString(name), meta);
	}

	public inline function emitClosureCall(callee:AstExprId, argsStart:Int, argsCount:Int, span:SourceSpan):AstExprId
		return emitExprRow(KClosureCall, span, callee, argsStart, argsCount);

	public inline function emitNew(typeName:String, argsStart:Int, argsCount:Int, span:SourceSpan):AstExprId
		return emitExprRow(KNew, span, internString(typeName), argsStart, argsCount);

	public inline function emitArrayLiteral(valuesStart:Int, valuesCount:Int, span:SourceSpan):AstExprId
		return emitExprRow(KArrayLiteral, span, valuesStart, valuesCount, 0);

	public inline function emitBlockExpression(stmtsStart:Int, stmtsCount:Int, result:AstExprId,
			span:SourceSpan):AstExprId
		return emitExprRow(KBlockExpression, span, stmtsStart, stmtsCount, result);

	// Direct emitters for hot statement kinds.

	public function emitVarDeclaration(name:String, type:Null<AstType>, initializer:AstExprId, span:SourceSpan,
			nameSpan:SourceSpan, isFinal:Bool = false):AstStmtId {
		var nameSpanId = pushExtraSpan(nameSpan);
		var arg2 = type == null ? nameSpanId : ~pushPool2(internType(type), nameSpanId);
		var kind:Int = SVarDeclaration;
		return emitStmtRow(isFinal ? kind | AstBody.FINAL_DECLARATION : kind, span, internString(name), initializer,
			arg2);
	}

	public function emitScopedDeclaration(name:String, type:Null<AstType>, initializer:AstExprId, span:SourceSpan,
			nameSpan:SourceSpan):AstStmtId {
		var nameSpanId = pushExtraSpan(nameSpan);
		var arg2 = type == null ? nameSpanId : ~pushPool2(internType(type), nameSpanId);
		return emitStmtRow(SScopedDeclaration, span, internString(name), initializer, arg2);
	}

	public function emitAssignment(name:String, expression:AstExprId, span:SourceSpan, ?compound:Bool,
			?reference:AstReference):AstStmtId {
		var arg2 = (encodeReference(reference) << 2) | encodeOptBool(compound);
		return emitStmtRow(SAssignment, span, internString(name), expression, arg2);
	}

	public inline function emitFieldAssignment(object:AstExprId, field:String, expression:AstExprId,
			span:SourceSpan):AstStmtId
		return emitStmtRow(SFieldAssignment, span, object, internString(field), expression);

	public inline function emitIndexAssignment(array:AstExprId, index:AstExprId, expression:AstExprId,
			span:SourceSpan):AstStmtId
		return emitStmtRow(SIndexAssignment, span, array, index, expression);

	public inline function emitReturn(expression:AstExprId, span:SourceSpan):AstStmtId
		return emitStmtRow(SReturn, span, expression, 0, 0);

	public inline function emitReturnVoid(span:SourceSpan):AstStmtId
		return emitStmtRow(SReturnVoid, span, 0, 0, 0);

	public function emitIf(condition:AstExprId, thenStart:Int, thenCount:Int, elseStart:Int, elseCount:Int,
			span:SourceSpan):AstStmtId {
		if (elseCount == 0)
			return emitStmtRow(SIf, span, condition, thenStart, thenCount);
		var meta = pushPool4(thenStart, thenCount, elseStart, elseCount);
		return emitStmtRow(SIf, span, condition, meta, -1);
	}

	public inline function emitWhile(condition:AstExprId, bodyStart:Int, bodyCount:Int, span:SourceSpan):AstStmtId
		return emitStmtRow(SWhile, span, condition, bodyStart, bodyCount);

	public inline function emitBreak(span:SourceSpan):AstStmtId
		return emitStmtRow(SBreak, span, 0, 0, 0);

	public inline function emitContinue(span:SourceSpan):AstStmtId
		return emitStmtRow(SContinue, span, 0, 0, 0);

	public function emitIncrement(name:String, delta:Int, span:SourceSpan, ?reference:AstReference):AstStmtId
		return emitStmtRow(SIncrement, span, internString(name), delta, encodeReference(reference));

	public inline function emitExpressionStmt(expression:AstExprId, span:SourceSpan):AstStmtId
		return emitStmtRow(SExpression, span, expression, 0, 0);

	// Recursive tree encoders.

	/** Encodes a block of statements into a contiguous run in `intPool` and returns its start offset. */
	public function encodeBlock(statements:Array<AstStatement>):Int {
		var count = statements.length;
		if (count == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = encodeStatement(statements[i]);
		return start;
	}

	function encodeExpressions(expressions:Array<AstExpression>):Int {
		var count = expressions.length;
		if (count == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = encodeExpression(expressions[i]);
		return start;
	}

	public function encodeTypes(list:Array<AstType>):Int {
		var count = list.length;
		if (count == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = internType(list[i]);
		return start;
	}

	public function encodeStatement(statement:AstStatement):AstStmtId {
		return switch statement {
			case AnnotatedStatement(meta, inner, span):
				emitStmtRow(SAnnotatedStatement, span, encodeScopeMetadata(meta), encodeStatement(inner), 0);
			case ErrorStatement(span):
				emitStmtRow(SErrorStatement, span, 0, 0, 0);
			case UninitializedDeclaration(name, type, span, nameSpan):
				emitStmtRow(SUninitializedDeclaration, span, internString(name), internType(type),
					pushExtraSpan(nameSpan));
			case VarDeclaration(name, type, initializer, span, nameSpan, isFinal):
				emitVarDeclaration(name, type, encodeExpression(initializer), span, nameSpan, isFinal == true);
			case ScopedDeclaration(name, type, initializer, span, nameSpan):
				emitScopedDeclaration(name, type, encodeExpression(initializer), span, nameSpan);
			case Assignment(name, expression, span, compound, reference):
				emitAssignment(name, encodeExpression(expression), span, compound, reference);
			case TemporaryDeclaration(local, type, initializer, span):
				emitStmtRow(STemporaryDeclaration, span, internTemporary(local), encodeExpression(initializer),
					type == null ? -1 : internType(type));
			case TemporaryAssignment(local, expression, span):
				emitStmtRow(STemporaryAssignment, span, internTemporary(local), encodeExpression(expression), 0);
			case DeclaredAssignment(name, declaration, expression, span):
				emitStmtRow(SDeclaredAssignment, span, internString(name), declaration, encodeExpression(expression));
			case IndexAssignment(array, idx, expression, span):
				emitIndexAssignment(encodeExpression(array), encodeExpression(idx), encodeExpression(expression),
					span);
			case FieldAssignment(object, field, expression, span):
				emitFieldAssignment(encodeExpression(object), field, encodeExpression(expression), span);
			case Return(expression, span):
				emitReturn(encodeExpression(expression), span);
			case ReturnVoid(span):
				emitReturnVoid(span);
			case Throw(expression, span):
				emitStmtRow(SThrow, span, encodeExpression(expression), 0, 0);
			case Defer(body, span):
				emitStmtRow(SDefer, span, encodeBlock(body), body.length, 0);
			case Try(tryBranch, catchList, span):
				var tryStart = encodeBlock(tryBranch);
				var meta = -1;
				if (catchList.length > 0) {
					var built:Array<AstBodyCatch> = [];
					for (c in catchList) {
						var stmtsStart = encodeBlock(c.statements);
						built.push(new AstBodyCatch(internString(c.name), pushExtraSpan(c.nameSpan),
							internType(c.type), stmtsStart, c.statements.length, pushExtraSpan(c.span)));
					}
					var table = catches;
					if (table == null)
						catches = table = [];
					var cStart = table.length;
					for (item in built)
						table.push(item);
					meta = pushPool2(cStart, built.length);
				}
				emitStmtRow(STry, span, tryStart, tryBranch.length, meta);
			case If(cond, thenBranch, elseBranch, span):
				var condId = encodeExpression(cond);
				var thenStart = encodeBlock(thenBranch);
				var elseStart = encodeBlock(elseBranch);
				emitIf(condId, thenStart, thenBranch.length, elseStart, elseBranch.length, span);
			case While(cond, body, span):
				emitWhile(encodeExpression(cond), encodeBlock(body), body.length, span);
			case DoWhile(body, cond, span):
				var bodyStart = encodeBlock(body);
				emitStmtRow(SDoWhile, span, encodeExpression(cond), bodyStart, body.length);
			case ForIn(keyName, valueName, iterable, body, span, keySpan, valueSpan):
				var iterId = encodeExpression(iterable);
				var bodyStart = encodeBlock(body);
				var meta = pushPool6(internString(keyName), valueName == null ? -1 : internString(valueName),
					pushExtraSpan(keySpan), valueSpan == null ? -1 : pushExtraSpan(valueSpan), bodyStart, body.length);
				emitStmtRow(SForIn, span, iterId, meta, 0);
			case Break(span):
				emitBreak(span);
			case Continue(span):
				emitContinue(span);
			case Switch(expression, cases, defaultBranch, hasDefault, span):
				var subjId = encodeExpression(expression);
				var cStart = 0;
				if (cases.length > 0) {
					var built:Array<AstBodySwitchCase> = [];
					for (sc in cases) {
						var patStart = encodeExpressions(sc.patterns);
						var guardId = sc.guard == null ? AstExprId.NONE : encodeExpression(sc.guard);
						var stmtsStart = encodeBlock(sc.statements);
						built.push(new AstBodySwitchCase(patStart, sc.patterns.length, guardId, stmtsStart,
							sc.statements.length, pushExtraSpan(sc.span)));
					}
					var table = switchCases;
					if (table == null)
						switchCases = table = [];
					cStart = table.length;
					for (item in built)
						table.push(item);
				}
				var defStart = encodeBlock(defaultBranch);
				var meta = pushPool4(cStart, cases.length, defStart, defaultBranch.length);
				emitStmtRow(SSwitch, span, subjId, meta, hasDefault ? 1 : 0);
			case Increment(name, delta, span, reference):
				emitIncrement(name, delta, span, reference);
			case Expression(expression, span):
				emitExpressionStmt(encodeExpression(expression), span);
		};
	}

	public function encodeExpression(expression:AstExpression):AstExprId {
		return switch expression {
			case AnnotatedExpression(meta, inner, span):
				emitExprRow(KAnnotatedExpression, span, encodeScopeMetadata(meta), encodeExpression(inner), 0);
			case IntegerLiteral(value, span):
				emitIntLiteral(value, span);
			case HexBitsLiteral(bits, span):
				emitExprRow(KHexBitsLiteral, span, bits, 0, 0);
			case Int64Literal(value, span):
				emitExprRow(KInt64Literal, span, value.high, value.low, 0);
			case FloatLiteral(value, span):
				emitFloatLiteral(value, span);
			case QuantityLiteral(spelling, suffix, span):
				emitQuantityLiteral(spelling, suffix, span);
			case StringLiteral(value, span):
				emitStringLiteral(value, span);
			case BoolLiteral(value, span):
				emitBoolLiteral(value, span);
			case NullLiteral(span):
				emitNullLiteral(span);
			case Unreachable(span):
				emitExprRow(KUnreachable, span, 0, 0, 0);
			case EmptyExpression(span):
				emitExprRow(KEmptyExpression, span, 0, 0, 0);
			case ErrorExpression(span):
				emitExprRow(KErrorExpression, span, 0, 0, 0);
			case Variable(name, span, reference):
				emitVariable(name, span, reference);
			case TemporaryVariable(local, span):
				emitExprRow(KTemporaryVariable, span, internTemporary(local), 0, 0);
			case DeclaredVariable(name, declaration, span):
				emitExprRow(KDeclaredVariable, span, internString(name), declaration, 0);
			case Member(object, name, span):
				emitMember(encodeExpression(object), name, span);
			case Add(l, r, span):
				emitBinary(KAdd, encodeExpression(l), encodeExpression(r), span);
			case Sub(l, r, span):
				emitBinary(KSub, encodeExpression(l), encodeExpression(r), span);
			case Mul(l, r, span):
				emitBinary(KMul, encodeExpression(l), encodeExpression(r), span);
			case Div(l, r, span):
				emitBinary(KDiv, encodeExpression(l), encodeExpression(r), span);
			case Mod(l, r, span):
				emitBinary(KMod, encodeExpression(l), encodeExpression(r), span);
			case BitAnd(l, r, span):
				emitBinary(KBitAnd, encodeExpression(l), encodeExpression(r), span);
			case BitXor(l, r, span):
				emitBinary(KBitXor, encodeExpression(l), encodeExpression(r), span);
			case BitOr(l, r, span):
				emitBinary(KBitOr, encodeExpression(l), encodeExpression(r), span);
			case ShiftLeft(l, r, span):
				emitBinary(KShiftLeft, encodeExpression(l), encodeExpression(r), span);
			case ShiftRight(l, r, span):
				emitBinary(KShiftRight, encodeExpression(l), encodeExpression(r), span);
			case UnsignedShiftRight(l, r, span):
				emitBinary(KUnsignedShiftRight, encodeExpression(l), encodeExpression(r), span);
			case Negate(v, span):
				emitUnary(KNegate, encodeExpression(v), span);
			case Less(l, r, span):
				emitBinary(KLess, encodeExpression(l), encodeExpression(r), span);
			case LessEqual(l, r, span):
				emitBinary(KLessEqual, encodeExpression(l), encodeExpression(r), span);
			case Greater(l, r, span):
				emitBinary(KGreater, encodeExpression(l), encodeExpression(r), span);
			case GreaterEqual(l, r, span):
				emitBinary(KGreaterEqual, encodeExpression(l), encodeExpression(r), span);
			case Equal(l, r, span):
				emitBinary(KEqual, encodeExpression(l), encodeExpression(r), span);
			case NotEqual(l, r, span):
				emitBinary(KNotEqual, encodeExpression(l), encodeExpression(r), span);
			case Not(v, span):
				emitUnary(KNot, encodeExpression(v), span);
			case And(l, r, span):
				emitBinary(KAnd, encodeExpression(l), encodeExpression(r), span);
			case Or(l, r, span):
				emitBinary(KOr, encodeExpression(l), encodeExpression(r), span);
			case Conditional(c, t, f, span):
				emitConditional(encodeExpression(c), encodeExpression(t), encodeExpression(f), span);
			case BlockExpression(stmts, result, span):
				var start = encodeBlock(stmts);
				emitBlockExpression(start, stmts.length, encodeExpression(result), span);
			case Capture(name, pattern, span):
				emitExprRow(KCapture, span, internString(name), encodeExpression(pattern), 0);
			case Extractor(expr, pattern, span):
				emitExprRow(KExtractor, span, encodeExpression(expr), encodeExpression(pattern), 0);
			case Spread(expr, span):
				emitExprRow(KSpread, span, encodeExpression(expr), 0, 0);
			case NamedArgument(name, value, span):
				emitExprRow(KNamedArgument, span, internString(name), encodeExpression(value), 0);
			case DefaultArgument(span):
				emitExprRow(KDefaultArgument, span, 0, 0, 0);
			case ThrowExpression(expr, span):
				emitExprRow(KThrowExpression, span, encodeExpression(expr), 0, 0);
			case Propagate(value, span):
				emitExprRow(KPropagate, span, encodeExpression(value), 0, 0);
			case Await(value, span):
				emitExprRow(KAwait, span, encodeExpression(value), 0, 0);
			case BreakExpression(span):
				emitExprRow(KBreakExpression, span, 0, 0, 0);
			case ContinueExpression(span):
				emitExprRow(KContinueExpression, span, 0, 0, 0);
			case Cast(expr, target, span):
				emitExprRow(KCast, span, encodeExpression(expr), target == null ? -1 : internType(target), 0);
			case CheckType(expr, type, span):
				emitExprRow(KCheckType, span, encodeExpression(expr), internType(type), 0);
			case IsType(expr, type, span, nameSpan):
				var id = emitExprRow(KIsType, span, encodeExpression(expr), internType(type), 0);
				if (nameSpan != null)
					setExprNameSpan(id, nameSpan);
				id;
			case SafeCast(expr, type, span):
				emitExprRow(KSafeCast, span, encodeExpression(expr), internType(type), 0);
			case TextOf(expr, span):
				emitExprRow(KTextOf, span, encodeExpression(expr), 0, 0);
			case SwitchExpression(subject, cases, defaultExpr, span):
				var subjId = encodeExpression(subject);
				var meta = -1;
				if (cases.length > 0) {
					var built:Array<AstBodySwitchExprCase> = [];
					for (sc in cases) {
						var patStart = encodeExpressions(sc.patterns);
						var guardId = sc.guard == null ? AstExprId.NONE : encodeExpression(sc.guard);
						var resId = encodeExpression(sc.result);
						built.push(new AstBodySwitchExprCase(patStart, sc.patterns.length, guardId, resId,
							pushExtraSpan(sc.span)));
					}
					var table = switchExprCases;
					if (table == null)
						switchExprCases = table = [];
					var cStart = table.length;
					for (item in built)
						table.push(item);
					meta = pushPool2(cStart, built.length);
				}
				var defId = defaultExpr == null ? AstExprId.NONE : encodeExpression(defaultExpr);
				emitExprRow(KSwitchExpression, span, subjId, defId, meta);
			case ObjectLiteral(fields, span):
				var count = fields.length;
				var start = 0;
				if (count > 0) {
					start = intPool.length;
					intPool.resize(start + count * 3);
					for (i in 0...count) {
						var f = fields[i];
						intPool[start + i * 3] = internString(f.name);
						intPool[start + i * 3 + 1] = encodeExpression(f.value);
						intPool[start + i * 3 + 2] = pushExtraSpan(f.span);
					}
				}
				emitExprRow(KObjectLiteral, span, start, count, 0);
			case ObjectInitializer(target, fields, span, isUpdate):
				var targetId = encodeExpression(target), count = fields.length, start = 0;
				if (count > 0) {
					start = intPool.length;
					intPool.resize(start + count * 3);
					for (i in 0...count) {
						var f = fields[i];
						intPool[start + i * 3] = internString(f.name);
						intPool[start + i * 3 + 1] = encodeExpression(f.value);
						intPool[start + i * 3 + 2] = pushExtraSpan(f.span);
					}
				}
				emitExprRow(isUpdate == true ? KRecordUpdate : KObjectInitializer, span, targetId, start, count);
			case ArrayLiteral(values, span):
				emitArrayLiteral(encodeExpressions(values), values.length, span);
			case MapLiteral(entries, span):
				var count = entries.length;
				var start = 0;
				if (count > 0) {
					start = intPool.length;
					intPool.resize(start + count * 3);
					for (i in 0...count) {
						var e = entries[i];
						intPool[start + i * 3] = encodeExpression(e.key);
						intPool[start + i * 3 + 1] = encodeExpression(e.value);
						intPool[start + i * 3 + 2] = pushExtraSpan(e.span);
					}
				}
				emitExprRow(KMapLiteral, span, start, count, 0);
			case ArrayComprehension(keyName, valueName, iterable, cond, value, flattened, span, keySpan,
				valueSpan):
				var iterId = encodeExpression(iterable);
				var condId = cond == null ? AstExprId.NONE : encodeExpression(cond);
				var valId = encodeExpression(value);
				var meta = pushPool6(internString(keyName), valueName == null ? -1 : internString(valueName), condId,
					flattened ? 1 : 0, pushExtraSpan(keySpan), valueSpan == null ? -1 : pushExtraSpan(valueSpan));
				emitExprRow(KArrayComprehension, span, iterId, valId, meta);
			case MapComprehension(keyName, valueName, iterable, cond, key, value, span, keySpan, valueSpan):
				var iterId = encodeExpression(iterable);
				var condId = cond == null ? AstExprId.NONE : encodeExpression(cond);
				var keyId = encodeExpression(key);
				var valId = encodeExpression(value);
				var meta = pushPool6(internString(keyName), valueName == null ? -1 : internString(valueName), condId,
					valId, pushExtraSpan(keySpan), valueSpan == null ? -1 : pushExtraSpan(valueSpan));
				emitExprRow(KMapComprehension, span, iterId, keyId, meta);
			case Range(start, stop, span):
				emitBinary(KRange, encodeExpression(start), encodeExpression(stop), span);
			case Call(name, arguments, span, reference):
				emitCall(name, encodeExpressions(arguments), arguments.length, span, reference);
			case NativeLayoutQuery(kind, type, field, span):
				emitExprRow(KNativeLayoutQuery, span, encodeNativeLayoutQueryKind(kind), internType(type),
					field == null ? -1 : internString(field));
			case KeyPathLiteral(root, fields, span):
				var count = fields.length;
				var start = 0;
				if (count > 0) {
					start = intPool.length;
					intPool.resize(start + count);
					for (i in 0...count)
						intPool[start + i] = internString(fields[i]);
				}
				emitExprRow(KKeyPathLiteral, span, internType(root), start, count);
			case ClosureCall(callee, arguments, span):
				emitClosureCall(encodeExpression(callee), encodeExpressions(arguments), arguments.length, span);
			case MethodCall(object, name, arguments, span):
				emitMethodCall(encodeExpression(object), name, encodeExpressions(arguments), arguments.length, span);
			case GenericCall(innerCall, typeArguments, span):
				emitExprRow(KGenericCall, span, encodeExpression(innerCall), encodeTypes(typeArguments),
					typeArguments.length);
			case New(typeName, arguments, span):
				emitNew(typeName, encodeExpressions(arguments), arguments.length, span);
			case NewGeneric(typeName, typeArguments, arguments, span):
				var typeStart = encodeTypes(typeArguments);
				var argsStart = encodeExpressions(arguments);
				var meta = pushPool4(typeStart, typeArguments.length, argsStart, arguments.length);
				emitExprRow(KNewGeneric, span, internString(typeName), meta, 0);
			case NewArray(element, length, span):
				emitExprRow(KNewArray, span, internType(element), encodeExpression(length), 0);
			case NewMap(key, value, span):
				emitExprRow(KNewMap, span, internType(key), internType(value), 0);
			case Index(array, idx, span):
				emitIndex(encodeExpression(array), encodeExpression(idx), span);
			case PostfixIncrement(target, delta, span):
				emitExprRow(KPostfixIncrement, span, encodeExpression(target), delta, 0);
			case AssignmentValue(store, span):
				emitExprRow(KAssignmentValue, span, encodeStatement(store), 0, 0);
			case Lambda(arguments, statements, identity, span, isInline, isNamed, generic, isAsync):
				var builtArgs:Array<AstBodyArgument> = [];
				for (arg in arguments) {
					var defId = arg.defaultValue == null ? AstExprId.NONE : encodeExpression(arg.defaultValue);
					builtArgs.push(new AstBodyArgument(internString(arg.name), internType(arg.type),
						pushExtraSpan(arg.span), arg.nameSpan == null ? -1 : pushExtraSpan(arg.nameSpan), arg.optional,
						defId, arg.defaultValueSpan == null ? -1 : pushExtraSpan(arg.defaultValueSpan), arg.local,
						arg.metadata, encodeOptBool(arg.escapesByDefault)));
				}
				var stmtsStart = encodeBlock(statements);
				var table = lambdas;
				if (table == null)
					lambdas = table = [];
				var lamId = table.length;
				table.push(new AstBodyLambda(builtArgs, internString(identity), encodeOptBool(isInline),
					encodeOptBool(isNamed), generic, encodeOptBool(isAsync)));
				emitExprRow(KLambda, span, lamId, stmtsStart, statements.length);
		};
	}
}

/** Mutable 1-byte scratch buffer used by `AstBodyBuilder` and `ModuleCanonicalizer.ColumnarPatcher`. */
@:allow(compiler.syntax)
@:allow(compiler.semantic)
abstract AstByteBuffer(AstByteBufferStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new AstByteBufferStorage();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	@:arrayAccess
	public inline function set(index:Int, value:Int):Int
		return this.set(index, value);

	public inline function push(value:Int):Int
		return this.push(value);

	public inline function reserve(required:Int):Void
		this.reserve(required);

	public inline function truncate(len:Int):Void
		if (len < this.length)
			this.truncate(len);

	public inline function release():Void
		this.release();

	public inline function rawSlab():AtomicSlab
		return this.slab;

	public inline function copyFromRaw(src:AtomicSlab, byteOffset:Int, count:Int):Void
		this.copyFromRaw(src, byteOffset, count);
}

/** Mutable 32-bit int scratch buffer used by `AstBodyBuilder` and `ModuleCanonicalizer.ColumnarPatcher`. */
@:allow(compiler.syntax)
@:allow(compiler.semantic)
abstract AstIntBuffer(AstIntBufferStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new AstIntBufferStorage();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):Int
		return this.get(index);

	@:arrayAccess
	public inline function set(index:Int, value:Int):Int
		return this.set(index, value);

	public inline function push(value:Int):Int
		return this.push(value);

	public inline function push2(a:Int, b:Int):Void
		this.push2(a, b);

	public inline function push3(a:Int, b:Int, c:Int):Void
		this.push3(a, b, c);

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void
		this.push4(a, b, c, d);

	public inline function push6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void
		this.push6(a, b, c, d, e, f);

	public inline function reserve(required:Int):Void
		this.reserve(required);

	public inline function resize(required:Int):Void
		this.resize(required);

	public inline function truncate(len:Int):Void
		if (len < this.length)
			this.truncate(len);

	public inline function release():Void
		this.release();

	public inline function rawSlab():AtomicSlab
		return this.slab;

	public inline function copyFromRaw(src:AtomicSlab, byteOffset:Int, count:Int):Void
		this.copyFromRaw(src, byteOffset, count);
}

/** Mutable 64-bit `SourceSpan` scratch buffer used by `AstBodyBuilder`. */
@:allow(compiler.syntax)
abstract AstSpanBuffer(AstSpanBufferStorage) {
	public var length(get, never):Int;

	public inline function new()
		this = new AstSpanBufferStorage();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):SourceSpan
		return this.get(index);

	@:arrayAccess
	public inline function set(index:Int, value:SourceSpan):SourceSpan
		return this.set(index, value);

	public inline function push(value:SourceSpan):Int
		return this.push(value);

	public inline function truncate(len:Int):Void
		if (len < this.length)
			this.truncate(len);

	public inline function release():Void
		this.release();

	public inline function rawSlab():AtomicSlab
		return this.slab;
}

private final class AstByteBufferStorage {
	public var slab:AtomicSlab = AtomicSlab.nullSlab();
	public var length:Int = 0;
	var capacity:Int = 0;

	static inline final MAX_ENTRIES = 0x7FFFFFFF;

	public function new() {}

	public inline function get(index:Int):Int
		return slab.getByte(index);

	public inline function set(index:Int, value:Int):Int {
		slab.setByte(index, value);
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		slab.setByte(length, value);
		return ++length;
	}

	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 16 ? 16 : current > MAX_ENTRIES - (current >> 1) ? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('AstByteBuffer cannot hold $required entries');
		var grown = AtomicSlab.alloc(required), old = slab;
		if (length > 0)
			grown.copyFrom(0, slab, 0, length);
		slab = grown;
		if (capacity > 0)
			old.free();
		capacity = required;
	}

	public function copyFromRaw(src:AtomicSlab, byteOffset:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			slab.copyFrom(0, src, byteOffset, count);
		length = count;
	}

	public inline function truncate(len:Int):Void
		length = len;

	public function release():Void {
		if (capacity > 0)
			slab.free();
		slab = AtomicSlab.nullSlab();
		length = 0;
		capacity = 0;
	}
}

private final class AstIntBufferStorage {
	public var slab:AtomicSlab = AtomicSlab.nullSlab();
	public var length:Int = 0;
	var capacity:Int = 0;

	static inline final MAX_ENTRIES = 0x1FFFFFFF;

	public function new() {}

	public inline function get(index:Int):Int
		return slab.getInt(index);

	public inline function set(index:Int, value:Int):Int {
		slab.setInt(index, value);
		return value;
	}

	public inline function push(value:Int):Int {
		if (length >= capacity)
			grow(length + 1);
		slab.setInt(length, value);
		return ++length;
	}

	public inline function push2(a:Int, b:Int):Void {
		var end = length + 2;
		if (end > capacity)
			grow(end);
		slab.setInt2(length, a, b);
		length = end;
	}

	public inline function push3(a:Int, b:Int, c:Int):Void {
		var end = length + 3;
		if (end > capacity)
			grow(end);
		slab.setInt3(length, a, b, c);
		length = end;
	}

	public inline function push4(a:Int, b:Int, c:Int, d:Int):Void {
		var end = length + 4;
		if (end > capacity)
			grow(end);
		slab.setInt4(length, a, b, c, d);
		length = end;
	}

	public inline function push6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void {
		var end = length + 6;
		if (end > capacity)
			grow(end);
		slab.setInt6(length, a, b, c, d, e, f);
		length = end;
	}

	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 16 ? 16 : current > MAX_ENTRIES - (current >> 1) ? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('AstIntBuffer cannot hold $required entries');
		var grown = AtomicSlab.alloc(required * 4), old = slab;
		if (length > 0)
			grown.copyFrom(0, slab, 0, length * 4);
		slab = grown;
		if (capacity > 0)
			old.free();
		capacity = required;
	}

	public function resize(required:Int):Void {
		if (required > length) {
			grow(required);
			slab.fillBytes(length * 4, (required - length) * 4, 0);
		}
		length = required;
	}

	public function copyFromRaw(src:AtomicSlab, byteOffset:Int, count:Int):Void {
		reserve(count);
		if (count > 0)
			slab.copyFrom(0, src, byteOffset, count * 4);
		length = count;
	}

	public inline function truncate(len:Int):Void
		length = len;

	public function release():Void {
		if (capacity > 0)
			slab.free();
		slab = AtomicSlab.nullSlab();
		length = 0;
		capacity = 0;
	}
}

private final class AstSpanBufferStorage {
	public var slab:AtomicSlab = AtomicSlab.nullSlab();
	public var length:Int = 0;
	var capacity:Int = 0;

	static inline final MAX_ENTRIES = 0x0FFFFFFF;

	public function new() {}

	public inline function get(index:Int):SourceSpan
		return cast slab.getInt64(index);

	public inline function set(index:Int, value:SourceSpan):SourceSpan {
		slab.setInt64(index, cast value);
		return value;
	}

	public inline function push(value:SourceSpan):Int {
		if (length >= capacity)
			grow(length + 1);
		slab.setInt64(length, cast value);
		return ++length;
	}

	function grow(required:Int):Void {
		if (required <= capacity)
			return;
		var current = capacity > length ? capacity : length;
		var size = current < 16 ? 16 : current > MAX_ENTRIES - (current >> 1) ? MAX_ENTRIES : current + (current >> 1);
		reserve(size < required ? required : size);
	}

	public function reserve(required:Int):Void {
		if (required <= capacity)
			return;
		if (required > MAX_ENTRIES)
			throw new InternalError('AstSpanBuffer cannot hold $required entries');
		var grown = AtomicSlab.alloc(required * 8), old = slab;
		if (length > 0)
			grown.copyFrom(0, slab, 0, length * 8);
		slab = grown;
		if (capacity > 0)
			old.free();
		capacity = required;
	}

	public inline function truncate(len:Int):Void
		length = len;

	public function release():Void {
		if (capacity > 0)
			slab.free();
		slab = AtomicSlab.nullSlab();
		length = 0;
		capacity = 0;
	}
}

/** A late body request invalidates a declaration-only restart. */
class BodyRequired extends Exception {
	/** Source file path of the declaration whose skipped body was required, when known. */
	public final sourcePath:Null<String>;

	public function new(message:String, ?sourcePath:String) {
		super(message);
		this.sourcePath = sourcePath;
	}
}
