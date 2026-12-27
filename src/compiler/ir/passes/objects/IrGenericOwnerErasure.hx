package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.pipeline.IrDerivedHelpers;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.ProgramFacts;
import compiler.semantic.GeneratedNames;

/**
 * What one function asks the generic owner stage for (`IrGenericOwnerErasure.requests`): a method reference
 * (`METHOD_REFERENCE`: its receiver type as the one argument, its closure type as the result), an erased operation (`ERASED`: its
 * call's argument and result types) or an erased owner's type test (`TYPE_TEST`: the name alone).
 */
typedef IrErasureRequest = {
	final kind:Int;
	final name:String;
	final arguments:Array<IrType>;
	final result:IrType;
}

/** Operations through G<Dynamic> dispatch to the physical owner without changing object identity. */
class IrGenericOwnerErasure {
	/** How a summary of requests is stored (`IrStageMemos.summary`). */
	public static function summaryItems():compiler.ir.reuse.IrStageMemos.IrSummaryItems<IrErasureRequest>
		return new compiler.ir.reuse.IrStageMemos.IrSummaryItems<IrErasureRequest>((request, table, output) -> {
			output.int(request.kind);
			output.text(request.name);
			compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypes(request.arguments, table, output);
			output.int(table.typeIndex(request.result));
		}, (table, input, _) -> {
			var kind = input.int(),
				name = input.text(),
				arguments = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypes(table, input);
			({
				kind: kind,
				name: name,
				arguments: arguments,
				result: table.typeAt(input.int())
			}:IrErasureRequest);
		});

	public static inline final METHOD_REFERENCE = 0;
	public static inline final ERASED = 1;
	public static inline final TYPE_TEST = 2;

	/** The summary of what each function asks for, read at the stage `site` (`requests`). */
	public static function requestsAt(site:String):compiler.ir.reuse.IrStageMemos.IrSummaryKey<IrErasureRequest>
		return new compiler.ir.reuse.IrStageMemos.IrSummaryKey<IrErasureRequest>("erasure-requests:" + site,
			summaryItems());

	/** What each function asks for at this stage (`requestsAt`). */
	@:processWide("a step's declaration, only ever read")
	public static final REQUESTS = requestsAt(STAGE);

	/**
	 * What `functions` ask for, each request once: in a session, the summary `asked` of what each function asks for, the step
	 * reading them (`IrContributionSummary`), read again only of a function that changed; else read now, in program order.
	 */
	public static function requests(functions:Array<IrFunction>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>,
			asked:compiler.ir.reuse.IrStageMemos.IrSummaryKey<IrErasureRequest>):Array<IrErasureRequest> {
		if (stageMemos == null) {
			var count = functions.length,
				threads = count >= 64 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1) {
				var perFunction:Array<Null<haxe.ds.ReadOnlyArray<IrErasureRequest>>> = [];
				perFunction.resize(count);
				compiler.core.Parallel.forEachWith(count, threads, () -> 0,
					(index, _) -> perFunction[index] = readRequests(functions[index]));
				var result:Array<IrErasureRequest> = [];
				for (index in 0...count) {
					var items = perFunction[index];
					if (items != null)
						for (request in items)
							result.push(request);
				}
				return result;
			}
			return [for (fn in functions) for (request in readRequests(fn)) request];
		}
		var summary = asked.of(stageMemos);
		return summary.collect(stageMemos.database, functions, readRequests, requestText, stageMemos.checks,
			"generic owner requests");
	}

	/** What tells two requests apart: their kind, name and signature. */
	static function requestText(request:IrErasureRequest):String
		return request.kind + " " + request.name + " " + IrTypeIdentity.listText(request.arguments) + ":"
			+ IrTypeIdentity.text(request.result);

	/** Whether two functions ask for the same erased operations, type tests, and method references. */
	public static function hasNoRequests(fn:IrFunction):Bool
		return readRequests(fn).length == 0;

	public static function sameFunctionRequests(left:IrFunction, right:IrFunction):Bool {
		var a = readRequests(left), b = readRequests(right);
		if (a.length != b.length)
			return false;
		for (i in 0...a.length) {
			var x = a[i], y = b[i];
			if (x.kind != y.kind || x.name != y.name || !IrVerifier.sameType(x.result, y.result)
				|| !sameTypes(x.arguments, y.arguments))
				return false;
		}
		return true;
	}

	static function readRequests(fn:IrFunction):haxe.ds.ReadOnlyArray<IrErasureRequest> {
		var found:Null<Array<IrErasureRequest>> = null;
		function add(kind:Int, name:String, arguments:Array<IrType>, result:IrType):Void {
			var list = found;
			if (list == null)
				found = list = [];
			list.push({kind: kind, name: name, arguments: arguments, result: result});
		}
		function call(name:String, arguments:Array<IrType>, result:IrType):Void
			if (GeneratedNames.isErasedOperation(name))
				add(ERASED, name, arguments, result);
			else if (StringTools.startsWith(name, TYPE_TEST_PREFIX))
				add(TYPE_TEST, name, [], Void);
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case compiler.ir.IrOpcode.Call:
						var name = body.symbol(row).name;
						if (GeneratedNames.isErasedOperation(name)
							|| StringTools.startsWith(name, TYPE_TEST_PREFIX))
							call(name, [for (index in 0...body.operandCount(row)) body.valueType(body.operand(row,
								index))],
								body.valueType(body.output(row)));
					case compiler.ir.IrOpcode.InstanceClosure:
						var name = body.symbol(row).name;
						if (compiler.ir.gen.IrMethodReferences.isReference(name))
							add(METHOD_REFERENCE, name, [body.valueType(body.operand(row, 0))],
								body.valueType(body.output(row)));
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (found == null)
			return [];
		return found;
	}

	static inline final TYPE_TEST_PREFIX = "$generic-type-test:";
	/** Whether `name` is an operation through an erased generic owner (`$generic-erased:Owner:get|set|call:member`). */
	public static inline function isOperation(name:String):Bool
		return GeneratedNames.isErasedOperation(name);

	/** The erased-generic call a bound method of an erased owner makes (see IrMethodReferences). */
	public static inline function erasedCallName(owner:String, member:String):String
		return GeneratedNames.erasedOperation(owner, "call", member);

	public static function typeTestName(owner:String, exact:Bool):String
		return TYPE_TEST_PREFIX + (exact ? "exact:" : "instance:") + owner;

	/** What an operation reads (`IrDerivedHelpers`): what it dispatches to (`operationText`), by its name. */
	static inline final OPERATION = 0;

	/** What a type test reads: the classes whose generic owner it is, by the owner's name. */
	static inline final TESTED = 1;

	/**
	 * Generate only the operations that occur in typed code, before value-field lowering. Each is made through `helpers`
	 * (`IrDerivedHelpers`), reading what it dispatches to, so a session's operation whose classes are unchanged is last build's.
	 */
	public static function generate(facts:ProgramFacts, functions:Array<IrFunction>, declarations:IrProgramIndex,
			?stageMemos:compiler.ir.reuse.IrStageMemos, ?helpers:IrDerivedHelpers):Void {
		var objects = declarations.objects(),
			derived = helpers ?? new IrDerivedHelpers(STAGE),
			byName = IrObjectTable.ofIndex(declarations),
			plans:Map<String, ErasedPlan> = [],
			tested:Map<String, Array<String>> = [];
		derived.print = (kind, key) -> switch kind {
			case OPERATION:
				var plan = plans.get(key);
				plan == null ? "" : operationText(plan, byName);
			case TESTED: (tested.get(key) ?? []).join("\n");
			case _: "";
		};
		var asked = IrGenericOwnerErasure.requests(functions, stageMemos, REQUESTS);
		generateTypeTests(facts, functions, asked, objects, tested, derived);
		var requests:Map<String, {arguments:Array<IrType>, result:IrType}> = [];
		for (request in asked)
			if (request.kind == ERASED) {
				var name = request.name,
					signature = {arguments: request.arguments, result: request.result},
					previous = requests.get(name);
				if (previous != null && (!IrVerifier.sameType(previous.result, signature.result)
					|| !sameTypes(previous.arguments, signature.arguments)))
					throw new InternalError('Conflicting erased generic operation "$name"');
				requests.set(name, signature);
			}
		if (compiler.core.Maps.isEmpty(requests))
			return;
		var byFunction = new IrFunctionIndex(STAGE, functions, stageMemos == null ? null : stageMemos.functions);
		var sorted = [for (name => signature in requests) {
			name: name, signature: signature
		}];
		sorted.sort((a, b) -> Reflect.compare(a.name, b.name));
		var candidatesByOwner:Map<String, Array<IrObject>> = [],
			depthByName:Map<String, Int> = [];
		function cachedDepth(object:IrObject):Int {
			var known = depthByName.get(object.name);
			if (known != null)
				return known;
			var value = depth(object, byName);
			depthByName.set(object.name, value);
			return value;
		}
		for (entry in sorted) {
			var name = entry.name,
				signature = entry.signature,
				owner = "",
				operation = "",
				member = "";
			switch IrSymbol.of(name).request {
				case GenericErased(o, op, m) if (signature.arguments.length > 0 && (switch (signature.arguments[0]) {
					case Dyn: true;
					default: false;
				})): owner = o;
				operation = op;
				member = m;
				default:
					throw new InternalError('Invalid erased generic operation "$name"');
			}
			var candidates = candidatesByOwner.get(owner);
			if (candidates == null) {
				candidates =
					[for (object in objects) if (!object.isValue && derivesFrom(facts, object, owner, byName)) object];
				candidates.sort((a, b) -> cachedDepth(b) - cachedDepth(a));
				candidatesByOwner.set(owner, candidates);
			}
			// An exact-class arm per candidate, the owner's own layout first, then the rest most derived first.
			var arms = [for (candidate in candidates) armOf(candidate, operation, member, byName, byFunction)];
			arms.sort((a, b) -> (a.object == owner ? 0 : 1) - (b.object == owner ? 0 : 1));
			var own = byName.get(owner),
				ownArm = own == null ? null : armOf(own, operation, member, byName, byFunction),
				fast = own != null && !own.isValue && ownArm != null && (ownArm.field != null || ownArm.method != null),
				direct = fast && allInheritOwner(candidates, owner, byName)
					&& (operation != "call" || candidates.length == 1);
			var activeCount = 0;
			for (arm in arms)
				if (arm.field != null || arm.method != null)
					activeCount++;
			var plan:ErasedPlan = {
				owner: owner,
				operation: operation,
				member: member,
				arguments: signature.arguments,
				result: signature.result,
				arms: arms,
				own: fast ? ownArm : null
			};
			plans.set(name, plan);
			if (!fast) {
				functions.push(derived.make(name, reader -> {
					reader.read(OPERATION, name);
					dispatchOf(plan, name, name, byName, ProviderOperations.detailed(ProviderOperation.GenericErased,
						operation + ":" + member), false, false);
				}));
				continue;
			}
			if (direct) {
				// Every runtime layout for this erased owner inherits `Obj(owner)` directly (no sibling specialized layout):
				// cast straight to `Obj(owner)` and perform the operation in one straight-line block with no dispatch helper.
				functions.push(derived.make(name, reader -> {
					reader.read(OPERATION, name);
					directPathOf(plan, name, byName);
				}));
				continue;
			}
			if (operation != "call" && activeCount <= 2) {
				// At most two layouts (the owner and one specialization): inline both arms directly without a dispatch call.
				functions.push(derived.make(name, reader -> {
					reader.read(OPERATION, name);
					dispatchOf(plan, name, name, byName, ProviderOperations.detailed(ProviderOperation.GenericErased,
						operation + ":" + member), true, false);
				}));
				continue;
			}
			// When the owner's own class has the member, the operation's name is a fast path the inliner places at each call
			// site: its own class's arm, else a call to the full accessor (the dispatch, which skips `own`).
			var dispatch = GeneratedNames.erasedDispatch(owner, operation, member);
			functions.push(derived.make(dispatch, reader -> {
				reader.read(OPERATION, name);
				dispatchOf(plan, name, dispatch, byName,
					ProviderOperations.detailed(ProviderOperation.GenericErased,
					operation + ":" + member + ":dispatch"), false, true);
			}));
			functions.push(derived.make(name, reader -> {
				reader.read(OPERATION, name);
				fastPathOf(plan, name, dispatch, byName);
			}));
		}
	}

	public static inline final STAGE = "generic-owner-erasure";

	/** The arm of `operation` on `object`: the field it reads or writes, or the method it calls, found along its bases. */
	static function armOf(object:IrObject, operation:String, member:String, byName:IrObjectTable,
			byFunction:IrFunctionIndex):ErasedArm
		return {
			object: object.name,
			field: operation == "call" ? null : findField(object, member, byName),
			method: operation == "call" ? findMethod(object, member, byName, byFunction) : null
		};

	/** The text of what an operation's functions are made of: its signature, its arms and the conversions they make. */
	static function operationText(plan:ErasedPlan, byName:IrObjectTable):String {
		var parts = [
			'${plan.owner} ${plan.operation} ${plan.member}',
			[for (argument in plan.arguments) IrTypeIdentity.text(argument)].join(" "),
			conversionText(plan.result, byName)
		];
		function arm(label:String, arm:ErasedArm):Void {
			var field = arm.field, method = arm.method;
			if (field != null)
				parts.push('$label ${arm.object} field ${conversionText(IrTypeTools.valueType(field.type), byName)}');
			else if (method != null)
				parts.push('$label ${arm.object} method ${IrTypeIdentity.text(method.result)} '
					+ [for (argument in method.arguments) conversionText(argument.type, byName)].join(" "));
			else
				parts.push('$label ${arm.object} none');
		}
		for (entry in plan.arms)
			arm("exact", entry);
		var own = plan.own;
		if (own != null)
			arm("own", own);
		return parts.join("\n");
	}

	/** The operation on one class, its receiver already cast to it, emitted by `b` with its arguments `values`. */
	static function emitArm(b:IrBuilder, plan:ErasedPlan, name:String, values:Array<IrValue>, arm:ErasedArm,
			target:IrValue,
			byName:IrObjectTable):Void {
		var field = arm.field, method = arm.method;
		switch plan.operation {
			case "get" if (field != null):
				var scalar = IrNullableScalarFlow.splitScalar(byName, arm.object, plan.member);
				b.returnValue(convert(b, scalar == null ? b.fieldGet(target, plan.member,
					IrTypeTools.valueType(field.type)) : IrNullableScalarFlow.readSplit(b, target, plan.member, scalar),
					plan.result, byName));
			case "set" if (field != null && values.length == 1):
				var scalar = IrNullableScalarFlow.splitScalar(byName, arm.object, plan.member),
					value = convert(b, values[0], IrTypeTools.valueType(field.type), byName);
				if (scalar == null)
					b.fieldSet(target, plan.member, value);
				else
					IrNullableScalarFlow.writeSplit(b, target, plan.member, scalar, value);
				b.returnValue(b.constVoid());
			case "call" if (method != null):
				if (method.arguments.length != values.length + 1)
					throw new InternalError('Incompatible erased method "$name"');
				var adapted = [
					for (index in 0...values.length)
						convert(b, values[index], method.arguments[index + 1].type, byName)
				],
					result = b.methodCall(target, plan.member, adapted, method.result);
				b.returnValue((switch (plan.result) {
					case Void: true;
					default: false;
				}) ? result : convert(b, result, plan.result, byName));
			default:
				throw new InternalError('Invalid erased generic operation "$name"');
		}
	}

	/**
	 * The full accessor of the operation `name`, as the function `functionName`: an exact-class arm per class of the owner's family, a
	 * type compare and a cast that cannot fail (IrExactTypeFacts). Every object of the family is of one of those classes: Haxeon makes
	 * no HashLink virtual that could stand for one, so a receiver no arm takes is invalid.
	 */
	static function dispatchOf(plan:ErasedPlan, name:String, functionName:String, byName:IrObjectTable,
			detail:ProviderOperation, inlineHint:Bool, skipOwn:Bool):IrFunction {
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", Dyn),
			arguments = [for (index in 1...plan.arguments.length) builder.argument('argument$index',
				plan.arguments[index])];
		for (arm in plan.arms) {
			if ((arm.field == null && arm.method == null) || (skipOwn && arm.object == plan.owner))
				continue;
			var matched = builder.createBlock(),
				next = builder.createBlock(),
				type:IrType = Obj(SymbolTable.intern(arm.object));
			builder.branch(builder.exactTypeTest(receiver, type), matched,
				next);
			builder.select(matched);
			emitArm(builder, plan, name, arguments, arm, builder.safeCast(receiver, type), byName);
			builder.select(next);
		}
		builder.throwValue(builder.toDyn(builder.constString('Invalid receiver for ${plan.owner}.${plan.member}')));
		return builder.finish(functionName, plan.result, Provider(Obj(SymbolTable.intern(plan.owner)), detail), null,
			inlineHint);
	}

	/** Direct straight-line accessor when every candidate layout inherits `Obj(plan.owner)` directly. */
	static function directPathOf(plan:ErasedPlan, name:String, byName:IrObjectTable):IrFunction {
		var own = plan.own;
		if (own == null)
			throw new InternalError('The erased operation "$name" has no direct path');
		var direct = new IrBuilder(),
			receiver = direct.argument("receiver", Dyn),
			arguments = [
				for (index in 1...plan.arguments.length)
					direct.argument('argument$index', plan.arguments[index])
			],
			ownType:IrType = Obj(SymbolTable.intern(plan.owner));
		emitArm(direct, plan, name, arguments, own, direct.safeCast(receiver, ownType), byName);
		return direct.finish(name, plan.result, Provider(ownType,
			ProviderOperations.detailed(ProviderOperation.GenericErased, plan.operation + ":" + plan.member)), null,
			true);
	}

	/** The fast path `name` of an operation whose owner's own class has the member: that class's arm, else `dispatch`. */
	static function fastPathOf(plan:ErasedPlan, name:String, dispatch:String, byName:IrObjectTable):IrFunction {
		var own = plan.own;
		if (own == null)
			throw new InternalError('The erased operation "$name" has no fast path');
		var fast = new IrBuilder(),
			fastReceiver = fast.argument("receiver", Dyn),
			fastArguments = [
				for (index in 1...plan.arguments.length)
					fast.argument('argument$index', plan.arguments[index])
			],
			matched = fast.createBlock(),
			other = fast.createBlock(),
			ownType:IrType = Obj(SymbolTable.intern(plan.owner));
		fast.branch(fast.exactTypeTest(fastReceiver, ownType), matched, other);
		fast.select(matched);
		emitArm(fast, plan, name, fastArguments, own, fast.safeCast(fastReceiver, ownType), byName);
		fast.select(other);
		fast.returnValue(fast.call(dispatch, [fastReceiver].concat(fastArguments), plan.result));
		return fast.finish(name, plan.result, Provider(Obj(SymbolTable.intern(plan.owner)),
			ProviderOperations.detailed(ProviderOperation.GenericErased, plan.operation + ":" + plan.member)), null,
			true);
	}

	/** Regenerate type tests from the current layouts, including layouts added by an incremental edit. */
	static function generateTypeTests(facts:ProgramFacts, functions:Array<IrFunction>, asked:Array<IrErasureRequest>,
			objects:Array<IrObject>,
			tested:Map<String, Array<String>>, derived:IrDerivedHelpers):Void {
		var requests:Map<String, Bool> = [];
		for (request in asked)
			if (request.kind == TYPE_TEST)
				requests.set(request.name, true);
		var names = [for (name in requests.keys()) name];
		names.sort(Reflect.compare);
		// By origin, the classes made from it, grouped when the first owner asks: an owner's own pass over every class is one per owner.
		var byOrigin:Null<Map<String, Array<String>>> = null;
		for (name in names) {
			var owner = "", exact = false;
			switch IrSymbol.of(name).request {
				case GenericTypeTest(o, e):
					owner = o;
					exact = e;
				default:
					throw new InternalError('Invalid generic type test "$name"');
			}
			var candidates = tested.get(owner);
			if (candidates == null) {
				var grouped = byOrigin;
				if (grouped == null) {
					grouped = [];
					for (object in objects) {
						var origin = facts.genericOwnerOrigin(object.name), made = grouped.get(origin);
						if (made == null)
							grouped.set(origin, [object.name]);
						else
							made.push(object.name);
					}
					byOrigin = grouped;
				}
				var found = grouped.get(owner), ofOwner:Array<String> = found == null ? [] : found;
				ofOwner.sort(Reflect.compare);
				tested.set(owner, ofOwner);
				candidates = ofOwner;
			}
			var classes = candidates;
			functions.push(derived.make(name, reader -> {
				reader.read(TESTED, owner);
				var builder = new IrBuilder(), value = builder.argument("value", Dyn), matched = builder.createBlock();
				for (candidate in classes) {
					var next = builder.createBlock();
					builder.branch(builder.call(exact ? "__std_is_exact_type" : "__std_is_of_type", [
						value,
						builder.typeValue(Obj(SymbolTable.intern(candidate)))
					], Bool), matched, next);
					builder.select(next);
				}
				builder.returnValue(builder.constBool(false));
				builder.select(matched);
				builder.returnValue(builder.constBool(true));
				builder.finish(name, Bool, Provider(Obj(SymbolTable.intern(owner)),
					ProviderOperations.detailed(ProviderOperation.GenericTypeTest, exact ? "exact" : "instance")));
			}));
		}
	}

	/**
	 * What `convert` reads of `objects` to convert a value to `type`, as text: the type, and whether the object it names, or the
	 * element of the array it is, is a value.
	 */
	public static function conversionText(type:IrType, objects:IrObjectTable):String {
		var named = switch type {
			case Obj(nameSym), Array(Obj(nameSym)), Array(Nullable(Obj(nameSym))): var name = nameSym.name();
				name;
			default: null;
		}, text = IrTypeIdentity.text(type);
		if (named == null)
			return text;
		var object = objects.get(named);
		return text + (object == null ? " -" : object.isValue ? " value" : " object");
	}

	public static function convert(builder:IrBuilder, value:IrValue, type:IrType,
			objects:IrObjectTable):IrValue {
		// A sized result is returned in its compute type (`IrBuilder.call`).
		type = IrTypeTools.valueType(type);
		if (IrTypeIdentity.same(value.type, type)) return value;
		if (type.match(Dyn | SharedRef)) return builder.toDyn(value, type);
		// This boundary accepts a Dynamic value supplied through an erased owner. Check it
		// before the backend cast so failure is a catchable language exception on every target.
		if ((switch (value.type) {
			case Dyn: true;
			default: false;
		})) {
			var target = switch type {
				case Nullable(inner): inner;
				default: type;
			},
				checks:Array<IrType> = switch target {
				case Obj(_) | Virtual(_) | Enum(_) | Bytes | ManagedBytes | Abstract(_) | Iterator(_)
					| TypeRef: [target];
				case Array(_): [Array(Dyn)];
				case Function(_, _): [target];
				case I32 | F64 | Bool | I64 | RawPtr: [target];
				default: [];
			};
			if (checks.length > 0) {
				var nullable = switch type {
					case Nullable(_): true;
					case Obj(nameSym): var name = nameSym.name();
						var declaration = objects.get(name);
						declaration == null || !declaration.isValue;
					case Virtual(_) | Structure(_) | Enum(_) | Bytes | ManagedBytes | RawPtr | TypeRef | Abstract(_)
						| Iterator(_) | Array(_) | Function(_, _): true;
					default: false;
				}, accepted = builder.createBlock(), checkType = builder.createBlock(),
					rejected = builder.createBlock();
				builder.branch(builder.equal(value, builder.constNull(Dyn)), nullable ? accepted : rejected, checkType);
				builder.select(checkType);
				for (index in 0...checks.length) {
					var next = index == checks.length - 1 ? rejected : builder.createBlock();
					// A scalar's storage is exactly its kind: an Int is a Float to the language's `is`, but an Int stored where a
					// Float is laid out would not be one.
					var test = switch checks[index] {
						case Function(_, _): "__closure_is_of_type";
						case I32 | F64 | Bool | I64 | RawPtr: "__std_is_exact_type";
						default: "__std_is_of_type";
					};
					builder.branch(builder.call(test, [value, builder.typeValue(checks[index])], Bool), accepted, next);
					if (next != rejected) builder.select(next);
				}
				builder.select(rejected);
				builder.throwValue(builder.toDyn(builder.constString('Invalid value for ${compiler.ir.IrTypeIdentity.text(type)}')));
				builder.select(accepted);
			}
		}
		var dynamicValue = IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value);
		return switch type {
			case Array(element) if (!Type.enumEq(element, Dyn) && !isLaneElement(element, objects)):
				var array = builder.safeCast(dynamicValue, Array(Dyn));
				var checked = builder.call("__array_check_cast", [array, builder.typeValue(element)], Array(Dyn));
				builder.safeCast(builder.toDyn(checked), type);
			default: builder.safeCast(dynamicValue, type);
		};
	}

	static function isLaneElement(type:IrType, objects:IrObjectTable):Bool {
		var element = switch type {
			case Nullable(inner): inner;
			default: type;
		};
		return switch element {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.get(name);
				object != null && object.isValue;
			default: false;
		};
	}

	static function sameTypes(a:Array<IrType>, b:Array<IrType>):Bool {
		if (a.length != b.length) return false;
		for (index in 0...a.length) if (!IrVerifier.sameType(a[index], b[index])) return false;
		return true;
	}

	static function allInheritOwner(candidates:Array<IrObject>, owner:String, objects:IrObjectTable):Bool {
		if (candidates.length == 0)
			return false;
		for (candidate in candidates) {
			var current:Null<IrObject> = candidate, found = false;
			while (current != null) {
				if (current.name == owner) {
					found = true;
					break;
				}
				current = current.base == null ? null : objects.get(current.base);
			}
			if (!found)
				return false;
		}
		return true;
	}

	public static function derivesFrom(facts:ProgramFacts, object:IrObject, owner:String,
			objects:IrObjectTable):Bool {
		var current:Null<IrObject> = object;
		while (current != null) {
			if (facts.genericOwnerOrigin(current.name) == owner) return true;
			current = current.base == null ? null : objects.get(current.base);
		}
		return false;
	}

	static function depth(object:IrObject, objects:IrObjectTable):Int {
		var result = 0, current:Null<IrObject> = object;
		while (current != null) {
			result++;
			current = current.base == null ? null : objects.get(current.base);
		}
		return result;
	}

	/** The field `name` of `object` or of a base, as declared: a field stored split (ADR 0023) by its nullable type. */
	public static function findField(object:IrObject, name:String, objects:IrObjectTable):Null<IrObjectField> {
		var current:Null<IrObject> = object;
		while (current != null) {
			for (field in current.fields) if (field.name == name) return field;
			current = current.base == null ? null : objects.get(current.base);
		}
		var scalar = IrNullableScalarFlow.splitScalar(objects, object.name, name);
		return scalar == null ? null : {name: name, type: Nullable(scalar)};
	}

	public static function findMethod(object:IrObject, name:String, objects:IrObjectTable,
			functions:IrFunctionIndex):Null<IrFunction> {
		var current:Null<IrObject> = object;
		while (current != null) {
			for (method in current.methods) if (method.name == name) return functions.getSymbol(method.functionName);
			IrEntryPrune.noteMethodLookup(current.name, name);
			current = current.base == null ? null : objects.get(current.base);
		}
		return null;
	}
}

/** One class an erased operation dispatches to: the field it reads or writes, or the method it calls. */
private typedef ErasedArm = {
	final object:String;
	final field:Null<IrObjectField>;
	final method:Null<IrFunction>;
}

/** What an erased operation's functions are made of (`IrGenericOwnerErasure.generate`). */
private typedef ErasedPlan = {
	final owner:String;
	final operation:String;
	final member:String;
	final arguments:Array<IrType>;
	final result:IrType;
	final arms:Array<ErasedArm>;

	/** The owner's own arm, when the operation has a fast path. */
	final own:Null<ErasedArm>;
}
