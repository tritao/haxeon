package compiler.ir.passes.objects;

import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;

/** A typed dispatcher a function calls: its name and the signature of the call. */
typedef IrTypedDispatchRequest = {
	final name:String;
	final arguments:Array<IrType>;
	final result:IrType;
}

/** A place in the pipeline the typed dispatchers are made at, with the summary of what each function asks for there. */
class IrTypedDispatchSite {
	/** The stage's name, which the helpers it derives are a part of (`IrDerivedHelpers`). */
	public final name:String;

	public final requests:compiler.ir.reuse.IrContributionSummary.IrSummaryKey<IrTypedDispatchRequest>;

	public function new(name:String) {
		this.name = name;
		requests = new compiler.ir
			.reuse.IrContributionSummary.IrSummaryKey<IrTypedDispatchRequest>("interface-requests:" + name,
			IrTypedDispatch.summaryItems());
	}
}

/** Closed-world typed entry points for value interface calls and specialized generic contracts. */
class IrTypedDispatch {
	/** The dispatchers the inline enum lowering asks for. */
	@:processWide("a step's declaration, only ever read")
	public static final AT_LOWERING = new IrTypedDispatchSite("inline-enum-lowering");

	/** The dispatchers the typed interface dispatch stage makes. */
	@:processWide("a step's declaration, only ever read")
	public static final AT_DISPATCH = new IrTypedDispatchSite("typed-interface-dispatch");

	/** How a summary of requests is stored (`IrSummaryKey`). */
	public static function summaryItems():compiler.ir.reuse.IrSummaryItems<IrTypedDispatchRequest>
		return new compiler.ir.reuse.IrSummaryItems<IrTypedDispatchRequest>((request, table, output) -> {
			output.text(request.name);
			compiler.ir.reuse.IrSummaryItems.writeTypes(request.arguments, table, output);
			output.int(table.typeIndex(request.result));
		}, (table, input, _) -> {
			var name = input.text(), arguments = compiler.ir.reuse.IrSummaryItems.readTypes(table, input);
			({name: name, arguments: arguments, result: table.typeAt(input.int())}:IrTypedDispatchRequest);
		});

	public static inline final PREFIX = "$typed-dispatch:";
	public static inline final ADAPTER_PREFIX = "$typed-dispatch-entry:";

	/**
	 * The name of the typed dispatcher a function of `kind` is, or is a copy of in another ABI (`IrFunction.declarationOf`), or
	 * null. Dispatchers and their entries stay outlined, so a backend can use its class method table.
	 */
	public static function dispatcherOf(kind:IrFunctionKind):Null<String>
		return switch IrFunction.declarationOf(kind) {
			case Provider(_, operation) if (IrProviders.hasBase(operation, ProviderOperation.DynamicDispatch)):
				IrProviders.detail(operation);
			default: null;
		};

	/** Whether a function of `kind` is a typed dispatcher or a copy of one (`dispatcherOf`). */
	public static function isDispatcher(kind:IrFunctionKind):Bool
		return switch IrFunction.declarationOf(kind) {
			case Provider(_, operation): IrProviders.hasBase(operation, ProviderOperation.DynamicDispatch);
			default: false;
		};

	/**
	 * The dispatcher and the class of the typed entry a function of `kind` is, or is a copy of in another ABI
	 * (`IrFunction.declarationOf`), or null: the entry declares the class as its subject and the dispatcher as its detail.
	 */
	public static function entryOf(kind:IrFunctionKind):Null<{dispatch:String, object:String}>
		return switch IrFunction.declarationOf(kind) {
			case Provider(Obj(objectSym), operation): var object = objectSym.name();
				IrProviders.hasBase(operation, ProviderOperation.TypedDispatchEntry)
					? {dispatch: IrProviders.detail(operation), object: object} : null;
			default: null;
		};

	/** Whether a function of `kind` is a typed dispatcher or entry, or a copy of one (`dispatcherOf`, `entryOf`). */
	public static function isDispatchOrEntry(kind:IrFunctionKind):Bool
		return switch IrFunction.declarationOf(kind) {
			case Provider(_, operation):
				IrProviders.hasBase(operation, ProviderOperation.DynamicDispatch)
					|| IrProviders.hasBase(operation, ProviderOperation.TypedDispatchEntry);
			default: false;
		};

	public static function adapterName(dispatch:String, object:String):String
		return ADAPTER_PREFIX + dispatch.byteLength() + ":" + dispatch + ":" + object.byteLength() + ":" + object;

	/** Select the value ABI after physical value layouts are known, including nongeneric contracts. */
	public static function rewriteValueCalls(functions:Array<IrFunction>, objects:Array<IrObject>,
			interfaces:Array<IrInterface>):Array<IrFunction>
		return IrFunctionStages.apply("typed-interface-calls",
			new IrTypedInterfaceCalls(IrProgramIndex.ofTables(objects, interfaces)),
			functions);

	/**
	 * `rewriteValueCalls` on one body: an interface call or method value that carries a value object (`isValue`) calls its typed
	 * dispatcher. A method value is rewritten only for an interface that is a contract (`isContract`, by name). Whether any row
	 * changes; the rows change in place only when `edit`.
	 */
	public static function rewriteBodyValueCalls(body:IrBody, isValue:(IrType) -> Bool, isContract:(String) -> Bool,
			edit:Bool):Bool {
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.MethodCall:
						switch body.valueType(body.operand(row, 0)) {
							case Virtual(nameSym): var name = nameSym.name();
								var output = body.valueType(body.output(row)), carriesValue = isValue(output);
								for (index in 1...body.operandCount(row))
									if (isValue(body.valueType(body.operand(row, index))))
										carriesValue = true;
								if (carriesValue) {
									changed = true;
									if (edit)
										body.setOperation(row, IrOpcode.Call,
											IrSymbol.of(callName(name, body.symbol(row).name,
											[for (index in 1...body.operandCount(row)) body.valueType(body.operand(row,
											index))],
											output)).id);
								}
							default:
						}
					case IrOpcode.InstanceClosure:
						var name = body.symbol(row).name, separator = name.findLast(".");
						if (!name.startsWith(PREFIX) && separator != null
							&& isContract(name.slice(name.startIndex(), separator)))
							switch [body.valueType(body.operand(row, 0)), body.valueType(body.output(row))] {
								case [Virtual(ownerSym), Function(arguments, result)]
									if (isValue(result)
									|| arguments.any(isValue)): var owner = ownerSym.name();
									changed = true;
									if (edit)
										body.setAux(row,
											IrSymbol.of(callName(owner, name.slice(name.indexAfter(separator)),
											arguments, result)).id);
								default:
							}
					default:
				}
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	/**
	 * The dispatcher of `method` on `contract` for one call signature. The contract's name goes by its length: a class's name can
	 * hold colons (an erased generic owner's does), and the method and the signature's digest hold none.
	 */
	public static function callName(contract:String, method:String, arguments:Array<IrType>,
			result:IrType):String {
		var signature = IrTypeIdentity.listText(arguments) + ":" + IrTypeIdentity.text(result);
		var digest = compiler.core.TextDigest.sha256(signature);
		return PREFIX + contract.byteLength() + ":" + contract + ":" + method + ":"
			+ digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32));
	}

	/**
	 * The dispatchers `functions` call or take as a method value, each request of a name and signature once: in a session, the
	 * summary of what each function asks for at `site` (`IrContributionSummary`), read again only of a function that changed;
	 * else read now, in program order.
	 */
	static function requests(functions:Array<IrFunction>, stageMemos:Null<compiler.ir.reuse.IrStageMemos>,
			site:IrTypedDispatchSite,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Array<IrTypedDispatchRequest> {
		if (stageMemos == null)
			return compiler.ir.pipeline.IrColdReads.all(functions, () -> 0, (fn, _) -> readRequests(fn));
		var summary = site.requests.of(stageMemos);
		return summary.collect(stageMemos.database, functions, readRequests, requestText, stageMemos.checks,
			"typed dispatch requests", run, stageMemos);
	}

	/** Textual identity of a dispatcher request (`name argTypes:resultType`). */
	public static function requestText(request:IrTypedDispatchRequest):String
		return request.name + " " + IrTypeIdentity.listText(request.arguments) + ":"
			+ IrTypeIdentity.text(request.result);

	/** Reads the dispatcher requests of `fn` (`requests`). A function read past the encode point is its body; one before it, its objects. */
	public static function readRequests(fn:IrFunction):std.collections.ReadonlyArray<IrTypedDispatchRequest> {
		var found:Null<Array<IrTypedDispatchRequest>> = null;
		function request(name:String, arguments:Array<IrType>, result:IrType):Void {
			var list = found;
			if (list == null)
				found = list = [];
			list.push({name: name, arguments: arguments, result: result});
		}
		function closureRequest(name:String, output:IrType, receiver:IrType):Void
			switch output {
				case Function(arguments, result): request(name, [receiver].concat(arguments), result);
				default: throw new InternalError('Invalid typed dispatch method reference "$name"');
			}
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.Call || opcode == IrOpcode.InstanceClosure) {
					var name = body.symbol(row).name;
					if (name.startsWith(PREFIX)) {
						if (opcode == IrOpcode.Call)
							request(name, [for (index in 0...body.operandCount(row))
								body.valueType(body.operand(row, index))], body.valueType(body.output(row)));
						else
							closureRequest(name, body.valueType(body.output(row)),
								body.valueType(body.operand(row, 0)));
					}
				}
				row = body.nextRow(row);
			}
		}
		if (found == null)
			return [];
		return found;
	}

	/** The dispatchers `functions` ask for, and their entries; `site` names the place in the pipeline it runs at (`requests`). */
	public static function generate(functions:Array<IrFunction>, declarations:IrProgramIndex, site:IrTypedDispatchSite,
			?stageMemos:compiler.ir.reuse.IrStageMemos, ?builder:IrBodyBuilder,
			?createdClasses:Map<String, Bool>, ?interfaceBoxes:Map<String, Bool>,
			?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):Void {
		var start = functions.length;
		// What the changes say of the functions given, read before the overlay below updates them for the functions this leaves.
		var received = changes == null ? 0 : changes.producer,
			told = changes != null && changes.previous != 0 && changes.previousPositions == null
				? changes.current : null,
			toldPrevious = changes == null ? 0 : changes.previous,
			toldPrefix = changes == null ? 0 : changes.prefix;
		inline function overlaid(places:Null<Array<Int>>, made:Null<Array<IrFunction>>):Void
			if (changes != null) {
				if (stageMemos == null)
					changes.clear();
				else
					stageMemos.overlaid(site.name, changes, places, made, start);
			}
		var summaryRun = changes == null ? null : changes.outputRun(functions.length);
		var collected = IrTypedDispatch.requests(functions, stageMemos, site, summaryRun);
		if (collected.length == 0) {
			overlaid(NO_PLACES, NO_FUNCTIONS);
			return;
		}
		var requests:Map<String, {arguments:Array<IrType>, result:IrType}> = [];
		function request(name:String, signature:{arguments:Array<IrType>, result:IrType}):Void {
			var previous = requests.get(name);
			if (previous != null && (!IrVerifier.sameType(previous.result, signature.result)
				|| previous.arguments.length != signature.arguments.length))
				throw new InternalError('Conflicting typed dispatch "$name"');
			if (previous != null) for (index in 0...signature.arguments.length)
				if (!IrVerifier.sameType(previous.arguments[index], signature.arguments[index]))
				throw new InternalError('Conflicting typed dispatch "$name"');
			requests.set(name, signature);
		}
		for (found in collected)
			request(found.name, {arguments: found.arguments, result: found.result});
		var sorted:Array<{name:String, signature:{arguments:Array<IrType>, result:IrType}}> = [
			for (name => signature in requests) {
				name: name, signature: signature
			}
		];
		sorted.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		var objects = declarations.objects(), interfaces = declarations.interfaces();
		var cacheSite = stageMemos == null ? 0 : stageMemos.warmSite(site.name),
			cache = stageMemos != null ? stageMemos.typedDispatchCaches.active(stageMemos.checks, cacheSite) : null;
		if (cache != null && stageMemos != null
			&& functions.length == cache.functionsIn.length
			&& sameRequestEntries(cache.requests, sorted)
			&& compiler.ir.IrDeclarationEquality.sameNameSet(cache.createdClasses, createdClasses)
			&& compiler.ir.IrDeclarationEquality.sameNameSet(cache.interfaceBoxes, interfaceBoxes)
			&& compiler.ir.IrDeclarationEquality.sameObjects(cache.objects, objects)
			&& compiler.ir.IrDeclarationEquality.sameInterfaces(cache.interfaces, interfaces)) {
			var ok = true, dirty:Array<Int> = [], prevIn = cache.functionsIn;
			// Told what changed since the functions `functionsIn` holds, only those and what follows the producer's prefix differ.
			var candidates = told != null && toldPrevious == cache.received ? told : null,
				scanFrom = candidates != null ? toldPrefix : 0;
			inline function holds(i:Int):Bool {
				var fn = functions[i], prev = prevIn[i];
				if (fn == prev)
					return true;
				if (fn.symbol.functionKey() != prev.symbol.functionKey()
					|| !compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)
					|| cache.sensitiveNames.exists(fn.symbol.symbolId()))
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
				stageMemos.typedDispatchCaches.changeInPlace(cacheSite);
				for (i in dirty)
					prevIn[i] = functions[i];
				cache.received = received;
				var db = stageMemos.database;
				if (cache.derivedSlots.length > 0) {
					var derivedKind = stageMemos.sharedStage("ir-derived", true).functions;
					for (slot in cache.derivedSlots)
						derivedKind.hold(db, slot);
				}
				stageMemos.stageFacts.markStageLive(db, site.name + ":helpers");
				var places:Array<Int> = [], made:Array<IrFunction> = [];
				for (placement in cache.placements) {
					if (placement.index < functions.length)
						functions[placement.index] = placement.fn;
					else
						functions.push(placement.fn);
					places.push(placement.index);
					made.push(placement.fn);
				}
				overlaid(places, made);
				return;
			}
		}
		var cacheInput = stageMemos != null && !stageMemos.checks ? functions.copy() : null;
		// In a session each dispatcher and entry is last build's while what it is made of prints the same.
		var helpers = new compiler.ir.pipeline.IrDerivedHelpers(site.name, stageMemos, builder);
		var byName = IrObjectTable.ofIndex(declarations),
			byFunction = new IrFunctionIndex("typed-interface-dispatch", functions,
				stageMemos == null ? null : stageMemos.functions),
			// By the number of each function's name (`IrSymbol.functionKey`), its position plus one: no table of names.
			positions:Array<Int> = [];
		positions.resize(IrSymbol.functionKeysGiven());
		for (index in 0...functions.length)
			place(positions, functions[index].symbol.functionKey(), index);
		var depths:Map<String, Int> = [];
		function depth(object:IrObject):Int {
			var known = depths.get(object.name);
			if (known != null)
				return known;
			var base = object.base == null ? null : byName.get(object.base),
				count = base == null ? 1 : depth(base) + 1;
			depths.set(object.name, count);
			return count;
		}
		function isManagedReference(type:IrType):Bool {
			return switch type {
				case Obj(nameSym): var name = nameSym.name();
					var object = byName.get(name);
					object == null || !object.isValue;
				case Nullable(I32 | I64 | F32 | F64 | Bool): true;
				case Nullable(inner): isManagedReference(inner);
				case Dyn | Virtual(_) | Structure(_) | Enum(_) | Bytes | ManagedBytes | Array(_) | Function(_,
					_) | Iterator(_) | Abstract(_): true;
				default: false;
			};
		}
		// A sized result is carried in its compute type (`IrBuilder.call`).
		function carriersCompatible(a:IrType, b:IrType):Bool
			return IrVerifier.sameType(IrTypeTools.valueType(a), IrTypeTools.valueType(b))
				|| (isManagedReference(a) && isManagedReference(b));
		// What each dispatcher is made of, by its name: what its helpers read (`DISPATCH`).
		var plans:Map<String, String> = [];
		helpers.print = (_, key) -> plans.get(key) ?? "";
		var placements:Null<Array<compiler.ir.reuse.IrWarmRecords.IrTypedDispatchPlacement>> = cacheInput != null
			? [] : null;
		var sensitiveNames:Null<SymbolMap<Bool>> = cacheInput != null ? new SymbolMap<Bool>() : null;
		function add(made:IrFunction):Void {
			var sensitive = sensitiveNames;
			if (sensitive != null)
				sensitive.set(made.symbol.symbolId(), true);
			var key = made.symbol.functionKey(), index = positionOf(positions, key);
			var placementList = placements;
			if (index < 0) {
				var targetIndex = functions.length;
				place(positions, key, targetIndex);
				functions.push(made);
				if (placementList != null)
					placementList.push({index: targetIndex, fn: made});
			} else {
				functions[index] = made;
				if (placementList != null)
					placementList.push({index: index, fn: made});
			}
		}
		// Every dispatcher is planned before any is made, so outside a session they are made on threads (`IrDerivedHelpers.makeAll`).
		var jobs:Array<compiler.ir.pipeline.IrDerivedHelpers.IrDerivedJob> = [],
			// By job: null for an entry; for a dispatcher, whether the program has it already.
			replaces:Array<Null<Bool>> = [];
		for (entry in sorted) {
			var name = entry.name,
				signature = entry.signature,
				contract = "",
				method = "";
			switch IrSymbol.of(name).request {
				case TypedDispatch(c, m) if (signature.arguments.length > 0):
					contract = c;
					method = m;
				default:
					throw new InternalError('Invalid typed dispatch "$name"');
			}
			var receiverType = signature.arguments[0];
			if (!IrVerifier.sameType(receiverType, Virtual(SymbolTable.intern(contract))))
				throw new InternalError('Invalid typed dispatch receiver for "$name"');
			var existing = byFunction.get(name);
			if (existing != null) {
				if (!IrVerifier.sameType(existing.result, signature.result)
					|| existing.arguments.length != signature.arguments.length)
					throw new InternalError('Conflicting typed dispatch "$name"');
				for (index in 0...signature.arguments.length)
					if (!IrVerifier.sameType(existing.arguments[index].type, signature.arguments[index]))
						throw new InternalError('Conflicting typed dispatch "$name"');
			}
			var candidates = [
				for (object in declarations.implementorsOf(contract))
					if (!object.isValue
					&& (createdClasses == null || createdClasses.exists(object.name)
					|| (interfaceBoxes != null && interfaceBoxes.exists(object.name))))
					object
			];
			candidates.sort((a, b) -> {
				var order = depth(b) - depth(a);
				return order == 0 ? std.Comparison.compare(a.name, b.name) : order;
			});
			// The candidates with a method that takes the call's arguments, or the variable of an interface variable's hidden
			// accessor, each with what its entry calls, reads or writes (`IrInterfaceDispatch.memberOf`).
			var targets:Array<TypedTarget> = [];
			for (candidate in candidates) {
				var valueName = candidate.boxedValue;
				var member = IrInterfaceDispatch.memberOf(valueName ?? candidate.name, method,
					signature.arguments.length,
					declarations, byName, byFunction);
				if (member != null)
					targets.push({
						candidate: candidate,
						valueName: valueName,
						implementation: member.implementation,
						field: member.field
					});
			}
			if (sensitiveNames != null) {
				sensitiveNames.set(SymbolTable.intern(name), true);
				for (target in targets)
					if (target.implementation != null)
						sensitiveNames.set(target.implementation.symbol.symbolId(), true);
			}
			if (stageMemos != null)
				plans.set(name, planText(signature, targets, byName));
			for (target in targets) {
				var candidate = target.candidate,
					valueName = target.valueName,
					implementation = target.implementation,
					field = target.field;
				var entryName = adapterName(name, candidate.name);
				replaces.push(null);
				jobs.push({name: entryName, make: reader -> {
					reader.read(DISPATCH, name);
					var targetValueName = valueName,
						targetImplementation = implementation,
						targetField = field;
					var entry = new IrBuilder(),
						dynamicValue = entry.argument("receiver", Dyn),
						entryArgs =
							[for (index in 1...signature.arguments.length) entry.argument('argument${index - 1}',
							signature.arguments[index])];
					var compatible = true;
					if (targetField != null) {
						var type = compiler.ir.IrTypeTools.valueType(targetField.type);
						compatible = entryArgs.length == 0 ? carriersCompatible(signature.result,
							type) : carriersCompatible(entryArgs[0].type, type);
					} else if (targetImplementation != null) {
						for (index in 0...entryArgs.length)
							if (!carriersCompatible(entryArgs[index].type,
								targetImplementation.arguments[index + 1].type))
								compatible = false;
						if (!carriersCompatible(signature.result, targetImplementation.result)) compatible = false;
					}
					if (!compatible)
						entry.throwValue(entry.toDyn(entry.constString('Invalid implementation for $contract.$method')));
					else if (targetField != null)
						IrInterfaceDispatch.accessField(entry, signature, entryArgs,
							targetValueName ?? candidate.name, targetField,
							entry.safeCast(dynamicValue, Obj(SymbolTable.intern(candidate.name))), byName);
					else {
						var implementation:IrFunction = cast targetImplementation,
							concrete = entry.safeCast(dynamicValue, Obj(SymbolTable.intern(candidate.name))),
							receiver = targetValueName == null ? concrete : entry.fieldGet(concrete,
								IrValueInterfaceBoxes.PAYLOAD,
								Obj(SymbolTable.intern(targetValueName))),
							adapted = [for (index in 0...entryArgs.length)
								IrGenericOwnerErasure.convert(entry, entryArgs[index],
								implementation.arguments[index + 1].type, byName)],
							result = entry.call(implementation.name, [receiver].concat(adapted), implementation.result);
						entry.returnValue((switch signature.result {
							case Void: true;
							default: false;
						}) ? result : IrGenericOwnerErasure.convert(entry, result, signature.result, byName));
					}
					entry.finish(entryName, signature.result, Provider(Obj(SymbolTable.intern(candidate.name)),
						ProviderOperations.detailed(ProviderOperation.TypedDispatchEntry, name)));
				}
				});
			}
			replaces.push(existing != null);
			jobs.push({name: name, make: reader -> {
				reader.read(DISPATCH, name);
				var builder = new IrBuilder(),
					receiver = builder.argument("receiver", receiverType),
					arguments = [for (index in 1...signature.arguments.length) builder.argument('argument$index',
						signature.arguments[index])],
					dynamicReceiver = builder.toDyn(receiver);
				for (target in targets) {
					var matched = builder.createBlock(), next = builder.createBlock();
					builder.branch(builder.call("__std_is_of_type", [
						dynamicReceiver,
						builder.typeValue(Obj(SymbolTable.intern(target.candidate.name)))
					], Bool), matched, next);
					builder.select(matched);
					builder.returnValue(builder.call(adapterName(name, target.candidate.name),
						[dynamicReceiver].concat(arguments), signature.result));
					builder.select(next);
				}
				builder.throwValue(builder.toDyn(builder.constString('Invalid receiver for $contract.$method')));
				builder.finish(name, signature.result, Provider(receiverType,
					ProviderOperations.detailed(ProviderOperation.DynamicDispatch, name)));
			}
			});
		}
		var made = helpers.makeAll(jobs);
		for (at in 0...made.length) {
			var generated = made[at], name = jobs[at].name, replacing = replaces[at];
			if (replacing == null)
				add(generated);
			else if (!replacing) {
				var targetIndex = functions.length;
				functions.push(generated);
				if (placements != null)
					placements.push({index: targetIndex, fn: generated});
			} else {
				var index = positionOf(positions, IrSymbol.of(name).functionKey());
				if (index < 0) throw new InternalError('Missing typed dispatcher index "$name"');
				functions[index] = generated;
				if (placements != null)
					placements.push({index: index, fn: generated});
			}
		}
		if (cacheInput != null && stageMemos != null && !stageMemos.checks && placements != null
			&& sensitiveNames != null) {
			var derivedQueries = stageMemos.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				derivedSlots:Array<Int> = [];
			for (placement in placements) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey(site.name,
					placement.fn.symbol.functionKey()));
				if (slot >= 0)
					derivedSlots.push(slot);
			}
			var savedFunctionsIn:Array<IrFunction> = cacheInput,
				savedSensitiveNames:SymbolMap<Bool> = sensitiveNames,
				savedPlacements:Array<compiler.ir.reuse.IrWarmRecords.IrTypedDispatchPlacement> = placements;
			stageMemos.typedDispatchCaches.setAt(cacheSite, {
				received: received,
				requests: [for (item in sorted) {
					name: item.name,
					arguments: item.signature.arguments,
					result: item.signature.result
				}],
				objects: objects.copy(),
				interfaces: interfaces.copy(),
				createdClasses: createdClasses == null ? null : createdClasses.copy(),
				interfaceBoxes: interfaceBoxes == null ? null : interfaceBoxes.copy(),
				functionsIn: savedFunctionsIn,
				sensitiveNames: savedSensitiveNames,
				placements: savedPlacements,
				derivedSlots: derivedSlots
			});
		}
		// Every function made here is frozen and settled via `IrDerivedHelpers` (`ir-derived`), so the next build can compare directly.
		if (placements != null) {
			var places:Array<Int> = [], made:Array<IrFunction> = [];
			for (placement in placements) {
				places.push(placement.index);
				made.push(placement.fn);
			}
			overlaid(places, made);
		} else
			overlaid(null, null);
	}

	@:processWide("an empty array, only ever read")
	static final NO_PLACES:Array<Int> = [];

	@:processWide("an empty array, only ever read")
	static final NO_FUNCTIONS:Array<IrFunction> = [];

	static function sameRequestEntries(cached:Array<IrTypedDispatchRequest>,
			current:Array<{name:String, signature:{arguments:Array<IrType>, result:IrType}}>):Bool {
		if (cached.length != current.length)
			return false;
		for (index in 0...cached.length) {
			var a = cached[index], b = current[index];
			if (a.name != b.name || !IrVerifier.sameType(a.result, b.signature.result)
				|| !compiler.ir.IrDeclarationEquality.sameTypes(a.arguments, b.signature.arguments))
				return false;
		}
		return true;
	}

	/** The fact of a dispatcher's name: the text of what it and its entries are made of (`planText`). */
	static inline final DISPATCH = 0;

	/**
	 * What a dispatcher of `signature` and its entries are made of: each target in order, with the method its entry calls and
	 * that method's signature, and whether each object those types name is a value, which their conversions read.
	 */
	static function planText(signature:{arguments:Array<IrType>, result:IrType}, targets:Array<TypedTarget>,
			objects:IrObjectTable):String {
		var lines = [IrTypeIdentity.listText(signature.arguments) + ":" + IrTypeIdentity.text(signature.result)],
			named:Map<String, Bool> = [];
		function note(type:IrType):Void
			switch type {
				case Obj(nameSym): var name = nameSym.name();
					named.set(name, true);
				case Nullable(inner): note(inner);
				default:
			}
		for (type in signature.arguments) note(type);
		note(signature.result);
		for (target in targets) {
			var implementation = target.implementation,
				field = target.field,
				head = target.candidate.name + " " + (target.valueName ?? "") + " ";
			if (field != null) {
				lines.push(head + "field " + field.name + ":" + IrTypeIdentity.text(field.type));
				note(field.type);
			} else if (implementation != null) {
				lines.push(head + implementation.name + " "
					+ IrTypeIdentity.listText([for (argument in implementation.arguments) argument.type]) + ":"
					+ IrTypeIdentity.text(implementation.result));
				for (argument in implementation.arguments) note(argument.type);
				note(implementation.result);
			}
		}
		var names = [for (name in named.keys()) name];
		std.Comparison.sort(names);
		for (name in names) {
			var object = objects.get(name);
			lines.push(name + (object == null ? " undeclared" : object.isValue ? " value" : " reference"));
		}
		return lines.join("\n");
	}

	/** Records that the function whose name's number is `key` is at `position` (`generate`'s positions). */
	static function place(positions:Array<Int>, key:Int, position:Int):Void {
		if (key >= positions.length)
			positions.resize(key + 1 + (key >> 1));
		positions[key] = position + 1;
	}

	/** Where the function whose name's number is `key` is, or -1. */
	static function positionOf(positions:Array<Int>, key:Int):Int
		return key < positions.length ? positions[key] - 1 : -1;
}

/**
 * `IrTypedDispatch.rewriteValueCalls` per function (`IrFunctionPass`): the rewrite reads, for each object a call's types
 * name, whether it is a value object (`VALUE`), and for each method value's interface whether it is one (`CONTRACT`).
 */
class IrTypedInterfaceCalls extends IrFunctionPass {
	static inline final VALUE = 0;
	static inline final CONTRACT = 1;

	/** The declarations' maps (`IrProgramIndex`), which nothing here writes. */
	final objects:IrObjectTable;

	final contracts:Map<String, IrInterface>;

	final builder:Null<IrBodyBuilder>;

	public function new(declarations:IrProgramIndex, ?builder:IrBodyBuilder) {
		this.declarations = declarations;
		objects = IrObjectTable.ofIndex(declarations);
		contracts = declarations.interfacesByName();
		this.builder = builder;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int {
		if (kind == CONTRACT)
			return contracts.exists(key) ? 1 : 0;
		var object = objects.get(key);
		return object != null && object.isValue ? 1 : 0;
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

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var objSame = stage.sameObjects(declarations.objects());
		var intSame = stage.sameInterfaces(declarations.interfaces());
		return objSame && intSame;
	}

	final declarations:IrProgramIndex;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		function isValue(type:IrType):Bool
			return switch type {
				case Obj(nameSym): var name = nameSym.name();
					reader.read(VALUE, name) == 1;
				default: false;
			};
		function isContract(name:String):Bool
			return reader.read(CONTRACT, name) == 1;
		var source = fn.encodedBody();
		if (!IrTypedDispatch.rewriteBodyValueCalls(source, isValue, isContract, false))
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, workerBuilder);
		IrTypedDispatch.rewriteBodyValueCalls(edit.acquire(workerBuilder), isValue, isContract, true);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}

/** A class a typed dispatcher takes: the method its entry calls, or the variable it reads or writes (`IrInterfaceDispatch.memberOf`). */
private typedef TypedTarget = {
	final candidate:IrObject;
	final valueName:Null<String>;
	final implementation:Null<IrFunction>;
	final field:Null<IrObjectField>;
}
