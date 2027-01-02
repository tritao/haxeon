package compiler.ir.passes.enums;

import compiler.core.ColdIntPool;
import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkMemo;
import compiler.ir.reuse.IrSummaryItems;
import compiler.ir.reuse.IrStepKey;
import compiler.ir.reuse.IrStepKey.IrWalkKey;

/**
 * Project an unobserved nominal tag to its integer ABI, including ordinary integer arrays. On IR bodies
 * (docs/design/IR_CORE_COLUMNS.md, migration), in release builds, per function (`IrFunctionPass`).
 *
 * The whole-program step chooses the closed tags: the payload-free enums no escape reaches (`IrEnumEscapeReach`), from what each
 * function lets escape (`IrTagEscapeRecord`), a step of the session's database in a session (`CHOICE`). The rewrite of a function reads, for
 * each tag its types name, whether it is closed (`CLOSED`); a function that changes becomes its edited body, owned by the next
 * stage. The program's tables are projected after the functions (`projected`).
 */
class IrClosedEnumTagAbi extends IrFunctionPass {
	/** What each function lets escape (`IrTagEscapeRecord`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final ESCAPES = new compiler.ir
		.reuse.IrContributionKey<IrTagEscapeRecord>("ir-tag-escapes", IrTagEscapeRecord.same,
		IrTagEscapeRecord.write, IrTagEscapeRecord.readStored);

	/** The escape reach of the closed tags' choice, a session's walk (`IrEnumEscapeReach.collectWalked`). */
	@:processWide("a step's declaration, only ever read")
	public static final REACH =
		new IrWalkKey<compiler.ir.analysis.IrEnumEscapeReach.IrEscapeResults>("closed-tag-reach",
		IrEnumEscapeReach.escapeResultsCodec(), false);

	/** The closed tags, a session's step whose summary of a function is what it lets escape (`IrTagEscapeRecord`). */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE =
		IrStepKey.withValues("closed-tag-choice", IrTagEscapeRecord.same, ESCAPES,
		compiler.ir.reuse.IrResultCodec.nameSet(), IrTagEscapeRecord.inert,
		ReadsProviders, IgnoresInertMethods, compiler.ir.analysis.IrEnumEscapeReach.inertMethodSignature);

	/** The fact of an enum tag: 1 when it is closed. */
	static inline final CLOSED = 0;

	/** Whether any tag is closed (1 or 0), by the empty key: a rewrite that finds none reads only this. */
	static inline final ANY_CLOSED = 1;

	@:processWide("an empty array, only ever read")
	static final NO_TAGS:Array<String> = [];

	final program:IrProgram;
	final reflectableObjects:Null<Array<String>>;
	final builder:IrBodyBuilder;
	final stageMemos:Null<IrStageMemos>;
	var closed:Map<String, Bool> = [];
	var keptChoice = false;
	var closedSource:Null<Map<String, Bool>> = null;

	/** By type id: 1 when the type changes, 0 when not, -1 when not yet known. */
	final changing:Array<Int> = [];

	/** By type id: the tags the type names where the projection looks (`changes`), or null when not yet known. */
	final tagNames:Array<Null<Array<String>>> = [];

	/** The reader of the function being rewritten; null in the whole-program step, which reads the tables directly. */
	var reader:Null<IrFactReader> = null;

	/** The program with the closed tags projected, once the run is finished: the program itself when no tag is closed. */
	public var projected(default, null):Null<IrProgram> = null;

	public function new(program:IrProgram, reflectableObjects:Null<Array<String>>, builder:IrBodyBuilder,
			stageMemos:Null<IrStageMemos>) {
		this.program = program;
		this.reflectableObjects = reflectableObjects;
		this.builder = builder;
		this.stageMemos = stageMemos;
	}

	/**
	 * `program` with the closed tags projected, read from the functions' bodies, without a memo.
	 */
	public static function run(program:IrProgram, ?reflectableObjects:Array<String>, ?scratch:IrPassScratch):IrProgram {
		var pass = new IrClosedEnumTagAbi(program, reflectableObjects,
			scratch == null ? new IrBodyBuilder() : scratch.bodyBuilder, null);
		IrFunctionStages.apply("closed-enum-tag-abi", pass, program.functions);
		return pass.result();
	}

	/** The projected program (`projected`) of a finished run. */
	public function result():IrProgram {
		var made = projected;
		if (made == null)
			throw new InternalError("The closed enum tag ABI has not finished");
		return made;
	}

	function changes(type:IrType):Bool
		return switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				closed.exists(name);
			case Array(inner), Iterator(inner), Nullable(inner): changes(inner);
			case Function(args, result): args.any(changes) || changes(result);
			default: false;
		};

	static function addTags(type:IrType, names:Array<String>):Void
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				if (names.indexOf(name) < 0)
					names.push(name);
			case Array(inner), Iterator(inner), Nullable(inner):
				addTags(inner, names);
			case Function(args, result):
				for (arg in args)
					addTags(arg, names);
				addTags(result, names);
			default:
		}

	/** Whether the type of id `id` changes; while a function is rewritten, the reader reads the facts of the tags it names. */
	function changesId(id:Int, ?current:IrFactReader):Bool {
		var memos = stageMemos;
		if (memos == null) {
			if (id < changing.length) {
				var known = changing[id];
				if (known >= 0)
					return known == 1;
			}
			return changes(IrTypeIds.type(id));
		}
		var tNames = memos.closedTagNames;
		if (current != null && current.isRecording()) {
			var names = id < tNames.length ? tNames[id] : null;
			if (names != null) {
				for (name in names)
					current.read(CLOSED, name);
			} else {
				var local:Array<String> = [];
				addTags(IrTypeIds.type(id), local);
				for (name in local)
					current.read(CLOSED, name);
			}
			var cArr = (closedSource != null
				&& memos.closedChangingFor == closedSource) ? memos.closedChanging : changing;
			if (id < cArr.length) {
				var known = cArr[id];
				if (known >= 0)
					return known == 1;
			}
			return changes(IrTypeIds.type(id));
		}
		if (current != null) {
			var names = id < tNames.length ? tNames[id] : null;
			if (names == null) {
				names = [];
				addTags(IrTypeIds.type(id), names);
				if (id >= tNames.length) {
					var from = tNames.length, target = IrTypeIds.given();
					if (target <= id)
						target = id + 1 + (id >> 1);
					tNames.resize(target);
					for (i in from...target)
						tNames[i] = null;
				}
				tNames[id] = names;
			}
			for (name in names)
				current.read(CLOSED, name);
		}
		var cArr:Array<Int>;
		if (closedSource != null) {
			if (memos.closedChangingFor != closedSource) {
				memos.closedChangingFor = closedSource;
				memos.closedChanging.truncate(0);
			}
			cArr = memos.closedChanging;
		} else {
			cArr = changing;
		}
		var known = id < cArr.length ? cArr[id] : -1;
		if (known < 0) {
			known = changes(IrTypeIds.type(id)) ? 1 : 0;
			if (id >= cArr.length) {
				var from = cArr.length, target = IrTypeIds.given();
				if (target <= id)
					target = id + 1 + (id >> 1);
				cArr.resize(target);
				for (i in from...target)
					cArr[i] = -1;
			}
			cArr[id] = known;
		}
		return known == 1;
	}

	function isClosed(name:String, ?current:IrFactReader):Bool {
		if (current != null)
			current.read(CLOSED, name);
		return closed.exists(name);
	}

	function physical(type:IrType):IrType
		return switch type {
			case EnumTag(nameSym) if (closed.exists(nameSym.name())): I32;
			case Array(inner) if (changes(inner)): Array(physical(inner));
			case Iterator(inner) if (changes(inner)): Iterator(physical(inner));
			case Nullable(inner) if (changes(inner)): Nullable(physical(inner));
			case Function(args, result) if (changes(type)): Function([for (arg in args) physical(arg)],
				physical(result));
			default: type;
		};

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
				if (body.opcode(row) == IrOpcode.TypeValue && changesId(body.aux(row), current))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var known = closedSource;
		var sameC = stage.sameExtra(known);
		return known != null && sameC;
	}

	/**
	 * Chooses the closed tags: the payload-free enums that nothing lets escape. In a session the choice is the session's step
	 * `CHOICE`, kept while the program's tables and declarations and what each function lets escape are the same.
	 */
	/** The run `prepareRun` was told of, while it prepares: the choice's walk then settles the positions that changed alone. */
	var stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var known = stageMemos;
		if (known == null) {
			closed = choose(functions, names, null);
			if (!Maps.isEmpty(closed)) {
				var total = IrTypeIds.given();
				changing.resize(total);
				for (id in 0...total)
					changing[id] = changes(IrTypeIds.type(id)) ? 1 : 0;
			}
			return;
		}
		var reflectables = reflectableObjects, reflectableJoined:String;
		if (reflectables == null || reflectables.length == 0)
			reflectableJoined = "";
		else if (!known.checks && known.lastClosedReflectable != null
			&& compiler.ir.IrDeclarationEquality.sameStringArrays(known.lastClosedReflectable, reflectables))
			reflectableJoined = known.lastClosedReflectableJoined;
		else {
			reflectableJoined = reflectables.join(",");
			if (!known.checks) {
				known.lastClosedReflectable = reflectables.copy();
				known.lastClosedReflectableJoined = reflectableJoined;
			}
		}
		var given = [
			program.entryPoint,
			IrObjectReflection.usedByProgram(program) ? "reflection" : "",
			reflectableJoined
		],
			memo = CHOICE.of(known),
			records = ESCAPES.of(known),
			kept = memo.kept(known.database, program, functions, given, [],
				fn -> records.made(fn, fn -> IrTagEscapeRecord.of(fn, builder)), stageRun);
		if (kept != null) {
			keptChoice = true;
			closed = kept;
			closedSource = kept;
			if (known.checks && !sameNames(choose(functions, names, null), closed))
				throw new InternalError('--check-reuse: the closed enum tag ABI reused a choice that differs from choosing now');
			return;
		}
		memo.begin(known.database);
		closed = choose(functions, names, memo);
		var saved = closed.copy();
		memo.end(known.database, saved);
		closedSource = saved;
	}

	static function sameNames(left:Map<String, Bool>, right:Map<String, Bool>):Bool {
		for (name in left.keys())
			if (!right.exists(name))
				return false;
		for (name in right.keys())
			if (!left.exists(name))
				return false;
		return true;
	}

	/** The closed tags of the program of `functions`, reading what each lets escape through `memo` in a session. */
	function choose(functions:Array<IrFunction>, names:IrFunctionIndex,
			memo:Null<IrWalkMemo<IrTagEscapeRecord, Map<String, Bool>>>):Map<String, Bool> {
		var closed = [for (e in program.enums) if (IrEnumTagStorage.eligible(e)) e.name => true];
		if (Maps.isEmpty(closed))
			return closed;
		var natives = [for (n in program.natives) n.name => n];
		var roots:Array<Int> = [], rooted:Array<Bool> = [];
		function escape(type:IrType):Void
			roots.push(IrTypeIds.id(type));
		// The records' types are named by id, each a root once.
		function escapeId(id:Int):Void {
			while (rooted.length <= id)
				rooted.push(false);
			if (!rooted[id]) {
				rooted[id] = true;
				roots.push(id);
			}
		}

		for (n in program.cNatives) {
			for (a in n.arguments)
				IrEnumEscapeReach.addNativeRoot(roots, a);
			IrEnumEscapeReach.addNativeRoot(roots, n.result);
		}
		for (n in program.natives)
			if (!IrArrayRuntimeNatives.isStorage(n.name)) {
				for (a in n.arguments)
					IrEnumEscapeReach.addNativeRoot(roots, a);
				IrEnumEscapeReach.addNativeRoot(roots, n.result);
			}
		// The closures and map stores the reach follows are the records', so it reads no function itself.
		var reach = new IrEnumEscapeReach(program, _ -> false);
		if (memo == null) {
			var dynParams:Map<String, Array<Bool>> = [];
			for (fn in functions) {
				var mask:Null<Array<Bool>> = null;
				for (index in 0...fn.arguments.length)
					switch fn.arguments[index].type {
						case Dyn:
							if (mask == null)
								mask = [for (_ in 0...fn.arguments.length) false];
							mask[index] = true;
						default:
					}
				if (mask != null)
					dynParams.set(fn.name, mask);
			}
			var count = functions.length,
				threads = count >= 64 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1,
				workers:Array<IrClosedTagWorker> = [for (_ in 0...threads) new IrClosedTagWorker()];
			if (threads > 1) {
				var lock = new std.thread.Mutex(), nextWorker = 0;
				compiler.core.Parallel.forEachWith(count, threads, () -> {
					lock.acquire();
					var worker = workers[nextWorker++];
					lock.release();
					return worker;
				}, (index, worker) -> IrTagEscapeRecord.scanDirect(functions[index].encodedBody(), natives, dynParams,
					worker));
			} else {
				var worker = workers[0];
				for (fn in functions)
					IrTagEscapeRecord.scanDirect(fn.encodedBody(), natives, dynParams, worker);
			}
			for (fn in functions) {
				switch fn.kind {
					case ClosureAdapter(source, target):
						escape(source);
						escape(target);
					case ClosureCast(target), ClosureVarargs(target):
						escape(target);
					case EnumTagAdapter(type, _):
						escape(type);
					default:
				}
				if (fn.retention == Expose || fn.name == program.entryPoint) {
					for (a in fn.arguments)
						escape(a.type);
					escape(fn.result);
				}
			}
			for (worker in workers) {
				for (id in worker.escaped)
					escapeId(id);
				var closures = worker.closures, index = 0;
				while (index < closures.length) {
					reach.closureEnvironment(closures[index], closures[index + 1]);
					index += 2;
				}
			}
		} else {
			var session = stageMemos;
			if (session != null)
				ESCAPES.of(session)
					.readAhead(memo.unsummarized(functions), session, () -> {
						var own = new IrBodyBuilder();
						fn -> IrTagEscapeRecord.of(fn, own);
					});
			for (fn in functions) {
				var record = memo.summary(fn);
				for (i in 0...record.kindTypesCount())
					escape(IrTypeIds.type(record.kindTypeAt(i)));
				if (fn.retention == Expose || fn.name == program.entryPoint) {
					memo.signature(fn);
					for (a in fn.arguments)
						escape(a.type);
					escape(fn.result);
				}
				for (i in 0...record.escapedCount())
					escapeId(record.escapedAt(i));
				var cCount = record.calleesCount();
				for (index in 0...cCount) {
					var type = record.calleeArgTypeAt(index);
					if (rooted.length > type && rooted[type])
						continue;
					var name = record.calleeNameAt(index), position = record.calleeArgPosAt(index);
					if (natives.exists(name))
						escapeId(type);
					else {
						var target = names.get(name);
						if (target != null)
							memo.signature(target);
						if (target != null && position < target.arguments.length
							&& switch target.arguments[position].type {
								case Dyn: true;
								default: false;
							})
								escapeId(type);
					}
				}
				var clCount = record.closuresCount(), index = 0;
				while (index < clCount) {
					reach.closureEnvironment(record.closureAt(index), record.closureAt(index + 1));
					index += 2;
				}
			}
		}
		if (IrObjectReflection.usedByProgram(program)) {
			var reflectable = reflectableObjects;
			if (reflectable != null)
				for (name in reflectable)
					escape(Obj(SymbolTable.intern(name)));
			for (object in program.objects)
				if (object.isValue
					|| compiler.semantic.SemanticSignature.isAnonymousName(object.name)
					|| object.boxedValue != null)
					escape(Obj(SymbolTable.intern(object.name)));
		}
		for (id in reach.collectWalked(REACH, roots, _ -> false, memo == null ? null : stageMemos).keys())
			closed.remove(id.name());
		return closed;
	}

	override public function fact(kind:Int, key:String):Int
		return (kind == ANY_CLOSED ? !Maps.isEmpty(closed) : closed.exists(key)) ? 1 : 0;

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function keepsPlaces():Bool
		return true;

	override public function prepareParallel():Void {
		if (Maps.isEmpty(closed))
			return;
		var total = IrTypeIds.given();
		if (changing.length < total)
			changing.resize(total);
		if (tagNames.length < total)
			tagNames.resize(total);
		for (id in 0...total) {
			var existing = tagNames[id], list:Array<String>;
			if (existing == null) {
				var found:Array<String> = [];
				addTags(IrTypeIds.type(id), found);
				list = found.length == 0 ? NO_TAGS : found;
				tagNames[id] = list;
			} else
				list = existing;
			var doesChange = false;
			for (name in list)
				if (closed.exists(name)) {
					doesChange = true;
					break;
				}
			changing[id] = doesChange ? 1 : 0;
		}
	}

	override public function hasSummary():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		reader.read(ANY_CLOSED, "");
		if (Maps.isEmpty(closed))
			return fn;
		return projectFunction(fn, fn.encodedBody(), reader);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("The closed enum tag ABI asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (Maps.isEmpty(closed)) {
			projected = program;
			return functions;
		}
		var memos = stageMemos,
			cache = memos != null ? memos.closedEnumTagTableCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& sameClosedList(cache.closed, closed)
			&& compiler.ir.IrDeclarationEquality.sameObjects(cache.objectsIn, program.objects)
			&& compiler.ir.IrDeclarationEquality.sameInterfaces(cache.interfacesIn, program.interfaces)
			&& compiler.ir.IrDeclarationEquality.sameEnums(cache.enumsIn, program.enums)
			&& compiler.ir.IrDeclarationEquality.sameStaticFields(cache.staticsIn, program.staticFields)
			&& compiler.ir.IrDeclarationEquality.sameNatives(cache.nativesIn, program.natives)
			&& compiler.ir.IrDeclarationEquality.sameCNatives(cache.cNativesIn, program.cNatives)) {
			var result = new IrProgram(program.entryPoint);
			result.natives = cache.nativesOut.copy();
			result.cNatives = cache.cNativesOut.copy();
			result.functions = functions;
			result.objects = cache.objectsOut;
			result.interfaces = cache.interfacesOut;
			result.enums = cache.enumsOut;
			result.staticFields = cache.staticsOut;
			result.keepFacts(program);
			projected = result;
			return functions;
		}
		var objectsInCopy = memos != null && !memos.checks ? program.objects.copy() : null,
			interfacesInCopy = memos != null && !memos.checks ? program.interfaces.copy() : null,
			enumsInCopy = memos != null && !memos.checks ? program.enums.copy() : null,
			staticsInCopy = memos != null && !memos.checks ? program.staticFields.copy() : null,
			nativesInCopy = memos != null && !memos.checks ? program.natives.copy() : null,
			cNativesInCopy = memos != null && !memos.checks ? program.cNatives.copy() : null;
		var result = new IrProgram(program.entryPoint);
		result.natives = [for (native in program.natives) {
			var changed = changes(native.result);
			if (!changed)
				for (argument in native.arguments)
					if (changes(argument)) {
						changed = true;
						break;
					}
			changed ? projectNative(native) : native;
		}];
		result.cNatives = [for (native in program.cNatives) {
			var changed = changes(native.result);
			if (!changed)
				for (argument in native.arguments)
					if (changes(argument)) {
						changed = true;
						break;
					}
			changed ? projectCNative(native) : native;
		}];
		result.functions = functions;
		// Only the selected tag carriers change; native placement and optional payload widths stay intact.
		result.objects = [for (object in program.objects) {
			var fields = object.fields, changed = false;
			for (field in fields)
				if (changes(field.type)) {
					changed = true;
					break;
				}
			!changed ? object : IrObjectTools.withFields(object, [for (field in fields)
				!changes(field.type) ? field : {
					name: field.name,
					type: physical(field.type),
					nativeLayout: field.nativeLayout
				}]);
		}];
		result.interfaces = [for (entry in program.interfaces) {
			var changed = false;
			for (method in entry.methods) {
				if (changes(method.result)) {
					changed = true;
					break;
				}
				for (argument in method.arguments)
					if (changes(argument)) {
						changed = true;
						break;
					}
				if (changed)
					break;
			}
			!changed ? entry : {
				name: entry.name,
				bases: entry.bases,
				methods: [for (method in entry.methods)
					{
						name: method.name,
						arguments: [for (argument in method.arguments) physical(argument)],
						result: physical(method.result)
					}]
			};
		}];
		result.enums = [for (entry in program.enums) {
			var changed = false;
			for (enumCase in entry.cases) {
				for (type in enumCase.params)
					if (changes(type)) {
						changed = true;
						break;
					}
				if (changed)
					break;
			}
			!changed ? entry : {
				name: entry.name,
				isRecursive: entry.isRecursive,
				inlineStorage: entry.inlineStorage,
				declaration: entry.declaration,
				cases: [for (enumCase in entry.cases)
					{
						name: enumCase.name, params: [for (type in enumCase.params) physical(type)]
					}]
			};
		}];
		result.staticFields = [for (field in program.staticFields) {
			var valueType = IrTypeTools.valueType(field.type);
			!IrTypeTools.declaresWidth(field.type) && !changes(valueType) ? field : {
				name: field.name,
				type: physical(valueType)
			};
		}];
		result.keepFacts(program);
		if (memos != null && !memos.checks && objectsInCopy != null && interfacesInCopy != null && enumsInCopy != null
			&& staticsInCopy != null && nativesInCopy != null && cNativesInCopy != null) {
			var closedList = [for (name in closed.keys()) name];
			std.Comparison.sort(closedList);
			memos.closedEnumTagTableCache.set({
				closed: closedList,
				objectsIn: objectsInCopy,
				interfacesIn: interfacesInCopy,
				enumsIn: enumsInCopy,
				staticsIn: staticsInCopy,
				nativesIn: nativesInCopy,
				cNativesIn: cNativesInCopy,
				objectsOut: result.objects,
				interfacesOut: result.interfaces,
				enumsOut: result.enums,
				staticsOut: result.staticFields,
				nativesOut: result.natives.copy(),
				cNativesOut: result.cNatives.copy()
			});
		}
		projected = result;
		return functions;
	}

	static function sameClosedList(left:Array<String>, right:Map<String, Bool>):Bool {
		var count = 0;
		for (_ in right.keys())
			count++;
		if (count != left.length)
			return false;
		for (name in left)
			if (!right.exists(name))
				return false;
		return true;
	}

	function projectFunction(fn:IrFunction, source:IrBody, ?current:IrFactReader):IrFunction {
		if (!functionChanges(source, current))
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, workerBuilder),
			body = edit.acquire(workerBuilder);
		for (value in 0...body.valueLimit()) {
			var id = IrValueId.of(value), type = body.valueTypeId(id);
			if (type >= 0 && changesId(type, current))
				body.setValueType(id, body.typeId(physical(IrTypeIds.type(type))));
		}
		var i32 = body.typeId(I32);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				switch body.opcode(row) {
					// A tag checked here is a constant case's, never null: any other keeps its enum open (`IrTagEscapeRecord.checksTag`).
					case IrOpcode.NullCheck if (body.valueTypeId(body.operand(row, 0)) == i32):
						body.removeRow(block, row);
					case IrOpcode.MakeEnum if (body.operandCount(row) == 0 && isClosed(body.symbol(row).name, current)):
						body.setOperation(row, IrOpcode.ConstInt, body.auxInt(row, 1) + 1);
					case IrOpcode.ConstNull if (body.valueTypeId(body.output(row)) == i32):
						body.setOperation(row, IrOpcode.ConstInt, 0);
					case IrOpcode.TypeValue if (changesId(body.aux(row), current)):
						body.setAux(row, body.typeId(physical(body.typeOperand(row))));
					default:
				}
				row = next;
			}
		}
		body.setResult(body.typeId(physical(IrTypeIds.type(body.result))));
		return IrFunction.ofOwnedBody(edit.take());
	}

	function projectNative(native:IrNative):IrNative
		return {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			arguments: [for (argument in native.arguments) physical(argument)],
			result: physical(native.result),
			generatedFunctionDependencies: native.generatedFunctionDependencies
		};

	function projectCNative(native:IrCNative):IrCNative
		return {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			signature: native.signature,
			pointerOwnership: native.pointerOwnership,
			pointerRelease: native.pointerRelease,
			pointerLength: native.pointerLength,
			pointerNullable: native.pointerNullable,
			pointerSize: native.pointerSize,
			fixedResult: native.fixedResult,
			arguments: [for (argument in native.arguments) physical(argument)],
			argumentModes: native.argumentModes,
			result: physical(native.result),
			blocking: native.blocking
		};
}

/**
 * What one function lets escape, for the closed tag ABI's choice (`IrClosedEnumTagAbi.prepare`), by type ids: the types its
 * instructions hand to `Dyn`, a type value, a throw or a cast; each call's callee with the position and type of each argument (an
 * argument escapes when the callee is a native, or takes `Dyn` there); the closures it makes with their receivers, and the map
 * stores, which the escape reach follows; and the types its kind lets escape (an adapter's or a cast's). Only types that can lead
 * to an enum are kept. It depends on the function alone, so a session's choice reads it again only of a function that is not the
 * object it was (`IrWalkMemo`).
 */
class IrTagEscapeRecord {
	/** The record of a function that lets nothing escape, shared. */
	@:processWide("an empty record, only ever read")
	static final NONE = new IrTagEscapeRecord();

	static inline final HEADER_SIZE = 4;

	/**
	 * Packed slice `[escapedLen, calleesLen, closuresLen, kindTypesLen, escaped..., (calleeSymbolId, pos, typeId)..., closures..., kindTypes...]`,
	 * or null when empty (`NONE`).
	 */
	var data:Null<IntColumn> = null;

	/** Offset into `data` once packed into `ColdIntPool`, or -1 when `data` is a standalone unpacked `IntColumn`. */
	var dataStart = 0;

	function new() {}

	inline function base():Int
		return dataStart < 0 ? 0 : dataStart;

	public inline function escapedCount():Int {
		var col = data;
		return col == null ? 0 : col[base()];
	}

	public inline function escapedAt(index:Int):Int {
		var col = data;
		return col == null ? 0 : col[base() + HEADER_SIZE + index];
	}

	public inline function calleesCount():Int {
		var col = data;
		return col == null ? 0 : col[base() + 1];
	}

	public inline function calleeNameAt(index:Int):String {
		var col = data, b = base();
		return SymbolId.fromInt(col == null ? 0 : col[b + HEADER_SIZE + col[b] + index * 3]).name();
	}

	public inline function calleeArgPosAt(index:Int):Int {
		var col = data, b = base();
		return col == null ? 0 : col[b + HEADER_SIZE + col[b] + index * 3 + 1];
	}

	public inline function calleeArgTypeAt(index:Int):Int {
		var col = data, b = base();
		return col == null ? 0 : col[b + HEADER_SIZE + col[b] + index * 3 + 2];
	}

	public inline function closuresCount():Int {
		var col = data;
		return col == null ? 0 : col[base() + 2];
	}

	public inline function closureAt(index:Int):Int {
		var col = data, b = base();
		return col == null ? 0 : col[b + HEADER_SIZE + col[b] + col[b + 1] * 3 + index];
	}

	public inline function kindTypesCount():Int {
		var col = data;
		return col == null ? 0 : col[base() + 3];
	}

	public inline function kindTypeAt(index:Int):Int {
		var col = data, b = base();
		return col == null ? 0 : col[b + HEADER_SIZE + col[b] + col[b + 1] * 3 + col[b + 2] + index];
	}

	/** Moves unpacked `data` into `pool` so it leaves the GC heap for `ColdArena` at idle. */
	public function packCold(pool:ColdIntPool):Void {
		var col = data;
		if (col == null || dataStart >= 0)
			return;
		pool.appendSlice(col, 0, col.length);
		col.release();
		data = pool.lastChunk;
		dataStart = pool.lastStart;
	}

	/** Whether `record` gives `IrClosedEnumTagAbi.CHOICE` nothing (`IrWalkMemo.inertWhen`). */
	public static inline function inert(record:IrTagEscapeRecord):Bool
		return record.data == null;

	static function pack(escaped:Null<Array<Int>>, calls:Null<Array<Int>>, callCount:Int,
			closures:Null<Array<Int>>, kindTypes:Null<Array<Int>>):IrTagEscapeRecord {
		var eLen = escaped == null ? 0 : escaped.length,
			cLen = calls == null ? 0 : calls.length,
			clLen = closures == null ? 0 : closures.length,
			kLen = kindTypes == null ? 0 : kindTypes.length;
		if (eLen + cLen + clLen + kLen == 0)
			return NONE;
		var size = HEADER_SIZE + eLen + cLen + clLen + kLen;
		var col = new IntColumn();
		col.reserve(size);
		col.resize(size);
		col[0] = eLen;
		col[1] = callCount;
		col[2] = clLen;
		col[3] = kLen;
		var at = HEADER_SIZE;
		if (escaped != null)
			for (v in escaped)
				col[at++] = v;
		if (calls != null)
			for (v in calls)
				col[at++] = v;
		if (closures != null)
			for (v in closures)
				col[at++] = v;
		if (kindTypes != null)
			for (v in kindTypes)
				col[at++] = v;
		var record = new IrTagEscapeRecord();
		record.data = col;
		record.dataStart = -1;
		return record;
	}

	/** What `fn` lets escape, read from its body and its kind. */
	public static function of(fn:IrFunction, builder:IrBodyBuilder):IrTagEscapeRecord {
		var body = fn.encodedBody(),
			escaped:Null<Array<Int>> = null,
			calls:Null<Array<Int>> = null,
			closures:Null<Array<Int>> = null,
			kindTypes:Null<Array<Int>> = null,
			callCount = 0;
		inline function addEsc(id:Int):Void {
			if (leads(IrTypeIds.type(id))) {
				if (escaped == null)
					escaped = [id];
				else if (escaped.indexOf(id) < 0)
					escaped.push(id);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.TypeValue:
						addEsc(body.aux(row));
					case IrOpcode.ToDyn | IrOpcode.ToVirtual | IrOpcode.EnumIndex | IrOpcode.Throw | IrOpcode.Rethrow:
						addEsc(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.SafeCast:
						addEsc(body.valueTypeId(body.output(row)));
						addEsc(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.NullCheck if (checksTag(body, row)):
						addEsc(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.Call:
						var calleeSymId = body.symbol(row).symbolId().toInt(), count = body.operandCount(row);
						for (index in 0...count) {
							var type = body.valueTypeId(body.operand(row, index));
							if (!leads(IrTypeIds.type(type)))
								continue;
							if (calls == null || !hasArgument(calls, calleeSymId, index, type)) {
								if (calls == null)
									calls = [];
								calls.push(calleeSymId);
								calls.push(index);
								calls.push(type);
								callCount++;
							}
						}
					case IrOpcode.CNativeCall:
						for (index in 0...body.operandCount(row))
							addEsc(body.valueTypeId(body.operand(row, index)));
					case IrOpcode.CallClosure:
						switch body.valueType(body.operand(row, 0)) {
							case Dyn: for (index in 1...body.operandCount(row))
								addEsc(body.valueTypeId(body.operand(row, index)));
							default:
						}
					case IrOpcode.InstanceClosure:
						if (closures == null)
							closures = [];
						closures.push(body.valueTypeId(body.output(row)));
						closures.push(body.valueTypeId(body.operand(row, 0)));
					default:
				}
				row = body.nextRow(row);
			}
		}
		switch fn.kind {
			case ClosureAdapter(source, target):
				kindTypes = [IrTypeIds.id(source), IrTypeIds.id(target)];
			case ClosureCast(target), ClosureVarargs(target):
				kindTypes = [IrTypeIds.id(target)];
			case EnumTagAdapter(type, _):
				kindTypes = [IrTypeIds.id(type)];
			default:
		}
		return pack(escaped, calls, callCount, closures, kindTypes);
	}

	/** Writes `record` for the query store, each type through the segment's identities. */
	public static function write(record:IrTagEscapeRecord, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var eLen = record.escapedCount();
		output.count(eLen);
		for (i in 0...eLen)
			output.int(table.typeIndex(IrTypeIds.type(record.escapedAt(i))));
		var cLen = record.calleesCount();
		output.count(cLen);
		for (entry in 0...cLen) {
			output.text(record.calleeNameAt(entry));
			output.int(record.calleeArgPosAt(entry));
			output.int(table.typeIndex(IrTypeIds.type(record.calleeArgTypeAt(entry))));
		}
		var clLen = record.closuresCount();
		output.count(clLen);
		for (i in 0...clLen)
			output.int(table.typeIndex(IrTypeIds.type(record.closureAt(i))));
		var kLen = record.kindTypesCount();
		output.count(kLen);
		for (i in 0...kLen)
			output.int(table.typeIndex(IrTypeIds.type(record.kindTypeAt(i))));
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrTagEscapeRecord {
		var escaped = IrSummaryItems.readTypeIds(table, input);
		var calls:Array<Int> = [], callCount = input.count();
		for (_ in 0...callCount) {
			calls.push(SymbolTable.intern(input.text()).toInt());
			calls.push(input.int());
			calls.push(IrTypeIds.id(table.typeAt(input.int())));
		}
		var closures = IrSummaryItems.readTypeIds(table, input);
		var kindTypes = IrSummaryItems.readTypeIds(table, input);
		return pack(escaped, calls, callCount, closures, kindTypes);
	}

	public static function same(left:IrTagEscapeRecord, right:IrTagEscapeRecord):Bool {
		if (left == right)
			return true;
		var ld = left.data, rd = right.data;
		if (ld == null || rd == null)
			return ld == rd;
		var lb = left.base(), rb = right.base();
		var eLen = ld[lb], cLen = ld[lb + 1], clLen = ld[lb + 2], kLen = ld[lb + 3];
		if (eLen != rd[rb] || cLen != rd[rb + 1] || clLen != rd[rb + 2] || kLen != rd[rb + 3])
			return false;
		var total = eLen + cLen * 3 + clLen + kLen;
		for (i in 0...total)
			if (ld[lb + HEADER_SIZE + i] != rd[rb + HEADER_SIZE + i])
				return false;
		return true;
	}

	/** Whether `calls` already has `(calleeSymId, index, type)`. */
	static function hasArgument(calls:Array<Int>, calleeSymId:Int, index:Int, type:Int):Bool {
		var at = 0;
		while (at < calls.length) {
			if (calls[at + 2] == type && calls[at + 1] == index && calls[at] == calleeSymId)
				return true;
			at += 3;
		}
		return false;
	}

	/** Whether a type can lead the escape reach to an enum (`IrEnumEscapeReach.collect`): the others add nothing to it. */
	static function leads(type:IrType):Bool
		return switch type {
			case Enum(_), EnumTag(_), Nullable(_), Array(_), Iterator(_), Function(_, _), Obj(_), Virtual(_),
				Structure(_), Abstract(_):
				true;
			default:
				false;
		};

	/** Direct zero-record scan for one-shot builds: checks `natives` and `dynParams` inline without storing call tables. */
	public static function scanDirect(body:IrBody, natives:Map<String, IrNative>, dynParams:Map<String, Array<Bool>>,
			worker:IrClosedTagWorker):Void {
		inline function escapeType(id:Int):Void {
			if ((id >= worker.seen.length || !worker.seen[id]) && leads(IrTypeIds.type(id))) {
				while (worker.seen.length <= id)
					worker.seen.push(false);
				worker.seen[id] = true;
				worker.escaped.push(id);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.TypeValue:
						escapeType(body.aux(row));
					case IrOpcode.ToDyn | IrOpcode.ToVirtual | IrOpcode.EnumIndex | IrOpcode.Throw | IrOpcode.Rethrow:
						escapeType(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.SafeCast:
						escapeType(body.valueTypeId(body.output(row)));
						escapeType(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.NullCheck if (checksTag(body, row)):
						escapeType(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.Call:
						var name = body.symbol(row).name, count = body.operandCount(row);
						if (natives.exists(name)) {
							for (index in 0...count)
								escapeType(body.valueTypeId(body.operand(row, index)));
						} else {
							var mask = dynParams.get(name);
							if (mask != null) {
								var limit = count < mask.length ? count : mask.length;
								for (index in 0...limit)
									if (mask[index])
										escapeType(body.valueTypeId(body.operand(row, index)));
							}
						}
					case IrOpcode.CNativeCall:
						for (index in 0...body.operandCount(row))
							escapeType(body.valueTypeId(body.operand(row, index)));
					case IrOpcode.CallClosure:
						switch body.valueType(body.operand(row, 0)) {
							case Dyn: for (index in 1...body.operandCount(row))
								escapeType(body.valueTypeId(body.operand(row, index)));
							default:
						}
					case IrOpcode.InstanceClosure:
						worker.closures.push(body.valueTypeId(body.output(row)));
						worker.closures.push(body.valueTypeId(body.operand(row, 0)));
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * Whether the call at `row` checks a tag that may be null for null access. A closed tag is an `I32`, which the check does not
	 * take, so such a tag keeps its enum open; a constant case's tag is never null.
	 */
	static function checksTag(body:IrBody, row:Int):Bool {
		if (body.opcode(row) != IrOpcode.NullCheck)
			return false;
		var value = body.operand(row, 0);
		if (!body.valueType(value).match(EnumTag(_)))
			return false;
		var definition = body.definingRow(value);
		return definition < 0 || body.opcode(definition) != IrOpcode.MakeEnum;
	}
}

/** Per-worker scratch for parallel one-shot scanning in `IrClosedEnumTagAbi.choose`. */
private class IrClosedTagWorker {
	public final escaped:Array<Int> = [];
	public final seen:Array<Bool> = [];
	public final closures:Array<Int> = [];

	public function new() {}
}
