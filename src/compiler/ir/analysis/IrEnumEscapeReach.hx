package compiler.ir.analysis;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeMap;
import compiler.ir.IrTypeTools;
import compiler.ir.reuse.IrStageMemos.IrStepKey;
import compiler.ir.reuse.IrStageMemos.IrWalkKey;
import compiler.ir.reuse.IrStageMemos;
import compiler.semantic.SemanticSignature;

/** The shared transitive storage reach of Dynamic, reflection, descriptors and host boundaries.
 * Value-layout classification remains with its caller; reference traversal is defined only here.
 */
class IrEnumEscapeReach {
	/** Each function's closures (`closuresOf`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final CLOSURES =
		new compiler.ir.reuse.IrStageMemos.IrContributionKey<Array<Int>>("ir-escape-closures", sameClosures,
		(closures, table, output) -> compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypeIds(closures, table,
		output),
		(table, input) -> compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypeIds(table, input));

	// The program's tables by symbol id, made when the reach first walks (`index`): a session that keeps the walk reads none of them.
	var objects = new SymbolMap<IrObject>();
	final contracts = new SymbolMap<IrInterface>();
	final declarations = new SymbolMap<IrEnum>();
	var functions:Null<compiler.ir.pipeline.IrFunctionIndex> = null;
	final staticFieldsByOwner = new SymbolMap<Array<IrStaticField>>();
	final subclasses = new SymbolMap<Array<IrObject>>();
	final closureEnvironments = new IrTypeMap<Array<IrType>>();

	/** The classes the types of `closureEnvironments` take first. */
	final closureReceivers = new SymbolMap<Bool>();

	final interfaceImplementers = new SymbolMap<Array<IrObject>>();
	final interfaceClosures = new SymbolMap<SymbolMap<Bool>>();
	final objectClosures = new SymbolMap<SymbolMap<Bool>>();
	var implementersBuilt = false;
	var indexed = false;

	inline function objectOf(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : objects.get(id);
	}

	/** The program this reach was made for (`collectEach`). */
	final program:IrProgram;

	/** The closures' environments given (`closureEnvironment`), as pairs in order, by type id, so a kept reach compares them as integers. */
	final closureLog:Array<Int> = [];

	/** Records a signature the reach reads in the session's walk or step under way (`IrWalkMemo.signature`). */
	var recordSignature:Null<(IrFunction) -> Void> = null;

	/**
	 * `scans`, when given, tells the functions whose closures to read: the others have none.
	 */
	public function new(program:IrProgram, ?scans:(IrFunction) -> Bool) {
		this.program = program;
		for (fn in program.functions)
			if (scans == null || scans(fn))
				give(closuresOf(fn));
	}

	static function sameClosures(left:Array<Int>, right:Array<Int>):Bool
		return IrTypeIds.sameList(left, right);

	/** Gives the reach what a function gives it (`closuresOf`). */
	function give(closures:Array<Int>):Void {
		for (type in closures)
			closureLog.push(type);
	}

	/**
	 * The enums `roots` reach in `program`, given the closures of every function. In a session it is the session's
	 * step `key` (`IrWalkMemo`, `closuresStep`), whose summary of a function is what it gives (`closuresOf`): last build's result while the program
	 * and the roots give it the same; else walked again. With `--check-reuse` a kept result is walked again and compared.
	 */
	public static function collectClosures(key:IrStepKey<Array<Int>, SymbolMap<Bool>>, program:IrProgram,
			roots:Array<Int>,
			stageMemos:Null<IrStageMemos>):SymbolMap<Bool> {
		var reach = new IrEnumEscapeReach(program, _ -> false);
		if (stageMemos == null) {
			for (closures in compiler.ir.pipeline.IrColdReads.each(program.functions, () -> 0,
				(fn, _) -> closuresOf(fn)))
				if (closures != null)
					reach.give(closures);
			return reach.walkEach([roots], _ -> false)[0];
		}
		var lists = [roots],
			closures = CLOSURES.of(stageMemos),
			memo = key.of(stageMemos),
			kept = memo.kept(stageMemos.database, program, program.functions, reach.givenOf(lists),
				reach.givenTypesOf(lists),
				fn -> closures.made(fn, closuresOf));
		if (kept != null) {
			if (stageMemos.checks && !sameResults([collectClosures(key, program, roots, null)], [kept]))
				throw new compiler.core.InternalError('--check-reuse: the escape reach ${key.name()} reused results that differ from walking it now');
			return kept.copy();
		}
		memo.begin(stageMemos.database);
		closures.readAhead(program.functions, stageMemos, () -> closuresOf);
		for (fn in program.functions)
			reach.give(memo.summary(fn));
		reach.recordSignature = memo.signature;
		var result = reach.walkEach([roots], _ -> false)[0];
		reach.recordSignature = null;
		memo.end(stageMemos.database, result.copy());
		return result;
	}

	/** The declaration of a step that reaches by the closures of every function (`collectClosures`): a function with none gives it nothing (`IrWalkMemo.inertWhen`). */
	public static function closuresStep(name:String):IrStepKey<Array<Int>, SymbolMap<Bool>>
		return IrStepKey.withValues(name, sameClosures, CLOSURES,
			compiler.ir.reuse.IrStageMemos.IrResultCodec.symbolSet(), closures -> closures.length == 0,
			ReadsProviders, IgnoresInertMethods, inertMethodSignature);

	/**
	 * Whether a method on `object` whose function is `fn` contributes nothing to an `IrEnumEscapeReach` traversal of `object`:
	 * `object` is a reference class, every non-receiver parameter and the result is a scalar/primitive type that cannot reach any
	 * enum, object, interface, or closure, and no closure in `program` shares its `Function` signature type.
	 */
	public static function inertMethodSignature(program:IrProgram, object:IrObject, fn:IrFunction):Bool {
		if (object.isValue || object.nativeLayout != null)
			return false;
		var ownerName = object.name;
		for (index in 0...fn.arguments.length) {
			var type = fn.arguments[index].type;
			if (index == 0)
				switch type {
					case Obj(sym) if (sym.name() == ownerName): continue;
					default:
				}
			if (!isPrimitiveType(type))
				return false;
		}
		if (!isPrimitiveType(fn.result))
			return false;
		var sigId = IrTypeIds.id(Function([for (a in fn.arguments) a.type], fn.result));
		for (other in program.functions) {
			var body = other.encodedBody();
			if (!body.mayContain(IrOpcode.StaticClosure) && !body.mayContain(IrOpcode.InstanceClosure))
				continue;
			for (row in body.rows()) {
				var op = body.opcode(row);
				if ((op == IrOpcode.StaticClosure || op == IrOpcode.InstanceClosure)
					&& body.valueTypeId(body.output(row)) == sigId)
					return false;
			}
		}
		return true;
	}

	static function isPrimitiveType(type:IrType):Bool
		return switch type {
			case Nullable(inner): isPrimitiveType(inner);
			case Void | I32 | I64 | Bool | F32 | F64 | Bytes | I8 | U8 | I16 | U16 | U32 | U64 | RawPtr | ManagedBytes
				| TypeRef: true;
			default: false;
		};

	/** Codec for persisting `IrEscapeResults` in `IrWalkMemo.persistResultAs` (ADR 0025 decision 9). */
	public static function escapeResultsCodec():compiler.ir.reuse.IrStageMemos.IrResultCodec<IrEscapeResults>
		return new compiler.ir.reuse.IrStageMemos.IrResultCodec<IrEscapeResults>((value, table, output) -> {
			output.int(value.results.length);
			for (result in value.results)
				compiler.ir.reuse.IrStageMemos.IrResultCodec.writeSymbolSet(result, output);
			compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypes(value.asked, table, output);
			output.int(value.answers.length);
			for (answer in value.answers)
				output.flag(answer);
		}, (table, input) -> {
			var results = [
				for (_ in 0...input.count()) compiler.ir.reuse.IrStageMemos.IrResultCodec.readSymbolSet(input)
			],
				asked = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypes(table, input),
				answers = [for (_ in 0...input.count()) input.flag()];
			{
				results: results, asked: asked, answers: answers
			};
		});

	@:processWide("the closures of a function without any: a function's closures are only ever read")
	static final NO_CLOSURES:Array<Int> = [];

	/** Whether two functions produce identical closure contributions without recording memo reads. */
	public static function hasFunctionClosures(fn:IrFunction):Bool
		return closuresOf(fn).length > 0;

	public static function sameFunctionClosures(left:IrFunction, right:IrFunction):Bool
		return left == right || IrTypeIds.sameList(closuresOf(left), closuresOf(right));

	/** What `fn` gives the reach: each closure's type and its environment's, as pairs by type id. */
	static function closuresOf(fn:IrFunction):Array<Int> {
		var body = fn.encodedBody();
		if (!body.mayContain(IrOpcode.InstanceClosure))
			return NO_CLOSURES;
		var closures:Array<Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.InstanceClosure) {
					closures.push(body.valueTypeId(body.output(row)));
					closures.push(body.valueTypeId(body.operand(row, 0)));
				}
				row = body.nextRow(row);
			}
		}
		return closures;
	}

	/** Indexes the program's tables by name, and the closures given by type, once, before the reach first walks. */
	function index():Void {
		if (indexed)
			return;
		indexed = true;
		var position = 0;
		while (position < closureLog.length) {
			var closure = IrTypeIds.type(closureLog[position]), environments = closureEnvironments.get(closure);
			if (environments == null) {
				environments = [];
				closureEnvironments.set(closure, environments);
				switch closure {
					case Function(arguments, _) if (arguments.length > 0):
						switch arguments[0] {
							case Obj(name): closureReceivers.set(name, true);
							default:
						}
					default:
				}
			}
			environments.push(IrTypeIds.type(closureLog[position + 1]));
			position += 2;
		}
		objects = compiler.ir.IrProgramIndex.of(program).objectsById();
		for (entry in program.interfaces)
			contracts.set(SymbolTable.intern(entry.name), entry);
		for (entry in program.enums)
			declarations.set(SymbolTable.intern(entry.name), entry);
		functions = new compiler.ir.pipeline.IrFunctionIndex("enum-escape-reach", program.functions);
		for (field in program.staticFields) {
			var separator = field.name.indexOf(".");
			while (separator >= 0) {
				var owner = field.name.substr(0, separator);
				var ownerId = SymbolTable.known(owner);
				if (!ownerId.isNone() && objects.exists(ownerId)) {
					var fields = staticFieldsByOwner.get(ownerId);
					if (fields == null) {
						fields = [];
						staticFieldsByOwner.set(ownerId, fields);
					}
					fields.push(field);
				}
				separator = field.name.indexOf(".", separator + 1);
			}
		}
		for (object in program.objects) {
			var base = object.base;
			if (base != null) {
				var baseId = SymbolTable.intern(base);
				var children = subclasses.get(baseId);
				if (children == null) {
					children = [];
					subclasses.set(baseId, children);
				}
				children.push(object);
			}
		}
	}

	/** Whether some closure may have the type of the method `fn`: false only when none takes an object of its class first. */
	function mayBeClosureType(fn:IrFunction):Bool
		return fn.arguments.length == 0 || switch fn.arguments[0].type {
			case Obj(name): closureReceivers.exists(name);
			default: true;
		};

	/** Gives the reach a closure of type id `closure` over one of type id `receiver`; before it walks. */
	public function closureEnvironment(closure:Int, receiver:Int):Void {
		closureLog.push(closure);
		closureLog.push(receiver);
	}

	/** Adds a native's argument or result type to `roots`: an opaque native handle (`Abstract`) holds nothing the walk follows. */
	public static function addNativeRoot(roots:Array<Int>, type:IrType):Void
		switch type {
			case Abstract(_):
			default:
				roots.push(IrTypeIds.id(type));
		}

	function values(type:IrType, output:SymbolMap<Bool>, seenEnums:SymbolMap<Bool>, seenObjects:SymbolMap<Bool>):Void
		switch type {
			case Enum(nameSym), EnumTag(nameSym): var name = nameSym.name();
				var id = SymbolTable.intern(name);
				output.set(id, true);
				var declaration = declarations.get(id);
				if (declaration != null && !seenEnums.exists(id)) {
					seenEnums.set(id, true);
					for (entry in declaration.cases)
						for (part in entry.params)
							values(part, output, seenEnums, seenObjects);
				}
			case Nullable(inner), Array(inner), Iterator(inner):
				values(inner, output, seenEnums, seenObjects);
			case Function(arguments, result):
				for (argument in arguments)
					values(argument, output, seenEnums, seenObjects);
				values(result, output, seenEnums, seenObjects);
			case Obj(nameSym): var name = nameSym.name();
				var id = SymbolTable.known(name);
				if (!id.isNone()) {
					var object = objects.get(id);
					if (object != null && object.isValue && !seenObjects.exists(id)) {
						seenObjects.set(id, true);
						for (field in object.fields)
							values(IrTypeTools.valueType(field.type), output, seenEnums, seenObjects);
					}
				}
			default:
		}

	/** The enums `roots` reach that are not a callable `supportsCallableEscape` accepts. */
	public function collect(roots:Array<Int>, supportsCallableEscape:(IrType) -> Bool):Map<String, Bool> {
		var result:Map<String, Bool> = [];
		for (id in walkEach([roots], supportsCallableEscape)[0].keys())
			result.set(id.name(), true);
		return result;
	}

	/** `collect` as the session's walk `key` (`collectEach`). */
	public function collectWalked(key:IrWalkKey<IrEscapeResults>, roots:Array<Int>,
			supportsCallableEscape:(IrType) -> Bool,
			stageMemos:Null<IrStageMemos>):SymbolMap<Bool>
		return collectEach(key, [roots], supportsCallableEscape, stageMemos)[0];

	/**
	 * The enums one walk reaches after each list of `lists` (`walkEach`), each a map of its own. In a session the walk is the session's
	 * walk `key` (`IrWalkMemo`): last build's results while this reach reads what last build's did, the lists are the same and
	 * `supportsCallableEscape` answers what it answered then; else walked again. With `--check-reuse` kept results are walked again
	 * and compared.
	 *
	 * Besides the program's tables, a reach reads the signature of the function each object method names, the closures and map
	 * stores it was given in order, and the lists. It follows no function's edges.
	 */
	public function collectEach(key:IrWalkKey<IrEscapeResults>,
			lists:Array<Array<Int>>, supportsCallableEscape:(IrType) -> Bool,
			stageMemos:Null<IrStageMemos>):Array<SymbolMap<Bool>> {
		if (stageMemos == null)
			return walkEach(lists, supportsCallableEscape);
		var memo = key.of(stageMemos),
			kept = memo.kept(stageMemos.database, program, methodFunctionsOf(), givenOf(lists), givenTypesOf(lists),
				null);
		if (kept != null && sameAnswers(kept, supportsCallableEscape)) {
			if (stageMemos.checks && !sameResults(walkEach(lists, supportsCallableEscape), kept.results))
				throw new compiler.core.InternalError('--check-reuse: the escape reach ${key.name()} reused results that differ from walking it now');
			return [for (result in kept.results) result.copy()];
		}
		memo.begin(stageMemos.database);
		recordSignature = memo.signature;
		var asked:Array<IrType> = [], answers:Array<Bool> = [];
		var results = walkEach(lists, type -> {
			var answer = supportsCallableEscape(type);
			asked.push(type);
			answers.push(answer);
			answer;
		});
		recordSignature = null;
		memo.end(stageMemos.database,
			{results: [for (result in results) result.copy()], asked: asked, answers: answers});
		return results;
	}

	/** What a kept reach is given besides the program: how many closures and roots of each list, as names... */
	function givenOf(lists:Array<Array<Int>>):Array<String> {
		var given = ['closures ${closureLog.length}'];
		for (roots in lists)
			given.push('roots ${roots.length}');
		return given;
	}

	/** ...and the closures and the roots, as type ids. */
	function givenTypesOf(lists:Array<Array<Int>>):Array<Int> {
		var givenTypes = closureLog.copy();
		for (roots in lists)
			for (root in roots)
				givenTypes.push(root);
		return givenTypes;
	}

	/** The functions the methods name, in program order, found without indexing every function by name. */
	function methodFunctionsOf():Array<IrFunction> {
		var methodIds = new SymbolMap<Bool>();
		for (object in program.objects)
			for (method in object.methods)
				methodIds.set(method.functionName.symbolId(), true);
		return [for (fn in program.functions) if (methodIds.exists(fn.symbol.symbolId())) fn];
	}

	/** Whether `supportsCallableEscape` answers what the walk that found `kept` was answered. */
	static function sameAnswers(kept:IrEscapeResults, supportsCallableEscape:(IrType) -> Bool):Bool {
		for (index in 0...kept.asked.length)
			if (supportsCallableEscape(kept.asked[index]) != kept.answers[index])
				return false;
		return true;
	}

	/** Whether two walks found the same, for `--check-reuse`. */
	static function sameResults(left:Array<SymbolMap<Bool>>, right:Array<SymbolMap<Bool>>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			for (id in left[index].keys())
				if (!right[index].exists(id))
					return false;
			for (id in right[index].keys())
				if (!left[index].exists(id))
					return false;
		}
		return true;
	}

	/**
	 * One walk that takes the roots of `lists` one list after the other and gives, after each, every enum it has reached so far:
	 * what one list reaches through what an earlier one visited, that one reached already, so the walk visits each part of the
	 * program once.
	 */
	function walkEach(lists:Array<Array<Int>>, supportsCallableEscape:(IrType) -> Bool):Array<SymbolMap<Bool>> {
		index();
		var unsupported = new SymbolMap<Bool>(),
			visited = new SymbolMap<Bool>(),
			// What the reference walk has visited: named types by symbol id; function types, the only other ones that can lead back to
			// themselves, by structure. Wrappers and primitives are not recorded: walking them again is cheap and finite.
			referenceTypes = new IrTypeMap<Bool>(),
			referenceObjects = new SymbolMap<Bool>(),
			referenceVirtuals = new SymbolMap<Bool>(),
			valueEnums = new SymbolMap<Bool>(),
			valueObjects = new SymbolMap<Bool>();

		function interfaceClosure(id:SymbolId, path:Array<SymbolId>):SymbolMap<Bool> {
			var existing = interfaceClosures.get(id);
			if (existing != null)
				return existing;
			if (path.contains(id))
				return new SymbolMap<Bool>();
			var result = new SymbolMap<Bool>();
			result.set(id, true);
			var contract = contracts.get(id),
				next = path.concat([id]);
			if (contract != null)
				for (base in contract.bases)
					for (inherited in interfaceClosure(SymbolTable.intern(base), next).keys())
						result.set(inherited, true);
			interfaceClosures.set(id, result);
			return result;
		}
		function objectClosure(id:SymbolId, path:Array<SymbolId>):SymbolMap<Bool> {
			var existing = objectClosures.get(id);
			if (existing != null)
				return existing;
			if (path.contains(id))
				return new SymbolMap<Bool>();
			var object = objects.get(id);
			if (object == null)
				return new SymbolMap<Bool>();
			var result = new SymbolMap<Bool>(), next = path.concat([id]);
			if (object.base != null)
				for (inherited in objectClosure(SymbolTable.intern(object.base), next).keys())
					result.set(inherited, true);
			for (contract in object.interfaces)
				for (inherited in interfaceClosure(SymbolTable.intern(contract), []).keys())
					result.set(inherited, true);
			objectClosures.set(id, result);
			return result;
		}
		function buildInterfaceImplementers():Void {
			if (implementersBuilt)
				return;
			implementersBuilt = true;
			for (object in program.objects)
				if (!object.isValue)
					for (id in objectClosure(SymbolTable.intern(object.name), []).keys()) {
						var entries = interfaceImplementers.get(id);
						if (entries == null) {
							entries = [];
							interfaceImplementers.set(id, entries);
						}
						entries.push(object);
					}
		}

		function inspect(type:IrType, allowCallable:Bool):Void {
			if (!(allowCallable && supportsCallableEscape(type)))
				values(type, unsupported, valueEnums, valueObjects);
		}
		var walk:(IrObject) -> Void = _ -> {},
			referenceEnums = new SymbolMap<Bool>();
		function firstReference(type:IrType):Bool {
			if (referenceTypes.exists(type))
				return false;
			referenceTypes.set(type, true);
			return true;
		}
		function walkReferences(type:IrType):Void {
			switch type {
				case Enum(nameSym), EnumTag(nameSym): var name = nameSym.name();
					var id = SymbolTable.known(name);
					if (!id.isNone() && !referenceEnums.exists(id)) {
						referenceEnums.set(id, true);
						var declaration = declarations.get(id);
						if (declaration != null)
							for (entry in declaration.cases)
								for (part in entry.params) {
									inspect(part, true);
									walkReferences(part);
								}
					}
				case Obj(nameSym): var name = nameSym.name();
					var id = SymbolTable.known(name);
					if (id.isNone() || referenceObjects.exists(id))
						return;
					referenceObjects.set(id, true);
					var child = objects.get(id);
					if (child != null) {
						if (child.isValue)
							for (field in child.fields)
								walkReferences(IrTypeTools.valueType(field.type));
						else
							walk(child);
					}
				case Nullable(inner), Array(inner), Iterator(inner):
					walkReferences(inner);
				case Function(arguments, result):
					if (!firstReference(type))
						return;
					for (argument in arguments)
						walkReferences(argument);
					walkReferences(result);
					var environments = closureEnvironments.get(type);
					if (environments != null)
						for (environment in environments)
							walkReferences(environment);
				case Virtual(nameSym): var name = nameSym.name();
					var id = SymbolTable.intern(name);
					if (referenceVirtuals.exists(id))
						return;
					referenceVirtuals.set(id, true);
					var anonymous = objects.get(id);
					if (anonymous != null && SemanticSignature.isAnonymousName(name))
						walk(anonymous);
					buildInterfaceImplementers();
					var implementers = interfaceImplementers.get(id);
					if (implementers != null)
						for (object in implementers)
							walk(object);
				default:
			}
		}
		function signaturePart(type:IrType):Void {
			// Types without parts lead nowhere.
			if (IrTypeIds.simpleId(type) >= 0)
				return;
			values(type, unsupported, valueEnums, valueObjects);
			walkReferences(type);
		}
		walk = function(current:IrObject):Void {
			var currentId = SymbolTable.intern(current.name);
			if (visited.exists(currentId))
				return;
			visited.set(currentId, true);
			for (field in current.fields) {
				inspect(IrTypeTools.valueType(field.type), true);
				walkReferences(IrTypeTools.valueType(field.type));
			}
			var staticFields = staticFieldsByOwner.get(currentId);
			if (staticFields != null)
				for (field in staticFields) {
					inspect(IrTypeTools.valueType(field.type), true);
					walkReferences(IrTypeTools.valueType(field.type));
				}
			for (method in current.methods) {
				var fns = functions, fn = fns == null ? null : fns.findSymbol(method.functionName);
				if (fn != null) {
					var record = recordSignature;
					if (record != null)
						record(fn);
					// What the signature's function type leads to is what its parts do, besides what closures of that type hold.
					for (argument in fn.arguments)
						signaturePart(argument.type);
					signaturePart(fn.result);
					if (mayBeClosureType(fn))
						walkReferences(Function([for (argument in fn.arguments) argument.type], fn.result));
				}
			}
			if (current.base != null) {
				var base = objectOf(current.base);
				if (base != null)
					walk(base);
			}
			var children = subclasses.get(currentId);
			if (children != null)
				for (child in children)
					walk(child);
		};
		var reached:Array<SymbolMap<Bool>> = [];
		for (index in 0...lists.length) {
			for (root in lists[index]) {
				var type = IrTypeIds.type(root);
				inspect(type, true);
				walkReferences(type);
			}
			// The walk's own map goes to the last list: nothing changes it after.
			reached.push(index == lists.length - 1 ? unsupported : unsupported.copy());
		}
		return reached;
	}
}

/**
 * The results of an escape reach a session keeps (`IrEnumEscapeReach.collectEach`), with each type the walk asked whether it is a
 * supported callable and the answer it got.
 */
typedef IrEscapeResults = {
	final results:Array<SymbolMap<Bool>>;
	final asked:Array<IrType>;
	final answers:Array<Bool>;
}
