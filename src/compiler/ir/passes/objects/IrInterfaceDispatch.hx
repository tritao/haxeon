package compiler.ir.passes.objects;

import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrValueId;
import compiler.ir.model.TypeKey;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.model.Ir;

/**
 * Interface calls through the receiver's class (docs/design/INTERFACE_VALUES.md): an interface value is its object, and a call on one
 * calls the dispatch entry of its interface and method, `$interface-call:I:m(receiver, arguments)`. The entry finds the receiver's
 * implementation by a binary search on its class id (`ClassId`) over the implementing classes, ends each arm with a proof of the exact
 * class, which lets the cast to it go unchecked (`IrExactTypeFacts`): the compare of that id where ids are the program's, else a test of
 * the exact class. It calls the implementation directly. A receiver no arm takes
 * is called by the method's name (`METHOD`): an object of another module, which a reloaded program was handed, has a class of its
 * own, unknown to this program's ids and types; a receiver without the method throws. The entry is a provider of its interface: it is
 * made again when the implementing classes, their ids or their methods change, and its callers do not change with it.
 */
@:nullSafety(Strict)
class IrInterfaceDispatch {
	public static inline final PREFIX = "$interface-call:";

	/** The runtime's method of an object by name, bound to it, or null (`__interface_method`, native/runtime/reflection.c). */
	public static inline final METHOD = "__interface_method";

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
		return PREFIX + interfaceName.length + ":" + interfaceName + ":" + method;

	/**
	 * The most classes an entry calls for call sites to splice it (its inline hint) in a build that is not live: the site then tests the
	 * class and calls the method, a direct call an engine inlines on its own terms. An entry with more stays one shared function.
	 */
	public static inline final SPLICED_TARGETS = 4;

	public static function isEntry(name:String):Bool
		return StringTools.startsWith(name, PREFIX);

	/** Whether `name` is an entry, also under the name of an ABI a later pass gave it (`IrTypedDispatch.originalEntryName`). */
	public static function isEntryOrAbi(name:String):Bool
		return isEntry(IrTypedDispatch.originalEntryName(name));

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

	/** The interface and method a call of `name` makes when `name` is an entry (also under an ABI's name), else null. */
	public static function interfaceCallOf(name:String):Null<{interfaceName:String, method:String}> {
		var original = IrTypedDispatch.originalEntryName(name);
		return isEntry(original) ? parse(original) : null;
	}

	/** The interface and method of the entry `name` (`entryName`). */
	static function parse(name:String):{interfaceName:String, method:String} {
		var rest = name.substr(PREFIX.length),
			colon = rest.indexOf(":"),
			length = colon < 0 ? null : Std.parseInt(rest.substr(0, colon));
		if (length == null || rest.length < colon + 1 + length + 1 || rest.charAt(colon + 1 + length) != ":")
			throw new InternalError('Invalid interface dispatch entry "$name"');
		return {interfaceName: rest.substr(colon + 1, length), method: rest.substr(colon + 2 + length)};
	}

	/**
	 * Every interface call of `body` (a `MethodCall` on a `Virtual` receiver) as a call of its dispatch entry: the operands stay, the
	 * receiver first. Whether any row changes; the rows change in place only when `edit`.
	 */
	public static function rewriteBody(body:IrBody, edit:Bool):Bool {
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.MethodCall)
					switch body.valueType(body.operand(row, 0)) {
						case Virtual(interfaceName):
							changed = true;
							if (edit)
								body.setOperation(row, IrOpcode.Call,
									IrSymbol.of(entryName(interfaceName, body.symbol(row).name)).id);
						default:
					}
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	static final NO_REQUESTS:haxe.ds.ReadOnlyArray<String> = [];

	/** The entries `fn` calls. */
	static function readRequests(fn:IrFunction):haxe.ds.ReadOnlyArray<String> {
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
		return found == null ? NO_REQUESTS : found;
	}

	/**
	 * The entries `functions` call, each once: in a session, a summary of what each function asks for (`IrContributionSummary`), read
	 * again only of a function that changed; else read now, in program order.
	 */
	static function requests(functions:Array<IrFunction>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):Array<String> {
		var listed:Array<String>;
		if (stageMemos == null)
			listed = [for (fn in functions) for (name in readRequests(fn)) name];
		else {
			var summary:compiler.ir.reuse.IrStageMemos.IrContributionSummary<String> =
				stageMemos.summary("interface-call-requests");
			listed = summary.collect(stageMemos.database, functions, readRequests, name -> name, stageMemos.checks,
				"interface call requests");
		}
		var seen:Map<String, Bool> = [], result:Array<String> = [];
		for (name in listed)
			if (!seen.exists(name)) {
				seen.set(name, true);
				result.push(name);
			}
		result.sort(Reflect.compare);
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
	public static function generate(functions:Array<IrFunction>, declarations:IrProgramIndex,
			classIdState:IrClassIdState,
			foreignObjects:Bool, spliced:Bool, ?stageMemos:compiler.ir.reuse.IrStageMemos,
			?builder:IrBodyBuilder):Void {
		var classIds = classIdState.ids, idsProveClasses = classIdState.ofProgram;
		var asked = requests(functions, stageMemos);
		if (asked.length == 0)
			return;
		var helpers = new compiler.ir.pipeline.IrDerivedHelpers("interface-dispatch", stageMemos, builder),
			byName = declarations.objectsByName(),
			byInterface = declarations.interfacesByName(),
			byFunction = new IrFunctionIndex("interface-dispatch", functions,
				stageMemos == null ? null : stageMemos.functions),
			positions:Map<String, Int> = [];
		for (index in 0...functions.length)
			if (isEntry(functions[index].name))
				positions.set(functions[index].name, index);
		var plans:Map<String, String> = [],
			kept = stageMemos == null ? null : stageMemos.interfaceDispatch,
			build = stageMemos == null ? 0 : stageMemos.build;
		helpers.print = (_, key) -> plans.get(key) ?? "";
		for (name in asked) {
			// Last build's plan, while what it is made of holds (`IrInterfaceDispatchPlan.holds`): a body edit plans nothing again.
			var plan = kept == null ? null : kept.plans.get(name);
			if (plan == null || !plan.holds(byInterface, declarations, byName, byFunction, classIds)) {
				var parsed = parse(name),
					declaration = byInterface.get(parsed.interfaceName),
					contract = declaration == null ? null : findInterfaceMethod(declaration, parsed.method,
						byInterface);
				if (contract == null)
					throw new InternalError('Interface dispatch entry "$name" names no interface method');
				var signature = {
					arguments: [Virtual(parsed.interfaceName)].concat(contract.arguments),
					result: contract.result
				},
					targets = targetsOf(parsed.interfaceName, parsed.method, signature, declarations, byName,
						byFunction,
						classIds),
					named = namedObjects(signature, targets);
				plan = new IrInterfaceDispatchPlan(parsed.interfaceName, parsed.method, signature, targets, named,
					[for (object in named) kindOf(byName, object)], planText(signature, targets, named, byName));
				if (kept != null)
					kept.plans.set(name, plan);
			}
			plan.build = build;
			var current:IrInterfaceDispatchPlan = plan;
			plans.set(name, foreignObjects ? "foreign " + current.text : current.text);
			var made = helpers.make(name, reader -> {
				reader.read(DISPATCH, name);
				return entryOf(name, current.interfaceName, current.method, current.signature, current.targets, byName,
					foreignObjects, spliced, idsProveClasses);
			});
			var position = positions.get(name);
			if (position == null)
				functions.push(made);
			else
				functions[position] = made;
		}
		// A plan no call asks for any more goes: the session keeps only what this build planned.
		if (kept != null && Lambda.count(kept.plans) > asked.length)
			for (name => plan in [for (name => plan in kept.plans) name => plan])
				if (plan.build != build)
					kept.plans.remove(name);
	}

	/** Whether `object` is undeclared (0), a value (1) or a reference (2) in `byName`: what a plan reads of each object it names. */
	static function kindOf(byName:Map<String, IrObject>, object:String):Int {
		var found = byName.get(object);
		return found == null ? 0 : found.isValue ? 1 : 2;
	}

	/**
	 * The classes an entry takes, in the order of their ids: each class that implements `interfaceName` (not a value: a value
	 * implements it through its box), has an id, and has a kept method `method` that takes the entry's arguments.
	 */
	static function targetsOf(interfaceName:String, method:String, signature:{arguments:Array<IrType>, result:IrType},
			declarations:IrProgramIndex, byName:Map<String, IrObject>, byFunction:IrFunctionIndex,
			classIds:Map<String, Int>):Array<DispatchTarget> {
		var targets:Array<DispatchTarget> = [];
		for (candidate in declarations.implementorsOf(interfaceName)) {
			var id = classIds.get(candidate.name);
			if (candidate.isValue || id == null)
				continue;
			var valueName = StringTools.startsWith(candidate.name, IrValueInterfaceBoxes.BOX_PREFIX)
				? candidate.name.substr(IrValueInterfaceBoxes.BOX_PREFIX.length) : null,
				owner = valueName == null ? candidate.name : valueName,
				functionName = byName.exists(owner) ? declarations.findMethod(owner, method) : null,
				implementation = functionName == null ? null : byFunction.get(functionName);
			if (implementation != null && implementation.arguments.length == signature.arguments.length) {
				// Stock Haxe's null safety narrows a local but not the same local inside an object literal.
				var known:Int = id, found:IrFunction = implementation;
				targets.push({
					object: candidate.name,
					id: known,
					valueName: valueName,
					implementation: found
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
	static function entryOf(name:String, interfaceName:String, method:String,
			signature:{arguments:Array<IrType>, result:IrType}, targets:Array<DispatchTarget>,
			byName:Map<String, IrObject>, foreignObjects:Bool, spliced:Bool, idsProveClasses:Bool):IrFunction {
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", signature.arguments[0]),
			arguments = [for (index in 1...signature.arguments.length) builder.argument('argument$index',
				signature.arguments[index])],
			invalid = builder.createBlock();
		var classId = targets.length > 1 ? builder.classId(receiver) : null;
		function search(low:Int, high:Int):Void {
			if (high - low == 1) {
				var target = targets[low], type:IrType = Obj(target.object), matched = builder.createBlock();
				// The class id the search read proves the class where ids are the program's: no object of another layout has one.
				var id = idsProveClasses ? classId : null;
				if (id != null)
					builder.branch(builder.equal(id, builder.constInt(target.id)), matched, invalid);
				else
					builder.branch(builder.call(IrExactTypeFacts.TEST, [receiver, builder.typeValue(type)], Bool),
						matched, invalid);
				builder.select(matched);
				callTarget(builder, interfaceName, method, signature, arguments, target,
					builder.exactCast(receiver, type), byName);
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
		builder.throwValue(builder.toDyn(builder.constString('Invalid receiver for $interfaceName.$method')));
		return builder.finish(name, signature.result, Provider(TypeKey.of(Virtual(interfaceName)),
			ProviderOperations.detailed(ProviderOperation.InterfaceCall, name)), null,
			spliced && targets.length <= SPLICED_TARGETS);
	}

	/**
	 * The arm of `target`: its implementation called with the receiver as its class (or its box's value), the arguments and the result
	 * converted between the contract's carriers and the implementation's (a generic contract's `T` is a Dynamic, an implementation's an Int).
	 */
	static function callTarget(builder:IrBuilder, interfaceName:String, method:String,
			signature:{arguments:Array<IrType>, result:IrType}, arguments:Array<IrValue>, target:DispatchTarget,
			concrete:IrValue, byName:Map<String, IrObject>):Void {
		var implementation = target.implementation,
			valueName = target.valueName,
			receiver = valueName == null ? concrete : builder.fieldGet(concrete, IrValueInterfaceBoxes.PAYLOAD,
				Obj(valueName)),
			adapted = [for (index in 0...arguments.length)
				IrGenericOwnerErasure.convert(builder, arguments[index], implementation.arguments[index + 1].type,
				byName)],
			result = builder.call(implementation.name, [receiver].concat(adapted), implementation.result);
		builder.returnValue(switch signature.result {
			case Void: result;
			default: IrGenericOwnerErasure.convert(builder, result, signature.result, byName);
		});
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
			named:Array<String>, objects:Map<String, IrObject>):String {
		var lines = [IrTypeIdentity.listText(signature.arguments) + ":" + IrTypeIdentity.text(signature.result)];
		for (target in targets) {
			var implementation = target.implementation;
			lines.push(target.id + " " + target.object + " " + (target.valueName ?? "") + " " + implementation.name
				+ " "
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
				case Obj(name): named.set(name, true);
				case Nullable(inner): note(inner);
				default:
			}
		for (type in signature.arguments)
			note(type);
		note(signature.result);
		for (target in targets) {
			for (argument in target.implementation.arguments)
				note(argument.type);
			note(target.implementation.result);
		}
		var names = [for (name in named.keys()) name];
		names.sort(Reflect.compare);
		return names;
	}
}

/**
 * The plan of one interface dispatch entry that a session keeps (`IrInterfaceDispatchKept`): what it was made of, and its text, the
 * fact the entry reads. `holds` checks what it was made of against this build's declarations without allocating, so an edit that
 * changes none of it neither plans the entry nor prints its text again.
 */
class IrInterfaceDispatchPlan {
	public final interfaceName:String;
	public final method:String;
	public final signature:{arguments:Array<IrType>, result:IrType};
	public final targets:Array<DispatchTarget>;
	public final named:Array<String>;
	public final kinds:Array<Int>;
	public final text:String;

	/** The build that last asked for the entry. */
	public var build = 0;

	public function new(interfaceName:String, method:String, signature:{arguments:Array<IrType>, result:IrType},
			targets:Array<DispatchTarget>, named:Array<String>, kinds:Array<Int>, text:String) {
		this.interfaceName = interfaceName;
		this.method = method;
		this.signature = signature;
		this.targets = targets;
		this.named = named;
		this.kinds = kinds;
		this.text = text;
	}

	/**
	 * Whether this build's declarations make the same plan: the same contract, the same targets (class, id, method and its
	 * signature) as `IrInterfaceDispatch.targetsOf` would find them, and the same kind of each object named.
	 */
	public function holds(byInterface:Map<String, IrInterface>, declarations:IrProgramIndex,
			byName:Map<String, IrObject>,
			byFunction:IrFunctionIndex, classIds:Map<String, Int>):Bool {
		var declaration = byInterface.get(interfaceName),
			contract = declaration == null ? null : @:privateAccess IrInterfaceDispatch.findInterfaceMethod(declaration,
				method,
				byInterface);
		if (contract == null || !sameTypes(contract.arguments, signature.arguments, 1)
			|| !IrTypeIdentity.same(contract.result, signature.result))
			return false;
		var matched = 0;
		for (candidate in declarations.implementorsOf(interfaceName)) {
			var id = classIds.get(candidate.name);
			if (candidate.isValue || id == null)
				continue;
			var target:Null<DispatchTarget> = null;
			for (kept in targets)
				if (kept.object == candidate.name)
					target = kept;
			// A target's value name is its class name's own part, so a class it was is checked by that name.
			var owner = target == null
				? (StringTools.startsWith(candidate.name, IrValueInterfaceBoxes.BOX_PREFIX) ? null : candidate.name)
				: target.valueName ?? target.object;
			if (owner == null)
				return false;
			var functionName = byName.exists(owner) ? declarations.findMethod(owner, method) : null,
				implementation = functionName == null ? null : byFunction.get(functionName),
				takes = implementation != null && implementation.arguments.length == signature.arguments.length;
			if (takes != (target != null))
				return false;
			if (target != null) {
				var found:IrFunction = cast implementation;
				if (target.id != id
					|| (found != target.implementation && !sameSignature(found, target.implementation)))
					return false;
				matched++;
			}
		}
		if (matched != targets.length)
			return false;
		for (index in 0...named.length)
			if (@:privateAccess IrInterfaceDispatch.kindOf(byName, named[index]) != kinds[index])
				return false;
		return true;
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

/** The plans of the interface dispatch entries a session keeps, by entry name (`IrStageMemos.interfaceDispatch`). */
class IrInterfaceDispatchKept {
	public final plans:Map<String, IrInterfaceDispatchPlan> = [];

	public function new() {}
}

/** A class an interface dispatch entry takes: its id, the box's value when it is a box, and the method its arm calls. */
typedef DispatchTarget = {
	final object:String;
	final id:Int;
	final valueName:Null<String>;
	final implementation:IrFunction;
}

/** `IrInterfaceDispatch.rewriteBody` per function (`IrFunctionPass`): the rewrite reads nothing but the body. */
@:nullSafety(Strict)
class IrInterfaceCalls extends IrFunctionPass {
	final builder:Null<IrBodyBuilder>;

	public function new(?builder:IrBodyBuilder)
		this.builder = builder;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int
		return 0;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody();
		if (!IrInterfaceDispatch.rewriteBody(source, false))
			return fn;
		var body = source.forEditing(builder);
		IrInterfaceDispatch.rewriteBody(body, true);
		return IrFunction.ofOwnedBody(body);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
