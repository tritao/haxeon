package compiler.ir.passes.enums;

import compiler.core.Maps;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.reuse.IrStageMemos.IrStepKey;
import compiler.ir.reuse.IrStageMemos.IrWalkKey;
import compiler.semantic.SemanticSignature;

private typedef EnumUseNode = {
	final parents:Array<Int>;
	final bits:Array<Int>;
	var queued:Bool;
}

/** What the inline enum eligibility decided (`IrInlineEnumEligibility.decision`). */
private typedef IrInlineEnumDecision = {
	final allowed:Map<String, Bool>;
	final reasons:Map<String, String>;
	final callableDescriptors:Map<String, Map<Int, Bool>>;
}

/** Conservative first source subset. A rejected enum keeps its nominal storage everywhere in the program. */
class IrInlineEnumEligibility {
	/** Each function's uses of enums (`IrInlineEnumUses`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final USES = new compiler.ir.reuse.IrStageMemos
		.IrContributionKey<IrInlineEnumUses>("ir-inline-enum-uses", IrInlineEnumUses.same,
		IrInlineEnumUses.write, IrInlineEnumUses.readStored);

	/** The escape reach of the reflected layouts, a session's walk (`IrEnumEscapeReach.collectWalked`). */
	@:processWide("a step's declaration, only ever read")
	public static final REFLECTED =
		new IrWalkKey<compiler.ir.analysis.IrEnumEscapeReach.IrEscapeResults>("inline-enum-reflected-reach",
		IrEnumEscapeReach.escapeResultsCodec(), false);

	/** The escape reach of the escape reasons, a session's walk (`IrEnumEscapeReach.collectEach`). */
	@:processWide("a step's declaration, only ever read")
	public static final ESCAPES =
		new IrWalkKey<compiler.ir.analysis.IrEnumEscapeReach.IrEscapeResults>("inline-enum-escape-reach",
		IrEnumEscapeReach.escapeResultsCodec(), false);

	/**
	 * The eligibility, a session's step whose summary of a function is what it lets escape or keeps in value form
	 * (`IrInlineEnumUses`).
	 */
	@:processWide("a step's declaration, only ever read")
	public static final STEP =
		IrStepKey.withValues("inline-enum-eligibility", IrInlineEnumUses.same, USES, decisionCodec(),
		IrInlineEnumUses.inert, ReadsProviders, IgnoresInertMethods, inertMethodSignature);

	/** Whether a method on `object` whose function is `fn` contributes no enum or value-layout dependency to `STEP`. */
	static function inertMethodSignature(program:IrProgram, object:IrObject, fn:IrFunction):Bool {
		if (object.isValue || object.nativeLayout != null)
			return false;
		var objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		for (argument in fn.arguments)
			if (!inertField(argument.type, objects))
				return false;
		return inertField(fn.result, objects);
	}

	static function decisionCodec():compiler.ir.reuse.IrStageMemos.IrResultCodec<IrInlineEnumDecision>
		return new compiler.ir.reuse.IrStageMemos.IrResultCodec<IrInlineEnumDecision>((value, table, output) -> {
			compiler.ir.reuse.IrStageMemos.IrResultCodec.writeNameSet(value.allowed, output);
			var reasonNames = [for (name in value.reasons.keys()) name];
			reasonNames.sort(Reflect.compare);
			output.int(reasonNames.length);
			for (name in reasonNames) {
				output.text(name);
				output.text(value.reasons.get(name) ?? "");
			}
			var descNames = [for (name in value.callableDescriptors.keys()) name];
			descNames.sort(Reflect.compare);
			output.int(descNames.length);
			for (name in descNames) {
				output.text(name);
				var descriptors = value.callableDescriptors.get(name);
				var ids = descriptors == null ? [] : [for (id in descriptors.keys()) id];
				compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypeIds(ids, table, output);
			}
		}, (table, input) -> {
			var allowed = compiler.ir.reuse.IrStageMemos.IrResultCodec.readNameSet(input),
				reasons:Map<String, String> = [];
			for (_ in 0...input.count()) {
				var name = input.text(), reason = input.text();
				reasons.set(name, reason);
			}
			var callableDescriptors:Map<String, Map<Int, Bool>> = [];
			for (_ in 0...input.count()) {
				var name = input.text(),
					ids = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypeIds(table, input),
					set:Map<Int, Bool> = [];
				for (id in ids)
					set.set(id, true);
				callableDescriptors.set(name, set);
			}
			{
				allowed: allowed, reasons: reasons, callableDescriptors: callableDescriptors
			};
		});

	public var allowed(default, null):Map<String, Bool> = [];
	public var reasons(default, null):Map<String, String> = [];
	/** Type descriptors that describe a verified callable boundary for a selected enum. */
	public var callableDescriptors(default, null):Map<String, Map<Int, Bool>> = [];

	var _objects:Null<IrObjectTable> = null;
	var _declarations:Null<Map<String, IrEnum>> = null;
	final planner:IrInlineEnumLayout;
	final program:IrProgram;
	var reflectionReach:Null<IrEnumEscapeReach> = null;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;
	final enumNodes:Map<String, Int> = [];
	final objectNodes:Map<String, Int> = [];
	final interfaceNodes:Map<String, Int> = [];
	final escapeRoots:Map<String, Array<Int>> = [];
	final escapeOrder:Array<String> = [];
	var names:Array<String> = [];
	final nodes:Array<EnumUseNode> = [];
	var words:Int = 0;
	var rejected:Array<Int> = [];

	inline function objectTable():IrObjectTable {
		var known = _objects;
		if (known == null)
			_objects = known = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		return known;
	}

	inline function declarationMap():Map<String, IrEnum> {
		var known = _declarations;
		if (known == null)
			_declarations = known = IrProgramIndex.of(program).enumsByName();
		return known;
	}

	/**
	 * The enums of `program` that may be lowered to value packets, reading the functions' bodies, encoding a function that has
	 * none. In a session the decision is the session's step `STEP` (`decide`), kept while the program's tables and declarations,
	 * what the layouts read besides them and what each function lets escape are the same; with `--check-reuse` a kept one is
	 * decided again and compared.
	 */
	public function new(program:IrProgram, planner:IrInlineEnumLayout, ?reflectableObjects:Array<String>,
			?builder:IrBodyBuilder, ?stageMemos:compiler.ir.reuse.IrStageMemos,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun, ?cachedGiven:Array<String>) {
		this.program = program;
		this.planner = planner;
		this.stageMemos = stageMemos;
		var hasPayloadEnum = false;
		for (declaration in program.enums)
			if (!IrEnumTagStorage.eligible(declaration)) {
				hasPayloadEnum = true;
				break;
			}
		if (!hasPayloadEnum)
			return;
		if (stageMemos == null) {
			initDecisionTables();
			decide(program, reflectableObjects, builder, null);
			return;
		}
		var uses = USES.of(stageMemos),
			memo = STEP.of(stageMemos),
			given = cachedGiven != null ? cachedGiven : givenOf(program, reflectableObjects),
			kept = memo.kept(stageMemos.database, program, program.functions, given, [],
				fn -> uses.made(fn, fn -> IrInlineEnumUses.read(fn.encodedBody())), run);
		if (kept != null) {
			allowed = kept.allowed;
			reasons = kept.reasons;
			callableDescriptors = kept.callableDescriptors;
			if (stageMemos.checks
				&& !sameDecision(new IrInlineEnumEligibility(program, planner, reflectableObjects, builder).decision(),
				kept))
				throw new compiler.core
					.InternalError('--check-reuse: the inline enum eligibility reused a decision that differs from deciding now');
			return;
		}
		initDecisionTables();
		memo.begin(stageMemos.database);
		decide(program, reflectableObjects, builder, memo);
		var made = decision();
		memo.end(stageMemos.database, made, (grown, growth) -> decidesTheSame(grown, growth, memo) ? made : null);
	}

	function initDecisionTables():Void {
		// Tag enums have no payload storage to classify. Exclude them before allocating graph bitsets.
		names = [for (declaration in program.enums) if (!IrEnumTagStorage.eligible(declaration)) declaration.name];
		words = (names.length + 31) >> 5;
		rejected = [for (_ in 0...words) 0];
	}

	/**
	 * Whether a program that only adds `growth` to the one decided is decided the same: it adds no class or changed function,
	 * any functions that joined are inert reachable functions, and every field or method signature gained by widened reference
	 * classes holds only types the decision takes nothing from (`inertField`). The classes so widened are reference classes
	 * without a native layout (`IrWalkTables.grownClasses`).
	 */
	static function decidesTheSame(grown:IrProgram, growth:compiler.ir.reuse.IrWalkMemo.IrWalkGrowth,
			memo:compiler.ir.reuse.IrWalkMemo<IrInlineEnumUses, IrInlineEnumDecision>):Bool {
		if (growth.changed.length > 0 || growth.classes.length > 0)
			return false;
		for (fn in growth.joined) {
			if (fn.retention != Reachable || !fn.provides.match(None))
				return false;
			if (!IrInlineEnumUses.inert(memo.summary(fn)))
				return false;
		}
		var grownIndex = IrProgramIndex.of(grown),
			objects = IrObjectTable.ofIndex(grownIndex);
		for (widened in growth.widened) {
			for (method in widened.methods) {
				var fn = grownIndex.func(method.functionName.name);
				if (fn == null)
					continue;
				memo.signature(fn);
				for (argument in fn.arguments)
					if (!inertField(argument.type, objects))
						return false;
				if (!inertField(fn.result, objects))
					return false;
			}
			for (type in widened.gained)
				if (!inertField(IrTypeTools.valueType(type), objects))
					return false;
		}
		return true;
	}

	/**
	 * Whether a field or method signature type `type` gives its class no dependency (`depend`) and no container of callables
	 * (`containerCallable`): a reference class, or a type that names no declaration and holds no other type.
	 */
	static function inertField(type:IrType, objects:IrObjectTable):Bool
		return switch type {
			case Nullable(inner): inertField(inner, objects);
			case Obj(symbol):
				var object = objects.get(symbol.name());
				object == null || !object.isValue;
			case Void | I32 | I64 | Bool | F32 | F64 | Bytes | I8 | U8 | I16 | U16 | U32 | U64 | RawPtr | ManagedBytes
				| Dyn | SharedRef
				| TypeRef: true;
			default: false;
		};

	/**
	 * What the decision reads besides the program's tables and declarations and the functions' uses: the entry point, the
	 * reflectable objects, whether the program reflects and what the layouts read (`IrInlineEnumLayout.inputs`).
	 */
	public static function givenInputs(program:IrProgram, planner:IrInlineEnumLayout,
			reflectableObjects:Null<Array<String>>):Array<String>
		return [
			program.entryPoint,
			(reflectableObjects ?? []).join(","),
			IrObjectReflection.usedByProgram(program) ? "reflection" : "",
			planner.inputs()
		];

	function givenOf(program:IrProgram, reflectableObjects:Null<Array<String>>):Array<String>
		return givenInputs(program, planner, reflectableObjects);

	/** The decision made, copied: what a session's step keeps. */
	function decision():IrInlineEnumDecision
		return {
			allowed: allowed.copy(),
			reasons: reasons.copy(),
			callableDescriptors: [for (name => descriptors in callableDescriptors) name => descriptors.copy()]
		};

	static function sameDecision(left:IrInlineEnumDecision, right:IrInlineEnumDecision):Bool {
		if (!sameKeys(left.allowed, right.allowed) || !sameKeys(left.reasons, right.reasons)
			|| !sameKeys(left.callableDescriptors, right.callableDescriptors))
			return false;
		for (name => reason in left.reasons)
			if (right.reasons.get(name) != reason)
				return false;
		for (name => descriptors in left.callableDescriptors) {
			var other = right.callableDescriptors.get(name);
			if (other == null || !sameKeys(descriptors, other))
				return false;
		}
		return true;
	}

	static function sameKeys<K, V>(left:Map<K, V>, right:Map<K, V>):Bool {
		for (key in left.keys())
			if (!right.exists(key))
				return false;
		for (key in right.keys())
			if (!left.exists(key))
				return false;
		return true;
	}

	/** Decides which enums are allowed, reading what each function lets escape through `memo` in a session. */
	function decide(program:IrProgram, reflectableObjects:Null<Array<String>>, builder:Null<IrBodyBuilder>,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrInlineEnumUses, IrInlineEnumDecision>>):Void {
		// The reach follows the closures and map stores the records name.
		var fns = program.functions, count = fns.length, uses:Array<IrInlineEnumUses> = [];
		if (memo != null)
			uses = [for (fn in fns) memo.summary(fn)];
		else {
			var threads = count >= 64 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1) {
				var collected:Array<Null<IrInlineEnumUses>> = [];
				collected.resize(count);
				compiler.core.Parallel.forEachWith(count, threads, () -> new IrInlineEnumUsesScratch(),
					(index, workerScratch) -> collected[index] = IrInlineEnumUses.read(fns[index].encodedBody(),
					workerScratch));
				for (item in collected)
					if (item != null)
						uses.push(item);
			} else {
				var singleScratch = new IrInlineEnumUsesScratch();
				uses = [for (fn in fns) IrInlineEnumUses.read(fn.encodedBody(), singleScratch)];
			}
		}
		for (record in uses)
			record.follow(escapeReach());
		for (index in 0...names.length) {
			var name = names[index], node = named(enumNodes, name);
			nodes[node].bits[index >> 5] |= 1 << (index & 31);
		}
		for (object in program.objects) {
			var node = named(objectNodes, object.name);
			for (field in object.fields)
				depend(node, IrTypeTools.valueType(field.type));
			if (object.base != null) {
				var base = named(objectNodes, object.base);
				edge(node, base);
				edge(base, node);
			}
			for (contract in object.interfaces)
				edge(named(interfaceNodes, contract), node);
		}
		for (contract in program.interfaces) {
			var node = named(interfaceNodes, contract.name);
			for (base in contract.bases)
				edge(named(interfaceNodes, base), node);
		}
		for (declaration in program.enums)
			for (constructor in declaration.cases)
				for (parameter in constructor.params)
					depend(named(enumNodes, declaration.name), parameter);
		var programIndex = IrProgramIndex.of(program);
		for (object in program.objects)
			for (method in object.methods) {
				var fn = programIndex.func(method.functionName.name);
				if (fn == null)
					continue;
				if (memo != null)
					memo.signature(fn);
				var node = named(objectNodes, object.name);
				for (argument in fn.arguments)
					depend(node, argument.type);
				depend(node, fn.result);
			}
		for (field in program.staticFields) {
			var separator = field.name.lastIndexOf(".");
			if (separator < 0)
				continue;
			var node = objectNodes.get(field.name.substr(0, separator));
			if (node != null)
				depend(node, IrTypeTools.valueType(field.type));
		}
		closeDependencies();
		// Retained fields can survive even when no instruction reads or initializes them. Their container
		// descriptors still carry closure signatures, so apply the same restriction as instruction outputs.
		for (object in program.objects)
			for (field in object.fields)
				containerCallable(IrTypeTools.valueType(field.type));
		for (field in program.staticFields)
			containerCallable(IrTypeTools.valueType(field.type));
		for (declaration in program.enums) if (!IrEnumTagStorage.eligible(declaration)) {
			if (nativePayload(Enum(SymbolTable.intern(declaration.name))))
				block(declaration.name, "canonical native payload layout");
			else if (planner.shape(declaration.name) == null)
				block(declaration.name, "recursive or disproportionate layout");
			// Reference payloads retain nominal callable descriptors; do not rewrite one side of their ABI.
			for (constructor in declaration.cases)
				for (parameter in constructor.params)
					callablePayload(parameter);
		}
		// Selecting a larger inline field must never reuse native offsets computed for a boxed enum.
		for (object in program.objects)
			if (object.nativeLayout != null)
				for (field in object.fields)
					value(IrTypeTools.valueType(field.type), "enclosing native layout");
		for (native in program.natives)
			if (!IrArrayRuntimeNatives.isStorage(native.name)) {
				for (argument in native.arguments)
					escape(argument, "native signature");
				escape(native.result, "native signature");
			}
		for (native in program.cNatives) {
			for (argument in native.arguments)
				escape(argument, "C native signature");
			escape(native.result, "C native signature");
		}
		var seenEvents:Map<Int, Bool> = [];
		for (index in 0...program.functions.length)
			replay(program.functions[index], uses[index], program.entryPoint, memo, seenEvents);
		// One walk for every reason: an enum is blocked for the first reason, in order, whose roots reach it.
		var rooted = [for (reason in escapeOrder) if (escapeRoots.get(reason) != null) reason],
			reachedEach = escapeReach().collectEach(ESCAPES, [for (reason in rooted) escapeRoots.get(reason) ?? []],
				supportsCallableEscape, stageMemos),
			reached = new compiler.core.Symbol.SymbolMap<Bool>();
		for (index in 0...rooted.length)
			for (id in reachedEach[index].keys())
				if (!reached.exists(id)) {
					reached.set(id, true);
					block(id.name(), rooted[index]);
				}
		// Registered layouts are a conservative reflection fallback. Report a traced escape first.
		if (IrObjectReflection.usedByProgram(program)) {
			var reflectedNames = reflectableObjects == null ? [] : reflectableObjects,
				reflected = [for (name in reflectedNames) name => true];
			for (object in program.objects) {
				// Anonymous records have runtime layouts too. A Dynamic/reflection edge can reach
				// one even when it was created inside a Dynamic object literal.
				if (!object.isValue && SemanticSignature.isAnonymousName(object.name))
					reflected.set(object.name, true);
				if (object.isValue || object.boxedValue != null)
					reflected.set(object.name, true);
			}
			var unsupported = reflectedUnsupportedEnums(reflected);
			for (id in unsupported.keys()) block(id.name(), "registered reflection layout");
		}
		for (name in names)
			if (!reasons.exists(name))
				allowed.set(name, true);
	}

	/** What one function's rows let escape or keep in value form (its record, `IrInlineEnumUses`), and its verified callable descriptors. */
	function replay(fn:IrFunction, uses:IrInlineEnumUses, entryPoint:String,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrInlineEnumUses, IrInlineEnumDecision>>,
			seenEvents:Map<Int, Bool>):Void {
		if (fn.retention == Expose || fn.name == entryPoint) {
			if (memo != null)
				memo.signature(fn);
			for (argument in fn.arguments)
				escape(argument.type, "host signature");
			escape(fn.result, "host signature");
		}
		var events = uses.events, index = 0;
		while (index < events.length) {
			var kind = events[index],
				typeId = events[index + 1],
				reasonIndex = events[index + 2];
			if (kind != IrInlineEnumUses.CAST && typeId < 1 << 24) {
				var key = (kind << 28) | (reasonIndex << 24) | typeId;
				if (seenEvents.exists(key)) {
					index += 3;
					continue;
				}
				seenEvents.set(key, true);
			}
			var type = IrTypeIds.type(typeId),
				reason = IrInlineEnumUses.REASONS[reasonIndex];
			switch kind {
				case IrInlineEnumUses.ESCAPE:
					escape(type, reason);
				case IrInlineEnumUses.DYNAMIC:
					if (!supportsCallableEscape(type))
						escape(type, reason);
				case IrInlineEnumUses.CAST:
					var out = IrTypeIds.type(events[index + 3]);
					if (!((switch type {
						case Dyn: true;
						default: false;
					}) && supportsCallableEscape(out))) {
						escape(out, reason);
						escape(type, reason);
					}
				case IrInlineEnumUses.VALUE:
					value(type, reason);
				case IrInlineEnumUses.CALLABLE_VALUE:
					callableValue(type, reason, true);
				case IrInlineEnumUses.CONTAINER:
					containerCallable(type);
				default:
					throw new compiler.core.InternalError('Unknown inline enum use $kind');
			}
			index += kind == IrInlineEnumUses.CAST ? 4 : 3;
		}
		var descriptors = uses.descriptors;
		if (descriptors.length == 0)
			return;
		var logical = IrVerifier.testsByEnumDescriptor(fn),
			validCallableDescriptors:Map<Int, Bool> = [];
		index = 0;
		while (index < descriptors.length) {
			var id = descriptors[index],
				type = IrTypeIds.type(descriptors[index + 1]),
				closures = descriptors[index + 2],
				tests = descriptors[index + 3],
				arrays = descriptors[index + 4],
				others = descriptors[index + 5],
				escapes = descriptors[index + 6] != 0;
			index += IrInlineEnumUses.DESCRIPTOR;
			// The uses of the descriptor, classified as the scan of the rows does: a type test or a closure test that does not
			// verify the descriptor counts as another use.
			var uses = closures + tests + arrays + others,
				callableUse = false,
				referenceUse = false,
				logicalUse = false,
				arrayUse = arrays > 0,
				other = escapes || others > 0;
			if (closures > 0) {
				if (supportsCallableEscape(type))
					callableUse = true;
				else
					other = true;
			}
			if (tests > 0) {
				if (isReferenceTypeDescriptor(type))
					referenceUse = true;
				else if (logical && isSelectedEnumDescriptor(type))
					logicalUse = true;
				else
					other = true;
			}
			var singleUse = uses == 1 && !other;
			if (referenceUse && singleUse && isReferenceTypeDescriptor(type))
				continue;
			if (logicalUse && singleUse && isSelectedEnumDescriptor(type))
				continue;
			if (callableUse && singleUse && supportsCallableEscape(type))
				validCallableDescriptors.set(id, true);
			else if (!arrayUse || other || uses != 1)
				escape(type, "runtime type descriptor");
		}
		if (!Maps.isEmpty(validCallableDescriptors))
			callableDescriptors.set(fn.name, validCallableDescriptors);
	}

	/**
	 * Whether an enum may be held inline as far as its own cases go. One that reaches a native layout is not laid out to find out:
	 * its record's C layout has no room for another enum's inline form, and it is blocked by name.
	 */
	function mayHaveShape(name:String):Bool
		return nativeEnumNames().exists(name) || planner.shape(name) != null;

	function isSelectedEnumDescriptor(type:IrType):Bool
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				mayHaveShape(name);
			default: false;
		};

	/** A class type check consumes nominal identity without observing the class's field layout. */
	function isReferenceTypeDescriptor(type:IrType):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable().get(name);
				object != null && !object.isValue;
			default: false;
		};

	// Native structs need the independent canonical layout, not target-specific pointer offsets.
	// A type has one when a payload or value field it reaches, through enums and value objects, is a value object with a native
	// layout: the enums that reach one are found once (`nativeEnums`), as a walk of each enum's paths would visit them again.
	function nativePayload(type:IrType):Bool
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				nativeEnumNames().exists(name);
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable().get(name);
				object != null && object.isValue && (object.nativeLayout != null
					|| Lambda.exists(object.fields, field -> nativePayload(IrTypeTools.valueType(field.type))));
			case Nullable(inner): nativePayload(inner);
			default: false;
		}

	/** The enums whose payloads reach a native layout (`nativePayload`), made on first use. */
	var nativeEnums:Null<Map<String, Bool>> = null;

	function nativeEnumNames():Map<String, Bool> {
		var known = nativeEnums;
		if (known != null)
			return known;
		var found:Map<String, Bool> = [];
		nativeEnums = found;
		// What an enum reaches grows with what the enums it names reach, until no enum is added.
		var changed = true;
		while (changed) {
			changed = false;
			for (declaration in declarationMap())
				if (!found.exists(declaration.name)
					&& Lambda.exists(declaration.cases, item -> Lambda.exists(item.params, nativePayload))) {
					found.set(declaration.name, true);
					changed = true;
				}
		}
		return found;
	}

	function named(map:Map<String, Int>, name:String):Int {
		var found = map.get(name);
		if (found != null)
			return found;
		var index = nodes.length;
		nodes.push({parents: [], bits: [for (_ in 0...words) 0], queued: false});
		map.set(name, index);
		return index;
	}

	function edge(parent:Int, child:Int):Void
		nodes[child].parents.push(parent);

	function depend(parent:Int, type:IrType):Void
		switch type {
			case Enum(nameSym): var name = nameSym.name();
				edge(parent, named(enumNodes, name));
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable().get(name);
				// Ordinary classes are reference leaves in every value layout. Their fields and methods matter only when
				// that class itself crosses a Dynamic/reflection or typed-call boundary.
				if (object != null && object.isValue)
					edge(parent, named(objectNodes, name));
			case Virtual(nameSym): var name = nameSym.name();
				edge(parent, named(interfaceNodes, name));
			case Array(inner), Iterator(inner), Nullable(inner):
				depend(parent, inner);
			case Function(arguments, result):
				for (argument in arguments)
					depend(parent, argument);
				depend(parent, result);
			default:
		}

	function closeDependencies():Void {
		var pending:Array<Int> = [];
		for (index in enumNodes) {
			pending.push(index);
			nodes[index].queued = true;
		}
		var cursor = 0;
		while (cursor < pending.length) {
			var node = nodes[pending[cursor++]];
			node.queued = false;
			for (parent in node.parents) {
				var target = nodes[parent], changed = false;
				for (word in 0...words) {
					var merged = target.bits[word] | node.bits[word];
					if (merged != target.bits[word]) {
						target.bits[word] = merged;
						changed = true;
					}
				}
				if (changed && !target.queued) {
					pending.push(parent);
					target.queued = true;
				}
			}
		}
	}

	function mark(node:Null<Int>, reason:String):Void {
		if (node == null)
			return;
		var bits = nodes[node].bits;
		for (word in 0...words) {
			var fresh = bits[word] & ~rejected[word];
			if (fresh == 0)
				continue;
			rejected[word] |= fresh;
			for (bit in 0...32)
				if ((fresh & (1 << bit)) != 0) {
					reasons.set(names[(word << 5) + bit], reason);
				}
		}
	}

	/** Direct selected enum arguments/results can use the established scalar closure ABI and enum escape adapters. */
	public function supportsCallableEscape(type:IrType):Bool {
		var signature:Null<IrType> = switch type {
			case Function(_, _): type;
			case Nullable(inner): switch inner {
					case Function(_, _): inner;
					default: null;
				};
			default: null;
		};
		if (signature == null) return false;
		var parts:Array<IrType> = switch signature {
			case Function(arguments, result): arguments.concat([result]);
			default: [];
		};
		var found = false;
		for (part in parts)
			switch part {
				case Enum(nameSym) if (!nativePayload(Enum(nameSym)) && planner.shape(nameSym.name()) != null
					&& isBaseEnum(nameSym.name())):
					found = true;
				default:
					if (hasSelectedEnum(part, [])) return false;
			}
		return found;
	}

	inline function isBaseEnum(name:String):Bool {
		var entry = declarationMap().get(name);
		return entry == null || entry.declaration == null;
	}

	function hasSelectedEnum(type:IrType, seenValues:Array<String>):Bool
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				mayHaveShape(name);
			case Nullable(inner), Array(inner), Iterator(inner): hasSelectedEnum(inner, seenValues);
			case Function(arguments, result): Lambda.exists(arguments,
				argument -> hasSelectedEnum(argument, seenValues)) || hasSelectedEnum(result, seenValues);
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable().get(name);
				object != null && object.isValue && !seenValues.contains(name)
					&& Lambda.exists(object.fields,
					field -> hasSelectedEnum(IrTypeTools.valueType(field.type), seenValues.concat([name])));
			default: false;
		};

	function reflectedUnsupportedEnums(reflected:Map<String, Bool>):compiler.core.Symbol.SymbolMap<Bool> {
		var roots = [for (name in reflected.keys()) IrTypeIds.id(Obj(SymbolTable.intern(name)))];
		return escapeReach().collectWalked(REFLECTED, roots, supportsCallableEscape, stageMemos);
	}

	function escapeReach():IrEnumEscapeReach {
		var reach = reflectionReach;
		if (reach == null) {
			reach = new IrEnumEscapeReach(program, _ -> false);
			reflectionReach = reach;
		}
		return reach;
	}

	function block(name:String, reason:String):Void {
		if (enumNodes.exists(name)) mark(enumNodes.get(name), reason);
	}


	function escape(type:IrType, reason:String):Void escapeType(type, reason);

	function escapeType(type:IrType, reason:String):Void {
		var roots = escapeRoots.get(reason);
		if (roots == null) {
			roots = [];
			escapeRoots.set(reason, roots);
			escapeOrder.push(reason);
		}
		if (reason == "native signature" || reason == "C native signature") IrEnumEscapeReach.addNativeRoot(roots,
			type);
		else roots.push(IrTypeIds.id(type));
	}

	function value(type:IrType, reason:String):Void
		switch type {
			case Enum(nameSym): var name = nameSym.name();
				block(name, reason);
			case Nullable(inner):
				value(inner, reason);
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable().get(name);
				if (object != null && object.isValue)
					for (field in object.fields)
						value(IrTypeTools.valueType(field.type), reason);
			default:
		}

	function callableValue(type:IrType, reason:String, allowInlineEnumEscape:Bool = false):Void
		switch type {
			case Function(arguments, result):
				if (allowInlineEnumEscape && supportsCallableEscape(type)) return;
				for (argument in arguments)
					value(argument, reason);
				value(result, reason);
			default:
		}

	function callablePayload(type:IrType):Void
		switch type {
			case Function(_, _):
				callableValue(type, "nominal callable payload");
			case Nullable(inner), Array(inner), Iterator(inner):
				callablePayload(inner);
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable().get(name);
				if (object != null && object.isValue)
					for (field in object.fields)
						callablePayload(IrTypeTools.valueType(field.type));
			default:
		}

	function containerCallable(type:IrType):Void
		switch type {
			case Array(inner), Iterator(inner):
				callablePayload(inner);
			case Nullable(inner):
				containerCallable(inner);
			default:
		}
}

/**
 * What one function's rows let escape or keep in value form, for the inline enum eligibility (`IrInlineEnumEligibility`), by type
 * ids of the body's table: a list of uses, each a kind, a type and a reason (`REASONS`), kept once each in the order the rows give
 * them; its type descriptors with their uses by kind; and the closures it makes, which the escape reach follows.
 * It depends on the body alone, so a session's eligibility reads it again only of a function that is not the object it was.
 */
class IrInlineEnumUses {
	public static inline final ESCAPE = 0;

	/** A value turned `Dyn`: an escape unless a callable the enum escape adapters support. */
	public static inline final DYNAMIC = 1;

	/** A checked cast, from the type to the next one (four entries): an escape of both unless a callable out of `Dyn`. */
	public static inline final CAST = 2;

	public static inline final VALUE = 3;
	public static inline final CALLABLE_VALUE = 4;
	public static inline final CONTAINER = 5;

	/** The entries of a descriptor: its value id, its type, its closure tests, type tests, array allocations, other uses, escape. */
	public static inline final DESCRIPTOR = 7;

	@:processWide("the reasons a use names, by number, only ever read")
	public static final REASONS = [
		"exception escape", "Dynamic escape", "checked escape",
		"ordinary method receiver", "bound value receiver", "bound value method",
		"unlowered enum comparison", ""
	];

	@:processWide("shared empty list, never mutated")
	static final EMPTY_INTS:Array<Int> = [];

	@:processWide("shared empty summary, never mutated")
	public static final EMPTY = new IrInlineEnumUses(EMPTY_INTS, EMPTY_INTS, EMPTY_INTS);

	public final events:Array<Int>;
	public final descriptors:Array<Int>;

	/** Pairs of a closure's type and its receiver's. */
	public final closures:Array<Int>;

	function new(events:Array<Int>, descriptors:Array<Int>, closures:Array<Int>) {
		this.events = events;
		this.descriptors = descriptors;
		this.closures = closures;
	}

	/** Whether the function uses no enum the eligibility reads: no event, descriptor or closure. */
	public static function inert(uses:IrInlineEnumUses):Bool
		return uses.events.length == 0 && uses.descriptors.length == 0 && uses.closures.length == 0;

	public static function same(left:IrInlineEnumUses, right:IrInlineEnumUses):Bool
		return left == right
			|| IrTypeIds.sameList(left.events, right.events) && IrTypeIds.sameList(left.descriptors, right.descriptors)
			&& IrTypeIds.sameList(left.closures, right.closures);

	/** Writes `uses` for the query store, each type through the segment's identities. */
	public static function write(uses:IrInlineEnumUses, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var events = uses.events, index = 0;
		output.count(events.length);
		while (index < events.length) {
			var kind = events[index];
			output.int(kind);
			output.int(table.typeIndex(IrTypeIds.type(events[index + 1])));
			output.int(events[index + 2]);
			if (kind == CAST)
				output.int(table.typeIndex(IrTypeIds.type(events[index + 3])));
			index += kind == CAST ? 4 : 3;
		}
		var descriptors = uses.descriptors;
		output.count(descriptors.length);
		index = 0;
		while (index < descriptors.length) {
			output.int(descriptors[index]);
			output.int(table.typeIndex(IrTypeIds.type(descriptors[index + 1])));
			output.ints(descriptors, index + 2, DESCRIPTOR - 2);
			index += DESCRIPTOR;
		}
		compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypeIds(uses.closures, table, output);
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrInlineEnumUses {
		var count = input.count();
		var events = count == 0 ? EMPTY_INTS : [];
		while (events.length < count) {
			var kind = input.int();
			events.push(kind);
			events.push(IrTypeIds.id(table.typeAt(input.int())));
			events.push(input.int());
			if (kind == CAST)
				events.push(IrTypeIds.id(table.typeAt(input.int())));
		}
		count = input.count();
		var descriptors = count == 0 ? EMPTY_INTS : [];
		while (descriptors.length < count) {
			descriptors.push(input.int());
			descriptors.push(IrTypeIds.id(table.typeAt(input.int())));
			for (_ in 2...DESCRIPTOR)
				descriptors.push(input.int());
		}
		var rawClosures = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypeIds(table, input),
			closures = rawClosures.length == 0 ? EMPTY_INTS : rawClosures;
		if (events == EMPTY_INTS && descriptors == EMPTY_INTS && closures == EMPTY_INTS)
			return EMPTY;
		return new IrInlineEnumUses(events, descriptors, closures);
	}

	/** Gives `reach` the closures of the function. */
	public function follow(reach:IrEnumEscapeReach):Void {
		var index = 0;
		while (index < closures.length) {
			reach.closureEnvironment(closures[index], closures[index + 1]);
			index += 2;
		}
	}

	/** Whether `row`, a cast, casts a method another module's object answers by name (`IrInterfaceDispatch.isForeignMethod`). */
	public static function foreignMethodCast(body:IrBody, row:Int):Bool
		return switch body.valueType(body.output(row)) {
			case Function(_, _): IrTypeTools.isDynamic(body.valueType(body.operand(row, 0)))
				&& compiler.ir.passes.objects.IrInterfaceDispatch.isForeignMethod(body, body.operand(row, 0));
			default: false;
		};

	/** Whether a container use of the type of id `type` can block an enum (`IrInlineEnumEligibility.containerCallable`). */
	static function container(type:IrType):Bool
		return switch type {
			case Array(_), Iterator(_): true;
			case Nullable(inner): container(inner);
			default: false;
		};

	public static function read(body:IrBody, ?scratch:IrInlineEnumUsesScratch):IrInlineEnumUses {
		var work = scratch ?? new IrInlineEnumUsesScratch();
		work.reset();
		var dynamicType = IrTypeIds.id(Dyn),
			events = work.events,
			descriptors = work.descriptors,
			closures = work.closures,
			keptKeys = work.keptKeys,
			keptMap:Null<Map<Int, Bool>> = null,
			descriptorValues = work.descriptorValues,
			descriptorOffsets = work.descriptorOffsets,
			descriptorMap:Null<Map<Int, Int>> = null;
		inline function addUse(kind:Int, type:Int, reason:Int):Void {
			var skip = false;
			if (type < 1 << 24) {
				var key = (kind << 28) | (reason << 24) | type;
				if (keptMap != null) {
					if (keptMap.exists(key))
						skip = true;
					else {
						keptMap.set(key, true);
						keptKeys.push(key);
					}
				} else {
					var count = keptKeys.length;
					for (i in 0...count)
						if (keptKeys[i] == key) {
							skip = true;
							break;
						}
					if (!skip) {
						keptKeys.push(key);
						if (keptKeys.length == IrInlineEnumUsesScratch.LINEAR_LIMIT) {
							var map = work.keptMap;
							for (existing in keptKeys)
								map.set(existing, true);
							keptMap = map;
						}
					}
				}
			}
			if (!skip) {
				events.push(kind);
				events.push(type);
				events.push(reason);
			}
		}
		inline function findDescriptor(value:Int):Int {
			var result = -1;
			if (descriptorMap != null) {
				var found = descriptorMap.get(value);
				if (found != null)
					result = found;
			} else
				for (i in 0...descriptorValues.length)
					if (descriptorValues[i] == value) {
						result = descriptorOffsets[i];
						break;
					}
			return result;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator()) {
					if (opcode == IrOpcode.Throw || opcode == IrOpcode.Rethrow)
						addUse(ESCAPE, body.valueTypeId(body.operand(row, 0)), 0);
					row = body.nextRow(row);
					continue;
				}
				switch opcode {
					case IrOpcode.TypeValue:
						var out:Int = body.output(row), offset = descriptors.length;
						descriptorValues.push(out);
						descriptorOffsets.push(offset);
						if (descriptorMap != null)
							descriptorMap.set(out, offset);
						else if (descriptorValues.length == IrInlineEnumUsesScratch.LINEAR_LIMIT) {
							var map = work.descriptorMap;
							for (i in 0...descriptorValues.length)
								map.set(descriptorValues[i], descriptorOffsets[i]);
							descriptorMap = map;
						}
						descriptors.push(out);
						descriptors.push(body.aux(row));
						descriptors.push(0);
						descriptors.push(0);
						descriptors.push(0);
						descriptors.push(0);
						descriptors.push(0);
					case IrOpcode.ToDyn:
						addUse(DYNAMIC, body.valueTypeId(body.operand(row, 0)), 1);
					case IrOpcode.SafeCast if (!foreignMethodCast(body, row)):
						// A value cast out of Dyn came from Dynamic: its escape is a Dynamic escape, however the program reached it.
						var input = body.valueTypeId(body.operand(row, 0));
						events.push(CAST);
						events.push(input);
						events.push(input == dynamicType ? 1 : 2);
						events.push(body.valueTypeId(body.output(row)));
					case IrOpcode.MethodCall:
						// An enum has no method table. A value a class or interface call carries goes by value: typed interface
						// dispatch, or a class's dispatch entry where its subclasses differ (`IrInterfaceDispatch`).
						addUse(VALUE, body.valueTypeId(body.operand(row, 0)), 3);
					case IrOpcode.InstanceClosure:
						var outType = body.valueTypeId(body.output(row)),
							recvType = body.valueTypeId(body.operand(row, 0));
						closures.push(outType);
						closures.push(recvType);
						switch body.valueType(body.operand(row, 0)) {
							case Virtual(_):
							case Obj(nameSym) if (StringTools.startsWith(nameSym.name(),
								compiler.semantic.LambdaName.ENVIRONMENT_PREFIX)):
							default:
								addUse(VALUE, recvType, 4);
								addUse(CALLABLE_VALUE, outType, 5);
						}
					case IrOpcode.Equal:
						var left = body.operand(row, 0), right = body.operand(row, 1);
						var leftRow = body.definingRow(left), rightRow = body.definingRow(right);
						if ((leftRow < 0 || body.opcode(leftRow) != IrOpcode.ConstNull)
							&& (rightRow < 0 || body.opcode(rightRow) != IrOpcode.ConstNull)) {
							addUse(VALUE, body.valueTypeId(left), 6);
							addUse(VALUE, body.valueTypeId(right), 6);
						}
					default:
				}
				var out = body.output(row);
				if (out.exists() && container(body.valueType(out)))
					addUse(CONTAINER, body.valueTypeId(out), 7);
				row = body.nextRow(row);
			}
		}
		if (descriptorValues.length > 0)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var opcode = body.opcode(row);
					if (opcode.isTerminator()) {
						switch opcode {
							case IrOpcode.Return, IrOpcode.Branch, IrOpcode.Switch:
								var at = findDescriptor(body.operand(row, 0));
								if (at >= 0)
									descriptors[at + 6] = 1;
							default:
						}
					} else
						for (inputIndex in 0...body.operandCount(row)) {
							var input:Int = body.operand(row, inputIndex), at = findDescriptor(input);
							if (at < 0)
								continue;
							// Closure tests, type tests, array allocations, then other uses (a phi's among them).
							var callTarget = opcode == IrOpcode.Call && body.operandCount(row) == 2
								&& body.operand(row, 1) == input ? body.symbol(row).name : null;
							// An exact class test (`ExactTypeTest`, an interface call's dispatch arm) is a type test too.
							var isExactTest = opcode == IrOpcode.ExactTypeTest && body.operandCount(row) == 2
								&& body.operand(row, 1) == input;
							var slot = opcode == IrOpcode.Phi ? 5 : callTarget == "__closure_is_of_type"
								? 2 : isExactTest || callTarget == "__std_is_exact_type"
								|| callTarget == "__std_is_of_type" ? 3 : callTarget == "__array_alloc_typed_ref"
								? 4 : 5;
							descriptors[at + slot]++;
						}
					row = body.nextRow(row);
				}
			}
		if (keptMap != null)
			for (key in keptKeys)
				keptMap.remove(key);
		if (descriptorMap != null)
			for (value in descriptorValues)
				descriptorMap.remove(value);
		if (events.length == 0 && descriptors.length == 0 && closures.length == 0)
			return EMPTY;
		return new IrInlineEnumUses(events.length == 0 ? EMPTY_INTS : events.copy(),
			descriptors.length == 0 ? EMPTY_INTS : descriptors.copy(),
			closures.length == 0 ? EMPTY_INTS : closures.copy());
	}
}

/** Per-worker reusable scratch buffers for `IrInlineEnumUses.read`, avoiding per-function map and array churn. */
class IrInlineEnumUsesScratch {
	public static inline final LINEAR_LIMIT = 16;

	public final events:Array<Int> = [];
	public final descriptors:Array<Int> = [];
	public final closures:Array<Int> = [];
	public final keptKeys:Array<Int> = [];
	public final keptMap:Map<Int, Bool> = [];
	public final descriptorValues:Array<Int> = [];
	public final descriptorOffsets:Array<Int> = [];
	public final descriptorMap:Map<Int, Int> = [];

	public function new() {}

	public function reset():Void {
		events.truncate(0);
		descriptors.truncate(0);
		closures.truncate(0);
		keptKeys.truncate(0);
		descriptorValues.truncate(0);
		descriptorOffsets.truncate(0);
	}
}
