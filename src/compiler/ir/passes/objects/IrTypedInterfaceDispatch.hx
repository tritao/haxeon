package compiler.ir.passes.objects;

import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.TypeKey;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.verify.IrVerifier;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.model.Ir;

/** A typed interface dispatcher a function calls: its name and the signature of the call. */
typedef IrTypedInterfaceRequest = {
	final name:String;
	final arguments:Array<IrType>;
	final result:IrType;
}

/**
 * Closed-world typed entry points for calls that carry a value object: through an interface, a specialized generic contract, or
 * on HashLink a class whose subclasses answer the method differently (`IrTypedClassCalls`). The receiver names the contract:
 * `Virtual(interface)` or `Obj(class)`, whose entries are the class and the classes extending it.
 */
@:nullSafety(Strict)
class IrTypedInterfaceDispatch {
	public static inline final PREFIX = "$typed-interface:";
	public static inline final ADAPTER_PREFIX = "$typed-interface-entry:";

	/** The same entry can be lowered through optional-flow and component-argument ABIs. */
	public static function originalEntryName(name:String):String {
		while (true) {
			if (StringTools.startsWith(name, IrScalarArguments.PREFIX)) name =
				name.substr(IrScalarArguments.PREFIX.length);
			else if (StringTools.startsWith(name, IrOptionalScalarFlow.PREFIX)) name =
				name.substr(IrOptionalScalarFlow.PREFIX.length);
			else return name;
		}
	}

	/** Dispatch entries stay outlined so a backend can use its class method table. */
	public static function isDispatchEntry(name:String):Bool
		return StringTools.startsWith(originalEntryName(name), PREFIX);

	public static function isAdapterEntry(name:String):Bool
		return StringTools.startsWith(originalEntryName(name), ADAPTER_PREFIX);

	public static function adapterName(dispatch:String, object:String):String
		return ADAPTER_PREFIX + dispatch.length + ":" + dispatch + ":" + object.length + ":" + object;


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
	public static function rewriteBodyValueCalls(body:IrBody, isValue:IrType->Bool, isContract:String->Bool,
			edit:Bool):Bool {
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.MethodCall:
						switch body.valueType(body.operand(row, 0)) {
							case Virtual(name):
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
						var name = body.symbol(row).name, separator = name.lastIndexOf(".");
						if (!StringTools.startsWith(name, PREFIX) && separator >= 0
							&& isContract(name.substr(0, separator)))
							switch [body.valueType(body.operand(row, 0)), body.valueType(body.output(row))] {
								case [Virtual(owner), Function(arguments, result)]
									if (isValue(result) || Lambda.exists(arguments, isValue)):
									changed = true;
									if (edit)
										body.setAux(row, IrSymbol.of(callName(owner, name.substr(separator + 1),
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
	 * The dispatcher of `method` on `interfaceName` for one call signature. The name goes by its length: a class's name can hold
	 * colons (an erased generic owner's does), and the method and the signature's digest hold none.
	 */
	public static function callName(interfaceName:String, method:String, arguments:Array<IrType>,
			result:IrType):String {
		var signature = IrTypeIdentity.listText(arguments) + ":" + IrTypeIdentity.text(result);
		return PREFIX + interfaceName.length + ":" + interfaceName + ":" + method + ":"
			+ compiler.core.TextDigest.sha256(signature).substr(0, 32);
	}

	/** The interface or class and the method a dispatcher's name (`callName`) holds, or null when it is no such name. */
	static function nameParts(name:String):Null<{contract:String, method:String}> {
		var rest = name.substr(PREFIX.length),
			colon = rest.indexOf(":"),
			length = colon < 0 ? null : Std.parseInt(rest.substr(0, colon));
		if (length == null || length <= 0 || colon + 1 + length >= rest.length
			|| rest.charAt(colon + 1 + length) != ":")
			return null;
		var contract = rest.substr(colon + 1, length), tail = rest.substr(colon + 2 + length).split(":");
		return tail.length == 2 && tail[0] != "" ? {contract: contract, method: tail[0]} : null;
	}

	static final NO_REQUESTS:haxe.ds.ReadOnlyArray<IrTypedInterfaceRequest> = [];

	/**
	 * The dispatchers `functions` call or take as a method value, each request of a name and signature once: in a session, a
	 * summary of what each function asks for at `site` (`IrContributionSummary`), read again only of a function that changed;
	 * else read now, in program order.
	 */
	static function requests(functions:Array<IrFunction>, stageMemos:Null<compiler.ir.reuse.IrStageMemos>,
			site:String):Array<IrTypedInterfaceRequest> {
		if (stageMemos == null)
			return [for (fn in functions) for (request in readRequests(fn)) request];
		var summary:compiler.ir.reuse.IrStageMemos.IrContributionSummary<IrTypedInterfaceRequest> =
			stageMemos.summary("interface-requests:" + site);
		return summary.collect(stageMemos.database, functions, readRequests, requestText, stageMemos.checks,
			"typed interface requests");
	}

	static function requestText(request:IrTypedInterfaceRequest):String
		return request.name + " " + IrTypeIdentity.listText(request.arguments) + ":"
			+ IrTypeIdentity.text(request.result);

	/** Reads the dispatcher requests of `fn` (`requests`). A function read past the encode point is its body; one before it, its objects. */
	static function readRequests(fn:IrFunction):haxe.ds.ReadOnlyArray<IrTypedInterfaceRequest> {
		var found:Null<Array<IrTypedInterfaceRequest>> = null;
		function request(name:String, arguments:Array<IrType>, result:IrType):Void {
			var list = found;
			if (list == null)
				found = list = [];
			list.push({name: name, arguments: arguments, result: result});
		}
		function closureRequest(name:String, output:IrType, receiver:IrType):Void
			switch output {
				case Function(arguments, result): request(name, [receiver].concat(arguments), result);
				default: throw new InternalError('Invalid typed interface method reference "$name"');
			}
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.Call || opcode == IrOpcode.InstanceClosure) {
					var name = body.symbol(row).name;
					if (StringTools.startsWith(name, PREFIX)) {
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
		return found == null ? NO_REQUESTS : found;
	}

	/** The dispatchers `functions` ask for, and their entries; `site` names the place in the pipeline it runs at (`requests`). */
	public static function generate(functions:Array<IrFunction>, declarations:IrProgramIndex, site:String,
			?stageMemos:compiler.ir.reuse.IrStageMemos, ?builder:IrBodyBuilder):Void {
		// In a session each dispatcher and entry is last build's while what it is made of prints the same.
		var helpers = new compiler.ir.pipeline.IrDerivedHelpers(site, stageMemos, builder);
		var objects = declarations.objects();
		var requests:Map<String, {arguments:Array<IrType>, result:IrType}> = [];
		function request(name:String, signature:{arguments:Array<IrType>, result:IrType}):Void {
			var previous = requests.get(name);
			if (previous != null && (!IrVerifier.sameType(previous.result, signature.result)
				|| previous.arguments.length != signature.arguments.length))
				throw new InternalError('Conflicting typed interface dispatch "$name"');
			if (previous != null) for (index in 0...signature.arguments.length)
				if (!IrVerifier.sameType(previous.arguments[index], signature.arguments[index]))
				throw new InternalError('Conflicting typed interface dispatch "$name"');
			requests.set(name, signature);
		}
		for (found in IrTypedInterfaceDispatch.requests(functions, stageMemos, site))
			request(found.name, {arguments: found.arguments, result: found.result});
		var byName = declarations.objectsByName(),
			byInterface = declarations.interfacesByName(),
			byFunction = new IrFunctionIndex("typed-interface-dispatch", functions,
				stageMemos == null ? null : stageMemos.functions),
			// By the number of each function's name (`IrSymbol.functionKey`), its position plus one: no table of names.
			positions:Array<Int> = [];
		positions.resize(IrSymbol.functionKeysGiven());
		for (index in 0...functions.length)
			place(positions, functions[index].symbol.functionKey(), index);
		function extendsInterface(actual:String, expected:String, visited:Map<String, Bool>):Bool {
			if (actual == expected) return true;
			if (visited.exists(actual)) return false;
			visited.set(actual, true);
			var entry = byInterface.get(actual);
			if (entry != null) for (base in entry.bases) if (extendsInterface(base, expected, visited)) return true;
			return false;
		}
		function implementsInterface(object:IrObject, name:String):Bool {
			var current:Null<IrObject> = object;
			while (current != null) {
				for (implemented in current.interfaces) if (extendsInterface(implemented, name, [])) return true;
				current = current.base == null ? null : byName.get(current.base);
			}
			return false;
		}
		function extendsClass(object:IrObject, name:String):Bool {
			var current:Null<IrObject> = object;
			while (current != null) {
				if (current.name == name)
					return true;
				current = current.base == null ? null : byName.get(current.base);
			}
			return false;
		}
		function depth(object:IrObject):Int {
			var count = 0, current:Null<IrObject> = object;
			while (current != null) {
				count++;
				current = current.base == null ? null : byName.get(current.base);
			}
			return count;
		}
		function findMethod(object:IrObject, method:String):Null<IrFunction> {
			var current:Null<IrObject> = object;
			while (current != null) {
				for (entry in current.methods) if (entry.name == method) return byFunction.get(entry.functionName.name);
				IrEntryPrune.noteMethodLookup(current.name, method);
				current = current.base == null ? null : byName.get(current.base);
			}
			return null;
		}
		function isManagedReference(type:IrType):Bool {
			return switch type {
				case Obj(name): var object = byName.get(name);
					object == null || !object.isValue;
				case Nullable(I32 | I64 | F32 | F64 | Bool): true;
				case Nullable(inner): isManagedReference(inner);
				case Dyn | Virtual(_) | Enum(_) | Bytes | ManagedBytes | Array(_) | Function(_,
					_) | Iterator(_) | Abstract(_): true;
				default: false;
			};
		}
		// A sized result is carried in its compute type (`IrBuilder.call`).
		function carriersCompatible(a:IrType, b:IrType):Bool
			return IrVerifier.sameType(IrTypeTools.valueType(a), IrTypeTools.valueType(b))
				|| (isManagedReference(a) && isManagedReference(b));
		var sorted = [for (name => signature in requests) {
			name: name, signature: signature
		}];
		sorted.sort((a, b) -> Reflect.compare(a.name, b.name));
		// What each dispatcher is made of, by its name: what its helpers read (`DISPATCH`).
		var plans:Map<String, String> = [];
		helpers.print = (_, key) -> plans.get(key) ?? "";
		function add(made:IrFunction):Void {
			var key = made.symbol.functionKey(), index = positionOf(positions, key);
			if (index < 0) {
				place(positions, key, functions.length);
				functions.push(made);
			} else
				functions[index] = made;
		}
		for (entry in sorted) {
			var name = entry.name, signature = entry.signature, parts = nameParts(name);
			if (parts == null || signature.arguments.length == 0)
				throw new InternalError('Invalid typed interface dispatch "$name"');
			var interfaceName = parts.contract,
				method = parts.method,
				receiverType = signature.arguments[0],
				receiverClass = switch receiverType {
					case Obj(owner) if (owner == interfaceName): true;
					default: false;
				};
			if (!receiverClass && !IrVerifier.sameType(receiverType, Virtual(interfaceName)))
				throw new InternalError('Invalid typed interface receiver for "$name"');
			var existing = byFunction.get(name);
			if (existing != null) {
				if (!IrVerifier.sameType(existing.result, signature.result)
					|| existing.arguments.length != signature.arguments.length)
					throw new InternalError('Conflicting typed interface dispatch "$name"');
				for (index in 0...signature.arguments.length)
					if (!IrVerifier.sameType(existing.arguments[index].type, signature.arguments[index]))
						throw new InternalError('Conflicting typed interface dispatch "$name"');
			}
			var candidates = [
				for (object in objects)
					if (!object.isValue
					&& (receiverClass ? extendsClass(object, interfaceName) : implementsInterface(object,
					interfaceName)))
					object
			];
			candidates.sort((a, b) -> {
				var order = depth(b) - depth(a);
				return order == 0 ? Reflect.compare(a.name, b.name) : order;
			});
			// The candidates with a method that takes the call's arguments, each with what its entry calls.
			var targets:Array<{candidate:IrObject, valueName:Null<String>, implementation:IrFunction}> = [];
			for (candidate in candidates) {
				var valueName = StringTools.startsWith(candidate.name, IrValueInterfaceBoxes.BOX_PREFIX)
					? candidate.name.substr(IrValueInterfaceBoxes.BOX_PREFIX.length) : null;
				var owner = valueName == null ? candidate : byName.get(valueName);
				var implementation = owner == null ? null : findMethod(owner, method);
				if (implementation != null && implementation.arguments.length == signature.arguments.length)
					targets.push({candidate: candidate, valueName: valueName, implementation: implementation});
			}
			plans.set(name, planText(signature, targets, byName));
			for (target in targets) {
				var candidate = target.candidate, valueName = target.valueName, implementation = target.implementation;
				var entryName = adapterName(name, candidate.name);
				add(helpers.make(entryName, reader -> {
					reader.read(DISPATCH, name);
					var entry = new IrBuilder(),
						dynamicValue = entry.argument("receiver", Dyn),
						entryArgs =
							[for (index in 1...signature.arguments.length) entry.argument('argument${index - 1}',
							signature.arguments[index])];
					var compatible = true;
					for (index in 0...entryArgs.length)
						if (!carriersCompatible(entryArgs[index].type, implementation.arguments[index + 1].type))
							compatible = false;
					if (!carriersCompatible(signature.result, implementation.result)) compatible = false;
					if (!compatible)
						entry.throwValue(entry.toDyn(entry.constString('Invalid implementation for $interfaceName.$method')));
					else {
						var concrete = entry.safeCast(dynamicValue, Obj(candidate.name)),
							receiver = valueName == null ? concrete : entry.fieldGet(concrete,
								IrValueInterfaceBoxes.PAYLOAD,
								Obj(valueName)),
							adapted = [for (index in 0...entryArgs.length)
								IrGenericOwnerErasure.convert(entry, entryArgs[index],
								implementation.arguments[index + 1].type, byName)],
							result = entry.call(implementation.name, [receiver].concat(adapted), implementation.result);
						entry.returnValue((switch signature.result {
							case Void: true;
							default: false;
						}) ? result : IrGenericOwnerErasure.convert(entry, result, signature.result, byName));
					}
					entry.finish(entryName, signature.result, Provider(TypeKey.of(Obj(candidate.name)),
						ProviderOperations.detailed(ProviderOperation.TypedInterfaceEntry, entryName)));
				}));
			}
			var generated = helpers.make(name, reader -> {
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
						builder.typeValue(Obj(target.candidate.name))
					], Bool), matched, next);
					builder.select(matched);
					builder.returnValue(builder.call(adapterName(name, target.candidate.name),
						[dynamicReceiver].concat(arguments), signature.result));
					builder.select(next);
				}
				builder.throwValue(builder.toDyn(builder.constString('Invalid receiver for $interfaceName.$method')));
				builder.finish(name, signature.result, Provider(TypeKey.of(receiverType),
					ProviderOperations.detailed(ProviderOperation.DynamicDispatch, name)));
			});
			if (existing == null) functions.push(generated);
			else {
				var index = positionOf(positions, IrSymbol.of(name).functionKey());
				if (index < 0) throw new InternalError('Missing typed interface dispatcher index "$name"');
				functions[index] = generated;
			}
		}
	}

	/** The fact of a dispatcher's name: the text of what it and its entries are made of (`planText`). */
	static inline final DISPATCH = 0;

	/**
	 * What a dispatcher of `signature` and its entries are made of: each target in order, with the method its entry calls and
	 * that method's signature, and whether each object those types name is a value, which their conversions read.
	 */
	static function planText(signature:{arguments:Array<IrType>, result:IrType},
			targets:Array<{candidate:IrObject, valueName:Null<String>, implementation:IrFunction}>,
			objects:Map<String, IrObject>):String {
		var lines = [IrTypeIdentity.listText(signature.arguments) + ":" + IrTypeIdentity.text(signature.result)],
			named:Map<String, Bool> = [];
		function note(type:IrType):Void
			switch type {
				case Obj(name): named.set(name, true);
				case Nullable(inner): note(inner);
				default:
			}
		for (type in signature.arguments) note(type);
		note(signature.result);
		for (target in targets) {
			var implementation = target.implementation;
			lines.push(target.candidate.name + " " + (target.valueName ?? "") + " " + implementation.name + " "
				+ IrTypeIdentity.listText([for (argument in implementation.arguments) argument.type]) + ":"
				+ IrTypeIdentity.text(implementation.result));
			for (argument in implementation.arguments) note(argument.type);
			note(implementation.result);
		}
		var names = [for (name in named.keys()) name];
		names.sort(Reflect.compare);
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
 * `IrTypedInterfaceDispatch.rewriteValueCalls` per function (`IrFunctionPass`): the rewrite reads, for each object a call's types
 * name, whether it is a value object (`VALUE`), and for each method value's interface whether it is one (`CONTRACT`).
 */
@:nullSafety(Strict)
class IrTypedInterfaceCalls extends IrFunctionPass {
	static inline final VALUE = 0;
	static inline final CONTRACT = 1;

	/** The declarations' maps (`IrProgramIndex`), which nothing here writes. */
	final objects:Map<String, IrObject>;

	final contracts:Map<String, IrInterface>;

	final builder:Null<IrBodyBuilder>;

	public function new(declarations:IrProgramIndex, ?builder:IrBodyBuilder) {
		objects = declarations.objectsByName();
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

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		function isValue(type:IrType):Bool
			return switch type {
				case Obj(name): reader.read(VALUE, name) == 1;
				default: false;
			};
		function isContract(name:String):Bool
			return reader.read(CONTRACT, name) == 1;
		var source = fn.encodedBody();
		if (!IrTypedInterfaceDispatch.rewriteBodyValueCalls(source, isValue, isContract, false))
			return fn;
		var body = source.forEditing(builder);
		IrTypedInterfaceDispatch.rewriteBodyValueCalls(body, isValue, isContract, true);
		return IrFunction.ofOwnedBody(body);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
