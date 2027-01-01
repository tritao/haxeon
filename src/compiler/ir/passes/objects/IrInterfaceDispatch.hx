package compiler.ir.passes.objects;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrValueId;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.Ir;
import runtime.NumberText;

/**
 * Interface calls through the receiver's class (docs/design/INTERFACE_VALUES.md): an interface value is its object, and a call on one
 * calls the dispatch entry of its interface and method, `$interface-call:I:m(receiver, arguments)`. The entry finds the receiver's
 * implementation by a binary search on its class id (`ClassId`) over the implementing classes, ends each arm with a proof of the exact
 * class, which lets the cast to it go unchecked (`IrExactTypeFacts`): the compare of that id where ids are the program's, else a test of
 * the exact class. It calls the implementation directly. A receiver no arm takes
 * is called by the method's name (`METHOD`): an object of another module, which a reloaded program was handed, has a class of its
 * own, unknown to this program's ids and types; a receiver without the method throws. The entry is a provider of its interface: it is
 * made again when the implementing classes, their ids or their methods change, and its callers do not change with it.
 *
 * A class call that more than one function answers and that carries a value (a struct, or an enum, which may be inline) calls the
 * class's entry the same way, `$class-call:C:m`, over the classes that extend C: its arms call the implementations directly, so the
 * scalar call ABI carries the values by lanes through it, where a method table would take them as heap objects. Every entry checks
 * its receiver first, as the method call it replaces did. A nullable scalar is such a value too (`IrInterfaceCalls`): a method with a
 * value default is reached through its dispatch entry, which takes the default nullable, and a method table would take it boxed,
 * where the entry's specialization (`IrNullableScalarFlow`) takes its flag and payload and passes them to each override's own.
 */
@:allow(compiler.ir.passes.objects.IrInterfaceDispatchPlan)
class IrInterfaceDispatch {
	/** The plan of each dispatch entry, by the entry's name, kept with the store (`IrInterfaceDispatchPlan`). */
	@:processWide("a contribution's declaration, only ever read")
	/** The interface methods each function calls (`IrContributionSummary`). */
	@:processWide("a step's declaration, only ever read")
	public static final CALL_REQUESTS =
		new compiler.ir.reuse.IrContributionSummary.IrSummaryKey<String>("interface-call-requests",
		compiler.ir.reuse.IrSummaryItems.texts());

	public static final PLANS =
		new compiler.ir.reuse.IrKeptKey<IrInterfaceDispatchPlan>("ir-dispatch-plans",
		(left, right) -> left == right, IrInterfaceDispatchPlan.write, IrInterfaceDispatchPlan.read);

	public static inline final PREFIX = "$interface-call:";

	public static inline final CLASS_PREFIX = "$class-call:";

	/** The runtime's method of an object by name, bound to it, or null (`__interface_method`, native/runtime/reflection.c). */
	public static inline final METHOD = "__interface_method";

	/** The runtime's field of an object by name (`__reflect_field`): a foreign receiver's variable, which no accessor reads. */
	public static final FIELD_NATIVE:IrNative = {
		name: "__reflect_field",
		library: "haxeon_runtime",
		symbol: "__reflect_field",
		arguments: [Dyn, Bytes],
		result: Dyn
	};

	/** The runtime's store of an object's field by name (`__reflect_set_field`), as `FIELD_NATIVE` reads it. */
	public static final SET_FIELD_NATIVE:IrNative = {
		name: "__reflect_set_field",
		library: "haxeon_runtime",
		symbol: "__reflect_set_field",
		arguments: [Dyn, Bytes, Dyn],
		result: Void
	};

	/** Whether `functions` hold an entry of an interface variable's hidden accessor, whose foreign receivers `FIELD_NATIVE` reads. */
	public static function hasVariableEntry(functions:Array<IrFunction>):Bool {
		for (fn in functions)
			if (isEntry(fn.name)
				&& compiler.semantic.InterfaceFieldAccessors.hiddenVariable(parse(fn.name).method) != null)
				return true;
		return false;
	}

	/** The declaration of `METHOD`, which a program with entries has. */
	public static final METHOD_NATIVE:IrNative = {
		name: METHOD,
		library: "haxeon_runtime",
		symbol: METHOD,
		arguments: [Dyn, Bytes],
		result: Dyn
	};

	/** The dispatch entry of `method` on `interfaceName`; the interface's name is counted, as it may contain a colon. */
	public static function entryName(interfaceName:String, method:String):String
		return PREFIX + interfaceName.byteLength() + ":" + interfaceName + ":" + method;

	/** The dispatch entry of `method` on class `className` and the classes that extend it, counted as `entryName` is. */
	public static function classEntryName(className:String, method:String):String
		return CLASS_PREFIX + className.byteLength() + ":" + className + ":" + method;

	/**
	 * The most classes an entry calls for call sites to splice it (its inline hint) in a build that is not live: the site then tests the
	 * class and calls the method, a direct call an engine inlines on its own terms. An entry with more stays one shared function.
	 */
	public static inline final SPLICED_TARGETS = 4;

	public static function isEntry(name:String):Bool
		return name.startsWith(PREFIX) || name.startsWith(CLASS_PREFIX);

	/** Whether a function of `kind` is an entry, or a copy of one in another ABI (`IrFunction.declarationOf`). */
	public static function isEntryKind(kind:IrFunctionKind):Bool
		return switch IrFunction.declarationOf(kind) {
			case Provider(_, operation):
				IrProviders.hasBase(operation, ProviderOperation.InterfaceCall)
					|| IrProviders.hasBase(operation, ProviderOperation.ClassCall);
			default: false;
		};

	/**
	 * Whether `value` of `body` is a method another module's object answers by name (`METHOD`, the slow path of `entryOf`). Its cast
	 * to the contract's function type is no Dynamic boundary of this program's values: the method was compiled with its own module,
	 * and the runtime's check of the cast adapts it if its types differ. So the enum storage that decides from such boundaries
	 * (`IrInlineEnumEligibility`) does not count that cast. Only casts from Dynamic to a function type ask, so the scan is rare.
	 */
	public static function isForeignMethod(body:IrBody, value:IrValueId):Bool {
		var method = IrSymbol.of(METHOD).id;
		for (row in body.rows())
			if ((body.output(row):Int) == (value:Int))
				return body.opcode(row) == IrOpcode.Call && body.aux(row) == method;
		return false;
	}

	/**
	 * Whether `row` of `body` calls a method another module's object answers by name: a closure call of the cast of one
	 * (`isForeignMethod`). An entry makes that call only for an object of a program loaded before, so the values it passes are
	 * no boundary of this program's values, and the scalar call ABI may make them as objects for it alone.
	 */
	public static function isForeignCall(body:IrBody, row:Int):Bool {
		if (body.opcode(row) != IrOpcode.CallClosure)
			return false;
		var made = body.definingRow(body.operand(row, 0));
		return made >= 0 && body.opcode(made) == IrOpcode.SafeCast && isForeignMethod(body, body.operand(made, 0));
	}

	/**
	 * The receiver type (an interface's `Virtual` or a class's `Obj`) and the method of the call the entry `name` stands for,
	 * else null.
	 */
	public static function callOf(name:String):Null<{receiver:IrType, method:String}> {
		if (!isEntry(name))
			return null;
		var parsed = parse(name);
		return {
			receiver: parsed.isClass
				? Obj(SymbolTable.intern(parsed.owner)) : Virtual(SymbolTable.intern(parsed.owner)),
			method: parsed.method
		};
	}

	/**
	 * `callOf` of the entry a function named `name` of `kind` is, or is a copy of in another ABI (`IrFunction.originalOf`), else
	 * null.
	 */
	public static function callOfFunction(name:String, kind:IrFunctionKind):Null<{receiver:IrType, method:String}>
		return isEntryKind(kind) ? callOf(IrFunction.originalOf(name, kind)) : null;

	/** The interface or class, the method, and which of the two it is, of the entry `name` (`entryName`, `classEntryName`). */
	static function parse(name:String):{owner:String, method:String, isClass:Bool} {
		var isClass = name.startsWith(CLASS_PREFIX),
			counted = name.removePrefix(isClass ? CLASS_PREFIX : PREFIX).splitOnce(":"),
			length = counted == null ? null : NumberText.parseIntPrefix(counted.before);
		if (counted == null || length == null || length < 0)
			throw new InternalError('Invalid interface dispatch entry "$name"');
		var rest = counted.after, bytes = rest.utf8Bytes();
		if (bytes.length < length + 1 || bytes.get(length) != ":".code)
			throw new InternalError('Invalid interface dispatch entry "$name"');
		return {
			owner: rest.slice(rest.startIndex(), bytes.textIndex(length)),
			method: rest.slice(bytes.textIndex(length + 1)),
			isClass: isClass
		};
	}

	/**
	 * Every interface call of `body` (a `MethodCall` on a `Virtual` receiver), and every class call `dispatched` takes, as a call of
	 * its dispatch entry: the operands stay, the receiver first. Whether any row changes; the rows change in place only when `edit`.
	 */
	public static function rewriteBody(body:IrBody, edit:Bool,
			dispatched:(body:IrBody, row:Int, owner:String) -> Bool):Bool {
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.MethodCall)
					switch body.valueType(body.operand(row, 0)) {
						case Virtual(interfaceNameSym): var interfaceName = interfaceNameSym.name();
							changed = true;
							if (edit)
								body.setOperation(row, IrOpcode.Call,
									IrSymbol.of(entryName(interfaceName, body.symbol(row).name)).id);
						case Obj(ownerSym) if (dispatched(body, row, ownerSym.name())): var owner = ownerSym.name();
							changed = true;
							if (edit)
								body.setOperation(row, IrOpcode.Call,
									IrSymbol.of(classEntryName(owner, body.symbol(row).name)).id);
						default:
					}
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	/** The entries `fn` calls. */
	static function readRequests(fn:IrFunction):std.collections.ReadonlyArray<String> {
		var found:Null<Array<String>> = null;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (isEntry(name)) {
						var list = found;
						if (list == null)
							found = list = [];
						list.push(name);
					}
				}
				row = body.nextRow(row);
			}
		}
		if (found == null)
			return [];
		return found;
	}

	/**
	 * The entries `functions` call, each once: in a session, a summary of what each function asks for (`IrContributionSummary`), read
	 * again only of a function that changed; else read now, in program order.
	 */
	static function requests(functions:Array<IrFunction>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Array<String> {
		var listed:Array<String>;
		if (stageMemos == null)
			listed = compiler.ir.pipeline.IrColdReads.all(functions, () -> 0, (fn, _) -> readRequests(fn));
		else {
			var summary = CALL_REQUESTS.of(stageMemos);
			listed = summary.collect(stageMemos.database, functions, readRequests, name -> name, stageMemos.checks,
				"interface call requests", run, stageMemos);
		}
		var seen:Map<String, Bool> = [], result:Array<String> = [];
		for (name in listed)
			if (!seen.exists(name)) {
				seen.set(name, true);
				result.push(name);
			}
		std.Comparison.sort(result);
		return result;
	}

	/** The fact of an entry's name: the text of what it is made of (`planText`). */
	static inline final DISPATCH = 0;

	/**
	 * The entries the calls of `functions` ask for, each made from the implementing classes of its interface in `declarations` and
	 * their ids in `classIds` (an arm's own test is the compare of ids where they are the program's), and added to `functions` (or put in place of last build's). With `foreignObjects`, a receiver no arm
	 * takes may be another load's object, which the entry calls by name (`METHOD`); without, it is an invalid receiver. With `spliced`,
	 * an entry with few classes is spliced into its call sites (`SPLICED_TARGETS`); a live build keeps every entry one function, which a
	 * patch replaces without touching its callers.
	 */
	static function sameInterfaceListExact(left:Array<IrInterface>, right:Array<IrInterface>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i] && !compiler.ir.IrDeclarationEquality.sameInterface(left[i], right[i]))
				return false;
		return true;
	}

	static function sameStringList(left:std.collections.ReadonlyArray<String>,
			right:std.collections.ReadonlyArray<String>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	public static function generate(functions:Array<IrFunction>, declarations:IrProgramIndex,
			classIdState:IrClassIdState,
			foreignObjects:Bool, spliced:Bool, ?stageMemos:compiler.ir.reuse.IrStageMemos,
			?builder:IrBodyBuilder, ?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):Void {
		var classIds = classIdState.ids, idsProveClasses = classIdState.ofProgram;
		var memos = stageMemos, start = functions.length;
		// What the changes say of the functions given, read before the overlay below updates them for the functions this leaves.
		var received = changes == null ? 0 : changes.producer,
			told = changes != null && changes.previous != 0 && changes.previousPositions == null
				? changes.current : null,
			toldPrevious = changes == null ? 0 : changes.previous,
			toldPrefix = changes == null ? 0 : changes.prefix,
			summaryRun = changes == null ? null : changes.outputRun(functions.length);
		inline function overlaid(places:Null<Array<Int>>, made:Null<Array<IrFunction>>):Void
			if (changes != null) {
				if (memos == null)
					changes.clear();
				else
					memos.overlaid("interface-dispatch", changes, places, made, start);
			}
		var cache = memos != null ? memos.interfaceDispatchCache.active(memos.checks) : null;
		if (cache != null && memos != null && changes != null && changes.tablesUnchanged
			&& !compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.intersects(changes.impact,
			compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.TABLES
			| compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.SIGNATURES
			| compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.INTERFACE_DISPATCH)
			&& cache.ofProgram == idsProveClasses
			&& cache.classIds == classIds
			&& cache.foreignObjects == foreignObjects
			&& cache.spliced == spliced
			&& told != null && toldPrevious == cache.received && toldPrefix == functions.length
			&& cache.functionsIn.length == functions.length) {
			var prevIn = cache.functionsIn;
			var safe = true;
			for (i in told) {
				if (isEntry(functions[i].name) || isEntry(prevIn[i].name)) {
					safe = false;
					break;
				}
			}
			if (safe) {
				memos.interfaceDispatchCache.changeInPlace();
				for (i in told)
					prevIn[i] = functions[i];
				cache.received = received;
				if (cache.asked.length == 0) {
					overlaid(NO_PLACES, NO_FUNCTIONS);
					return;
				}
				var plansKind = PLANS.of(memos);
				var derivedKind = memos.sharedStage("ir-derived", true).functions;
				var db = memos.database;
				for (slot in cache.planSlots)
					plansKind.hold(db, slot);
				for (slot in cache.derivedSlots)
					derivedKind.hold(db, slot);
				memos.stageFacts.markStageLive(db, "interface-dispatch:helpers");
				var madeEntries = cache.madeEntries, entryPositions = cache.positions;
				for (i in 0...madeEntries.length) {
					var pos = entryPositions[i];
					if (pos < 0)
						functions.push(madeEntries[i]);
					else
						functions[pos] = madeEntries[i];
				}
				overlaid(entryPositions, madeEntries);
				return;
			}
		}
		if (cache != null && memos != null
			&& cache.ofProgram == idsProveClasses
			&& cache.classIds == classIds
			&& cache.foreignObjects == foreignObjects
			&& cache.spliced == spliced
			&& cache.functionsIn.length == functions.length
			&& sameInterfaceListExact(cache.interfaces, declarations.interfaces())
			&& compiler.ir.reuse.IrWalkTables.sameObjectList(cache.objects, declarations.objects())) {
			var ok = true, dirty:Array<Int> = [], prevIn = cache.functionsIn;
			// Told what changed since the functions `functionsIn` holds, only those and what follows the producer's prefix differ.
			var candidates = told != null && toldPrevious == cache.received ? told : null,
				scanFrom = candidates != null ? toldPrefix : 0;
			inline function holds(i:Int):Bool {
				var fn = functions[i], prev = prevIn[i];
				if (fn == prev)
					return true;
				if (fn.symbol.functionKey() != prev.symbol.functionKey()
					|| isEntry(fn.name)
					|| isEntry(prev.name)
					|| !compiler.ir.reuse.IrWalkTables.sameSignature(fn, prev)
					|| !sameStringList(readRequests(fn), readRequests(prev)))
					return false;
				dirty.push(i);
				return true;
			}
			if (candidates != null)
				for (i in candidates) {
					if (i >= scanFrom)
						break;
					if (!holds(i)) {
						ok = false;
						break;
					}
				}
			if (ok)
				for (i in scanFrom...functions.length)
					if (!holds(i)) {
						ok = false;
						break;
					}
			if (ok) {
				// `functionsIn` follows the functions given, so the next build's changes are told against them.
				memos.interfaceDispatchCache.changeInPlace();
				for (i in dirty)
					prevIn[i] = functions[i];
				cache.received = received;
				if (cache.asked.length == 0) {
					overlaid(NO_PLACES, NO_FUNCTIONS);
					return;
				}
				var plansKind = PLANS.of(memos);
				var derivedKind = memos.sharedStage("ir-derived", true).functions;
				var db = memos.database;
				for (slot in cache.planSlots)
					plansKind.hold(db, slot);
				for (slot in cache.derivedSlots)
					derivedKind.hold(db, slot);
				memos.stageFacts.markStageLive(db, "interface-dispatch:helpers");
				var madeEntries = cache.madeEntries, entryPositions = cache.positions;
				for (i in 0...madeEntries.length) {
					var pos = entryPositions[i];
					if (pos < 0)
						functions.push(madeEntries[i]);
					else
						functions[pos] = madeEntries[i];
				}
				overlaid(entryPositions, madeEntries);
				return;
			}
		}
		var asked = requests(functions, memos, summaryRun);
		if (asked.length == 0) {
			if (memos != null && !memos.checks)
				memos.interfaceDispatchCache.set({
					received: received,
					asked: asked,
					objects: declarations.objects().copy(),
					interfaces: declarations.interfaces().copy(),
					classIds: classIds,
					ofProgram: idsProveClasses,
					foreignObjects: foreignObjects,
					spliced: spliced,
					functionsIn: functions.copy(),
					madeEntries: [],
					positions: [],
					planSlots: [],
					derivedSlots: []
				});
			overlaid(NO_PLACES, NO_FUNCTIONS);
			return;
		}
		var cacheInput = memos != null && !memos.checks ? functions.copy() : null;
		var helpers = new compiler.ir.pipeline.IrDerivedHelpers("interface-dispatch", memos, builder),
			byName = IrObjectTable.ofIndex(declarations),
			byInterface = declarations.interfacesByName(),
			byFunction = new IrFunctionIndex("interface-dispatch", functions,
				memos == null ? null : memos.functions),
			positions:Null<Map<String, Int>> = null;
		for (index in 0...functions.length)
			if (isEntry(functions[index].name)) {
				if (positions == null)
					positions = [];
				positions.set(functions[index].name, index);
			}
		var kept = memos == null ? null : PLANS.of(memos),
			database = memos == null ? null : memos.database,
			derivedQueries = memos == null ? null : memos.sharedStage("ir-derived", true),
			currentPlanText = "";
		var cacheEntries:Null<Array<IrFunction>> = cacheInput != null ? [] : null;
		var cachePositions:Null<Array<Int>> = cacheInput != null ? [] : null;
		var cachePlanSlots:Null<Array<Int>> = cacheInput != null ? [] : null;
		var cacheDerivedSlots:Null<Array<Int>> = cacheInput != null ? [] : null;
		helpers.print = (_, _) -> currentPlanText;
		for (name in asked) {
			// Last build's plan, while what it is made of holds (`IrInterfaceDispatchPlan.holds`): a body edit plans nothing again.
			var symbolKey = IrSymbol.of(name).functionKey(), plan = kept == null ? null : kept.kept(symbolKey);
			if (plan == null || !plan.holds(byInterface, declarations, byName, byFunction, classIds)) {
				var parsed = parse(name),
					signature = contractOf(parsed.owner, parsed.method, parsed.isClass, declarations, byInterface,
						byName,
						byFunction);
				if (signature == null)
					throw new InternalError('Dispatch entry "$name" names no method');
				var known:{arguments:Array<IrType>, result:IrType} = signature,
					targets = parsed.isClass ? classTargetsOf(parsed.owner, parsed.method, known, declarations, byName,
						byFunction, classIds) : targetsOf(parsed.owner, parsed.method, known, declarations, byName,
						byFunction,
						classIds),
					named = namedObjects(known, targets);
				plan = new IrInterfaceDispatchPlan(parsed.owner, parsed.method, parsed.isClass, known, targets, named,
					[for (object in named) kindOf(byName, object)], planText(known, targets, named, byName));
			}
			// A plan no build asks for goes with the kind's sweep.
			if (kept != null && database != null) {
				plan = kept.put(database, symbolKey, plan);
				if (cachePlanSlots != null)
					cachePlanSlots.push(kept.slotFor(symbolKey));
			}
			var current:IrInterfaceDispatchPlan = plan;
			currentPlanText = foreignObjects ? "foreign " + current.text : current.text;
			var made = helpers.make(name, reader -> {
				reader.read(DISPATCH, name);
				return entryOf(name, current.owner, current.method, current.isClass, current.signature, current.targets,
					byName, foreignObjects, spliced, idsProveClasses);
			});
			if (derivedQueries != null && cacheDerivedSlots != null)
				cacheDerivedSlots.push(derivedQueries.functions.slotFor(derivedQueries.sharedKey("interface-dispatch",
					symbolKey)));
			var position = positions == null ? null : positions.get(name);
			if (cacheEntries != null && cachePositions != null) {
				cacheEntries.push(made);
				cachePositions.push(position == null ? -1 : position);
			}
			if (position == null)
				functions.push(made);
			else
				functions[position] = made;
		}
		if (memos != null && cacheInput != null && cacheEntries != null && cachePositions != null
			&& cachePlanSlots != null && cacheDerivedSlots != null)
			memos.interfaceDispatchCache.set({
				received: received,
				asked: asked,
				objects: declarations.objects().copy(),
				interfaces: declarations.interfaces().copy(),
				classIds: classIds,
				ofProgram: idsProveClasses,
				foreignObjects: foreignObjects,
				spliced: spliced,
				functionsIn: cacheInput,
				madeEntries: cacheEntries,
				positions: cachePositions,
				planSlots: cachePlanSlots,
				derivedSlots: cacheDerivedSlots
			});
		// Every entry made here is frozen and settled via `IrDerivedHelpers` (`ir-derived`), so the next build can compare directly.
		if (cachePositions != null && cacheEntries != null)
			overlaid(cachePositions, cacheEntries);
		else
			overlaid(null, null);
	}

	@:processWide("an empty array, only ever read")
	static final NO_PLACES:Array<Int> = [];

	@:processWide("an empty array, only ever read")
	static final NO_FUNCTIONS:Array<IrFunction> = [];

	/** Whether `object` is undeclared (0), a value (1) or a reference (2) in `byName`: what a plan reads of each object it names. */
	static function kindOf(byName:IrObjectTable, object:String):Int {
		var found = byName.get(object);
		return found == null ? 0 : found.isValue ? 1 : 2;
	}

	/**
	 * The signature of the entry of `method` on `owner`, its receiver first: the interface's contract, or the function a class runs
	 * for it, as its callers type the call; null when there is none.
	 */
	static function contractOf(owner:String, method:String, isClass:Bool, declarations:IrProgramIndex,
			byInterface:Map<String, IrInterface>, byName:IrObjectTable,
			byFunction:IrFunctionIndex):Null<{
				arguments:Array<IrType>,
				result:IrType
			}> {
		if (isClass) {
			var functionSymbol = byName.get(owner) != null ? declarations.findMethodSymbol(owner, method) : null,
				found = functionSymbol == null ? null : byFunction.getSymbol(functionSymbol);
			return found == null ? null : {
				arguments: [Obj(SymbolTable.intern(owner))]
					.concat([for (index in 1...found.arguments.length) found.arguments[index].type]),
				result: found.result
			};
		}
		var declaration = byInterface.get(owner),
			contract = declaration == null ? null : findInterfaceMethod(declaration, method, byInterface);
		return contract == null ? null : {
			arguments: [Virtual(SymbolTable.intern(owner))].concat(contract.arguments),
			result: contract.result
		};
	}

	/**
	 * The classes a class entry takes, in the order of their ids: `className` and each class that extends it, that has an id and
	 * runs a kept method `method` that takes the entry's arguments.
	 */
	static function classTargetsOf(className:String, method:String, signature:{arguments:Array<IrType>, result:IrType},
			declarations:IrProgramIndex, byName:IrObjectTable, byFunction:IrFunctionIndex,
			classIds:Map<String, Int>):Array<DispatchTarget> {
		var targets:Array<DispatchTarget> = [];
		for (candidate in compiler.ir.analysis.IrMethodResolution.of(declarations).subtreeOf(className)) {
			var object = byName.get(candidate), id = classIds.get(candidate);
			if (object == null || object.isValue || id == null)
				continue;
			var member = memberOf(candidate, method, signature.arguments.length, declarations, byName, byFunction);
			if (member != null) {
				var known:Int = id;
				targets.push({
					object: candidate,
					id: known,
					valueName: null,
					implementation: member.implementation,
					field: member.field
				});
			}
		}
		targets.sort((left, right) -> left.id - right.id);
		return targets;
	}

	/**
	 * What the class `className` runs for `method` with `arity` arguments, its receiver counted: the method it has, or, for the hidden
	 * accessor of an interface variable it has no method for (`$get_x`, `$set_x`), its own variable, which the arm reads or writes in
	 * place. A dynamic method's accessors and a struct's are methods. Null when it has neither.
	 */
	public static function memberOf(className:String, method:String, arity:Int, declarations:IrProgramIndex,
			byName:IrObjectTable, byFunction:IrFunctionIndex):Null<DispatchMember> {
		var object = byName.get(className);
		if (object == null)
			return null;
		var functionSymbol = declarations.findMethodSymbol(className, method),
			implementation = functionSymbol == null ? null : byFunction.getSymbol(functionSymbol);
		if (implementation != null)
			return implementation.arguments.length == arity ? {implementation: implementation, field: null} : null;
		var variable = compiler.semantic.InterfaceFieldAccessors.hiddenVariable(method);
		if (variable == null)
			return null;
		var field = IrGenericOwnerErasure.findField(object, variable, byName);
		// A getter takes the receiver, a setter the receiver and the value.
		var takes = (compiler.semantic.InterfaceFieldAccessors.isHiddenSetter(method) ? 2 : 1) == arity;
		return field == null || !takes ? null : {implementation: null, field: field};
	}

	/**
	 * The classes an entry takes, in the order of their ids: each class that implements `interfaceName` (not a value: a value
	 * implements it through its box), has an id, and has a kept method `method` that takes the entry's arguments.
	 */
	static function targetsOf(interfaceName:String, method:String, signature:{arguments:Array<IrType>, result:IrType},
			declarations:IrProgramIndex, byName:IrObjectTable, byFunction:IrFunctionIndex,
			classIds:Map<String, Int>):Array<DispatchTarget> {
		var targets:Array<DispatchTarget> = [];
		for (candidate in declarations.implementorsOf(interfaceName)) {
			var id = classIds.get(candidate.name);
			if (candidate.isValue || id == null)
				continue;
			var valueName = candidate.boxedValue,
				owner = valueName == null ? candidate.name : valueName,
				member = memberOf(owner, method, signature.arguments.length, declarations, byName, byFunction);
			if (member != null) {
				// Stock Haxe's null safety narrows a local but not the same local inside an object literal.
				var known:Int = id;
				targets.push({
					object: candidate.name,
					id: known,
					valueName: valueName,
					implementation: member.implementation,
					field: member.field
				});
			}
		}
		targets.sort((left, right) -> left.id - right.id);
		return targets;
	}

	/**
	 * The entry `name`: the binary search on the receiver's class id over `targets`, an exact arm at each leaf; a receiver none takes is
	 * called by name with `foreignObjects` (`generate`), else invalid.
	 */
	static function entryOf(name:String, owner:String, method:String, isClass:Bool,
			signature:{arguments:Array<IrType>, result:IrType}, targets:Array<DispatchTarget>,
			byName:IrObjectTable, foreignObjects:Bool, spliced:Bool, idsProveClasses:Bool):IrFunction {
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", signature.arguments[0]),
			arguments = [for (index in 1...signature.arguments.length) builder.argument('argument$index',
				signature.arguments[index])],
			invalid = builder.createBlock();
		// A null receiver fails as the method call did, before its class id is read.
		builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [receiver], Void);
		var classId = targets.length > 1 ? builder.classId(receiver) : null;
		function search(low:Int, high:Int):Void {
			if (high - low == 1) {
				var target = targets[low],
					type:IrType = Obj(SymbolTable.intern(target.object)),
					matched = builder.createBlock();
				// The class id the search read proves the class where ids are the program's: no object of another layout has one.
				var id = idsProveClasses ? classId : null;
				if (id != null)
					builder.branch(builder.equal(id, builder.constInt(target.id)), matched, invalid);
				else
					builder.branch(builder.exactTypeTest(receiver, type),
						matched, invalid);
				builder.select(matched);
				callTarget(builder, signature, arguments, target, builder.exactCast(receiver, type), byName);
				return;
			}
			var middle = (low + high) >> 1,
				left = builder.createBlock(),
				right = builder.createBlock(),
				id:IrValue = cast classId;
			builder.branch(builder.less(id, builder.constInt(targets[middle].id)), left, right);
			builder.select(left);
			search(low, middle);
			builder.select(right);
			search(middle, high);
		}
		if (targets.length == 0)
			builder.jump(invalid);
		else
			search(0, targets.length);
		builder.select(invalid);
		if (foreignObjects) {
			var bound = builder.call(METHOD, [receiver, builder.constString(method)], Dyn),
				found = builder.createBlock(),
				missing = builder.createBlock();
			builder.branch(builder.equal(bound, builder.constNull(Dyn)), missing, found);
			builder.select(found);
			// An object no arm takes is another module's, retained across a reload: its class has an id but its old type, which the exact
			// tests rightly refuse, as its layout can differ. Its method, found by name, is called as the contract's function type, which the
			// runtime checks and adapts the method to, not with Dynamic arguments (`isForeignMethod`).
			var contract = builder.safeCast(bound,
				Function([for (argument in arguments) argument.type], signature.result));
			builder.returnValue(builder.callClosure(contract, arguments, signature.result));
			builder.select(missing);
		}
		// A foreign receiver of an interface variable's entry has no accessor either: its variable is read or written by name.
		var variable = foreignObjects ? compiler.semantic.InterfaceFieldAccessors.hiddenVariable(method) : null;
		if (variable == null)
			builder.throwValue(builder.toDyn(builder.constString('Invalid receiver for $owner.$method')));
		else if (compiler.semantic.InterfaceFieldAccessors.isHiddenSetter(method)) {
			builder.call(SET_FIELD_NATIVE.name, [
				receiver,
				builder.constString(variable),
				IrGenericOwnerErasure.convert(builder, arguments[0], Dyn, byName)
			], Void);
			builder.returnValue(IrGenericOwnerErasure.convert(builder, arguments[0], signature.result, byName));
		} else
			builder.returnValue(IrGenericOwnerErasure.convert(builder,
				builder.call(FIELD_NATIVE.name, [receiver, builder.constString(variable)], Dyn), signature.result,
				byName));
		return builder.finish(name, signature.result, Provider(signature.arguments[0],
			ProviderOperations.detailed(isClass ? ProviderOperation.ClassCall : ProviderOperation.InterfaceCall, name)),
			null, spliced && targets.length <= SPLICED_TARGETS);
	}

	/**
	 * The arm of `target`: its implementation called with the receiver as its class (or its box's value), the arguments and the result
	 * converted between the contract's carriers and the implementation's (a generic contract's `T` is a Dynamic, an implementation's an Int).
	 */
	static function callTarget(builder:IrBuilder, signature:{arguments:Array<IrType>, result:IrType},
			arguments:Array<IrValue>, target:DispatchTarget, concrete:IrValue, byName:IrObjectTable):Void {
		var valueName = target.valueName,
			receiver = valueName == null ? concrete : builder.fieldGet(concrete, IrValueInterfaceBoxes.PAYLOAD,
				Obj(SymbolTable.intern(valueName))),
			field = target.field;
		if (field != null) {
			accessField(builder, signature, arguments, target.object, field, receiver, byName);
			return;
		}
		var implementation:IrFunction = cast target.implementation,
			adapted = [for (index in 0...arguments.length)
				IrGenericOwnerErasure.convert(builder, arguments[index], implementation.arguments[index + 1].type,
				byName)],
			result = builder.call(implementation.name, [receiver].concat(adapted), implementation.result);
		builder.returnValue(switch signature.result {
			case Void: result;
			default: IrGenericOwnerErasure.convert(builder, result, signature.result, byName);
		});
	}

	/**
	 * The arm of a target whose class has no accessor for an interface variable: its variable `field`, read or (with an argument)
	 * written in place, a split nullable scalar through its flag and payload (ADR 0023), converted between the contract's carrier and
	 * the variable's type. A write gives back the value, as the accessor did.
	 */
	public static function accessField(builder:IrBuilder, signature:{arguments:Array<IrType>, result:IrType},
			arguments:Array<IrValue>, className:String, field:IrObjectField, receiver:IrValue,
			byName:IrObjectTable):Void {
		var scalar = IrNullableScalarFlow.splitScalar(byName, className, field.name),
			type = compiler.ir.IrTypeTools.valueType(field.type);
		if (arguments.length == 0) {
			var value = scalar == null ? builder.fieldGet(receiver, field.name,
				type) : IrNullableScalarFlow.readSplit(builder, receiver, field.name, scalar);
			builder.returnValue(IrGenericOwnerErasure.convert(builder, value, signature.result, byName));
			return;
		}
		var value = IrGenericOwnerErasure.convert(builder, arguments[0], type, byName);
		if (scalar == null)
			builder.fieldSet(receiver, field.name, value);
		else
			IrNullableScalarFlow.writeSplit(builder, receiver, field.name, scalar, value);
		builder.returnValue(IrGenericOwnerErasure.convert(builder, arguments[0], signature.result, byName));
	}

	static function findInterfaceMethod(declaration:IrInterface, method:String,
			byInterface:Map<String, IrInterface>):Null<IrInterfaceMethod> {
		for (entry in declaration.methods)
			if (entry.name == method)
				return entry;
		for (base in declaration.bases) {
			var baseDeclaration = byInterface.get(base),
				found = baseDeclaration == null ? null : findInterfaceMethod(baseDeclaration, method, byInterface);
			if (found != null)
				return found;
		}
		return null;
	}

	/**
	 * What an entry of `signature` is made of: each target in id order, with its id, the method it calls and that method's signature,
	 * and whether each object those types name is a value, which the conversions read.
	 */
	static function planText(signature:{arguments:Array<IrType>, result:IrType}, targets:Array<DispatchTarget>,
			named:Array<String>, objects:IrObjectTable):String {
		var lines = [IrTypeIdentity.listText(signature.arguments) + ":" + IrTypeIdentity.text(signature.result)];
		for (target in targets) {
			var implementation = target.implementation,
				field = target.field,
				head = target.id + " " + target.object + " " + (target.valueName ?? "") + " ";
			if (field != null)
				lines.push(head + "field " + field.name + ":" + IrTypeIdentity.text(field.type));
			else if (implementation != null)
				lines.push(head + implementation.name + " "
					+ IrTypeIdentity.listText([for (argument in implementation.arguments) argument.type]) + ":"
					+ IrTypeIdentity.text(implementation.result));
		}
		for (name in named)
			lines.push(name + switch kindOf(objects, name) {
				case 0: " undeclared";
				case 1: " value";
				default: " reference";
			});
		return lines.join("\n");
	}

	/** The objects the types of `signature` and of the targets' methods name, sorted: the conversions read whether each is a value. */
	static function namedObjects(signature:{arguments:Array<IrType>, result:IrType},
			targets:Array<DispatchTarget>):Array<String> {
		var named:Map<String, Bool> = [];
		function note(type:IrType):Void
			switch type {
				case Obj(nameSym): var name = nameSym.name();
					named.set(name, true);
				case Nullable(inner): note(inner);
				default:
			}
		for (type in signature.arguments)
			note(type);
		note(signature.result);
		for (target in targets) {
			var implementation = target.implementation, field = target.field;
			if (implementation != null) {
				for (argument in implementation.arguments)
					note(argument.type);
				note(implementation.result);
			}
			if (field != null)
				note(field.type);
		}
		var names = [for (name in named.keys()) name];
		std.Comparison.sort(names);
		return names;
	}
}

/**
 * The plan of one interface dispatch entry that a session keeps with the store (`IrInterfaceDispatch.PLANS`): what it was made
 * of, and its text, the fact the entry reads. `holds` checks what it was made of against this build's declarations without
 * allocating, so an edit that changes none of it neither plans the entry nor prints its text again.
 */
class IrInterfaceDispatchPlan {
	/** The interface, or with `isClass` the class, whose method the entry calls. */
	public final owner:String;

	public final method:String;
	public final isClass:Bool;
	public final signature:{arguments:Array<IrType>, result:IrType};
	public final targets:Array<DispatchTarget>;
	final targetsByObject:Null<Map<String, DispatchTarget>>;
	public final named:Array<String>;
	public final kinds:Array<Int>;
	public final text:String;

	public function new(owner:String, method:String, isClass:Bool, signature:{arguments:Array<IrType>, result:IrType},
			targets:Array<DispatchTarget>, named:Array<String>, kinds:Array<Int>, text:String) {
		this.owner = owner;
		this.method = method;
		this.isClass = isClass;
		this.signature = signature;
		this.targets = targets;
		if (targets.length > 8) {
			var byObject:Map<String, DispatchTarget> = [];
			for (kept in targets)
				byObject.set(kept.object, kept);
			targetsByObject = byObject;
		} else
			targetsByObject = null;
		this.named = named;
		this.kinds = kinds;
		this.text = text;
	}

	/** Checks one candidate class against `targets`: -1 on mismatch, 0 when skipped, 1 when matched. */
	function checkCandidate(candidate:IrObject, declarations:IrProgramIndex, byName:IrObjectTable,
			byFunction:IrFunctionIndex, classIds:Map<String, Int>):Int {
		var id = classIds.get(candidate.name);
		if (candidate.isValue || id == null)
			return 0;
		var target:Null<DispatchTarget> = null;
		var byObject = targetsByObject;
		if (byObject != null)
			target = byObject.get(candidate.name);
		else
			for (kept in targets)
				if (kept.object == candidate.name) {
					target = kept;
					break;
				}
		// A target's value name is its class name's own part, so a class it was is checked by that name.
		var className = target == null
			? (candidate.boxedValue != null ? null : candidate.name)
			: target.valueName ?? target.object;
		if (className == null)
			return -1;
		var member = IrInterfaceDispatch.memberOf(className, method, signature.arguments.length, declarations, byName,
			byFunction);
		if ((member != null) != (target != null))
			return -1;
		if (member != null && target != null)
			return target.id != id || !sameMember(member, target) ? -1 : 1;
		return 0;
	}

	/**
	 * Whether this build's declarations make the same plan: the same contract, the same targets (class, id, method and its
	 * signature) as `IrInterfaceDispatch.targetsOf` or `classTargetsOf` would find them, and the same kind of each object named.
	 */
	public function holds(byInterface:Map<String, IrInterface>, declarations:IrProgramIndex,
			byName:IrObjectTable,
			byFunction:IrFunctionIndex, classIds:Map<String, Int>):Bool {
		if (isClass) {
			var functionSymbol = byName.get(owner) != null ? declarations.findMethodSymbol(owner, method) : null,
				found = functionSymbol == null ? null : byFunction.getSymbol(functionSymbol);
			if (found == null || found.arguments.length != signature.arguments.length
				|| !IrTypeIdentity.same(found.result, signature.result))
				return false;
			for (index in 1...found.arguments.length)
				if (!IrTypeIdentity.same(found.arguments[index].type, signature.arguments[index]))
					return false;
		} else {
			var declaration = byInterface.get(owner),
				contract = declaration == null
					? null : IrInterfaceDispatch.findInterfaceMethod(declaration,
					method, byInterface);
			if (contract == null || !sameTypes(contract.arguments, signature.arguments, 1)
				|| !IrTypeIdentity.same(contract.result, signature.result))
				return false;
		}
		var matched = 0;
		if (isClass) {
			for (name in compiler.ir.analysis.IrMethodResolution.of(declarations).subtreeOf(owner)) {
				var candidate = byName.get(name);
				if (candidate != null) {
					var result = checkCandidate(candidate, declarations, byName, byFunction, classIds);
					if (result < 0)
						return false;
					matched += result;
				}
			}
		} else
			for (candidate in declarations.implementorsOf(owner)) {
				var result = checkCandidate(candidate, declarations, byName, byFunction, classIds);
				if (result < 0)
					return false;
				matched += result;
			}
		if (matched != targets.length)
			return false;
		for (index in 0...named.length)
			if (IrInterfaceDispatch.kindOf(byName, named[index]) != kinds[index])
				return false;
		return true;
	}

	/** Whether `member` is what `target` was made of: the same function by name and signature, or the same variable and type. */
	static function sameMember(member:DispatchMember, target:DispatchTarget):Bool {
		var found = member.implementation, kept = target.implementation, field = member.field, keptField = target.field;
		if (found != null && kept != null)
			return found == kept || sameSignature(found, kept);
		if (field != null && keptField != null)
			return field.name == keptField.name && IrTypeIdentity.same(field.type, keptField.type);
		return false;
	}

	/** Whether `found` is `kept`'s function by name and signature: what a plan reads of a method. */
	static function sameSignature(found:IrFunction, kept:IrFunction):Bool {
		if (found.name != kept.name || found.arguments.length != kept.arguments.length
			|| !IrTypeIdentity.same(found.result, kept.result))
			return false;
		for (index in 0...found.arguments.length)
			if (!IrTypeIdentity.same(found.arguments[index].type, kept.arguments[index].type))
				return false;
		return true;
	}

	/** Writes the plan, its types through `table` and its targets' implementations by function number. */
	public static function write(plan:IrInterfaceDispatchPlan, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.text(plan.owner);
		output.text(plan.method);
		output.int(plan.isClass ? 1 : 0);
		output.int(plan.signature.arguments.length);
		for (type in plan.signature.arguments)
			output.int(table.typeIndex(type));
		output.int(table.typeIndex(plan.signature.result));
		output.int(plan.targets.length);
		for (target in plan.targets) {
			output.text(target.object);
			output.int(target.id);
			var valueName = target.valueName;
			output.int(valueName == null ? 0 : 1);
			if (valueName != null)
				output.text(valueName);
			var implementation = target.implementation;
			output.int(implementation == null ? -1 : table.numberOf(implementation));
			var field = target.field;
			output.int(field == null ? 0 : 1);
			if (field != null) {
				output.text(field.name);
				output.int(table.typeIndex(field.type));
			}
		}
		output.int(plan.named.length);
		for (index in 0...plan.named.length) {
			output.text(plan.named[index]);
			output.int(plan.kinds[index]);
		}
		output.text(plan.text);
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrInterfaceDispatchPlan {
		var owner = input.text(),
			method = input.text(),
			isClass = input.int() == 1,
			arguments = [for (_ in 0...input.int()) table.typeAt(input.int())],
			result = table.typeAt(input.int()),
			targets:Array<DispatchTarget> = [];
		for (_ in 0...input.int()) {
			var object = input.text(), id = input.int(), valueName = input.int() == 0 ? null : input.text();
			var implIndex = input.int(),
				implementation = implIndex < 0 ? null : table.loadedAt(implIndex),
				field:Null<IrObjectField> = input.int() == 0 ? null : {
					name: input.text(),
					type: table.typeAt(input.int())
				};
			targets.push({
				object: object,
				id: id,
				valueName: valueName,
				implementation: implementation,
				field: field
			});
		}
		var named:Array<String> = [], kinds:Array<Int> = [];
		for (_ in 0...input.int()) {
			named.push(input.text());
			kinds.push(input.int());
		}
		return new IrInterfaceDispatchPlan(owner, method, isClass, {arguments: arguments, result: result}, targets,
			named,
			kinds, input.text());
	}

	/** Whether `types` are `expected` from index `from` on, one for one. */
	static function sameTypes(types:Array<IrType>, expected:Array<IrType>, from:Int):Bool {
		if (types.length != expected.length - from)
			return false;
		for (index in 0...types.length)
			if (!IrTypeIdentity.same(types[index], expected[index + from]))
				return false;
		return true;
	}
}

/** A class an interface dispatch entry takes: its id, the box's value when it is a box, and the method its arm calls. */
typedef DispatchTarget = {
	final object:String;
	final id:Int;
	final valueName:Null<String>;

	/** The method the arm calls, or null when it reads or writes `field`. */
	final implementation:Null<IrFunction>;

	/** The class's variable the arm reads or writes in place, for an interface variable's hidden accessor (`memberOf`). */
	final field:Null<IrObjectField>;
}

/** What a class runs for an entry's method (`IrInterfaceDispatch.memberOf`): a method, or its variable. */
typedef DispatchMember = {
	final implementation:Null<IrFunction>;
	final field:Null<IrObjectField>;
}

/**
 * `IrInterfaceDispatch.rewriteBody` per function (`IrFunctionPass`). Beside the body, a class call's rewrite reads whether the objects
 * its types name are values (`VALUE`) and whether more than one function answers its method (`DISPATCHED`). A call that passes or
 * returns a nullable scalar goes through the entry as well (`nullableScalars`), except where the entry may be handed a foreign object
 * (a live HashLink build): it calls that object's method as a closure, which takes the scalar boxed, so the method table costs less.
 */
class IrInterfaceCalls extends IrFunctionPass {
	/** The fact of an object's name: 1 when it is a value object. */
	static inline final VALUE = 0;

	/** The fact of `class\u0001method`: 1 when the class is a reference class that runs a function for it and its subclasses differ. */
	static inline final DISPATCHED = 1;

	final builder:Null<IrBodyBuilder>;
	final objects:IrObjectTable;
	final resolution:compiler.ir.analysis.IrMethodResolution;

	/** Whether a call that carries a nullable scalar calls the class's entry, which `IrNullableScalarFlow` splits. */
	final nullableScalars:Bool;

	public function new(declarations:IrProgramIndex, nullableScalars:Bool, ?builder:IrBodyBuilder) {
		this.declarations = declarations;
		this.nullableScalars = nullableScalars;
		this.builder = builder;
		objects = IrObjectTable.ofIndex(declarations);
		resolution = compiler.ir.analysis.IrMethodResolution.of(declarations);
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int {
		if (kind == VALUE) {
			var object = objects.get(key);
			return object != null && object.isValue ? 1 : 0;
		}
		var parts = key.splitOnce("\u0001") ?? {before: "", after: key},
			owner = parts.before,
			method = parts.after,
			object = objects.get(owner);
		return (object != null && !object.isValue && resolution.find(owner, method) != null
			&& resolution.uniqueImplementationReadOnly(owner, method) == null) ? 1 : 0;
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.MethodCall];

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.sameObjects(declarations.objects());

	final declarations:IrProgramIndex;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		// A value the call carries, or an enum, which the inline enum storage decided after this may keep inline, or a nullable scalar.
		function carries(type:IrType):Bool
			return switch type {
				case Obj(nameSym): var name = nameSym.name();
					reader.read(VALUE, name) == 1;
				case Enum(_): true;
				case Nullable(inner): (nullableScalars && IrNullableScalarFlow.inner(type) != null) || carries(inner);
				default: false;
			};
		function dispatched(body:IrBody, row:Int, owner:String):Bool {
			if (reader.read(VALUE, owner) == 1)
				return false;
			var found = carries(body.valueType(body.output(row)));
			for (index in 1...body.operandCount(row))
				if (!found && carries(body.valueType(body.operand(row, index))))
					found = true;
			return found && reader.read(DISPATCHED, owner + "\u0001" + body.symbol(row).name) == 1;
		}
		var source = fn.encodedBody();
		if (!IrInterfaceDispatch.rewriteBody(source, false, dispatched))
			return fn;
		var body = source.forEditing(IrBodyBuilder.worker());
		IrInterfaceDispatch.rewriteBody(body, true, dispatched);
		return IrFunction.ofOwnedBody(body);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
