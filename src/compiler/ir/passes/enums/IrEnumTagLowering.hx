package compiler.ir.passes.enums;

import compiler.core.Maps;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrEdges;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageFacts;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.reuse.IrStepKey.IrWalkKey;

/** Select nominal scalar storage independently of payload-enum escape eligibility. */
class IrEnumTagLowering {
	/** Lowers the tag-stored enums of `program` (`IrEnumTagLoweringPass`), without a memo. */
	public static function run(program:IrProgram):IrProgram {
		var pass = new IrEnumTagLoweringPass(program, null, new IrBodyBuilder());
		program.functions = IrFunctionStages.apply(IrEnumTagLoweringPass.STAGE, pass, program.functions);
		return program;
	}

	/** Run again after reflection and other helpers are generated: their escapes need the same checked ABI. */
	public static function escapes(program:IrProgram):Void
		IrTagEscapesPass.rewriteProgram(program, null);

	/**
	 * `fn`, a function a late producer has just made, with its escapes rewritten and the adapters it calls added to `program`, when
	 * it crosses an enum boundary: when it calls a tag adapter or an inline enum's box or unbox provider.
	 */
	public static function resolveGeneratedFunction(program:IrProgram, fn:IrFunction,
			builder:IrBodyBuilder):IrFunction
		return crossesEnumBoundary(fn) ? IrTagEscapesPass.rewriteFunction(program, fn, builder) : fn;

	static function crossesEnumBoundary(fn:IrFunction):Bool {
		var body = fn.encodedBody();
		if (!body.mayContain(IrOpcode.Call))
			return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call)
					switch body.symbol(row).request {
						case TagAdapter(_, _) | InlineEnumBoundary(_, _):
							return true;
						default:
					}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	static final EXACT_TYPE_NATIVE:IrNative = {
		name: "__std_is_exact_type",
		library: "haxeon_runtime",
		symbol: "__std_is_exact_type",
		arguments: [Dyn, TypeRef],
		result: Bool
	};

	/** Ensures `__std_is_exact_type` is present on `program.natives` when at least one tag adapter is needed. */
	public static function ensureExactTypeNative(program:IrProgram):Void {
		if (!program.natives.any(native -> native.name == "__std_is_exact_type"))
			program.natives.push(EXACT_TYPE_NATIVE);
	}

	/**
	 * Adds the adapters the `required` tags need that `existing` lacks; with `helpers`, a stage's (`IrDerivedHelpers`), each is last
	 * build's when the enum it adapts has the same cases, so the stages after this one take it as they took it then.
	 */
	public static function addAdapters(program:IrProgram, required:SymbolMap<Bool>, existing:IrFunctionIndex,
			boxNames:SymbolMap<String>, unboxNames:SymbolMap<String>,
			?helpers:compiler.ir.pipeline.IrDerivedHelpers):Void {
		for (helper in makeAdapters(program, required, existing, boxNames, unboxNames, helpers))
			program.functions.push(helper);
	}

	/**
	 * Builds the adapters the `required` tags need that `existing` lacks, updating `existing` and declaring any needed
	 * runtime native, and returns the appended adapters without mutating `program.functions`.
	 */
	public static function makeAdapters(program:IrProgram, required:SymbolMap<Bool>, existing:IrFunctionIndex,
			boxNames:SymbolMap<String>, unboxNames:SymbolMap<String>,
			?helpers:compiler.ir.pipeline.IrDerivedHelpers):Array<IrFunction> {
		if (required.isEmpty())
			return [];
		var names = [for (id in required.keys()) id.name()];
		std.Comparison.sort(names);
		if (names.length > 0)
			ensureExactTypeNative(program);
		var declarations = IrProgramIndex.of(program).enumsById();
		if (helpers != null)
			helpers.print = (_, key) -> {
				var id = SymbolTable.known(key);
				var declaration = id.isNone() ? null : declarations.get(id);
				declaration == null ? "" : IrEnumTagStorage.adapterInput(declaration);
			};
		var made:Array<IrFunction> = [];
		for (name in names) {
			var id = SymbolTable.intern(name),
				declaration = declarations.get(id),
				box = boxNames.get(id),
				unbox = unboxNames.get(id);
			if (declaration == null || box == null || unbox == null)
				throw new InternalError('Enum tag "$name" needs adapters but has no declaration or adapter names');
			if (!existing.exists(box)) {
				var helper = adapter(helpers, declaration, box, true);
				existing.add(helper);
				made.push(helper);
			}
			if (!existing.exists(unbox)) {
				var helper = adapter(helpers, declaration, unbox, false);
				existing.add(helper);
				made.push(helper);
			}
		}
		return made;
	}

	/** The adapter `name` of `declaration`, which boxes when `box`; with `helpers`, last build's when made of the same. */
	static function adapter(helpers:Null<compiler.ir.pipeline.IrDerivedHelpers>, declaration:IrEnum, name:String,
			box:Bool):IrFunction {
		if (helpers == null)
			return box ? IrEnumTagStorage.boxAdapter(declaration, name) : IrEnumTagStorage.unboxAdapter(declaration,
				name);
		return helpers.make(name, reader -> {
			reader.read(ADAPTED_ENUM, declaration.name);
			return box ? IrEnumTagStorage.boxAdapter(declaration, name) : IrEnumTagStorage.unboxAdapter(declaration,
				name);
		});
	}

	/** The fact an adapter reads, by the enum's name: what it is made of (`IrEnumTagStorage.adapterInput`). */
	static inline final ADAPTED_ENUM = 0;

	/** The box adapter of the tag-stored enum `name`, which every tag that is boxed has. */
	public static function boxAdapter(reads:IrTagEscapeReader, name:String, ?reader:IrFactReader):String {
		var box = reads.boxName(name, reader);
		if (box == null)
			throw new InternalError('Enum tag "$name" has no box adapter');
		return box;
	}

	/** The unbox adapter of the tag-stored enum `name`. */
	public static function unboxAdapter(reads:IrTagEscapeReader, name:String, ?reader:IrFactReader):String {
		var unbox = reads.unboxName(name, reader);
		if (unbox == null)
			throw new InternalError('Enum tag "$name" has no unbox adapter');
		return unbox;
	}

}

/**
 * What the escape rewrite of a body reads (`IrBodyTagEscapes`) in a per-function stage (`IrFunctionPass`): the signatures, fields
 * and globals where a tag leaves the function, which callees are tag adapters, the adapters' names and whether the program has any
 * (`TAGS`). While a function is rewritten each is read through the stage's fact
 * reader (`begin`), which records it, and the adapters it needs are asked for; in the whole-program steps the tables are read
 * directly and the adapters recorded as needed. The stage fills the tables in its `prepare` (`prepareEscapes`); its own facts are
 * numbered from `FIRST_OWN`. A class, not an interface, as `IrFunctionPass` is.
 */
class IrTagEscapeReader extends IrFunctionPass {
	// Facts.
	static inline final TAGS = 0;
	static inline final SIGNATURE = 1;
	static inline final METHOD = 2;
	static inline final FIELD = 3;
	static inline final GLOBAL = 4;
	static inline final ADAPTER = 5;
	static inline final ADAPTER_NAMES = 6;

	/** The first fact kind of a stage's own. */
	public static inline final FIRST_OWN = 7;

	/** The helper kind of an enum's adapters (`request`). */
	static inline final ADAPTERS = 0;

	final readerMemos:Null<compiler.ir.reuse.IrStageMemos>;
	final readerStageKey:String;
	var adapterEnums = new SymbolMap<String>();

	/** The eligible enums by their adapters' names, the adapters that are not functions yet included (`adapterOf`). */
	var adapterNameEnums = new SymbolMap<String>();

	var boxNames = new SymbolMap<String>();
	var unboxNames = new SymbolMap<String>();
	final required = new SymbolMap<Bool>();
	var tags = false;
	var lookups:Null<IrTagEscapeSignatures> = null;
	var escapeIndex:Null<IrFunctionIndex> = null;

	/** The reader of the function being rewritten; null in the whole-program steps, which read the tables directly. */
	var reader:Null<IrFactReader> = null;

	/** The enums whose adapters the function being rewritten asked for, so it asks once. */
	var asked = new SymbolMap<Bool>();

	function new(program:IrProgram, ?memos:compiler.ir.reuse.IrStageMemos, stageKey:String = "tag-escapes") {
		this.readerMemos = memos;
		this.readerStageKey = stageKey;
	}

	override public function usesParallelIndex():Bool
		return true;

	override public function prepareParallel():Void {
		var tables = lookups;
		if (tables != null)
			tables.enableConcurrent();
	}

	/** The tables: the adapters' names by enum (`IrEnumTagStorage.adapterNames`), the adapters among `functions`, the signatures. */
	function prepareEscapes(adapterNames:Map<String, {box:String, unbox:String}>, functions:Array<IrFunction>,
			lookups:IrTagEscapeSignatures, ?names:IrFunctionIndex, concurrent:Bool = false):Void {
		escapeIndex = names;
		for (name => pair in adapterNames) {
			var id = SymbolTable.intern(name);
			boxNames.set(id, pair.box);
			unboxNames.set(id, pair.unbox);
			tags = true;
		}
		adapterNameEnums = adaptedByName(boxNames, unboxNames);
		for (fn in functions)
			switch fn.kind {
				case EnumTagAdapter(EnumTag(nameSym), _): var name = nameSym.name();
					adapterEnums.set(fn.symbol.symbolId(), name);
				default:
			}
		this.lookups = lookups;
	}

	function setPreparedEscapes(boxNames:SymbolMap<String>, unboxNames:SymbolMap<String>,
			adapterEnums:SymbolMap<String>, tags:Bool, lookups:IrTagEscapeSignatures,
			?names:IrFunctionIndex):Void {
		escapeIndex = names;
		this.boxNames = boxNames;
		this.unboxNames = unboxNames;
		adapterNameEnums = adaptedByName(boxNames, unboxNames);
		this.adapterEnums = adapterEnums;
		this.tags = tags;
		this.lookups = lookups;
	}

	/** Reads through `reader` until `end`: a function is being rewritten. */
	function begin(reader:IrFactReader):Void {
		this.reader = reader;
		asked = new SymbolMap<Bool>();
	}

	function end():Void
		reader = null;

	static function adaptedByName(boxNames:SymbolMap<String>, unboxNames:SymbolMap<String>):SymbolMap<String> {
		var result = new SymbolMap<String>();
		for (id => adapter in boxNames)
			result.set(SymbolTable.intern(adapter), id.name());
		for (id => adapter in unboxNames)
			result.set(SymbolTable.intern(adapter), id.name());
		return result;
	}

	override public function fact(kind:Int, key:String):Int {
		var tables = lookups;
		return switch kind {
			case TAGS: tags ? 1 : 0;
			case SIGNATURE: tables == null ? -1 : dynMask(tables.signature(key));
			case METHOD:
				var parts = key.splitOnce("\u0001") ?? {before: "", after: key};
				tables == null
					? -1 : dynMask(tables.methodArguments(keyType(parts.before), parts.after));
			case FIELD:
				var parts = key.splitOnce("\u0001") ?? {before: "", after: key};
				tables != null && isDyn(tables.fieldType(keyType(parts.before), parts.after)) ? 1 : 0;
			case GLOBAL: tables != null && isDyn(tables.global(key)) ? 1 : 0;
			case ADAPTER:
				var id = SymbolTable.known(key);
				!id.isNone() && (adapterEnums.exists(id) || adapterNameEnums.exists(id)) ? 1 : 0;
			case ADAPTER_NAMES:
				var id = SymbolTable.known(key);
				(!id.isNone() && boxNames.get(id) == "$enum-tag-box:" + key
					&& unboxNames.get(id) == "$enum-tag-unbox:" + key) ? 0 : IrStageFacts.UNKNOWN;
			default: IrStageFacts.UNKNOWN;
		};
	}

	/** Encodes the positions of `Dyn` in `types` for a fact: -1 for none at all, `IrStageFacts.UNKNOWN` past 30 arguments. */
	static function dynMask(types:Null<Array<IrType>>):Int {
		if (types == null)
			return -1;
		var mask = 0;
		for (index in 0...types.length)
			if (isDyn(types[index])) {
				if (index >= 30)
					return IrStageFacts.UNKNOWN;
				mask |= 1 << index;
			}
		return mask;
	}

	static function isDyn(type:Null<IrType>):Bool
		return switch type {
			case Dyn: true;
			default: false;
		};

	/** The object type of a fact key: `O` for a class, `V` for an interface, then the name. */
	static function typeKey(type:IrType):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				"O" + name;
			case Virtual(nameSym): var name = nameSym.name();
				"V" + name;
			default: null;
		};

	static function keyType(key:String):IrType {
		var isInterface = key.startsWith("V"), name = key.removePrefix(isInterface ? "V" : "O");
		return isInterface ? Virtual(SymbolTable.intern(name)) : Obj(SymbolTable.intern(name));
	}

	/** Whether the program has tag adapters. */
	public function hasTags(?current:IrFactReader):Bool {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(TAGS, "");
		return tags;
	}

	public function signature(name:String, ?current:IrFactReader):Null<Array<IrType>> {
		var active = current != null ? current : reader, tables = lookups;
		if (active != null)
			active.read(SIGNATURE, name);
		return tables == null ? null : tables.signature(name);
	}

	public function signatureSymbol(sym:IrSymbol, ?current:IrFactReader):Null<Array<IrType>> {
		var active = current != null ? current : reader, tables = lookups;
		if (active != null)
			active.read(SIGNATURE, sym.name);
		return tables == null ? null : tables.signatureId(sym.symbolId());
	}

	public function methodArguments(type:IrType, method:String, ?current:IrFactReader):Null<Array<IrType>> {
		var active = current != null ? current : reader, tables = lookups, key = typeKey(type);
		if (key == null)
			return null;
		if (active != null)
			active.read(METHOD, key + "\u0001" + method);
		return tables == null ? null : tables.methodArguments(type, method);
	}

	public function fieldType(type:IrType, field:String, ?current:IrFactReader):Null<IrType> {
		var active = current != null ? current : reader, tables = lookups, key = switch type {
			case Obj(_) | Structure(_): typeKey(type);
			default: null;
		};
		if (key == null)
			return null;
		if (active != null)
			active.read(FIELD, key + "\u0001" + field);
		return tables == null ? null : tables.fieldType(type, field);
	}

	public function global(name:String, ?current:IrFactReader):Null<IrType> {
		var active = current != null ? current : reader, tables = lookups;
		if (active != null)
			active.read(GLOBAL, name);
		return tables == null ? null : tables.global(name);
	}

	public function globalSymbol(sym:IrSymbol, ?current:IrFactReader):Null<IrType> {
		var active = current != null ? current : reader, tables = lookups;
		if (active != null)
			active.read(GLOBAL, sym.name);
		return tables == null ? null : tables.globalId(sym.symbolId());
	}

	/** The enum whose tag adapter `name` is, whether the adapter is a function yet or only called (`IrEnumTagStorage.boxName`). */
	public function adapterOf(name:String, ?current:IrFactReader):Null<String> {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(ADAPTER, name);
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var adapted = adapterEnums.get(id);
		return adapted != null ? adapted : adapterNameEnums.get(id);
	}

	public function adapterOfSymbol(sym:IrSymbol, ?current:IrFactReader):Null<String> {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(ADAPTER, sym.name);
		var id = sym.symbolId(), adapted = adapterEnums.get(id);
		return adapted != null ? adapted : adapterNameEnums.get(id);
	}

	public function boxName(enumName:String, ?current:IrFactReader):Null<String> {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(ADAPTER_NAMES, enumName);
		var id = SymbolTable.known(enumName);
		return id.isNone() ? null : boxNames.get(id);
	}

	public function unboxName(enumName:String, ?current:IrFactReader):Null<String> {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(ADAPTER_NAMES, enumName);
		var id = SymbolTable.known(enumName);
		return id.isNone() ? null : unboxNames.get(id);
	}

	public function require(enumName:String, ?current:IrFactReader, ?seen:SymbolMap<Bool>):Void {
		var active = current != null ? current : reader,
			id = SymbolTable.intern(enumName);
		if (active == null)
			required.set(id, true);
		else {
			var askedSet = seen != null ? seen : asked;
			if (!askedSet.exists(id)) {
				askedSet.set(id, true);
				active.request(ADAPTERS, EnumTag(SymbolTable.intern(enumName)));
			}
		}
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				required.set(SymbolTable.intern(name), true);
			default: throw new InternalError("An enum tag adapter request names no tag");
		}

	/** `fn` with its requests and escapes rewritten (`IrBodyTagEscapes`): `fn` itself when it has none, else its edited body. */
	function rewriteEscapes(fn:IrFunction, builder:IrBodyBuilder, ?current:IrFactReader):IrFunction {
		var walk = new IrBodyTagEscapes(this, current), body = fn.encodedBody();
		if (!walk.rewrite(body, false))
			return fn;
		var edit = IrBodyEdit.open(body, builder);
		walk.rewrite(edit.acquire(builder), true);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/**
	 * Rewrites the requests and escapes of `body`, lazily thawing via `builder` only when escapes or requests
	 * exist. Returns the edited body if any rewrite occurred, or `null` when `body` is unchanged.
	 */
	function rewriteEscapesBody(body:IrBody, builder:IrBodyBuilder, ?current:IrFactReader):Null<IrBody> {
		var walk = new IrBodyTagEscapes(this, current);
		if (!walk.rewrite(body, false))
			return null;
		var edit = IrBodyEdit.open(body, builder);
		walk.rewrite(edit.acquire(builder), true);
		if (!edit.hasEdits()) {
			edit.discard();
			return null;
		}
		return edit.take();
	}
}

/**
 * The inline-enum requests and tag escapes of each function, as the last step of assembly and the pipeline's last check before the
 * inliner (`IrBodyTagEscapes`), per function (`IrFunctionPass`) on bodies: a function that changes becomes its edited body, owned
 * by the next stage. The rewrite reads what `IrTagEscapeReader` reads; it asks for the adapters it needs, which `finish` adds.
 */
class IrTagEscapesPass extends IrTagEscapeReader {
	final program:IrProgram;
	final builder:IrBodyBuilder;
	var existing:Null<IrFunctionIndex> = null;
	var escapesRunNumber = 0;
	var escapesRunSince = 0;
	var escapesRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;

	public function new(program:IrProgram, builder:IrBodyBuilder, ?memos:compiler.ir.reuse.IrStageMemos,
			stageKey:String = "tag-escapes") {
		super(program, memos, stageKey);
		this.program = program;
		this.builder = builder;
	}

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		escapesRunNumber = run.number;
		escapesRunSince = run.since;
		escapesRunChanged = run.changed;
		prepare(functions, summaries, names);
		escapesRunChanged = null;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function hasSummary():Bool
		return false;

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function keepsPlaces():Bool
		return true;

	static function sameStringArray(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		existing = names;
		var tables = new IrTagEscapeSignatures(program, names);
		var memos = readerMemos;
		if (memos != null && !memos.checks) {
			var eligibleNames = [for (entry in program.enums) if (IrEnumTagStorage.eligible(entry)) entry.name];
			var site = memos.warmSite(readerStageKey),
				cache = memos.enumTagEscapesCaches.get(site);
			if (cache != null
				&& cache.functionsIn.length == functions.length
				&& sameStringArray(cache.eligibleNames, eligibleNames)) {
				var ok = true;
				var fastChanged = (cache.preparedRun != 0
					&& cache.preparedRun == escapesRunSince) ? escapesRunChanged : null;
				var scanCount = fastChanged != null ? fastChanged.length : functions.length;
				for (pos in 0...scanCount) {
					var i = fastChanged != null ? fastChanged[pos] : pos;
					if (functions[i] != cache.functionsIn[i]
						&& (IrEnumTagStorage.adapterNamed(cache.functionsIn[i])
						|| IrEnumTagStorage.adapterNamed(functions[i]))) {
						ok = false;
						break;
					}
				}
				if (ok) {
					memos.enumTagEscapesCaches.changeInPlace(site);
					if (fastChanged != null)
						for (i in fastChanged)
							cache.functionsIn[i] = functions[i];
					else
						for (i in 0...functions.length)
							if (functions[i] != cache.functionsIn[i])
								cache.functionsIn[i] = functions[i];
					cache.preparedRun = escapesRunNumber;
					setPreparedEscapes(cache.boxNames.copy(), cache.unboxNames.copy(),
						cache.adapterEnums.copy(), cache.tags, tables, names);
					return;
				}
			}
			prepareEscapes(IrEnumTagStorage.adapterNames(program), functions, tables, names, false);
			memos.enumTagEscapesCaches.setAt(site, {
				preparedRun: escapesRunNumber,
				eligibleNames: eligibleNames,
				functionsIn: functions.copy(),
				boxNames: boxNames.copy(),
				unboxNames: unboxNames.copy(),
				adapterEnums: adapterEnums.copy(),
				tags: tags
			});
			return;
		}
		prepareEscapes(IrEnumTagStorage.adapterNames(program), functions, tables, names, false);
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.sameTables(program) && !signaturesChanged;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction
		return rewriteEscapes(fn, IrBodyBuilder.worker(), reader);

	/**
	 * Rewrites the requests and escapes of `selected` among the program's functions (all of them when null), outside any stage,
	 * and adds the adapters they need.
	 */
	public static function rewriteProgram(program:IrProgram, selected:Null<Array<IrFunction>>):Void {
		var builder = new IrBodyBuilder(), pass = new IrTagEscapesPass(program, builder);
		pass.prepare(program.functions, [], new IrFunctionIndex(IrEnumTagLoweringPass.STAGE, program.functions));
		var chosen:Null<SymbolMap<Bool>> = null;
		if (selected != null) {
			chosen = new SymbolMap<Bool>();
			for (fn in selected)
				chosen.set(fn.symbol.symbolId(), true);
		}
		pass.finish([
			for (fn in program.functions)
				chosen == null || chosen.exists(fn.symbol.symbolId()) ? pass.rewriteEscapes(fn, builder) : fn
		]);
	}

	/** Rewrites the requests and escapes of a single newly generated function, adding any adapters it needs to `program`. */
	public static function rewriteFunction(program:IrProgram, fn:IrFunction, builder:IrBodyBuilder):IrFunction {
		var pass = new IrTagEscapesPass(program, builder);
		pass.prepare(program.functions, [], new IrFunctionIndex(IrEnumTagLoweringPass.STAGE, program.functions));
		var rewritten = pass.rewriteEscapes(fn, builder);
		pass.finish(program.functions);
		return rewritten;
	}

	override public function finishAppends():Bool
		return true;

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		var names = existing;
		if (tags && names != null && !required.isEmpty())
			return IrEnumTagLowering.makeAdapters(program, required, names, boxNames, unboxNames);
		return [];
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var result = super.finish(functions);
		program.functions = result;
		return result;
	}
}

/** The types an escape check expects where a value leaves its function: arguments of calls, fields, globals. Memoized by symbol id. */
class IrTagEscapeSignatures {
	final functions:IrFunctionIndex;

	/** The argument types of a function by symbol id, when given: in place of the functions' own (`IrEnumTagLoweringPass`). */
	final argumentsOf:Null<(SymbolId) -> Null<Array<IrType>>>;

	/** The argument types of the functions asked about. */
	final signatures = new SymbolMap<Array<IrType>>();

	final declarations:IrProgramIndex;
	final fieldTypes = new SymbolMap<SymbolMap<Null<IrType>>>();
	final interfaceMethods = new SymbolMap<SymbolMap<Null<Array<IrType>>>>();
	final objectMethods = new SymbolMap<SymbolMap<Null<Array<IrType>>>>();
	final methodNames = new SymbolMap<SymbolMap<IrSymbol>>();
	var concurrent = false;

	public function new(program:IrProgram, functions:IrFunctionIndex, ?argumentsOf:(SymbolId) -> Null<Array<IrType>>) {
		this.functions = functions;
		this.argumentsOf = argumentsOf;
		declarations = IrProgramIndex.of(program);
	}

	/** Disables lazy cache writes and materializes program index tables so lookups are safe from concurrent parallel workers. */
	public function enableConcurrent():Void {
		concurrent = true;
		functions.materialize();
		declarations.materializeById();
		declarations.staticFieldsById();
		declarations.nativesById();
		declarations.cNativesById();
	}

	/** The argument types of the function or native `name`, or null when there is none. */
	public function signature(name:String):Null<Array<IrType>> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : signatureId(id);
	}

	/** The argument types of the function or native `id`, or null when there is none. */
	public function signatureId(id:SymbolId):Null<Array<IrType>> {
		var cNative = declarations.cNativesById().get(id);
		if (cNative != null)
			return cNative.arguments;
		var native = declarations.nativesById().get(id);
		if (native != null)
			return native.arguments;
		if (signatures.exists(id))
			return signatures.get(id);
		var resolve = argumentsOf;
		if (resolve != null) {
			var given = resolve(id);
			if (given != null && !concurrent)
				signatures.set(id, given);
			return given;
		}
		var fn = functions.findSymbol(IrSymbol.ofSymbol(id));
		if (fn == null)
			return null;
		var arguments = [for (argument in fn.arguments) argument.type];
		if (!concurrent)
			signatures.set(id, arguments);
		return arguments;
	}

	public function global(name:String):Null<IrType> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : globalId(id);
	}

	public function globalId(id:SymbolId):Null<IrType> {
		var field = declarations.staticFieldsById().get(id);
		return field == null ? null : IrTypeTools.valueType(field.type);
	}

	function fieldIndex(id:SymbolId):Null<SymbolMap<Null<IrType>>> {
		var known = fieldTypes.get(id);
		if (known != null)
			return known;
		var object = declarations.objectsById().get(id);
		if (object == null)
			return null;
		var index = new SymbolMap<Null<IrType>>();
		for (field in object.fields)
			index.set(SymbolTable.intern(field.name), IrTypeTools.valueType(field.type));
		fieldTypes.set(id, index);
		return index;
	}

	/** The declared type of `field` on an object of `type`, inherited ones included, or null. */
	public function fieldType(type:IrType, field:String):Null<IrType> {
		var name = switch type {
			case Obj(nameSym) | Structure(nameSym): var name = nameSym.name();
				name;
			default:
				return null;
		};
		var objects = declarations.objectsById(),
			ownerId = SymbolTable.known(name);
		if (ownerId.isNone())
			return null;
		if (concurrent) {
			var currentId = ownerId;
			while (!currentId.isNone()) {
				var object = objects.get(currentId);
				if (object == null)
					return null;
				for (entry in object.fields)
					if (entry.name == field)
						return IrTypeTools.valueType(entry.type);
				currentId = object.base == null ? compiler.core.Symbol.SymbolId.NONE : SymbolTable.known(object.base);
			}
			return null;
		}
		var cache = fieldIndex(ownerId);
		if (cache == null)
			return null;
		var fieldId = SymbolTable.intern(field);
		if (cache.exists(fieldId))
			return cache.get(fieldId);
		var object = objects.get(ownerId),
			parentId = (object == null
				|| object.base == null) ? compiler.core.Symbol.SymbolId.NONE : SymbolTable.known(object.base);
		while (!parentId.isNone()) {
			var inherited = fieldIndex(parentId);
			if (inherited != null && inherited.exists(fieldId)) {
				var found = inherited.get(fieldId);
				cache.set(fieldId, found);
				return found;
			}
			var parent = objects.get(parentId);
			parentId = (parent == null
				|| parent.base == null) ? compiler.core.Symbol.SymbolId.NONE : SymbolTable.known(parent.base);
		}
		cache.set(fieldId, null);
		return null;
	}

	function interfaceArguments(id:SymbolId, methodId:SymbolId, method:String):Null<Array<IrType>> {
		var declaration = declarations.interfacesById().get(id);
		if (declaration == null)
			return null;
		if (concurrent) {
			for (entry in declaration.methods)
				if (entry.name == method)
					return entry.arguments;
			for (base in declaration.bases) {
				var baseId = SymbolTable.known(base);
				if (!baseId.isNone()) {
					var inherited = interfaceArguments(baseId, methodId, method);
					if (inherited != null)
						return inherited;
				}
			}
			return null;
		}
		var cache = interfaceMethods.get(id);
		if (cache == null) {
			cache = new SymbolMap<Null<Array<IrType>>>();
			for (entry in declaration.methods)
				cache.set(SymbolTable.intern(entry.name), entry.arguments);
			interfaceMethods.set(id, cache);
		}
		if (cache.exists(methodId))
			return cache.get(methodId);
		for (base in declaration.bases) {
			var baseId = SymbolTable.known(base);
			if (!baseId.isNone()) {
				var inherited = interfaceArguments(baseId, methodId, method);
				if (inherited != null) {
					cache.set(methodId, inherited);
					return inherited;
				}
			}
		}
		cache.set(methodId, null);
		return null;
	}

	function methodIndex(id:SymbolId):Null<SymbolMap<IrSymbol>> {
		var known = methodNames.get(id);
		if (known != null)
			return known;
		var object = declarations.objectsById().get(id);
		if (object == null)
			return null;
		var index = new SymbolMap<IrSymbol>();
		for (entry in object.methods)
			index.set(SymbolTable.intern(entry.name), entry.functionName);
		methodNames.set(id, index);
		return index;
	}

	/** The argument types, receiver left out, of `method` called on a value of `type`, or null. */
	public function methodArguments(type:IrType, method:String):Null<Array<IrType>> {
		var name = switch type {
			case Virtual(nameSym): var name = nameSym.name();
				var ifaceId = SymbolTable.known(name);
				return ifaceId.isNone() ? null : interfaceArguments(ifaceId, SymbolTable.intern(method), method);
			case Obj(nameSym): var name = nameSym.name();
				name;
			default:
				return null;
		};
		var objects = declarations.objectsById(),
			ownerId = SymbolTable.known(name);
		if (ownerId.isNone())
			return null;
		if (concurrent) {
			var currentId = ownerId;
			while (!currentId.isNone()) {
				var object = objects.get(currentId);
				if (object == null)
					return null;
				for (entry in object.methods)
					if (entry.name == method) {
						var arguments = signatureId(entry.functionName.symbolId());
						return arguments == null ? null : arguments.slice(1);
					}
				currentId = object.base == null ? compiler.core.Symbol.SymbolId.NONE : SymbolTable.known(object.base);
			}
			return null;
		}
		var cache = objectMethods.get(ownerId);
		if (cache == null) {
			cache = new SymbolMap<Null<Array<IrType>>>();
			objectMethods.set(ownerId, cache);
		}
		var methodId = SymbolTable.intern(method);
		if (cache.exists(methodId))
			return cache.get(methodId);
		var currentId = ownerId, result:Null<Array<IrType>> = null;
		while (!currentId.isNone()) {
			var methods = methodIndex(currentId),
				target = methods == null ? null : methods.get(methodId);
			if (target != null) {
				var arguments = signatureId(target.symbolId());
				if (arguments != null)
					result = arguments.slice(1);
				break;
			}
			var object = objects.get(currentId);
			currentId = (object == null
				|| object.base == null) ? compiler.core.Symbol.SymbolId.NONE : SymbolTable.known(object.base);
		}
		cache.set(methodId, result);
		return result;
	}
}

/**
 * `IrEnumTagLowering.finishEscapes` on a body: when the program has tag adapters, a tag that escapes where a `Dyn` is expected is
 * boxed by its adapter, as the object version does, and a call of an adapter asks for it. Everything it
 * reads of the program is read through `reads` (`IrTagEscapeReader`), which records it, and so are the adapters it needs. A walk
 * that does not `edit` only says whether one that does would change the body.
 */
class IrBodyTagEscapes {
	final reads:IrTagEscapeReader;
	final reader:Null<IrFactReader>;
	final asked = new SymbolMap<Bool>();

	/** Whether the program has tag adapters: -1 until a row with a tag asks, so a body without tags does not read it. */
	var tags = -1;
	/** The body being rewritten (`rewrite`), null before the first. */
	var body:Null<IrBody> = null;
	var edit = false;
	var changed = false;

	public function new(reads:IrTagEscapeReader, ?reader:IrFactReader) {
		this.reads = reads;
		this.reader = reader;
	}

	inline function requireBody():IrBody {
		var current = body;
		if (current == null)
			throw new InternalError("Tag escapes were asked about before a body was given");
		return current;
	}

	/** Whether `body` changes; it is changed when `edit` is set. */
	public function rewrite(body:IrBody, edit:Bool):Bool {
		this.body = body;
		this.edit = edit;
		tags = -1;
		changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row);
				visit(block, row);
				if (changed && !edit)
					return true;
				row = following;
			}
		}
		return changed;
	}

	static function tagName(type:IrType):Null<String>
		return switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				name;
			default: null;
		};

	static function isDyn(type:Null<IrType>):Bool
		return switch type {
			case Dyn: true;
			default: false;
		};

	inline function isTag(value:IrValueId):Bool
		return tagName(requireBody().valueType(value)) != null;

	function hasTag(row:Int, from:Int):Bool {
		var body = requireBody();
		for (index in from...body.operandCount(row))
			if (isTag(body.operand(row, index)))
				return true;
		return false;
	}

	function needsArguments(row:Int, from:Int, expected:Null<Array<IrType>>):Bool {
		var body = requireBody();
		if (expected == null)
			return false;
		for (index in from...body.operandCount(row))
			if (index - from < expected.length && isTag(body.operand(row, index)) && isDyn(expected[index - from]))
				return true;
		return false;
	}

	/** Makes `row` a call of `name` with its operands and output. */
	function call(row:Int, name:String):Void {
		var body = requireBody();
		changed = true;
		if (edit)
			body.setOperation(row, IrOpcode.Call, IrSymbol.of(name).id);
	}

	/** Boxes each tag operand of `row` from `from` on whose expected type is `Dyn`, in a call before the row. */
	function adapt(block:Int, row:Int, from:Int, expected:Null<Array<IrType>>):Void {
		var body = requireBody();
		changed = true;
		if (!edit || expected == null)
			return;
		for (index in from...body.operandCount(row)) {
			var value = body.operand(row, index), name = tagName(body.valueType(value));
			if (name == null || index - from >= expected.length || !isDyn(expected[index - from]))
				continue;
			adaptOne(block, row, index, value, name);
		}
	}

	function adaptOne(block:Int, row:Int, index:Int, value:IrValueId, name:String):Void {
		var body = requireBody();
		var boxed = body.newValue("$enum-tag:implicit-box", body.typeId(Dyn));
		reads.require(name, reader, asked);
		body.beginRow();
		body.pushOperand(value);
		var made = body.endRow(IrOpcode.Call, boxed, IrSymbol.of(IrEnumTagLowering.boxAdapter(reads, name, reader)).id,
			body.position(row));
		body.linkBefore(block, row, made);
		body.setOperand(row, index, boxed);
	}

	function hasTags():Bool {
		if (tags < 0)
			tags = reads.hasTags(reader) ? 1 : 0;
		return tags == 1;
	}

	/** Whether a tag is among `row`'s operands or is its output: the rows the tag escapes rewrite. */
	function involvesTag(row:Int):Bool {
		var body = requireBody();
		var output = body.output(row);
		return hasTag(row, 0) || (output.exists() && isTag(output));
	}

	function visit(block:Int, row:Int):Void {
		var body = requireBody();
		switch body.opcode(row) {
			case _ if (!involvesTag(row) || !hasTags()):
			case IrOpcode.ToDyn:
				var value = body.operand(row, 0), name = tagName(body.valueType(value));
				// The box adapter gives a `Dyn`; a conversion to another type, a map's shared reference, converts its box.
				if (name != null) {
					if (isDyn(body.valueType(body.output(row)))) {
						reads.require(name, reader, asked);
						call(row, IrEnumTagLowering.boxAdapter(reads, name, reader));
					} else
						boxOperand(block, row, 0, value, name);
				}
			case IrOpcode.SafeCast:
				var name = tagName(body.valueType(body.output(row)));
				if (name != null) {
					reads.require(name, reader, asked);
					call(row, IrEnumTagLowering.unboxAdapter(reads, name, reader));
				}
			case IrOpcode.Call:
				var tagArgument = hasTag(row, 0), output = body.output(row);
				if (!tagArgument && (!output.exists() || !isTag(output)))
					return;
				var sym = body.symbol(row),
					adapter = sym.request.match(TagAdapter(_, _)) ? reads.adapterOfSymbol(sym, reader) : null;
				if (adapter != null) {
					reads.require(adapter, reader, asked);
					return;
				}
				if (!tagArgument)
					return;
				// Lane primitives consume tags directly in the subsequent array rewrite.
				var lane = body.operandCount(row) > 0 && (switch body.valueType(body.operand(row, 0)) {
					case Array(EnumTag(_)): sym.hasFlag(IrSymbol.FLAG_ARRAY_STORAGE);
					default: false;
				});
				var expected = lane ? null : reads.signatureSymbol(sym, reader);
				if (needsArguments(row, 0, expected))
					adapt(block, row, 0, expected);
			case IrOpcode.CNativeCall:
				if (!hasTag(row, 0))
					return;
				var expected = reads.signatureSymbol(body.symbol(row), reader);
				if (needsArguments(row, 0, expected))
					adapt(block, row, 0, expected);
			case IrOpcode.MethodCall:
				if (!hasTag(row, 1))
					return;
				var expected = reads.methodArguments(body.valueType(body.operand(row, 0)), body.symbol(row).name,
					reader);
				if (needsArguments(row, 1, expected))
					adapt(block, row, 1, expected);
			case IrOpcode.CallClosure:
				if (!hasTag(row, 1))
					return;
				var expected = switch body.valueType(body.operand(row, 0)) {
					case Function(arguments, _): arguments;
					default: [];
				};
				if (needsArguments(row, 1, expected))
					adapt(block, row, 1, expected);
			case IrOpcode.FieldSet:
				var value = body.operand(row, 1), name = tagName(body.valueType(value));
				if (name != null
					&& isDyn(reads.fieldType(body.valueType(body.operand(row, 0)), body.symbol(row).name, reader)))
					boxOperand(block, row, 1, value, name);
			case IrOpcode.StructureSet:
				var value = body.operand(row, 1), name = tagName(body.valueType(value));
				if (name != null
					&& isDyn(reads.fieldType(body.valueType(body.operand(row, 0)),
					compiler.ir.passes.objects.IrStructureAccess.fieldName(body, row), reader)))
					boxOperand(block, row, 1, value, name);
			case IrOpcode.GlobalSet:
				var value = body.operand(row, 0), name = tagName(body.valueType(value));
				if (name != null && isDyn(reads.globalSymbol(body.symbol(row), reader)))
					boxOperand(block, row, 0, value, name);
			case IrOpcode.ArraySet:
				var value = body.operand(row, 2), name = tagName(body.valueType(value));
				if (name != null && isDyn(switch body.valueType(body.operand(row, 0)) {
					case Array(element): element;
					default: null;
				}))
					boxOperand(block, row, 2, value, name);
			default:
		}
	}

	function boxOperand(block:Int, row:Int, index:Int, value:IrValueId, name:String):Void {
		changed = true;
		if (edit)
			adaptOne(block, row, index, value, name);
	}
}

/**
 * Selects nominal scalar storage for the payload-free enums that can have it (`IrEnumTagStorage.eligible`), per function
 * (`IrFunctionPass`) on bodies. A function whose values, calls or type values involve such an enum becomes its body edited to carry
 * its tag, owned by the next stage, and the tags its rewrite lets escape where a `Dyn` is expected are boxed by the enum's adapter
 * (`IrBodyTagEscapes`). The rewrite reads, through the fact reader: which enums are eligible (`ELIGIBLE`), which callees are tag
 * equalities, native wrappers or Dynamic unboxes, and what the escapes read (`IrTagEscapeReader`); it asks for the adapters it
 * needs. The program's tables, the native wrappers, the adapters and the dropping of tag equalities nothing calls are the
 * whole-program steps around it.
 */
class IrEnumTagLoweringPass extends IrTagEscapeReader {
	public static inline final STAGE = "enum-tag-lowering";

	/** The tag equalities something calls, a session's walk (`IrTypeAwareWalk.referenced`). */
	@:processWide("a step's declaration, only ever read")
	public static final CALLED_EQUALITIES =
		new IrWalkKey<SymbolMap<Bool>>("called-tag-equalities",
		compiler.ir.reuse.IrResultCodec.symbolSet());

	// Facts, after the escapes' (`IrTagEscapeReader.FIRST_OWN`).
	static inline final ELIGIBLE = 7;
	static inline final TAG_EQUALITY = 8;
	static inline final WRAPPER = 9;
	static inline final UNBOX = 10;

	/**
	 * Whether any enum is eligible (1 or 0), by the empty key: a function transformed when none is reads only this. One transformed
	 * otherwise reads what it meets of each enum (`ELIGIBLE`), which moves when none is eligible any more.
	 */
	static inline final ANY_ELIGIBLE = 11;

	// Summary bits.

	/** An equality provider of two arguments, which may compare tags (`prepare`). */
	static inline final EQUALITY = 2;

	/** A function with an adapter's name or kind, which the adapters' naming reads (`IrEnumTagStorage.adapterNames`). */
	static inline final ADAPTER_NAMED = 4;

	/** A Dynamic unbox helper (`EnumDynamicUnbox`). */
	static inline final DYNAMIC_UNBOX = 8;

	final program:IrProgram;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;
	final builder:IrBodyBuilder;
	var names = new SymbolMap<Bool>();
	var dynamicUnboxes = new SymbolMap<IrType>();
	var tagEqualities = new SymbolMap<Bool>();
	var equalityIndices:Array<Int> = [];
	var nativeWrappers = new SymbolMap<String>();
	var generated:Array<IrFunction> = [];
	var input:Null<IrFunctionIndex> = null;
	var generatedByName = new SymbolMap<IrFunction>();
	var cachedRewrittenGenerated:Null<Array<IrFunction>> = null;
	var cachedWrapperRequired:Null<Array<String>> = null;
	var prepareCacheEntry:Null<compiler.ir.reuse.IrWarmRecords.IrEnumTagLoweringCache> = null;
	var currentRunNumber = 0;
	var currentRunSince = 0;
	var currentRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, index:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		currentRunNumber = run.number;
		currentRunSince = run.since;
		currentRunChanged = run.changed;
		prepare(functions, summaries, index);
		currentRunChanged = null;
	}

	var finishRunNumber = 0;
	var finishRunSince = 0;
	var finishRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;

	/** The output places `finish` changed since its last output, when it reused that output's layout (`finishChanged`). */
	var lastFinishChanged:Null<Array<Int>> = null;

	/** Whether `finish` keeps its output in the cache, so the next build's can tell what changed in it (`finishTracksOutput`). */
	var trackedOutput = false;

	override public function finishReadsOnly():Bool
		return true;

	override public function finishTracksOutput():Bool
		return trackedOutput;

	override public function finishChanged():Null<Array<Int>>
		return lastFinishChanged;

	override public function finishRun(functions:Array<IrFunction>,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Array<IrFunction> {
		finishRunNumber = run.number;
		finishRunSince = run.since;
		finishRunChanged = run.changed;
		var result = finish(functions);
		finishRunChanged = null;
		return result;
	}

	var prepareSummaries:Array<Int> = [];
	var prepareFunctions:Array<IrFunction> = [];
	var prepareObjectsIn:Array<IrObject> = [];
	var prepareStaticsIn:Array<IrStaticField> = [];
	var prepareInterfacesIn:Array<IrInterface> = [];
	var prepareEnumsIn:Array<IrEnum> = [];
	var prepareNativesIn:Array<IrNative> = [];
	var prepareCNativesIn:Array<IrCNative> = [];
	var preparedFromCache = false;

	@:processWide("an empty array, only ever read")
	static final NO_ENUMS:Array<String> = [];

	/** By type id, whether the type changes (1 or 0), -1 until asked; and the enums the type names, which a rewrite reads. */
	var changing:Array<Int> = [];

	final enumNames:Array<Null<Array<String>>> = [];

	public function new(program:IrProgram, stageMemos:Null<compiler.ir.reuse.IrStageMemos>, builder:IrBodyBuilder) {
		super(program, stageMemos, STAGE);
		this.program = program;
		this.stageMemos = stageMemos;
		this.builder = builder;
	}

	function eligible(name:String, ?current:IrFactReader):Bool {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(ELIGIBLE, name);
		var id = SymbolTable.known(name);
		return !id.isNone() && names.exists(id);
	}

	function changes(type:IrType, ?current:IrFactReader):Bool
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				eligible(name, current);
			case Array(inner), Iterator(inner), Nullable(inner):
				changes(inner, current);
			case Function(arguments, result):
				var changed = changes(result, current);
				for (argument in arguments)
					if (changes(argument, current)) {
						changed = true;
						break;
					}
				changed;
			default:
				false;
		};

	function mapped(type:IrType, ?current:IrFactReader):IrType
		return switch type {
			case Enum(nameSym) if (eligible(nameSym.name(), current)): var name = nameSym.name();
				EnumTag(SymbolTable.intern(name));
			case Nullable(Enum(nameSym)) if (eligible(nameSym.name(), current)): var name = nameSym.name();
				EnumTag(SymbolTable.intern(name));
			case Array(inner) if (changes(inner, current)):
				Array(mapped(inner, current));
			case Iterator(inner) if (changes(inner, current)):
				Iterator(mapped(inner, current));
			case Nullable(inner) if (changes(inner, current)):
				Nullable(mapped(inner, current));
			case Function(arguments, result) if (changes(type, current)):
				Function([for (argument in arguments) mapped(argument, current)], mapped(result, current));
			default:
				type;
		};

	static function addEnums(type:IrType, names:Array<String>):Void
		switch type {
			case Enum(nameSym): var name = nameSym.name();
				if (names.indexOf(name) < 0)
					names.push(name);
			case Array(inner), Iterator(inner), Nullable(inner):
				addEnums(inner, names);
			case Function(arguments, result):
				for (argument in arguments)
					addEnums(argument, names);
				addEnums(result, names);
			default:
		}

	/**
	 * Whether the type of id `id` changes, worked out once per type; while a function is rewritten the reader reads whether each enum
	 * the type names is eligible, every one, as any of them could make it change.
	 */
	function changesId(id:Int, ?current:IrFactReader):Bool {
		if (stageMemos == null) {
			if (id < changing.length) {
				var known = changing[id];
				if (known >= 0)
					return known == 1;
			}
			return changes(IrTypeIds.type(id));
		}
		var active = current != null ? current : reader;
		if (active != null && active.isRecording()) {
			var named = id < enumNames.length ? enumNames[id] : null;
			if (named != null) {
				for (name in named)
					active.read(ELIGIBLE, name);
			} else {
				var local:Array<String> = [];
				addEnums(IrTypeIds.type(id), local);
				for (name in local)
					active.read(ELIGIBLE, name);
			}
			if (id < changing.length) {
				var known = changing[id];
				if (known >= 0)
					return known == 1;
			}
			return changes(IrTypeIds.type(id));
		}
		if (active != null) {
			var named = id < enumNames.length ? enumNames[id] : null;
			if (named == null) {
				named = [];
				addEnums(IrTypeIds.type(id), named);
				while (enumNames.length <= id)
					enumNames.push(null);
				enumNames[id] = named;
			}
			for (name in named)
				active.read(ELIGIBLE, name);
		}
		var known = id < changing.length ? changing[id] : -1;
		if (known < 0) {
			known = changes(IrTypeIds.type(id)) ? 1 : 0;
			while (changing.length <= id)
				changing.push(-1);
			changing[id] = known;
		}
		return known == 1;
	}

	/** The id of the type of id `id` as the rewrite carries it; what it depends on was read by `changesId`. */
	function mappedId(id:Int, ?current:IrFactReader):Int {
		if (!changesId(id, current))
			return id;
		return IrTypeIds.id(mapped(IrTypeIds.type(id)));
	}

	function isTagEquality(sym:IrSymbol, ?current:IrFactReader):Bool {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(TAG_EQUALITY, sym.name);
		return tagEqualities.exists(sym.symbolId());
	}

	function wrapperOf(sym:IrSymbol, ?current:IrFactReader):Null<String> {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(WRAPPER, sym.name);
		return nativeWrappers.get(sym.symbolId());
	}

	function wrapperName(sym:IrSymbol, ?current:IrFactReader):String {
		var wrapper = wrapperOf(sym, current);
		if (wrapper == null)
			throw new InternalError('Native "${sym.name}" has no enum tag wrapper');
		return wrapper;
	}

	function unboxOf(sym:IrSymbol, ?current:IrFactReader):Null<IrType> {
		var active = current != null ? current : reader;
		if (active != null)
			active.read(UNBOX, sym.name);
		return dynamicUnboxes.get(sym.symbolId());
	}

	override public function summarize(fn:IrFunction):Int {
		var summary = IrEnumTagStorage.adapterNamed(fn) ? ADAPTER_NAMED : 0;
		switch fn.kind {
			case EnumDynamicUnbox(_):
				summary |= DYNAMIC_UNBOX;
			default:
		}
		switch fn.provides {
			case Serves(_, operation) if (fn.arguments.length == 2):
				var base = IrProviders.base(operation);
				if (base == compiler.core.Provides.ProviderOperation.Equals
					|| base == compiler.core.Provides.ProviderOperation.ReflectEquals)
					summary |= EQUALITY;
			default:
		}
		return summary;
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return preparedFromCache && !summariesChanged && !signaturesChanged;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, index:IrFunctionIndex):Void {
		input = index;
		preparedFromCache = false;
		prepareCacheEntry = null;
		var memos = stageMemos,
			cached = memos != null ? memos.enumTagLoweringCache.active(memos.checks) : null;
		if (cached != null && memos != null
			&& functions.length == cached.functionsIn.length
			&& summaries.length == cached.summariesIn.length
			&& IrDeclarationEquality.sameEnums(cached.enumsIn, program.enums)
			&& IrDeclarationEquality.sameStaticFields(cached.staticsIn, program.staticFields)
			&& IrDeclarationEquality.sameInterfaces(cached.interfacesIn, program.interfaces)
			&& IrDeclarationEquality.sameNatives(cached.nativesIn, program.natives)
			&& IrDeclarationEquality.sameCNatives(cached.cNativesIn, program.cNatives)
			&& IrDeclarationEquality.sameObjects(cached.objectsIn, program.objects)) {
			var ok = true, dirty:Null<Array<Int>> = null;
			var fastChanged = currentRunSince != 0 && cached.preparedRun == currentRunSince ? currentRunChanged : null;
			var scanCount = fastChanged != null ? fastChanged.length : functions.length;
			for (pos in 0...scanCount) {
				var i = fastChanged != null ? fastChanged[pos] : pos;
				var fn = functions[i], prev = cached.functionsIn[i];
				if (fn != prev) {
					if (fn.symbol.functionKey() != prev.symbol.functionKey()
						|| summaries[i] != cached.summariesIn[i]
						|| (summaries[i] & (EQUALITY | ADAPTER_NAMED | DYNAMIC_UNBOX)) != 0
						|| !compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
			}
			if (ok) {
				memos.enumTagLoweringCache.changeInPlace();
				if (dirty != null)
					for (idx in dirty)
						cached.functionsIn[idx] = functions[idx];
				cached.preparedRun = currentRunNumber;
				preparedFromCache = true;
				prepareCacheEntry = cached;
				names = cached.names.copy();
				dynamicUnboxes = cached.dynamicUnboxes.copy();
				tagEqualities = cached.tagEqualities.copy();
				equalityIndices = cached.equalityIndices;
				nativeWrappers = cached.nativeWrappers.copy();
				generated = cached.generated;
				generatedByName = cached.generatedByName;
				cachedRewrittenGenerated = cached.rewrittenGenerated;
				cachedWrapperRequired = cached.wrapperRequired;
				program.objects = cached.objectsOut;
				program.staticFields = cached.staticsOut;
				program.interfaces = cached.interfacesOut;
				program.enums = cached.enumsOut;
				changing = cached.changing.copy();
				setPreparedEscapes(cached.boxNames.copy(), cached.unboxNames.copy(),
					cached.adapterEnums.copy(), cached.tags,
					new IrTagEscapeSignatures(program, index, argumentsOf), index);
				return;
			}
		}
		if (memos != null && !memos.checks) {
			prepareObjectsIn = program.objects.copy();
			prepareStaticsIn = program.staticFields.copy();
			prepareInterfacesIn = program.interfaces.copy();
			prepareEnumsIn = program.enums.copy();
			prepareNativesIn = program.natives.copy();
			prepareCNativesIn = program.cNatives.copy();
			prepareFunctions = functions;
			prepareSummaries = summaries;
		}
		for (position in 0...functions.length) {
			var hasSummaries = summaries.length == functions.length;
			if (!hasSummaries || (summaries[position] & DYNAMIC_UNBOX) != 0)
				switch functions[position].kind {
					case EnumDynamicUnbox(type):
						dynamicUnboxes.set(functions[position].symbol.symbolId(), type);
					default:
				}
		}
		names = new SymbolMap<Bool>();
		for (entry in program.enums)
			if (IrEnumTagStorage.eligible(entry))
				names.set(SymbolTable.intern(entry.name), true);
		if (names.isEmpty())
			return;
		// Payload-free enums cannot override equality. Their synthesized calls are
		// scalar comparisons even with source inlining disabled.
		equalityIndices = [];
		for (position in 0...functions.length)
			if (summaries[position] & EQUALITY != 0) {
				var fn = functions[position];
				switch mapped(fn.arguments[0].type) {
					case EnumTag(nameSym): var name = nameSym.name();
						if (IrVerifier.sameType(mapped(fn.arguments[1].type), EnumTag(SymbolTable.intern(name)))) {
							tagEqualities.set(fn.symbol.symbolId(), true);
							equalityIndices.push(position);
						}
					default:
				}
			}
		for (native in program.natives)
			nativeWrapper(native.name, native.arguments, native.result, false);
		for (native in program.cNatives)
			nativeWrapper(native.name, native.arguments, native.result, true);
		generatedByName = new SymbolMap<IrFunction>();
		for (fn in generated)
			generatedByName.set(fn.symbol.symbolId(), fn);
		// A declaration with no type to change is kept as it is, so what compares the tables compares it by identity.
		var nextObjects:Null<Array<IrObject>> = null;
		for (i in 0...program.objects.length) {
			var object = program.objects[i], dirty = false;
			for (field in object.fields)
				if (changes(IrTypeTools.valueType(field.type))) {
					dirty = true;
					break;
				}
			if (dirty) {
				if (nextObjects == null)
					nextObjects = program.objects.copy();
				nextObjects[i] = IrObjectTools.withFields(object, [for (field in object.fields)
					{
						name: field.name,
						type: mapped(field.type),
						nativeLayout: field.nativeLayout
					}]);
			}
		}
		if (nextObjects != null)
			program.objects = nextObjects;
		var nextStatics:Null<Array<IrStaticField>> = null;
		for (i in 0...program.staticFields.length) {
			var field = program.staticFields[i], valueType = IrTypeTools.valueType(field.type);
			if (changes(valueType)) {
				if (nextStatics == null)
					nextStatics = program.staticFields.copy();
				nextStatics[i] = {name: field.name, type: mapped(valueType)};
			}
		}
		if (nextStatics != null)
			program.staticFields = nextStatics;
		var nextInterfaces:Null<Array<IrInterface>> = null;
		for (i in 0...program.interfaces.length) {
			var entry = program.interfaces[i], dirty = false;
			for (method in entry.methods) {
				if (changes(method.result)) {
					dirty = true;
					break;
				}
				for (argument in method.arguments)
					if (changes(argument)) {
						dirty = true;
						break;
					}
				if (dirty)
					break;
			}
			if (dirty) {
				if (nextInterfaces == null)
					nextInterfaces = program.interfaces.copy();
				nextInterfaces[i] = {
					name: entry.name,
					bases: entry.bases,
					methods: [for (method in entry.methods)
						{
							name: method.name,
							arguments: [for (argument in method.arguments) mapped(argument)],
							result: mapped(method.result)
						}]
				};
			}
		}
		if (nextInterfaces != null)
			program.interfaces = nextInterfaces;
		var nextEnums:Null<Array<IrEnum>> = null;
		for (i in 0...program.enums.length) {
			var entry = program.enums[i], dirty = false;
			for (constructor in entry.cases) {
				for (parameter in constructor.params)
					if (changes(parameter)) {
						dirty = true;
						break;
					}
				if (dirty)
					break;
			}
			if (dirty) {
				if (nextEnums == null)
					nextEnums = program.enums.copy();
				nextEnums[i] = {
					name: entry.name,
					isRecursive: entry.isRecursive,
					inlineStorage: entry.inlineStorage,
					declaration: entry.declaration,
					cases: [for (constructor in entry.cases)
						{
							name: constructor.name, params: [for (parameter in constructor.params) mapped(parameter)]
						}]
				};
			}
		}
		if (nextEnums != null)
			program.enums = nextEnums;
		// What the escapes read: the program's tables as lowered, and the functions' signatures as their rewrite makes them.
		var view = new IrProgram(program.entryPoint);
		view.enums = program.enums;
		// Only a function with an adapter's name or kind bears on the adapters' names; the wrappers have neither.
		view.functions =
			[for (position in 0...functions.length) if (summaries[position] & ADAPTER_NAMED != 0) functions[position]];
		var tables = new IrTagEscapeSignatures(program, index, argumentsOf);
		if (stageMemos == null) {
			tables.enableConcurrent();
			var total = IrTypeIds.given();
			changing.resize(total);
			for (id in 0...total)
				changing[id] = changes(IrTypeIds.type(id)) ? 1 : 0;
		}
		prepareEscapes(IrEnumTagStorage.adapterNames(view), functions, tables, index, stageMemos == null);
	}

	function argumentsOf(nameId:SymbolId):Null<Array<IrType>> {
		var made = generatedByName.get(nameId);
		if (made != null)
			return [for (argument in made.arguments) argument.type];
		var functions = input, fn = functions == null ? null : functions.findSymbol(IrSymbol.ofSymbol(nameId));
		return fn == null ? null : [for (argument in fn.arguments) mapped(argument.type)];
	}

	function nativeWrapper(name:String, arguments:Array<IrType>, result:IrType, cNative:Bool):Void {
		function directTag(type:IrType):Bool
			return switch mapped(type) {
				case EnumTag(_): true;
				default: false;
			};
		if (!arguments.any(directTag) && !directTag(result))
			return;
		var wrapper = "$enum-tag:native:" + name,
			b = new IrBuilder(),
			converted:Array<IrValue> = [];
		for (index in 0...arguments.length) {
			var logical = arguments[index],
				physical = mapped(logical),
				value = b.argument('argument$index', physical);
			converted.push(switch physical {
				case EnumTag(enumNameSym): var enumName = enumNameSym.name();
					b.safeCast(b.call(IrEnumTagStorage.boxName(enumName), [value], Dyn), logical);
				default: value;
			});
		}
		var called = cNative ? b.cNativeCall(name, converted, result) : b.call(name, converted, result);
		var returned = switch mapped(result) {
			case EnumTag(enumNameSym): var enumName = enumNameSym.name();
				b.call(IrEnumTagStorage.unboxName(enumName), [b.toDyn(called)], mapped(result));
			default: called;
		};
		b.returnValue(returned);
		generated.push(b.finish(wrapper, mapped(result), GeneratedHelper));
		nativeWrappers.set(SymbolTable.intern(name), wrapper);
	}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case ELIGIBLE:
				var id = SymbolTable.known(key);
				!id.isNone() && names.exists(id) ? 1 : 0;
			case ANY_ELIGIBLE: !names.isEmpty() ? 1 : 0;
			case TAG_EQUALITY:
				var id = SymbolTable.known(key);
				!id.isNone() && tagEqualities.exists(id) ? 1 : 0;
			case WRAPPER:
				var id = SymbolTable.known(key);
				!id.isNone() && nativeWrappers.exists(id) ? 1 : 0;
			case UNBOX:
				var id = SymbolTable.known(key);
				!id.isNone() && dynamicUnboxes.exists(id) ? 1 : 0;
			default: super.fact(kind, key);
		};

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function prepareParallel():Void {
		super.prepareParallel();
		if (names.isEmpty())
			return;
		var total = IrTypeIds.given();
		if (changing.length < total)
			changing.resize(total);
		if (enumNames.length < total)
			enumNames.resize(total);
		for (id in 0...total) {
			var existing = enumNames[id], list:Array<String>;
			if (existing == null) {
				var found:Array<String> = [];
				addEnums(IrTypeIds.type(id), found);
				list = found.length == 0 ? NO_ENUMS : found;
				enumNames[id] = list;
			} else
				list = existing;
			var doesChange = false;
			for (name in list) {
				var symId = SymbolTable.known(name);
				if (!symId.isNone() && names.exists(symId)) {
					doesChange = true;
					break;
				}
			}
			changing[id] = doesChange ? 1 : 0;
		}
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (names.isEmpty()) {
			reader.read(ANY_ELIGIBLE, "");
			return fn;
		}
		var body = lower(fn, reader), result = fn;
		if (body != null) {
			new IrBodyTagEscapes(this, reader).rewrite(body, true);
			result = IrFunction.ofOwnedBody(body);
		}
		return result;
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		lastFinishChanged = null;
		trackedOutput = false;
		if (names.isEmpty())
			return functions;
		var rewrittenWrappers = cachedRewrittenGenerated;
		var wrapperReq = cachedWrapperRequired;
		if (rewrittenWrappers == null || wrapperReq == null) {
			var reqBefore = required.copy();
			rewrittenWrappers = [for (wrapper in generated) {
				var out = rewriteEscapes(wrapper, builder);
				if (stageMemos != null)
					out.freeze(builder);
				out;
			}];
			wrapperReq = [for (id in required.keys()) if (!reqBefore.exists(id)) id.name()];
		} else {
			for (name in wrapperReq)
				required.set(SymbolTable.intern(name), true);
		}
		var memos = stageMemos,
			cache = prepareCacheEntry,
			reqNames = tags && !required.isEmpty() ? [for (id in required.keys()) id.name()] : [];
		if (reqNames.length > 1)
			std.Comparison.sort(reqNames);
		if (preparedFromCache && cache != null && memos != null && !memos.checks) {
			var prevIn = cache.finishBaselineIn,
				prevOut = cache.finishResultOut,
				outIndexOfIn = cache.finishOutIndexOfIn,
				eqNames = cache.finishEqualityNames;
			if (prevIn != null && prevOut != null && outIndexOfIn != null
				&& prevIn.length == functions.length
				&& IrDeclarationEquality.sameStringArrays(reqNames, cache.finishRequiredNames)) {
				var ok = true, dirty:Null<Array<Int>> = null;
				// Told what changed since the run that left `prevIn`, only those places differ.
				var fastChanged = (cache.finishedRun != 0
					&& cache.finishedRun == finishRunSince) ? finishRunChanged : null;
				var scanCount = fastChanged != null ? fastChanged.length : functions.length;
				for (pos in 0...scanCount) {
					var i = fastChanged != null ? fastChanged[pos] : pos;
					var fn = functions[i], prev = prevIn[i];
					if (fn != prev) {
						if (fn.symbol.functionKey() != prev.symbol.functionKey()
							|| !compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)
							|| (eqNames != null && (eqNames.exists(fn.symbol.symbolId())
							|| !compiler.ir.analysis.IrTypeAwareWalk.sameTargetReferences(fn, prev, eqNames)))) {
							ok = false;
							break;
						}
						if (dirty == null)
							dirty = [];
						dirty.push(i);
					}
				}
				if (ok) {
					var db = memos.database;
					var adapterSlots = cache.finishAdapterSlots;
					if (adapterSlots != null && adapterSlots.length > 0) {
						var derivedKind = memos.sharedStage("ir-derived", true).functions;
						for (slot in adapterSlots)
							derivedKind.hold(db, slot);
					}
					if (tags && reqNames.length > 0) {
						memos.stageFacts.markStageLive(db, STAGE + ":helpers");
						IrEnumTagLowering.ensureExactTypeNative(program);
					}
					// The cache keeps its own output: the stages after this one may edit the array they are given in place.
					var outDirty:Array<Int> = [];
					if (dirty != null)
						for (idx in dirty) {
							var fn = functions[idx];
							prevIn[idx] = fn;
							var outPos = outIndexOfIn[idx];
							if (outPos >= 0) {
								prevOut[outPos] = fn;
								outDirty.push(outPos);
							}
						}
					cache.finishedRun = finishRunNumber;
					lastFinishChanged = outDirty;
					trackedOutput = true;
					memos.borrowedBaseline = prevOut;
					program.functions = prevOut;
					return prevOut;
				}
			}
		}
		var kept:Null<SymbolMap<Bool>> = null,
			equalityIds:Null<SymbolMap<Bool>> = null,
			result = functions;
		if (!tagEqualities.isEmpty()) {
			// A tag equality nothing calls goes: its callers compare tags. The wrappers are made each build, so what they call is
			// a root, as are the entry, the methods and what natives depend on.
			var equalities = new SymbolMap<IrFunction>(),
				eqIds = new SymbolMap<Bool>(),
				roots:Array<String> = [],
				scratch = IrEdges.scratch();
			for (pos in equalityIndices) {
				var fn = functions[pos],
					id = fn.symbol.symbolId();
				if (tagEqualities.exists(id)) {
					equalities.set(id, fn);
					eqIds.set(id, true);
				}
			}
			equalityIds = eqIds;
			function root(name:String):Void {
				var id = SymbolTable.known(name);
				if (!id.isNone() && equalities.exists(id))
					roots.push(name);
			}
			root(program.entryPoint);
			for (fn in generated) {
				if (fn.retention != Reachable)
					root(fn.name);
				var edges = IrEdges.ofTypes(fn, scratch);
				for (index in 0...edges.length)
					if (IrEdges.references(edges.at(index)))
						root(IrEdges.nameOf(edges.at(index)));
			}
			for (object in program.objects)
				for (method in object.methods)
					root(method.functionName.name);
			for (native in program.natives)
				if (native.generatedFunctionDependencies != null)
					for (name in native.generatedFunctionDependencies)
						root(name);
			var keptMap = compiler.ir.analysis.IrTypeAwareWalk.referenced(CALLED_EQUALITIES, program, functions,
				equalities, roots, false, memos);
			kept = keptMap;
			var dropped = false;
			for (fn in equalities)
				if (!keptMap.exists(fn.symbol.symbolId())) {
					dropped = true;
					break;
				}
			if (dropped)
				result =
					[for (fn in functions) if (!equalities.exists(fn.symbol.symbolId())
					|| keptMap.exists(fn.symbol.symbolId())) fn];
		}
		var canCache = memos != null && !memos.checks && (preparedFromCache || prepareFunctions.length > 0),
			baselineIn = canCache ? functions.copy() : null,
			outIndexOfIn:Null<Array<Int>> = null;
		if (canCache) {
			outIndexOfIn = [];
			outIndexOfIn.resize(functions.length);
			var eqIds = equalityIds, keptMap = kept, pos = 0;
			for (i in 0...functions.length) {
				var fn = functions[i],
					id = fn.symbol.symbolId();
				if (eqIds != null && eqIds.exists(id) && keptMap != null
					&& !keptMap.exists(id))
					outIndexOfIn[i] = -1;
				else
					outIndexOfIn[i] = pos++;
			}
		}
		// The wrappers are made each build: their escapes are finished here, as a rewritten function's are in its transform.
		// Copy before `addAdapters` when `result` is still the caller's `functions` array (which may be a borrowed baseline).
		program.functions = rewrittenWrappers.length > 0 ? result.concat(rewrittenWrappers)
			: (result == functions && tags && !required.isEmpty() ? result.copy() : result);
		var adaptersStart = program.functions.length;
		// The adapters are looked up in the stage's input: the rewrite renames nothing, the equalities it drops and the wrappers
		// are no adapters, and what `addAdapters` adds it indexes.
		if (tags && !required.isEmpty())
			IrEnumTagLowering.addAdapters(program, required,
				input ?? new IrFunctionIndex(STAGE, program.functions), boxNames, unboxNames,
				memos == null ? null : new compiler.ir.pipeline.IrDerivedHelpers(STAGE, memos, builder));
		if (canCache && memos != null) {
			var adapterSlots:Array<Int> = [];
			if (program.functions.length > adaptersStart) {
				var derivedQueries = memos.sharedStage("ir-derived", true),
					derivedKind = derivedQueries.functions;
				for (i in adaptersStart...program.functions.length) {
					var slot = derivedKind.slotOf(derivedQueries.sharedKey(STAGE,
						program.functions[i].symbol.functionKey()));
					if (slot >= 0)
						adapterSlots.push(slot);
				}
			}
			var equalityNames = equalityIds == null ? null : equalityIds.copy();
			var entry = cache;
			if (!preparedFromCache) {
				entry = {
					preparedRun: currentRunNumber,
					objectsIn: prepareObjectsIn,
					staticsIn: prepareStaticsIn,
					interfacesIn: prepareInterfacesIn,
					enumsIn: prepareEnumsIn,
					nativesIn: prepareNativesIn,
					cNativesIn: prepareCNativesIn,
					functionsIn: prepareFunctions.copy(),
					summariesIn: prepareSummaries.copy(),
					names: names.copy(),
					dynamicUnboxes: dynamicUnboxes.copy(),
					tagEqualities: tagEqualities.copy(),
					equalityIndices: equalityIndices,
					nativeWrappers: nativeWrappers.copy(),
					generated: generated,
					generatedByName: generatedByName,
					rewrittenGenerated: rewrittenWrappers,
					wrapperRequired: wrapperReq,
					objectsOut: program.objects,
					staticsOut: program.staticFields,
					interfacesOut: program.interfaces,
					enumsOut: program.enums,
					boxNames: boxNames.copy(),
					unboxNames: unboxNames.copy(),
					adapterEnums: adapterEnums.copy(),
					tags: tags,
					changing: changing.copy(),
					finishKeptEqualities: kept,
					finishEqualityNames: equalityNames,
					finishRequiredNames: reqNames,
					finishBaselineIn: baselineIn,
					finishedRun: finishRunNumber,
					finishResultOut: program.functions.copy(),
					finishOutIndexOfIn: outIndexOfIn,
					finishAdapterSlots: adapterSlots,
					finishHasNative: tags && reqNames.length > 0,
					finishNativesOut: null
				};
				memos.enumTagLoweringCache.set(entry);
				trackedOutput = true;
			} else if (entry != null) {
				entry.finishKeptEqualities = kept;
				entry.finishEqualityNames = equalityNames;
				entry.finishRequiredNames = reqNames;
				entry.finishBaselineIn = baselineIn;
				entry.finishedRun = finishRunNumber;
				entry.finishResultOut = program.functions.copy();
				entry.finishOutIndexOfIn = outIndexOfIn;
				entry.finishAdapterSlots = adapterSlots;
				entry.finishHasNative = tags && reqNames.length > 0;
				trackedOutput = true;
			}
		}
		return program.functions;
	}

	/**
	 * Whether the rewrite changes `body`: an argument, binding, output or the result whose type changes, or a call or type value it
	 * redirects. Valid SSA uses have the type of their definition, so the outputs and arguments cover every value an operand can be.
	 */
	function functionChanges(body:IrBody, ?current:IrFactReader):Bool {
		if (changesId(body.result, current))
			return true;
		for (index in 0...body.argumentCount())
			if (changesId(body.valueTypeId(body.argument(index)), current))
				return true;
		for (index in 0...body.bindingCount())
			if (changesId(body.valueTypeId(body.bindingValue(index)), current))
				return true;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists() && changesId(body.valueTypeId(output), current))
					return true;
				switch body.opcode(row) {
					case IrOpcode.Call:
						var sym = body.symbol(row);
						if (isTagEquality(sym, current) || wrapperOf(sym, current) != null)
							return true;
					case IrOpcode.CNativeCall:
						if (wrapperOf(body.symbol(row), current) != null)
							return true;
					case IrOpcode.TypeValue:
						switch body.typeOperand(row) {
							case Enum(_):
							default:
								if (changesId(body.aux(row), current))
									return true;
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/**
	 * `fn`'s body with its eligible enums carried as tags, edited in place when no cache holds it, else on a copy; null when none of
	 * its values, calls or type values involves one. The rows are rewritten while the values have their own types, then the types
	 * change: a tag equality call becomes an `Equal` of the tags, an `Equal` of two tags' indices compares the tags (and an index
	 * nothing else reads goes), a native with a wrapper is called through it, a Dynamic unbox to a tag calls the tag's unbox adapter.
	 */
	function lower(fn:IrFunction, ?current:IrFactReader):Null<IrBody> {
		var source = fn.encodedBody();
		if (!functionChanges(source, current))
			return null;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, workerBuilder),
			body = edit.acquire(workerBuilder);
		// The tag each index of a tag is read from, by the index's value id.
		var indexTags:Map<Int, IrValueId> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.EnumIndex) {
					var tag = body.operand(row, 0);
					switch mapped(body.valueType(tag), current) {
						case EnumTag(_): indexTags.set(body.output(row), tag);
						default:
					}
				}
				row = body.nextRow(row);
			}
		}
		var replacedIndices:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						var sym = body.symbol(row);
						if (isTagEquality(sym, current))
							body.setOperation(row, IrOpcode.Equal, 0);
						else if (wrapperOf(sym, current) != null)
							body.setOperation(row, IrOpcode.Call, IrSymbol.of(wrapperName(sym, current)).id);
						else {
							var unboxed = unboxOf(sym, current), output = body.output(row);
							if (unboxed != null)
								switch mapped(body.valueType(output), current) {
									case EnumTag(enumNameSym): var enumName = enumNameSym.name();
										if (!IrVerifier.sameType(unboxed, body.valueType(output)))
											throw new InternalError("Malformed enum unbox signature");
										body.setOperation(row, IrOpcode.Call,
											IrSymbol.of(IrEnumTagStorage.unboxName(enumName)).id);
									default:
								}
						}
					case IrOpcode.CNativeCall:
						var sym = body.symbol(row);
						if (wrapperOf(sym, current) != null)
							body.setOperation(row, IrOpcode.Call, IrSymbol.of(wrapperName(sym, current)).id);
					case IrOpcode.Equal:
						var left = body.operand(row, 0),
							right = body.operand(row, 1),
							leftTag = indexTags.get(left),
							rightTag = indexTags.get(right);
						if (leftTag != null && rightTag != null
							&& IrVerifier.sameType(mapped(body.valueType(leftTag), current),
							mapped(body.valueType(rightTag), current))) {
							body.setOperand(row, 0, leftTag);
							body.setOperand(row, 1, rightTag);
							replacedIndices.set(left, true);
							replacedIndices.set(right, true);
						}
					case IrOpcode.TypeValue:
						// A bare enum descriptor describes its nominal box, not its private scalar carrier.
						switch body.typeOperand(row) {
							case Enum(_):
							default:
								var id = body.aux(row), lowered = mappedId(id, current);
								if (lowered != id)
									body.setAux(row, lowered);
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (!Maps.isEmpty(replacedIndices))
			removeUnreadIndices(body, replacedIndices);
		for (value in 0...body.valueLimit()) {
			var id = IrValueId.of(value);
			if (!body.hasValue(id))
				continue;
			var type = body.valueTypeId(id), lowered = mappedId(type, current);
			if (lowered != type)
				body.setValueType(id, lowered);
		}
		var result = mappedId(body.result, current);
		if (result != body.result)
			body.setResult(result);
		if (!edit.hasEdits()) {
			edit.discard();
			return null;
		}
		return edit.take();
	}

	/** Removes the `EnumIndex` rows of the indices in `replaced` that nothing reads any more. */
	static function removeUnreadIndices(body:IrBody, replaced:Map<Int, Bool>):Void {
		var read:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row))
					read.set(body.operand(row, index), true);
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			read.set(body.bindingValue(index), true);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), output = body.output(row);
				if (body.opcode(row) == IrOpcode.EnumIndex && replaced.exists(output) && !read.exists(output))
					body.removeRow(block, row);
				row = next;
			}
		}
	}
}
