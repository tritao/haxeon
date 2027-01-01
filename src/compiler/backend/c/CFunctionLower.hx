package compiler.backend.c;

import compiler.backend.c.CTypes.HlcField;
import compiler.backend.c.CTypes.HlcUsage;
import compiler.backend.hl.HlType;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader;
import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.backend.hl.lower.HlLoweringDecisions.CValueCode;
import compiler.backend.hl.lower.HlLoweringDecisions.DirectCNative;
import compiler.backend.hl.lower.HlLoweringDecisions.ValueArrayAccessSymbols;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrNonNullScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.objects.IrStructureAccess;
import std.text.Format;

/** An IR construct the C backend does not lower yet: the compile stops with what and where (docs/design/AOT_BACKEND.md). */
class HlcUnsupported extends InternalError {}

/**
 * Lowers one function's IR body to C (docs/design/AOT_BACKEND.md). Each SSA value is a C local of its HashLink register type;
 * phis are assigned on the edges into their block; names resolve through the HashLink assembly's symbol table, as `HlLower`
 * resolves them, so both backends agree on every slot, field and type. What both backends decide alike, such as which rows
 * check their receiver for null, is decided once in `HlLoweringDecisions`.
 */
class CFunctionLower {
	final module:CModule;
	final types:CTypes;
	final graph = new IrBodyGraph();
	final nonNullScratch = new IrNonNullScratch();

	/** Value places that never escape, kept as one C local per field as `HlLower` keeps them in registers. */
	final scalarLocals = new compiler.backend.hl.lower.HlScalarValueLocals();

	/** The C type of each scalar local, by its number. */
	final scalarLocalTypes:Array<Int> = [];

	static final EMPTY_BODY = new compiler.ir.IrBodyBuilder().finishAs("",
		compiler.ir.IrFunction.IrFunctionKind.Ordinary, 0, false, compiler.ir.IrFunction.IrRetention.Reachable);

	var body:IrBody = EMPTY_BODY;

	/** Where the C text of the function being lowered goes, what it names, and the source paths its `#line`s name. */
	var out = new CText();

	var usage = new HlcUsage();
	var sourcePaths:SymbolMap<Bool> = new SymbolMap();

	/** Whether the function last lowered reads value arrays inline, which `hlc.h`'s view helper serves. */
	public var readsValueArrays(default, null) = false;

	/** The C string literal of each source path a `#line` named, kept across functions. */
	final quotedPaths:SymbolMap<String> = new SymbolMap();

	var valueTypes:Array<Int> = [];
	var nullValues:Array<Bool> = [];
	var nonNull = new IrValueMarks();
	var temporaries = 0;
	var lastLine = -1;
	var lastPath = "";
	var hasTry = false;
	var functionResult = -1;

	/** Whether the function's inline allocations pass the thread info its prologue fetched (`hoistsThread`). */
	var hoistedThread = false;
	final reachable:Array<Bool> = [];

	/** The function's phis, by value id. */
	final phis = new IrValueMarks();

	/** The values whose C local is declared, the arguments included. */
	final declared = new IrValueMarks();

	/** The values, and the scalar locals by number, a catch handler may read (`markCatchUsed`). */
	final catchUsed = new IrValueMarks();

	final catchScalarLocals = new IrValueMarks();

	/**
	 * In a development build, the statements that give the C locals named after Haxe locals their value, by the id of the
	 * value they take (`declareSourceLocals`).
	 */
	final mirrors:Map<Int, Array<String>> = [];

	/** The C locals' names by value id (`v`). */
	final valueNames:Array<String> = [];

	/** The phis an edge gives a value and the values, while `writeEdge` writes it. */
	final edgeTargets:Array<IrValueId> = [];

	final edgeValues:Array<IrValueId> = [];

	/** How many operands of the body read each value. */
	final uses:Array<Int> = [];

	/** The array bounds proved and validated in the block being lowered, and the loops' proofs of the function. */
	final arrayBounds:compiler.backend.hl.lower.HlArrayBounds;

	/** The block being lowered, by id. */
	var currentBlock = -1;

	/** The array values read or written inline (`ValueArrayAccessSymbols.isInline`), whose value array view is resolved where they are defined. */
	final viewedArrays:Map<Int, Bool> = [];

	/**
	 * `varray` values whose `data` pointer and `size` cannot change after definition (either in a function with no
	 * array-resizing calls, or freshly allocated and used only as the array operand of `ArrayGet`/`ArraySet`/`ArraySize`).
	 * Hoisted into local C variables so `-fno-strict-aliasing` and `vbyte` writes cannot force per-iteration header reloads.
	 */
	final cachedArrays:Map<Int, {elemType:String, needData:Bool, needSize:Bool}> = [];

	final valueArrayAccesses = new ValueArrayAccessSymbols();

	public function new(module:CModule) {
		this.module = module;
		this.types = module.types;
		arrayBounds = new compiler.backend.hl.lower.HlArrayBounds(module.pureCalls);
	}

	/**
	 * Interns in the module's tables what lowering the function in slot `slot`, whose body is `source`, looks up, and writes
	 * nothing. Every function is collected before any is lowered, so the C names are settled first and lowering only reads the
	 * tables (`CModule.typeIndex` and the others fail for anything not collected). It visits what `lower` looks up in the
	 * order `lower` looks it up, without writing any text: the scalar locals' types, the type of every value a reachable row
	 * defines, the typed interface key, then each reachable row's operands (a value a reachable row defines is collected
	 * already, so these add the arguments; a phi's only from a reachable predecessor, as `edge` reads them) and what the row
	 * names by itself: String literals, enum constants, structure records and field names, type values, the call error of a
	 * dynamic closure call, inline allocations and the Bytes header.
	 */
	public function collect(source:IrBody, slot:Int):Void {
		body = source;
		markReachable();
		valueTypes.truncate(0);
		for (_ in 0...body.valueLimit())
			valueTypes.push(-1);
		scalarLocalTypes.truncate(0);
		scalarLocals.reset(body, module.view, type -> {
			scalarLocalTypes.push(module.collectType(type));
			return scalarLocalTypes.length - 1;
		});
		eachRow((_, row) -> {
			var output = body.output(row);
			if (output.exists())
				collectValue(output);
		});
		var key = module.view.typedInterfaceKey(body.name);
		if (key != null)
			module.collectType(IrType.Abstract(compiler.core.Symbol.SymbolTable.intern(key)));
		eachRow((_, row) -> collectRow(row));
	}

	/** The HashLink type of `value`, interned (`collect`). */
	function collectValue(value:IrValueId):Int {
		var known = valueTypes[value];
		if (known < 0) {
			known = module.collectTypeById(body.valueTypeId(value));
			valueTypes[value] = known;
		}
		return known;
	}

	/** What lowering row `row` (`lowerRow`, `lowerTerminator`, `edge`) looks up besides the types of the values it defines. */
	function collectRow(row:Int):Void {
		var opcode = body.opcode(row);
		if (opcode == IrOpcode.Phi) {
			for (index in 0...body.operandCount(row))
				if (reachable[body.blockIndex(body.auxInt(row, index))])
					collectValue(body.operand(row, index));
		} else
			for (index in 0...body.operandCount(row))
				collectValue(body.operand(row, index));
		switch opcode {
			case IrOpcode.ConstString:
				module.collectStringConstant(body.string(row));
			case IrOpcode.TypeValue:
				collectTypeValue(body.typeOperand(row));
			case IrOpcode.CallClosure:
				if (types.kind(collectValue(body.operand(row, 0))) == HlType.Dyn)
					module.collectStringConstant(HlLoweringDecisions.CALL_ERROR);
			case IrOpcode.NewObject, IrOpcode.ValueInit:
				var output = body.output(row);
				if (module.inlineAllocation && scalarLocals.get(output) == null) {
					var type = collectValue(output);
					if (types.kind(type) == HlType.Obj)
						module.collectAllocation(type, body.valueTypeId(output));
				}
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				switch body.valueType(body.operand(row, 0)) {
					case Structure(shape):
						module.collectType(IrType.Obj(shape));
						module.collectStringConstant(IrStructureAccess.fieldName(body, row));
					default:
				}
			case IrOpcode.MakeEnum:
				if (HlLoweringDecisions.isEnumConstant(body, row))
					module.collectEnumConstant(body.symbol(row).name, body.auxInt(row, 1));
			case IrOpcode.Call:
				var base = fastPathBase(body.symbol(row).name);
				switch HlLoweringDecisions.classifyCall(base, body.symbol(row).intrinsic()) {
					case BytesGet, BytesSet:
						module.collectRuntimeHeader(BytesHeader);
					case Plain, StringEqual if (isDirectBytesCall(base)):
						module.collectRuntimeHeader(BytesHeader);
					default:
				}
			default:
		}
	}

	/** What `typeValue` looks up for `type`. */
	function collectTypeValue(type:IrType):Void {
		if (HlLoweringDecisions.sizedElementTypeNative(type) != null)
			return;
		var nested = HlLoweringDecisions.nestedArrayElement(type);
		if (nested != null)
			collectTypeValue(nested);
		else
			switch type {
				case Virtual(_):
				default: module.collectType(type);
			}
	}

	/**
	 * Writes the C definition of the function in slot `slot`, whose body is `source`, to `output`, recording what it names in
	 * `targetUsage` and the source paths of its `#line`s in `targetPaths`. It only reads the module, which `collect` and
	 * `CModule.settleNames` made final, so each thread lowers with its own instance.
	 */
	public function lower(source:IrBody, slot:Int, output:CText, targetUsage:HlcUsage,
			targetPaths:SymbolMap<Bool>):Void {
		out = output;
		usage = targetUsage;
		sourcePaths = targetPaths;
		readsValueArrays = false;
		lowerBody(source, slot);
	}

	inline function cTypeOf(index:Int):String
		return types.cType(index, usage);

	inline function structNameOf(index:Int):String
		return types.structName(index, usage);

	inline function functionPointerOf(slot:Int):String
		return module.functionPointer(slot, usage);

	inline function typeDescriptorOf(type:Int):String
		return module.typeDescriptor(type, usage);

	inline function globalPointerOf(global:Int):String
		return module.globalPointer(global, usage);

	/** The C string literal of `path` for a `#line` directive, recording that a directive names it. */
	function linePathOf(path:String):String {
		var id = SymbolTable.intern(path);
		sourcePaths.set(id, true);
		var quoted = quotedPaths.get(id);
		if (quoted == null) {
			quoted = CModule.quote(path);
			quotedPaths.set(id, quoted);
		}
		return quoted;
	}

	function lowerBody(source:IrBody, slot:Int):Void {
		body = source;
		temporaries = 0;
		lastLine = -1;
		lastPath = "";
		directiveLine = -1;
		linesSinceDirective = 0;
		var receiverClass = compiler.ir.analysis.IrNonNullFacts.receiverClass(body),
			receiver = receiverClass != null
				&& compiler.ir.analysis.IrNonNullFacts.isMethodReceiver(body, module.object(receiverClass));
		nonNull = compiler.ir.analysis.IrNonNullFacts.analyzeBody(body, graph.reset(body), nonNullScratch, receiver,
			module.nonNullFieldsOfId, module.nonNullArgumentsOf(body.name), module.returnsNonNullId,
			module.isNonNullGlobalId);
		var limit = body.valueLimit();
		valueTypes.truncate(0);
		nullValues.truncate(0);
		for (_ in 0...limit) {
			valueTypes.push(-1);
			nullValues.push(false);
		}
		markReachable();
		uses.truncate(0);
		for (_ in 0...limit)
			uses.push(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (operand in 0...body.operandCount(row))
					uses[body.operand(row, operand)]++;
				row = body.nextRow(row);
			}
		}
		scalarLocalTypes.truncate(0);
		scalarLocals.reset(body, module.view, type -> {
			scalarLocalTypes.push(module.typeIndex(type));
			return scalarLocalTypes.length - 1;
		});
		hasTry = false;
		arrayBounds.startFunction(body, graph);
		viewedArrays.clear();
		phis.clear();
		eachRow((block, row) -> {
			if (body.opcode(row) == IrOpcode.Call && valueArrayAccesses.isInline(body, row))
				viewedArrays.set(body.operand(row, 0), true);
			switch body.opcode(row) {
				case IrOpcode.ConstNull:
					nullValues[body.output(row)] = true;
				case IrOpcode.BeginTry:
					hasTry = true;
				case IrOpcode.Phi:
					phis.add(body.output(row));
				default:
			}
		});
		var signature = types.signature(module.slotType(slot));
		functionResult = signature.result;
		var arguments = [for (index in 0...body.argumentCount()) body.argument(index)];
		if (arguments.length != signature.arguments.length)
			throw new InternalError('C lowering of ${body.name}: ${arguments.length} arguments for a slot type of ${signature.arguments.length}');
		// The definition is at its first row's line, so its prologue is a Haxe line too, and a function of one Haxe file has no
		// line of the C file: a PDB records a function's lines file by file, and some readers (Wine's DbgHelp, LLVM's) look in the
		// first file only. The first row writes its directive again after the declarations.
		var first = body.firstRow(0);
		position(first >= 0 ? first : body.terminatorRow(0));
		lastLine = -1;
		// The prologue of a function with named locals has code of its own (`declareSourceLocals`). It is on the line before the
		// first statement's, the signature's as a rule, so that a breakpoint on that statement stops once the locals are set.
		if (module.debugLocals && (receiver || body.bindingCount() > 0) && directiveLine > 1) {
			directiveLine--;
			writeDirective();
		}
		// The definition repeats the declaration's section and inlining (`HLC_FUNCTION`): MSVC's `code_seg` applies where a
		// function is defined.
		out.add("HLC_FUNCTION ");
		module.writePrototype(slot, arguments, usage, out);
		out.add(" {\n");
		// The arguments, then each value once its local is declared.
		declared.clear();
		for (argument in arguments)
			declared.add(argument);
		// Locals assigned after a trap's setjmp and read in its handler are phis in SSA; C keeps them only when volatile.
		// Only values actually read in a block reachable from a catch handler can be observed after a longjmp, so loop
		// induction variables and other locals never read on catch paths stay non-volatile and live in registers.
		catchUsed.clear();
		catchScalarLocals.clear();
		if (hasTry)
			markCatchUsed();
		eachRow((block, row) -> {
			var value = body.output(row);
			if (!value.exists() || declared.has(value) || types.isVoid(typeOf(value)))
				return;
			declared.add(value);
			out.add("\t")
				.add(cTypeOf(typeOf(value)))
				.add(hasTry && phis.has(value) && catchUsed.has(value) ? " volatile " : " ")
				.add(v(value))
				.add(";\n");
		});
		for (local in 0...scalarLocalTypes.length)
			if (!types.isVoid(scalarLocalTypes[local]))
				write('\t${cTypeOf(scalarLocalTypes[local])}${catchScalarLocals.has(local) ? " volatile" : ""} s$local;\n');
		mirrors.clear();
		if (module.debugLocals)
			declareSourceLocals(arguments, signature.arguments, receiver);
		// A call's result area: words in this frame, which the collector scans with the rest of the stack.
		eachRow((block, row) -> {
			if (body.opcode(row) == IrOpcode.Call
				&& (body.symbol(row).intrinsic() == compiler.ir.IrIntrinsic.ResultArea
				|| body.symbol(row).intrinsic() == compiler.ir.IrIntrinsic.FrameBytes)) {
				var words = Math.trunc((HlLoweringDecisions.resultAreaSize(body, row) + 7) / 8);
				write('\tint64 ra${body.output(row)}[$words];\n');
			}
		});
		for (array in viewedArrays.keys()) {
			readsValueArrays = true;
			var qualifier = catchUsed.has(array) ? " volatile" : "";
			write('\tvbyte *$qualifier va$array = NULL; int$qualifier vs$array = 0;\n');
		}
		computeCachedArrays(arguments);
		for (array => info in cachedArrays) {
			if (info.needData)
				write('\t${info.elemType}* ad$array = NULL;\n');
			if (info.needSize)
				write('\tint as$array = 0;\n');
		}
		// The thread info the inline allocations read, fetched once (gc_inline.h) when that can save a fetch.
		hoistedThread = hoistsThread();
		if (hoistedThread)
			write("\thl_thread_info *_hl_t = hl_inline_hoisted_thread();\n");
		var traps:Map<Int, Bool> = [];
		eachRow((block, row) -> {
			if (body.opcode(row) == IrOpcode.BeginTry) {
				var catchBlock = body.auxInt(row, 0);
				if (!traps.exists(catchBlock)) {
					traps.set(catchBlock, true);
					write(body.auxInt(row, 2) == 1
						? '\thl_cleanup_trap_ctx trap$catchBlock;\n' : '\thl_trap_ctx trap$catchBlock;\n');
				}
			}
		});
		var key = module.view.typedInterfaceKey(body.name);
		if (key != null)
			typedInterfacePrologue(key, arguments, signature);
		for (argument in arguments) {
			defineView(argument);
			defineCachedArray(argument);
			var statements = mirrors.get(argument);
			if (statements != null)
				for (statement in statements) {
					writeDirective();
					write('\t$statement\n');
				}
		}
		for (block in 0...body.blockCount())
			if (reachable[block])
				lowerBlock(block, traps);
		write("}\n\n");
	}

	inline function write(text:String):Void {
		out.add(text);
	}

	/** Gives the Haxe locals that `value` is a value of their value, where it is defined. */
	function mirror(value:IrValueId):Void {
		var statements = mirrors.get(value);
		if (statements != null)
			for (statement in statements)
				line(statement);
	}

	/**
	 * Declares a C local for each Haxe parameter and local the body's debug bindings name (ADR 0026), so that a debugger
	 * shows it by name: one local for all the SSA values of a binding identity, which takes each of them where it is defined
	 * (`mirrors`). The values stay in their numbered locals, which alone the function's code reads, so the named ones change
	 * nothing it does. A value that a local only copies is taken where it was computed, as the HashLink debugger shows it.
	 * A method's receiver, which the IR binds no local to, is `this`.
	 */
	function declareSourceLocals(arguments:Array<IrValueId>, argumentTypes:Array<Int>, receiver:Bool):Void {
		var count = body.bindingCount();
		var locals:Array<{name:String, values:Array<Int>, types:Array<Int>}> = [],
			byIdentity:Map<String, Int> = [];
		if (receiver && arguments.length > 0)
			locals.push({name: "this", values: [(arguments[0]: Int)], types: [argumentTypes[0]]});
		for (index in 0...count) {
			var value = body.bindingValue(index);
			// A value of no reachable row has no C local, and a value place kept in scalar locals none that is set.
			if (!declared.has(value) || scalarLocals.get(value) != null)
				continue;
			var argument = -1;
			for (position in 0...arguments.length)
				if (arguments[position] == value)
					argument = position;
			var type = argument >= 0 ? argumentTypes[argument] : typeOf(value);
			if (types.isVoid(type) || types.kind(type) == HlType.Packed)
				continue;
			// `_` names nothing to look up.
			if (body.bindingName(index) == "_" || (receiver && body.bindingName(index) == "this"))
				continue;
			var identity = body.bindingIdentity(index), at = byIdentity.get(identity);
			if (at == null) {
				byIdentity.set(identity, at = locals.length);
				locals.push({name: body.bindingName(index), values: [], types: []});
			}
			var local = locals[at];
			if (local.values.indexOf((value:Int)) < 0) {
				local.values.push(value);
				local.types.push(type);
			}
		}
		var taken:Map<String, Bool> = [];
		for (local in locals) {
			var type = sourceLocalType(local.types);
			if (type == null)
				continue;
			var name = CSourceNames.unique(CSourceNames.identifier(local.name), taken, true);
			// An initializer is code, so it is at the function's line as the prologue is, not at the ones counted from it.
			writeDirective();
			write('\t$type $name = 0;\n');
			for (index in 0...local.values.length) {
				var value = local.values[index],
					source = v(IrValueId.of(value)),
					statement = cTypeOf(local.types[index]) == type ? '$name = $source;' : '$name = ($type)$source;';
				var statements = mirrors.get(value);
				if (statements == null)
					mirrors.set(value, statements = []);
				statements.push(statement);
			}
		}
	}

	/**
	 * The C type of a local whose values have the types `valueTypes`: theirs where they agree, the nearest class they all are,
	 * or a pointer of no particular type; null where they have nothing in common.
	 */
	function sourceLocalType(valueTypes:Array<Int>):Null<String> {
		var first = cTypeOf(valueTypes[0]);
		if (valueTypes.all(type -> cTypeOf(type) == first))
			return first;
		if (valueTypes.all(type -> types.kind(type) == HlType.Obj)) {
			var bases:Array<Int> = [], current = valueTypes[0];
			while (current >= 0) {
				bases.push(current);
				current = types.base(current);
			}
			var common = 0;
			for (type in valueTypes) {
				var candidate = type;
				while (candidate >= 0 && bases.indexOf(candidate) < 0)
					candidate = types.base(candidate);
				var at = candidate < 0 ? bases.length : bases.indexOf(candidate);
				if (at > common)
					common = at;
			}
			if (common < bases.length)
				return cTypeOf(bases[common]);
		}
		if (!valueTypes.all(type -> types.isPointer(type)))
			return null;
		return valueTypes.any(type -> isDynamic(type)) ? "vdynamic*" : "void*";
	}

	/** The runtime call `name` is, or is the shared helper of (`IrSharedRuntimeCalls`). */
	static function fastPathBase(name:String):String {
		var parts = name.splitOnce(compiler.backend.hl.IrSharedRuntimeCalls.SUFFIX);
		return parts != null && !parts.before.isEmpty() && compiler.backend.hl.IrSharedRuntimeCalls.isHelper(name)
			? parts.before : name;
	}

	/**
	 * `HlLower`'s typed interface method table prologue of a dispatch function: the receiver's class's private entry for the
	 * method, when it has one, is called directly; otherwise the body, the dispatch by name, runs.
	 */
	function typedInterfacePrologue(key:String, arguments:Array<IrValueId>,
			signature:{arguments:Array<Int>, result:Int}):Void {
		var slotNative = module.requireSlot(compiler.backend.hl.lower.HlTypedMethodTables.SLOT_NATIVE),
			entryNative = module.requireSlot(compiler.backend.hl.lower.HlTypedMethodTables.ENTRY_NATIVE),
			keyType = module.typeIndex(IrType.Abstract(compiler.core.Symbol.SymbolTable.intern(key))),
			slotType = module.slotResult(slotNative);
		var receiver = '(vdynamic*)${v(arguments[0])}';
		write('\t{ static ${cTypeOf(slotType)} slot_cache; ${cTypeOf(slotType)} slot = hlc_atomic_load(&slot_cache); if( !slot ) { slot = ${callExpression(slotNative, [typeAddress(keyType)], [module.typeRef])}; hlc_atomic_store(&slot_cache, slot); }\n');
		write('\tvclosure *entry = ${callExpression(entryNative, [receiver, "slot"], [module.dyn, slotType])};\n');
		var parameters = ["vdynamic*"]
			.concat([for (index in 1...signature.arguments.length) cTypeOf(signature.arguments[index])]),
			values = [receiver].concat([for (index in 1...arguments.length) v(arguments[index])]);
		var call = '((${cTypeOf(signature.result)} (*)(${parameters.join(",")}))entry->fun)(${values.join(",")})';
		write(types.isVoid(signature.result)
			? '\tif( entry ) { $call; return; } }\n' : '\tif( entry ) return $call; }\n');
	}

	/** The scalar local holding field `name` of value place `value`. */
	function scalarSlot(value:IrValueId, name:String):Int {
		var local = scalarLocals.get(value);
		if (local == null)
			throw new InternalError('IR value ${(value : Int)} of ${body.name} is not a scalar local');
		return cast local.fields.get(name);
	}

	/** Resolves the value array view of `array` where it is defined, when it is read inline (`HlArrayLower.defineValueArrayView`). */
	function defineView(array:IrValueId):Void
		if (viewedArrays.exists(array))
			line('{ int vs = 0; va$array = hlc_value_array_view(${v(array)},&vs); vs$array = vs; }');

	/** Populates the hoisted `data` pointer and `size` locals of a layout-immutable `varray`. */
	function defineCachedArray(array:IrValueId):Void {
		var info = cachedArrays.get(array);
		if (info == null)
			return;
		var ref = v(array);
		var assign = (info.needData ? 'ad$array = hl_aptr($ref,${info.elemType}); ' : "")
			+ (info.needSize ? 'as$array = $ref->size; ' : "");
		line('if( HLC_LIKELY($ref) ) { $assign}');
	}

	/**
	 * Finds `varray` values whose `data` pointer and `size` cannot change after definition.
	 * Skips functions with `BeginTry` to avoid `volatile`/`setjmp` interactions.
	 *
	 * Uses `IrEffectQueries.keepsArrayLengths` (plus checked `ArraySet`, which throws on OOB and never resizes)
	 * so `CNativeCall`, `CallClosure`, `MethodCall`, `Iterator*`, `MemoryStore`, and unknown calls all invalidate
	 * `pureCallsOnly`. For non-escaping `freshAlloc` arrays, holding `ad<id> = hl_aptr(a, T)` across a GC cycle is
	 * sound on HashLink because the collector unconditionally enables `GC_INTERIOR_POINTERS` (`gc.c`, `gc_concurrent.c`)
	 * and pins stack-referenced blocks (`gc_move.c`); zero-capacity `varray->data` points to the static shared type word.
	 */
	function computeCachedArrays(arguments:Array<IrValueId>):Void {
		cachedArrays.clear();
		if (hasTry)
			return;
		var pureCallsOnly = true;
		var candidates:Map<Int, {elemType:String, needData:Bool, needSize:Bool, valid:Bool}> = [];
		var escaped:Map<Int, Bool> = [];
		var freshAlloc:Map<Int, Bool> = [];
		for (argument in arguments) {
			if (types.kind(typeOf(argument)) == HlType.Array)
				candidates.set(argument, {elemType: "", needData: false, needSize: false, valid: true});
		}
		eachRow((_, row) -> {
			var op = body.opcode(row);
			if (pureCallsOnly && op != IrOpcode.ArraySet
				&& !compiler.ir.analysis.IrEffectQueries.keepsArrayLengths(body, row, false, false))
				pureCallsOnly = false;
			if (op == IrOpcode.Call) {
				var outVal = body.output(row);
				if (outVal.exists() && types.kind(typeOf(outVal)) == HlType.Array
					&& body.symbol(row).name.startsWith("__array_alloc_")) {
					freshAlloc.set(outVal, true);
					candidates.set(outVal, {elemType: "", needData: false, needSize: false, valid: true});
				}
			}
			var outVal = body.output(row);
			if (outVal.exists() && op != IrOpcode.Phi && op != IrOpcode.Catch
				&& types.kind(typeOf(outVal)) == HlType.Array && !candidates.exists(outVal))
				candidates.set(outVal, {elemType: "", needData: false, needSize: false, valid: true});
			// Track whether any array value escapes its role as operand 0 of ArrayGet/ArraySet/ArraySize.
			var count = body.operandCount(row);
			for (i in 0...count) {
				if (i == 0 && (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.ArraySize))
					continue;
				escaped.set(body.operand(row, i), true);
			}
		});
		eachRow((_, row) -> {
			var op = body.opcode(row);
			switch op {
				case IrOpcode.ArrayGet:
					var arr = body.operand(row, 0);
					var info = candidates.get(arr);
					if (info != null && info.valid) {
						var storage = integerStorageCType(body.valueType(arr));
						var t = storage != null ? storage : cTypeOf(typeOf(body.output(row)));
						if (info.elemType == "" || info.elemType == t) {
							info.elemType = t;
							info.needData = true;
							if (!IrBoundsCheckElimination.unchecked(body.aux(row))
								&& !inRange(arr, body.operand(row, 1)))
								info.needSize = true;
						} else
							info.valid = false;
					}
				case IrOpcode.ArraySet:
					var arr = body.operand(row, 0);
					var info = candidates.get(arr);
					if (info != null && info.valid) {
						var storage = integerStorageCType(body.valueType(arr));
						var t = storage != null ? storage : cTypeOf(typeOf(body.operand(row, 2)));
						if (info.elemType == "" || info.elemType == t) {
							info.elemType = t;
							info.needData = true;
							if (!IrBoundsCheckElimination.unchecked(body.aux(row))
								&& !inRange(arr, body.operand(row, 1)))
								info.needSize = true;
						} else
							info.valid = false;
					}
				case IrOpcode.ArraySize:
					var arr = body.operand(row, 0);
					var info = candidates.get(arr);
					if (info != null && info.valid)
						info.needSize = true;
				default:
			}
		});
		for (arr => info in candidates) {
			if (!info.valid || (!info.needData && !info.needSize))
				continue;
			// A layout-immutable array is either in a function with no resizing calls, or a fresh allocation that never escapes.
			if (!pureCallsOnly && !(freshAlloc.exists(arr) && !escaped.exists(arr)))
				continue;
			cachedArrays.set(arr, {elemType: info.elemType, needData: info.needData, needSize: info.needSize});
		}
	}

	/** The blocks control reaches from the entry, through branches and traps: as for `HlLower`, the others are not written. */
	function markReachable():Void {
		reachable.truncate(0);
		for (_ in 0...body.blockCount())
			reachable.push(false);
		var pending = [0];
		while (true) {
			var block = pending.pop() ?? break;
			if (reachable[block])
				continue;
			reachable[block] = true;
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					pending.push(body.blockIndex(body.auxInt(row, 0)));
				row = body.nextRow(row);
			}
			if (terminator >= 0)
				for (index in 0...body.successorCount(terminator))
					pending.push(body.blockIndex(body.successor(terminator, index)));
		}
	}

	/**
	 * Marks in `catchUsed` and `catchScalarLocals` the SSA values and scalar locals read in any block reachable from a `BeginTry` catch handler. Only those values can
	 * be observed after a `longjmp`, so locals outside catch-reachable blocks need not be `volatile`.
	 */
	function markCatchUsed():Void {
		var catchReachable = [for (_ in 0...body.blockCount()) false];
		var pending:Array<Int> = [];
		eachRow((_, row) -> {
			if (body.opcode(row) == IrOpcode.BeginTry)
				pending.push(body.blockIndex(body.auxInt(row, 0)));
		});
		while (true) {
			var block = pending.pop() ?? break;
			if (!reachable[block] || catchReachable[block])
				continue;
			catchReachable[block] = true;
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					pending.push(body.blockIndex(body.auxInt(row, 0)));
				row = body.nextRow(row);
			}
			if (terminator >= 0)
				for (index in 0...body.successorCount(terminator))
					pending.push(body.blockIndex(body.successor(terminator, index)));
		}
		for (block in 0...body.blockCount()) {
			if (!catchReachable[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				for (operand in 0...body.operandCount(row)) {
					var value = body.operand(row, operand);
					catchUsed.add(value);
				}
				if (body.opcode(row) == IrOpcode.FieldGet) {
					var place = body.operand(row, 0);
					if (scalarLocals.get(place) != null)
						catchScalarLocals.add(scalarSlot(place, body.symbol(row).name));
				}
				row = body.nextRow(row);
			}
		}
	}

	function eachRow(visit:(block:Int, row:Int) -> Void):Void
		for (block in 0...body.blockCount()) {
			if (!reachable[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				visit(block, row);
				row = body.nextRow(row);
			}
		}

	function lowerBlock(block:Int, traps:Map<Int, Bool>):Void {
		var id = body.blockId(block);
		out.add("b").int(id).add(":;\n");
		currentBlock = id;
		arrayBounds.startBlock(id);
		var terminator = body.terminatorRow(block), row = body.firstRow(block);
		if (terminator < 0)
			throw new InternalError('Reachable IR block $id of ${body.name} has no terminator');
		while (row >= 0 && row != terminator) {
			position(row);
			arrayBounds.step(row);
			var receiver = HlLoweringDecisions.receiverOf(body, row);
			if (receiver.exists())
				nullCheck(row, receiver, switch body.opcode(row) {
					case IrOpcode.FieldGet, IrOpcode.FieldSet: body.symbol(row).name;
					// The JIT names the field from the instruction after the check: `length` before the array's size;
					// raw array writes lower via `OSetArray` (`HlArrayLower.lowerRawArrayWrite`), which checks the array directly.
					case IrOpcode.ArraySize: "length";
					default: null;
				});
			lowerRow(row, traps);
			if (body.output(row).exists() && body.opcode(row) != IrOpcode.Catch) {
				defineView(body.output(row));
				if (body.opcode(row) != IrOpcode.Phi)
					defineCachedArray(body.output(row));
			}
			// A phi's value is taken on the edges into its block (`writeEdge`).
			if (body.output(row).exists() && body.opcode(row) != IrOpcode.Phi)
				mirror(body.output(row));
			row = body.nextRow(row);
		}
		arrayBounds.endBlock(id);
		position(terminator);
		lowerTerminator(block, terminator);
	}

	/** A `#line` directive when the row's source line differs from the last one written, so C debug info names Haxe lines. */
	function position(row:Int):Void {
		var position = body.position(row), located = position.located();
		// Rows of no source are where `HlLower` puts them: line 1 of `<generated>`.
		var sources = module.code.sources,
			line = located ? sources.line(position.anchor()) + position.line() : 1,
			path = located ? sources.path(position.anchor()) : "<generated>";
		if (line <= 0 || (line == lastLine && path == lastPath))
			return;
		lastLine = line;
		lastPath = path;
		directiveLine = line;
		directivePath = linePathOf(path);
		writeDirective();
		linesSinceDirective = 0;
	}

	function writeDirective():Void {
		out.add("#line ").int(directiveLine).add(" ").add(directivePath).add("\n");
	}

	/** The last `#line` written, which a row's second and later C lines repeat: each C line would count one more. No line is -1. */
	var directiveLine = -1;

	var directivePath = "";
	var linesSinceDirective = 0;

	/**
	 * Starts a C line, whose parts are added to the text returned and which ends with a newline. The rows most functions have
	 * are written so, part by part; `line` takes the text of the others.
	 */
	function open():CText {
		if (linesSinceDirective++ > 0 && directiveLine >= 0)
			writeDirective();
		return out.add("\t");
	}

	function line(text:String):Void {
		open().add(text).add("\n");
	}

	/** Starts the line that gives `output` its value: `v3 = `. */
	inline function set(output:IrValueId):CText
		return open().add(v(output)).add(" = ");

	/** Loads `output` from `address`, a `char*`, as `aux` says: the size shifted left by one, then whether it is signed. */
	function loadMemory(output:IrValueId, address:String, aux:Int):Void {
		var size = aux >> 1, signed = aux & 1 == 1;
		if (size == 1)
			line('${v(output)} = *(${signed ? "signed" : "unsigned"} char*)($address);');
		else if (size == 2)
			line('{ ${signed ? "short" : "unsigned short"} t; memcpy(&t,$address,2); ${v(output)} = t; }');
		else
			line('{ ${cTypeOf(typeOf(output))} t; memcpy(&t,$address,sizeof(t)); ${v(output)} = t; }');
	}

	/** The C local of `value`, `v<id>`; the names are kept, as every row's text names its values. */
	function v(value:IrValueId):String {
		var id:Int = value;
		while (valueNames.length <= id)
			valueNames.push("v" + valueNames.length);
		return valueNames[id];
	}

	/** The HashLink type of `value`, looked up on first use, as only the values `collect` visits were collected. */
	function typeOf(value:IrValueId):Int {
		var known = valueTypes[value];
		if (known < 0) {
			known = module.typeIndexById(body.valueTypeId(value));
			valueTypes[value] = known;
		}
		return known;
	}

	function unsupported(what:String):HlcUnsupported
		return new HlcUnsupported('C backend: $what in ${body.name}');

	/** `expression`, of type `from`, as a C value of type `to`. */
	function convert(expression:String, from:Int, to:Int):String {
		var fromType = cTypeOf(from), toType = cTypeOf(to);
		return fromType == toType ? expression : '(($toType)$expression)';
	}

	/**
	 * `value` as C text: a null constant is `NULL`, but for a payload-free enum in tag storage, whose null is the tag 0 its
	 * constant defined (C allows no pointer for an `int`).
	 */
	function valueOrNull(value:IrValueId):String
		return nullValues[value] && !isEnumTag(value) ? "NULL" : v(value);

	/** Writes C value `value` of type `from` as one of type `to`, as `convert` gives it. */
	function writeConverted(value:String, from:Int, to:Int):Void {
		var fromType = cTypeOf(from), toType = cTypeOf(to);
		if (fromType == toType)
			out.add(value);
		else
			out.add("((").add(toType).add(")").add(value).add(")");
	}

	/** Writes operand `index` of `row` as a C value of type `to`, as `operandAs` gives it. */
	function writeOperandAs(row:Int, index:Int, to:Int):Void {
		var value = body.operand(row, index);
		if (nullValues[value] && types.isPointer(to))
			out.add("NULL");
		else
			writeConverted(v(value), typeOf(value), to);
	}

	/** Operand `index` of `row` as a C value of type `to`. */
	function operandAs(row:Int, index:Int, to:Int):String {
		var value = body.operand(row, index);
		if (nullValues[value] && types.isPointer(to))
			return "NULL";
		return convert(v(value), typeOf(value), to);
	}

	/**
	 * Before a statement that calls through a pointer: clang keeps its call apart from the like calls of other lines
	 * (`hlc_prelude.h`). A function called by name is declared so.
	 */
	static inline final UNMERGED = "HLC_NOMERGE ";

	/**
	 * An assignment of `expression`, of type `from`, to `row`'s output, or the bare expression when the output is void, with
	 * `prefix` before the statement.
	 */
	function assign(row:Int, expression:String, from:Int, prefix:String = ""):Void {
		var converted = beginAssign(row, from, prefix);
		out.add(expression);
		endAssign(converted);
	}

	/**
	 * Starts `assign`'s statement: what is written until `endAssign` is the expression, of type `from`. Returns whether it is
	 * converted, which `endAssign` takes.
	 */
	function beginAssign(row:Int, from:Int, prefix:String = ""):Bool {
		var output = body.output(row);
		open().add(prefix);
		if (!output.exists() || types.isVoid(typeOf(output)))
			return false;
		out.add(v(output)).add(" = ");
		if (types.isVoid(from))
			return false;
		var fromType = cTypeOf(from), toType = cTypeOf(typeOf(output));
		if (fromType == toType)
			return false;
		out.add("((").add(toType).add(")");
		return true;
	}

	function endAssign(converted:Bool):Void {
		out.add(converted ? ");\n" : ";\n");
	}

	function nullCheck(row:Int, receiver:IrValueId, ?field:String):Void {
		if (nonNull.has(row) || scalarLocals.get(receiver) != null)
			return;
		// The JIT names the field a failed check was for; a check before anything else reads "Null access".
		if (field != null)
			open().add("if( !")
				.add(v(receiver))
				.add(" ) hl_jit_null_field_access(hl_hash_utf8(")
				.add(CModule.quote(field))
				.add("));\n");
		else
			open().add("if( !").add(v(receiver)).add(" ) hl_null_access();\n");
	}

	/**
	 * The runtime type `type` names as a value, as a C expression. The type of an array of arrays is the runtime's descriptor
	 * for its element (ADR 0034, `HlIntrinsicLower.typeValue`).
	 */
	function typeValue(type:IrType):String {
		var sizedNative = HlLoweringDecisions.sizedElementTypeNative(type);
		if (sizedNative != null)
			return '(hl_type*)${functionPointerOf(module.requireSlot(sizedNative))}()';
		var nested = HlLoweringDecisions.nestedArrayElement(type);
		if (nested != null)
			return '(hl_type*)${functionPointerOf(module.requireSlot(HlLoweringDecisions.ARRAY_TYPE_OF))}(${typeValue(nested)})';
		return typeAddress(switch type {
			// An interface's own type, which type tests name; its values are objects (`HlSymbolTable.interfaceType`).
			case Virtual(sym): module.symbols.interfaceType(sym.name());
			default: module.typeIndex(type);
		});
	}

	function typeAddress(type:Int):String
		return typeDescriptorOf(type);

	/** Writes the value of global `global`, `*` and `globalAddress`. */
	function writeGlobal(global:Int):Void {
		out.add("*((").add(cTypeOf(module.code.globals[global])).add("*)").add(globalPointerOf(global)).add(")");
	}

	/** Assigns the value of global `global` to `row`'s output. */
	function assignGlobal(row:Int, global:Int):Void {
		var converted = beginAssign(row, module.code.globals[global]);
		writeGlobal(global);
		endAssign(converted);
	}

	/** Assigns the constant a static holds (`CBootConstants`), in the static's type, to `row`'s output. */
	function assignConstant(row:Int, type:Int, constant:CBootConstants.CBootConstant):Void
		switch constant {
			case BootInt(value): assignInt(row, type, value);
			case BootFloat(value): assign(row, floatLiteral(value), type);
			case BootBool(value): assign(row, value ? "true" : "false", type);
		}

	function assignInt(row:Int, type:Int, value:Int):Void {
		var converted = beginAssign(row, type);
		if (value == -2147483648)
			out.add("(-2147483647 - 1)");
		else
			out.int(value);
		endAssign(converted);
	}

	static function floatLiteral(value:Float):String {
		var bits = runtime.FloatBits.toInt64(value);
		return 'hlc_f64(0x${Format.hex(bits.high, 8).toUpperCase()}u,0x${Format.hex(bits.low, 8).toUpperCase()}u)';
	}

	/** Writes field `field` of `object`, whose record is type `type`, as a C place. */
	function writeField(object:IrValueId, type:Int, field:HlcField):CText
		return out.add("((")
			.add(structNameOf(type))
			.add("*)")
			.add(v(object))
			.add(")->")
			.add(field.cName);

	function globalAddress(global:Int):String
		return '((${cTypeOf(module.code.globals[global])}*)${globalPointerOf(global)})';

	/** Only skip a contiguous prefix of scalar fields initialized in declaration order.
		Pointer stores may read their previous value for the concurrent collector.
		Any operation outside this list can observe the object or interrupt initialization. */
	function inlineNew(row:Int, type:Int):String {
		var args = '&${module.allocation(type, usage)},${typeAddress(type)}', name = structNameOf(type);
		if (hoistedThread)
			args = '_hl_t,$args';
		var suffix = hoistedThread ? "_t" : "";
		var object = body.output(row), next = body.nextRow(row), count = 0, bytes = 0;
		while (next >= 0) {
			switch body.opcode(next) {
				case IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat, IrOpcode.IntToFloat,
					IrOpcode.FloatToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
					IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitOr, IrOpcode.BitXor:
				case IrOpcode.FieldSet if (body.operand(next, 0) == object):
					var field = fieldOf(object, body.symbol(next).name);
					if (field.index != count)
						break;
					var width = switch types.kind(field.type) {
						case I64, F64: 8;
						case I32, F32: 4;
						default: 0;
					};
					if (width == 0)
						break;
					bytes += width;
					count++;
				default: break;
			}
			next = body.nextRow(next);
		}
		return count == 0
			? 'hlc_new_sized$suffix($args,sizeof($name))'
			: 'hlc_new_prefix$suffix($args,$name,${types.fields(type)[count - 1].cName},$bytes)';
	}

	/**
	 * Whether the prologue fetches the thread info for the inline allocations: with two or more of them, or one inside a loop.
	 * A single one outside loops fetches it where it is, so a call that does not reach it (a `throw new` on an error branch) pays
	 * no TLS lookup, which is a call on Mach-O and in Windows DLLs.
	 */
	function hoistsThread():Bool {
		var count = 0, block = -1;
		eachRow((at, row) -> {
			if (allocatesInline(row)) {
				count++;
				block = at;
			}
		});
		return count > 1 || (count == 1 && graph.loopForest().loopOf(body.blockId(block)) >= 0);
	}

	/** Whether row `row` allocates inline (`inlineNew`), for what `collectRow` collects and `lowerRow` writes. */
	function allocatesInline(row:Int):Bool {
		var opcode = body.opcode(row);
		if (!module.inlineAllocation || (opcode != IrOpcode.NewObject && opcode != IrOpcode.ValueInit))
			return false;
		var output = body.output(row);
		return scalarLocals.get(output) == null && types.kind(typeOf(output)) == HlType.Obj;
	}

	function lowerRow(row:Int, traps:Map<Int, Bool>):Void {
		var opcode = body.opcode(row), output = body.output(row);
		switch opcode {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.Catch:
			case IrOpcode.ConstInt:
				assignInt(row, module.i32, body.aux(row));
			case IrOpcode.ConstInt64:
				var high = Format.hex(body.auxInt(row, 0), 8).toUpperCase(),
					low = Format.hex(body.auxInt(row, 1), 8).toUpperCase();
				assign(row, '(int64)(((uint64)0x${high}u << 32) | 0x${low}u)', typeOf(output));
			case IrOpcode.ConstFloat:
				assign(row, floatLiteral(body.float(row)), module.f64);
			case IrOpcode.PointerOffset:
				// What `HlLower` folds into the access when it can, and makes with an `ORefOffset` when it cannot.
				line('${v(output)} = (${cTypeOf(typeOf(output))})((char*)${v(body.operand(row, 0))} + ${byteOffset(row)});');
			case IrOpcode.MemoryLoad:
				loadMemory(output, '(char*)${v(body.operand(row, 0))}', body.aux(row));
			case IrOpcode.SpanGet:
				var index = v(body.operand(row, 1)),
					span = v(body.operand(row, 0)),
					size = body.aux(row) >> 1;
				open().add("if( (unsigned)")
					.add(index)
					.add(" >= (unsigned)((vspan*)")
					.add(span)
					.add(")->length ) hl_array_out_of_bounds(NULL,")
					.add(index)
					.add(");\n");
				var bySize = size != 1 && size != 2, type = bySize ? cTypeOf(typeOf(output)) : "";
				if (!bySize)
					loadMemory(output, '((char*)((vspan*)$span)->base + (int_val)$index * $size)', body.aux(row));
				else
					open().add("{ ")
						.add(type)
						.add(" t; memcpy(&t,((char*)((vspan*)")
						.add(span)
						.add(")->base + (int_val)")
						.add(index)
						.add(" * ")
						.int(size)
						.add("),sizeof(t)); ")
						.add(v(output))
						.add(" = t; }\n");
			case IrOpcode.MemoryStore:
				var size = body.aux(row),
					address = '(char*)${v(body.operand(row, 0))}',
					value = v(body.operand(row, 1));
				if (size == 1)
					line('*(unsigned char*)($address) = (unsigned char)$value;');
				else if (size == 2)
					line('{ unsigned short t = (unsigned short)$value; memcpy($address,&t,2); }');
				else
					line('{ ${cTypeOf(typeOf(body.operand(row, 1)))} t = $value; memcpy($address,&t,sizeof(t)); }');
			case IrOpcode.ConstBool:
				assign(row, body.aux(row) == 1 ? "true" : "false", module.bool);
			case IrOpcode.ConstNull:
				if (isEnumTag(output))
					assign(row, '${HlLoweringDecisions.NULL_ENUM_TAG}', module.i32);
				else
					set(output).add("NULL;\n");
			case IrOpcode.ConstString:
				assignGlobal(row, module.stringConstant(body.string(row)));
			case IrOpcode.TypeValue:
				assign(row, typeValue(body.typeOperand(row)), module.typeRef);
			case IrOpcode.ToDyn:
				var value = body.operand(row, 0), from = typeOf(value);
				if (HlLoweringDecisions.isArrayRecast(body, row, uses))
					return;
				if (isDynamic(from))
					set(output).add("(vdynamic*)").add(v(value)).add(";\n");
				else
					line('{ ${cTypeOf(from)} t = ${v(value)}; ${v(output)} = hl_make_dyn(&t,${typeAddress(from)}); }');
			case IrOpcode.IntToFloat, IrOpcode.FloatToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt,
				IrOpcode.Int64ToFloat, IrOpcode.Upcast, IrOpcode.ExactCast:
				set(output).add("(").add(cTypeOf(typeOf(output))).add(")").add(v(body.operand(row, 0))).add(";\n");
			// C leaves a float out of an Int's range undefined; `float_to_int` gives what the JIT's conversion gives.
			case IrOpcode.FloatToInt:
				line('${v(output)} = float_to_int(${v(body.operand(row, 0))});');
			case IrOpcode.SafeCast:
				lowerCast(row);
			case IrOpcode.GlobalGet:
				var name = body.symbol(row).name, constant = module.bootConstant(name);
				if (constant == null)
					assignGlobal(row, module.symbols.requireGlobalIndex(name));
				else
					assignConstant(row, module.code.globals[module.symbols.requireGlobalIndex(name)], constant);
			case IrOpcode.TypeDescriptor:
				assignGlobal(row, module.symbols
					.requireGlobalIndex(compiler.ir.passes.objects.IrTypeDescriptors.global(body.symbol(row).name)));
			case IrOpcode.GlobalSet:
				var global = module.symbols.requireGlobalIndex(body.symbol(row).name),
					globalType = module.code.globals[global];
				store('*${globalAddress(global)}', operandAs(row, 0, globalType), globalType);
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				lowerArithmetic(row, opcode);
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal:
				set(output);
				writeComparison(row, opcode);
				out.add(";\n");
			case IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				lowerUnsigned(row, opcode);
			case IrOpcode.UnsignedToFloat:
				var value = body.operand(row, 0);
				line('${v(output)} = (double)(${unsignedCType(typeOf(value))})${v(value)};');
			case IrOpcode.Call:
				lowerCall(row);
			case IrOpcode.StaticClosure:
				var native = module.cNatives.get(body.symbol(row).symbolId());
				if (native != null && !HlLoweringDecisions.cNativeValue(native))
					throw unsupported('a C function whose values need a conversion as a function value');
				var slot = module.requireSlot(body.symbol(row).name), id = temporaries++;
				line('static vclosure cl$id;');
				line('if( !hlc_atomic_load(&cl$id.t) ) { cl$id.fun = ${functionPointerOf(slot)}; hlc_atomic_store(&cl$id.t, ${typeAddress(module.slotType(slot))}); }');
				assign(row, '&cl$id', module.dyn);
			case IrOpcode.InstanceClosure:
				var slot = module.requireSlot(body.symbol(row).name), receiver = body.operand(row, 0);
				assign(row,
					'hl_alloc_closure_ptr(${typeAddress(module.slotType(slot))},${functionPointerOf(slot)},(void*)${v(receiver)})',
					module.dyn);
			case IrOpcode.CallClosure:
				lowerClosureCall(row);
			// An interface value is its object (docs/design/INTERFACE_VALUES.md).
			case IrOpcode.ToVirtual:
				line('${v(output)} = (vdynamic*)${v(body.operand(row, 0))};');
			case IrOpcode.ClassId:
				line('${v(output)} = ((vdynamic*)${v(body.operand(row, 0))})->t->class_id;');
			case IrOpcode.ExactTypeTest:
				var object = v(body.operand(row, 0));
				line('${v(output)} = ($object ? ((vdynamic*)$object)->t : &hlt_void) == ${v(body.operand(row, 1))};');
			case IrOpcode.MethodCall:
				lowerMethodCall(row);
			case IrOpcode.CNativeCall:
				lowerCNativeCall(row);
			case IrOpcode.ValueInit if (scalarLocals.get(output) != null):
				var local = scalarLocals.get(output);
				if (local != null)
					for (field in local.declarations) {
						var slot:Int = cast local.fields.get(field.name);
						if (!types.isVoid(scalarLocalTypes[slot]))
							line('s$slot = ${types.isPointer(scalarLocalTypes[slot]) ? "NULL" : "0"};');
					}
			case IrOpcode.NewObject, IrOpcode.ValueInit:
				var type = typeOf(output);
				switch types.kind(type) {
					case Obj if (module.inlineAllocation): assign(row, inlineNew(row, type), module.dyn);
					case Obj | Struct: assign(row, 'hl_alloc_obj(${typeAddress(type)})', module.dyn);
					case DynObj: assign(row, 'hl_alloc_dynobj()', module.dyn);
					default: throw unsupported('allocation of ${types.typeName(type)}');
				}
			case IrOpcode.FieldGet if (scalarLocals.get(body.operand(row, 0)) != null):
				var slot = scalarSlot(body.operand(row, 0), body.symbol(row).name),
					converted = beginAssign(row, scalarLocalTypes[slot]);
				out.add("s").int(slot);
				endAssign(converted);
			case IrOpcode.FieldSet if (scalarLocals.get(body.operand(row, 0)) != null):
				var slot = scalarSlot(body.operand(row, 0), body.symbol(row).name);
				open().add("s").int(slot).add(" = ");
				writeOperandAs(row, 1, scalarLocalTypes[slot]);
				out.add(";\n");
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				lowerStructureAccess(row);
			case IrOpcode.FieldGet:
				var object = body.operand(row, 0), name = body.symbol(row).name;
				var field = fieldOf(object, name), record = objectType(object);
				// An inline record is read as a pointer into its owner, as the JIT reads an HPACKED field.
				if (types.kind(field.type) == HlType.Packed) {
					set(output).add("(").add(cTypeOf(typeOf(output))).add(")&");
					writeField(object, record, field).add(";\n");
				} else {
					var storage = integerStorage(body.valueType(object), name, field.type);
					if (storage != null && types.kind(typeOf(output)) == HlType.I64) {
						// A 32-bit field read into an Int64 widens by its own signedness, not the field's C type's. A byte or
						// short field's C type is signed or not as its value is, so a plain read widens it.
						set(output)
							.add("(")
							.add(cTypeOf(typeOf(output)))
							.add(")(")
							.add(storageType(storage))
							.add(")");
						writeField(object, record, field).add(";\n");
					} else {
						var converted = beginAssign(row, field.type);
						writeField(object, record, field);
						endAssign(converted);
					}
				}
			case IrOpcode.FieldSet:
				var object = body.operand(row, 0), name = body.symbol(row).name;
				var field = fieldOf(object, name), record = objectType(object);
				if (types.kind(field.type) == HlType.Packed) {
					var slot = '((${structNameOf(record)}*)${v(object)})->${field.cName}';
					line('hl_gc_copy_packed(&$slot,${v(body.operand(row, 1))},sizeof($slot),NULL);');
				} else if (integerStorage(body.valueType(object), name, field.type) != null) {
					open();
					writeField(object, record, field)
						.add(" = (")
						.add(cTypeOf(field.type))
						.add(")")
						.add(v(body.operand(row, 1)))
						.add(";\n");
				} else {
					beginStore(field.type);
					writeField(object, record, field);
					storedValue(field.type);
					writeOperandAs(row, 1, field.type);
					endStore(field.type);
				}
			case IrOpcode.ArrayGet:
				var array = body.operand(row, 0), index = body.operand(row, 1);
				requireArray(array);
				if (!IrBoundsCheckElimination.unchecked(body.aux(row)) && !inRange(array, index))
					checkBounds(array, index);
				arrayBounds.prove(array, index);
				var storage = integerStorageCType(body.valueType(array));
				if (storage == null) {
					var converted = beginAssign(row, typeOf(output));
					writeElement(array, cTypeOf(typeOf(output)), index);
					endAssign(converted);
				} else {
					var info = cachedArrays.get(array);
					var base = info != null && info.needData && info.elemType == storage
						? 'ad$array' : 'hl_aptr(${v(array)},$storage)';
					assign(row, '(${cTypeOf(typeOf(output))})$base[${v(index)}]', typeOf(output));
				}
			case IrOpcode.ArraySet:
				var array = body.operand(row, 0), index = body.operand(row, 1), value = body.operand(row, 2);
				requireArray(array);
				// A write stays inside the array, as a read does (ADR 0031).
				if (!IrBoundsCheckElimination.unchecked(body.aux(row)) && !inRange(array, index))
					checkBounds(array, index);
				arrayBounds.prove(array, index);
				var storage = integerStorageCType(body.valueType(array));
				if (storage == null) {
					beginStore(typeOf(value));
					writeElement(array, cTypeOf(typeOf(value)), index);
					storedValue(typeOf(value));
					out.add(v(value));
					endStore(typeOf(value));
				} else {
					var info = cachedArrays.get(array);
					var base = info != null && info.needData && info.elemType == storage
						? 'ad$array' : 'hl_aptr(${v(array)},$storage)';
					line('$base[${v(index)}] = ($storage)${v(value)};');
				}
			case IrOpcode.ArraySize:
				var array = body.operand(row, 0);
				requireArray(array);
				var converted = beginAssign(row, module.i32);
				var info = cachedArrays.get(array);
				if (info != null && info.needSize)
					out.add('as$array');
				else
					out.add(v(array)).add("->size");
				endAssign(converted);
			case IrOpcode.IteratorNew:
				callSlot(row, module.requireSlot("__iterator_new"), ['(vdynamic*)${v(body.operand(row, 0))}'],
					[module.dyn]);
			case IrOpcode.IteratorHasNext:
				callSlot(row, module.requireSlot("__iterator_has_next"), [v(body.operand(row, 0))],
					[typeOf(body.operand(row, 0))]);
			case IrOpcode.IteratorNext:
				var next = compiler.backend.hl.lower.HlLoweringDecisions.iteratorNextNative(body.valueType(output)),
					slot = module.requireSlot(next.name),
					call = callExpression(slot, [v(body.operand(row, 0))],
						[typeOf(body.operand(row, 0))]);
				if (types.kind(module.slotResult(slot)) == HlType.Dyn && !isDynamic(typeOf(output))) {
					var id = temporaries++;
					line('{ vdynamic *t$id = $call;');
					set(output);
					writeDynamicCast('t$id', module.dyn, typeOf(output));
					out.add("; }\n");
				} else
					assign(row, call, module.slotResult(slot));
			case IrOpcode.MakeEnum:
				lowerMakeEnum(row);
			case IrOpcode.EnumIndex:
				var value = body.operand(row, 0);
				if (isEnumTag(value))
					set(output).add(v(value)).add(" - ").int(HlLoweringDecisions.ENUM_TAG_BIAS).add(";\n");
				else
					set(output).add("((venum*)").add(v(value)).add(")->index;\n");
			case IrOpcode.EnumField:
				var value = body.operand(row, 0), constructor = body.auxInt(row, 0), field = body.auxInt(row, 1);
				var converted = beginAssign(row, typeOf(output));
				writeEnumField(cTypeOf(typeOf(output)), value, typeOf(value), constructor, field);
				endAssign(converted);
			case IrOpcode.BeginTry:
				var catchBlock = body.auxInt(row, 0), handler = catchValue(catchBlock);
				if (body.auxInt(row, 2) == 1) {
					line('hl_trap(trap$catchBlock.trap,${v(handler)},b$catchBlock);');
					line('hl_cleanup_trap_enter(&trap$catchBlock);');
				} else
					line('hl_trap(trap$catchBlock,${v(handler)},b$catchBlock);');
			case IrOpcode.EndTry:
				var catchBlock = body.auxInt(row, 0);
				if (body.auxInt(row, 1) == 1) {
					line('hl_cleanup_trap_leave(&trap$catchBlock);');
					line('hl_endtrap(trap$catchBlock.trap);');
				} else
					line('hl_endtrap(trap$catchBlock);');
			default:
				throw unsupported('IR opcode ${(opcode : Int)}');
		}
	}

	/** The value a catch block's `Catch` row defines, which its trap stores the exception in. */
	function catchValue(blockId:Int):IrValueId {
		var block = body.blockIndex(blockId), row = body.firstRow(block);
		while (row >= 0) {
			switch body.opcode(row) {
				case IrOpcode.Catch:
					return body.output(row);
				case IrOpcode.Phi:
					throw unsupported('a phi in catch block $blockId');
				default:
			}
			row = body.nextRow(row);
		}
		throw new InternalError('Catch block $blockId of ${body.name} has no catch value');
	}

	/** A store into the heap: a pointer goes through the incremental collector's write barrier, as the JIT's stores do. */
	function store(slot:String, value:String, type:Int):Void {
		beginStore(type);
		out.add(slot);
		storedValue(type);
		out.add(value);
		endStore(type);
	}

	/** Starts `store`'s statement: the place is written next, then `storedValue`, the value, and `endStore`. */
	function beginStore(type:Int):Void {
		open().add(types.isPointer(type) ? "hl_gc_store_ref(&" : "");
	}

	function storedValue(type:Int):Void {
		out.add(types.isPointer(type) ? ",(void*)" : " = ");
	}

	function endStore(type:Int):Void {
		out.add(types.isPointer(type) ? ",NULL);\n" : ";\n");
	}

	/** Writes the check that `index` is inside `array`. */
	function checkBounds(array:IrValueId, index:IrValueId):Void {
		var info = cachedArrays.get(array);
		open().add("if( (unsigned)").add(v(index)).add(" >= (unsigned)");
		if (info != null && info.needSize)
			out.add('as$array');
		else
			out.add(v(array)).add("->size");
		out.add(" ) hl_array_out_of_bounds(")
			.add(v(array))
			.add(",")
			.add(v(index))
			.add(");\n");
	}

	/** Writes the element at `index` of `array`, of C type `type`, as a C place. */
	function writeElement(array:IrValueId, type:String, index:IrValueId):Void {
		var info = cachedArrays.get(array);
		if (info != null && info.needData && info.elemType == type)
			out.add('ad$array[').add(v(index)).add("]");
		else
			out.add("hl_aptr(").add(v(array)).add(",").add(type).add(")[").add(v(index)).add("]");
	}

	/** The IR name of an object or interface value's type, which the symbol table's method slots are keyed by. */
	function irTypeName(value:IrValueId):String
		return switch body.valueType(value) {
			case Obj(sym), Virtual(sym): sym.name();
			default: throw new InternalError('IR value ${(value : Int)} of ${body.name} is not an object');
		};

	/** Whether `value` is a payload-free enum in tag storage (`HlLoweringDecisions.isEnumTag`). */
	function isEnumTag(value:IrValueId):Bool
		return HlLoweringDecisions.isEnumTag(body.valueType(value));

	/** The native storage of an integer field (`HlSymbolLower.internNativeStorage` has one only for those), or null. */
	/**
	 * A field of a structure value, as the JIT runs `OStructGet` and `OStructSet`: in place when the object is exactly the shape's
	 * record, else through the reader or writer (`IrStructureAccess`), which fails on null and reads or writes by name.
	 */
	function lowerStructureAccess(row:Int):Void {
		var write = body.opcode(row) == IrOpcode.StructureSet,
			object = body.operand(row, 0),
			name = IrStructureAccess.fieldName(body, row);
		var recordType:IrType = switch body.valueType(object) {
			case Structure(shape): Obj(shape);
			default: throw new InternalError('A structure access on a value that is not a structure in ${body.name}');
		}, record = module.typeIndex(recordType);
		var field:Null<HlcField> = null;
		for (candidate in types.fields(record))
			if (candidate.name == name)
				field = candidate;
		if (field == null)
			throw new InternalError('Record ${types.typeName(record)} has no field $name in ${body.name}');
		var place = '((${structNameOf(record)}*)${v(object)})->${field.cName}',
			storage = integerStorage(recordType, name, field.type),
			slot = module.requireSlot(IrStructureAccess.helper(body, row)),
			global = module.stringConstant(name);
		line('if( ${v(object)} && ((hl_type**)${v(object)})[0] == ${typeAddress(record)} ) {');
		if (write) {
			if (storage != null)
				line('$place = (${cTypeOf(field.type)})${v(body.operand(row, 1))};');
			else
				store(place, operandAs(row, 1, field.type), field.type);
		} else if (storage != null && types.kind(typeOf(body.output(row))) == HlType.I64)
			line('${v(body.output(row))} = (${cTypeOf(typeOf(body.output(row)))})(${storageType(storage)})$place;');
		else
			assign(row, place, field.type);
		line('} else {');
		var arguments = ['(vdynamic*)${v(object)}', '*${globalAddress(global)}'],
			argumentTypes = [module.dyn, module.code.globals[global]];
		if (write) {
			var value = body.operand(row, 1);
			arguments.push(v(value));
			argumentTypes.push(typeOf(value));
			line(callExpression(slot, arguments, argumentTypes) + ";");
		} else
			callSlot(row, slot, arguments, argumentTypes);
		line('}');
	}

	function integerStorage(type:IrType, name:String, fieldType:Int):Null<compiler.ir.Ir.IrScalarStorage>
		return switch types.kind(fieldType) {
			case Ui8, Ui16, I32, I64: module.fieldStorage(type, name);
			default: null;
		};

	/** The C integer type of a native storage width and signedness. */
	static function storageType(storage:compiler.ir.Ir.IrScalarStorage):String
		return switch storage.size {
			case 1: storage.signed ? "signed char" : "unsigned char";
			case 2: storage.signed ? "short" : "unsigned short";
			case 4: storage.signed ? "int" : "unsigned int";
			default: storage.signed ? "int64" : "uint64";
		};

	/** Whether `array` holds Int or Float elements in place, the arrays `HlLower` writes inline. */
	function rawArray(array:IrValueId):Bool
		return switch body.valueType(array) {
			case Array(I32), Array(F64): true;
			default: false;
		};

	/** Whether `index` is in range of `array`: checked since nothing could shrink it, or proved by the loops around the access. */
	function inRange(array:IrValueId, index:IrValueId):Bool
		return arrayBounds.isProven(array, index)
			|| arrayBounds.provenByLoop(array, index, currentBlock);

	function requireArray(array:IrValueId):Void
		if (types.kind(typeOf(array)) != HlType.Array)
			throw unsupported('array access on ${types.typeName(typeOf(array))}');

	function objectType(object:IrValueId):Int {
		var type = typeOf(object);
		if (!types.isObject(type))
			throw unsupported('field access on ${types.typeName(type)}');
		return type;
	}

	function fieldOf(object:IrValueId, name:String):HlcField {
		var type = objectType(object);
		for (field in types.fields(type))
			if (field.name == name)
				return field;
		throw new InternalError('Object ${types.typeName(type)} has no field $name in ${body.name}');
	}

	/** Writes field `field` of enum `value`, of type `type` and constructor `constructor`, as a C place of type `fieldType`. */
	function writeEnumField(fieldType:String, value:IrValueId, type:Int, constructor:Int, field:Int):Void {
		out.add("*(")
			.add(fieldType)
			.add("*)((char*)")
			.add(v(value))
			.add(" + ")
			.add(typeDescriptorOf(type))
			.add("->tenum->constructs[")
			.int(constructor)
			.add("].offsets[")
			.int(field)
			.add("])");
	}

	static function isDynamicKind(kind:HlType):Bool
		return switch kind {
			case Dyn, Fun, Obj, Array, Virtual, DynObj, Enum, Null: true;
			default: false;
		};

	function isDynamic(type:Int):Bool
		return isDynamicKind(types.kind(type));

	/** `HlLower`'s `SafeCast`, as the JIT does it: a checked cast through the runtime's `hl_dyn_cast*` (`emit_dyn_cast`). */
	function lowerCast(row:Int):Void {
		var value = body.operand(row, 0), output = body.output(row), previous = body.previousRow(row);
		if (previous >= 0 && HlLoweringDecisions.isArrayRecast(body, previous, uses)) {
			set(output).add("(varray*)").add(v(body.operand(previous, 0))).add(";\n");
			return;
		}
		switch body.valueType(output) {
			// A cast to an interface was checked before it (`IrCheckedDynamicCasts`), and its value is the object.
			case Virtual(_): set(output).add("(vdynamic*)").add(v(value)).add(";\n");
			// The typer proved the value of this type (`IrBuilder.provenCast`): the reference is itself as any type.
			case Obj(_), IrType.Bytes if (body.aux(row) == compiler.ir.IrBuilder.PROVEN_CAST):
				set(output).add("(").add(cTypeOf(typeOf(output))).add(")").add(v(value)).add(";\n");
			default:
				set(output);
				writeDynamicCast(v(value), typeOf(value), typeOf(output));
				out.add(";\n");
		}
	}

	/** Writes `dynamicCast`'s expression; the usual one, to an object, in parts. */
	function writeDynamicCast(expression:String, from:Int, to:Int):Void {
		if (types.kind(to) != HlType.Obj || types.kind(from) != HlType.Dyn) {
			out.add(dynamicCast(expression, from, to));
			return;
		}
		// Mirror hl_dyn_castp's exact object shortcut. Nulls and other types still go through the runtime.
		var type = typeAddress(to);
		out.add("(")
			.add(cTypeOf(to))
			.add(")(")
			.add(expression)
			.add(" && ")
			.add(expression)
			.add("->t == ")
			.add(type)
			.add(" ? (void*)")
			.add(expression)
			.add(" : hl_dyn_castp((")
			.add(cTypeOf(from))
			.add("[]){")
			.add(expression)
			.add("},")
			.add(typeAddress(from))
			.add(",")
			.add(type)
			.add("))");
	}

	/** The cast of `expression` from type `from` to type `to`, but for one from a Dynamic to an object (`writeDynamicCast`). */
	function dynamicCast(expression:String, from:Int, to:Int):String {
		var target = cTypeOf(to);
		// `Null<T>` to `T` reads the box or takes 0, inline, as the JIT does (`emit_dyn_cast`). Every caller passes a local.
		if (types.kind(from) == Null && types.kind(types.parameter(from)) == types.kind(to))
			return '($expression ? ($target)$expression->v.${dynamicField(to)} : 0)';
		// The runtime reads the value through a pointer: a named copy gives it one.
		var source = '(${cTypeOf(from)}[]){$expression}';
		return switch types.kind(to) {
			case F64: 'hl_dyn_castd($source,${typeAddress(from)})';
			case F32: 'hl_dyn_castf($source,${typeAddress(from)})';
			case I64, Guid: 'hl_dyn_casti64($source,${typeAddress(from)})';
			case I32, Ui8, Ui16, Bool,
				EnumTag: '($target)hl_dyn_casti($source,${typeAddress(from)},${typeAddress(to)})';
			default: '($target)hl_dyn_castp($source,${typeAddress(from)},${typeAddress(to)})';
		};
	}

	function lowerArithmetic(row:Int, opcode:IrOpcode):Void {
		var output = body.output(row),
			type = typeOf(output),
			left = v(body.operand(row, 0)),
			right = v(body.operand(row, 1)),
			kind = types.kind(type);
		var float = kind == HlType.F32 || kind == HlType.F64, wide = kind == HlType.I64, bits = wide ? 63 : 31;
		var signed = wide ? "int64" : "int", unsigned = wide ? "uint64" : "unsigned";
		set(output);
		switch opcode {
			case IrOpcode.Add if (float): out.add(left).add(" + ").add(right);
			case IrOpcode.Add: wrapping(signed, unsigned, left, " + ", right);
			case IrOpcode.Sub if (float): out.add(left).add(" - ").add(right);
			case IrOpcode.Sub: wrapping(signed, unsigned, left, " - ", right);
			case IrOpcode.Mul if (float): out.add(left).add(" * ").add(right);
			case IrOpcode.Mul: wrapping(signed, unsigned, left, " * ", right);
			case IrOpcode.Div if (float): out.add(left).add(" / ").add(right);
			// HashLink's integer division by 0 or -1 never traps (`hl2c`, the JIT's OSDiv).
			case IrOpcode.Div:
				out.add('($right == 0) ? 0 : ($right == -1 ? ($signed)(0u - ($unsigned)$left) : $left / $right)');
			case IrOpcode.Mod if (kind == HlType.F32): out.add('fmodf($left,$right)');
			case IrOpcode.Mod if (float): out.add('fmod($left,$right)');
			case IrOpcode.Mod: out.add('($right == 0 || $right == -1) ? 0 : $left % $right');
			case IrOpcode.BitAnd: out.add(left).add(" & ").add(right);
			case IrOpcode.BitXor: out.add(left).add(" ^ ").add(right);
			case IrOpcode.BitOr: out.add(left).add(" | ").add(right);
			case IrOpcode.ShiftLeft:
				out.add("(")
					.add(signed)
					.add(")((")
					.add(unsigned)
					.add(")")
					.add(left)
					.add(" << (")
					.add(right)
					.add(" & ")
					.int(bits)
					.add("))");
			case IrOpcode.ShiftRight: out.add(left).add(" >> (").add(right).add(" & ").int(bits).add(")");
			default: out.add('($signed)(($unsigned)$left >> ($right & $bits))');
		}
		out.add(";\n");
	}

	/** Writes integer arithmetic that wraps, done unsigned. */
	function wrapping(signed:String, unsigned:String, left:String, operation:String, right:String):Void {
		out.add("(")
			.add(signed)
			.add(")((")
			.add(unsigned)
			.add(")")
			.add(left)
			.add(operation)
			.add("(")
			.add(unsigned)
			.add(")")
			.add(right)
			.add(")");
	}

	/** The C type an array of a sized integer keeps its element as, or null for any other array. */
	static function integerStorageCType(array:IrType):Null<String>
		return switch array {
			case Array(I8): "int8_t";
			case Array(U8): "uint8_t";
			case Array(I16): "int16_t";
			case Array(U16): "uint16_t";
			case Array(U32): "uint32_t";
			case Array(U64): "uint64_t";
			default: null;
		};

	/** The unsigned C type an `I32` or `I64` is read as by the unsigned operations. */
	function unsignedCType(type:Int):String
		return types.kind(type) == HlType.I64 ? "uint64" : "unsigned";

	/** An unsigned comparison, division or remainder; as the JIT's OUDiv and OUMod, a zero divisor gives 0. */
	function lowerUnsigned(row:Int, opcode:IrOpcode):Void {
		var output = body.output(row),
			operand = body.operand(row, 0),
			reading = '(${unsignedCType(typeOf(operand))})',
			left = '$reading${v(operand)}',
			right = '$reading${v(body.operand(row, 1))}';
		var expression = switch opcode {
			case IrOpcode.UnsignedLess: '$left < $right';
			case IrOpcode.UnsignedLessEqual: '$left <= $right';
			case IrOpcode.UnsignedDiv: '($right == 0) ? 0 : (${cTypeOf(typeOf(output))})($left / $right)';
			default: '($right == 0) ? 0 : (${cTypeOf(typeOf(output))})($left % $right)';
		};
		line('${v(output)} = $expression;');
	}

	/** Writes a comparison as a C condition; those of numbers and references, most of them, in parts. */
	function writeComparison(row:Int, opcode:IrOpcode):Void {
		var left = body.operand(row, 0), right = body.operand(row, 1), equal = opcode == IrOpcode.Equal;
		if (equal && (nullValues[left] || nullValues[right]) && !isEnumTag(nullValues[left] ? right : left)) {
			out.add("(").add(v(nullValues[left] ? right : left)).add(" == NULL)");
			return;
		}
		switch types.kind(typeOf(left)) {
			case I32, F64, Bool, I64, EnumTag, Ui8, Ui16, F32 if (!comparesDynamically(typeOf(right))):
				out.add("(")
					.add(v(left))
					.add(equal ? " == " : opcode == IrOpcode.Less ? " < " : " <= ")
					.add(v(right))
					.add(")");
			default: out.add(comparison(row, opcode));
		}
	}

	/** Whether a comparison with a value of type `type` is the runtime's. */
	function comparesDynamically(type:Int):Bool
		return switch types.kind(type) {
			case Dyn, Fun: true;
			default: false;
		};

	/** A comparison as a C condition, with the semantics the JIT gives the same HashLink jump (`emit_jump_dyn`). */
	function comparison(row:Int, opcode:IrOpcode):String {
		var left = body.operand(row, 0), right = body.operand(row, 1);
		var operation = opcode == IrOpcode.Less ? "<" : opcode == IrOpcode.LessEqual ? "<=" : "==";
		var leftType = typeOf(left), rightType = typeOf(right), a = v(left), b = v(right);
		if (opcode == IrOpcode.Equal && (nullValues[left] || nullValues[right])
			&& !isEnumTag(nullValues[left] ? right : left))
			return nullValues[left] ? '(${v(right)} == NULL)' : '(${v(left)} == NULL)';
		var leftKind = types.kind(leftType), rightKind = types.kind(rightType);
		if (leftKind == HlType.Dyn || rightKind == HlType.Dyn || leftKind == HlType.Fun || rightKind == HlType.Fun)
			return '(hl_dyn_compare((vdynamic*)$a,(vdynamic*)$b) $operation 0)';
		switch leftKind {
			case Type:
				if (opcode != IrOpcode.Equal)
					throw unsupported("an ordering of types");
				// Equal pointers decide a type compared with itself (an exact type test), as the JIT does, without the call.
				return '($a == $b || hl_same_type($a,$b))';
			case Null:
				if (opcode != IrOpcode.Equal)
					throw unsupported("an ordering of nullable values");
				var field = dynamicField(types.parameter(leftType));
				return '($a == $b || ($a && $b && $a->v.$field == $b->v.$field))';
			case Obj | Struct:
				var compare = types.methodFunction(leftType, "__compare");
				if (compare >= 0 && module.isCompare(compare)) {
					var call =
						'${functionPointerOf(compare)}(${convert(a, leftType, module.slotArgument(compare, 0))},(vdynamic*)$b)';
					return opcode == IrOpcode.Equal
						? '((void*)$a == (void*)$b || ($a && $b && $call == 0))' : '($a && $b && $call $operation 0)';
				}
				return '((void*)$a $operation (void*)$b)';
			default:
				if (types.isPointer(leftType))
					return '((void*)$a $operation (void*)$b)';
				return '($a $operation $b)';
		}
	}

	/** The `vdynamic` value field a boxed value of type `type` is in (`hl2c`'s `dyn_value_field`). */
	function dynamicField(type:Int):String
		return switch types.kind(type) {
			case Ui8: "ui8";
			case Ui16: "ui16";
			case I32, EnumTag: "i";
			case I64, Guid: "i64";
			case F32: "f";
			case F64: "d";
			case Bool: "b";
			default: "ptr";
		};

	/** A call of slot `slot`: a direct C call, or through the slot table for a native the loader resolved. */
	function callExpression(slot:Int, arguments:Array<String>, argumentTypes:Array<Int>):String {
		var parameters = module.slotArguments(slot);
		if (parameters.length != arguments.length)
			throw new InternalError('Call of ${module.slotName(slot)} with ${arguments.length} arguments for ${parameters.length} in ${body.name}');
		var converted = [for (index in 0...arguments.length) convert(arguments[index], argumentTypes[index],
			parameters[index])];
		return '${functionPointerOf(slot)}(${converted.join(",")})';
	}

	/** Writes the call of `row` through slot `slot`, its operands the arguments, as `callExpression` gives it. */
	function writeCallOf(row:Int, slot:Int):Void {
		var parameters = module.slotArguments(slot), count = body.operandCount(row);
		if (parameters.length != count)
			throw new InternalError('Call of ${module.slotName(slot)} with $count arguments for ${parameters.length} in ${body.name}');
		out.add(functionPointerOf(slot)).add("(");
		for (index in 0...count) {
			if (index > 0)
				out.add(",");
			var value = body.operand(row, index);
			writeConverted(valueOrNull(value), typeOf(value), parameters[index]);
		}
		out.add(")");
	}

	function callSlot(row:Int, slot:Int, arguments:Array<String>, argumentTypes:Array<Int>):Void
		assign(row, callExpression(slot, arguments, argumentTypes), module.slotResult(slot));

	function operandsFrom(row:Int, from:Int):Array<IrValueId>
		return [for (index in from...body.operandCount(row)) body.operand(row, index)];

	function lowerCall(row:Int):Void {
		var name = body.symbol(row).name, output = body.output(row), base = fastPathBase(name);
		switch HlLoweringDecisions.classifyCall(base, body.symbol(row).intrinsic()) {
			case ReceiverCheck:
				nullCheck(row, body.operand(row, 0));
			case StringHash:
				// The hash the String keeps, else the runtime's, which computes and keeps it.
				var value = valueOrNull(body.operand(row, 0)), slow = callOf(row, module.requireSlot(name));
				line('{ vstring *s = (vstring*)$value; ${v(output)} = s && s->hash ? s->hash : $slow; }');
			case ReferenceIdentity:
				line('${v(output)} = (void*)${v(body.operand(row, 0))} == (void*)${v(body.operand(row, 1))};');
			case ObjectClassId:
				// As the runtime's `__object_class_id`: an interface value's object, then the id of an object's type, else -1.
				var object = v(body.operand(row, 0));
				line('{ vdynamic *o = (vdynamic*)$object; if (o && o->t->kind == HVIRTUAL) o = ((vvirtual*)o)->value;');
				line('${v(output)} = o && o->t->kind == HOBJ ? o->t->class_id : -1; }');
			case WordBits, LaneReference:
				line('${v(output)} = (${cTypeOf(typeOf(output))})${v(body.operand(row, 0))};');
			case ResultArea:
				line('${v(output)} = (vbyte*)ra$output;');
			case AreaStore:
				var stored = typeOf(body.operand(row, 2));
				line('{ ${cTypeOf(stored)} t = ${v(body.operand(row, 2))}; memcpy(${v(body.operand(row, 0))} + ${v(body.operand(row, 1))},&t,sizeof(t)); }');
			case AreaLoad:
				line('{ ${cTypeOf(typeOf(output))} t; memcpy(&t,${v(body.operand(row, 0))} + ${v(body.operand(row, 1))},sizeof(t)); ${v(output)} = t; }');
			case ArrayPush:
				lowerArrayPush(row, base);
			case BytesGet:
				lowerBytesAccess(row, base, true);
			case BytesSet:
				lowerBytesAccess(row, base, false);
			case ValueArrayRead:
				var slot = HlLoweringDecisions.inlineValueArraySlot(body, row),
					used = !output.exists() || uses[output] != 0;
				if (slot != null)
					lowerValueArrayRead(row, slot, name, used);
				else if (used || !arrayBounds.isElement(body.operand(row, 0), body.operand(row, 1), true))
					lowerPlainCall(row, name);
			case ValueArrayWrite:
				var stored = HlLoweringDecisions.inlineValueArrayStore(body, row);
				if (stored != null)
					lowerValueArrayWrite(row, stored, name);
				else
					lowerPlainCall(row, name);
			case ValueArrayValidate | ValueArrayCheckIndex | ValueArrayMark
				if (!HlLoweringDecisions.readsInline(body.valueType(body.operand(row, 0)))):
				lowerPlainCall(row, name);
			case ValueArrayValidate:
				requireElement(row, true, name);
			case ValueArrayCheckIndex:
				requireElement(row, false, name);
			case ValueArrayMark:
				lowerValueArrayMark(row, name);
			case Plain, StringEqual:
				if (!lowerDirectBytesCall(row, base) && !lowerDirectRuntimeCall(row, base))
					lowerPlainCall(row, name);
		}
	}

	function lowerPlainCall(row:Int, name:String):Void {
		var slot = module.requireSlot(name), converted = beginAssign(row, module.slotResult(slot));
		writeCallOf(row, slot);
		endAssign(converted);
	}

	/** The call of `row` through slot `slot`, as a C expression. */
	function callOf(row:Int, slot:Int):String {
		var arguments = operandsFrom(row, 0);
		return callExpression(slot, [for (value in arguments) valueOrNull(value)],
			[for (value in arguments) typeOf(value)]);
	}

	/** `target = ` for `row`'s output, or nothing when it has none. */
	function target(row:Int):String {
		var output = body.output(row);
		return output.exists() && !types.isVoid(typeOf(output)) ? '${v(output)} = ' : "";
	}

	/**
	 * Checks the element an access at `row` names, once for the accesses of it that follow in the block, as
	 * `HlArrayLower.requireElement` does; when it is not there, `name`, the row's own native, raises the error.
	 */
	function requireElement(row:Int, present:Bool, name:String):Void {
		var array = body.operand(row, 0), index = body.operand(row, 1);
		if (arrayBounds.isElement(array, index, present))
			return;
		var va = 'va$array',
			conditions:Array<String> = [],
			tested = arrayBounds.isElement(array, index, false),
			ranged = tested || arrayBounds.provenByLoop(array, index, currentBlock),
			inRange = '(unsigned)${v(index)} < *(unsigned int*)($va + ${HlLoweringDecisions.ARRAY_SIZE_OFFSET})';
		if (!tested)
			conditions.push(va);
		if (present && HlLoweringDecisions.hasValidity(body.valueType(array))) {
			// One comparison proves both for the usual array, which has no unwritten element.
			var bit = presenceBit(array, index);
			conditions.push('(HLC_LIKELY(${inPrefix(array, index)}) || ${ranged ? bit : '($inRange && $bit)'})');
		} else if (!ranged)
			conditions.push(inRange);
		if (conditions.length > 0) {
			open().add("if( HLC_UNLIKELY(!(");
			for (index in 0...conditions.length)
				out.add(index == 0 ? "" : " && ").add(conditions[index]);
			out.add(")) ) ");
			writeCallOf(row, module.requireSlot(name));
			out.add(";\n");
		}
		arrayBounds.proveElement(array, index, present);
	}

	/** Whether `index` is in the prefix of value array `array` whose elements are all written, as a C condition. */
	function inPrefix(array:IrValueId, index:IrValueId):String
		return '(unsigned)${v(index)} < *(unsigned int*)(va$array + ${HlLoweringDecisions.VALUE_ARRAY_PRESENT_OFFSET})';

	/** Whether the element at `index` of value array `array` was written, as a C condition. */
	function presenceBit(array:IrValueId, index:IrValueId):String
		return '((*(vbyte**)(va$array + ${HlLoweringDecisions.VALUE_ARRAY_VALIDITY_OFFSET}))[${HlLoweringDecisions.LANE_HEADER_BYTES} + ((unsigned)${v(index)} >> 3)] >> (${v(index)} & 7) & 1)';

	/** The address of `slot` of the element an access at `row` names, in its scalar or reference lane. */
	function slotAddress(row:Int, slot:compiler.backend.hl.lower.HlLoweringDecisions.InlineValueSlot):String {
		var array = body.operand(row, 0), i = v(body.operand(row, 1)), va = 'va$array';
		return slot.reference
			? '*(vbyte**)($va + ${HlLoweringDecisions.VALUE_ARRAY_REFERENCES_OFFSET}) + ((size_t)$i * *(int*)($va + ${HlLoweringDecisions.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET}) + ${slot.offset}) * sizeof(void*) + ${HlLoweringDecisions.LANE_HEADER_BYTES}'
			: '*(vbyte**)($va + ${HlLoweringDecisions.ARRAY_DATA_OFFSET}) + (size_t)$i * vs$array + ${HlLoweringDecisions.LANE_HEADER_BYTES + (slot.offset >> 3)}';
	}

	/** A value array element's read, inline as `HlArrayLower.lowerValueArrayRead` writes it. */
	function lowerValueArrayRead(row:Int, slot:compiler.backend.hl.lower.HlLoweringDecisions.InlineValueSlot,
			name:String,
			used:Bool):Void {
		requireElement(row, true, name);
		if (!used)
			return;
		var type = cTypeOf(typeOf(body.output(row)));
		var storage = slot.reference ? type : switch slot.width {
			case 8: slot.signed ? "signed char" : "unsigned char";
			case 16: slot.signed ? "short" : "unsigned short";
			default: type;
		};
		line('{ $storage e; memcpy(&e,${slotAddress(row, slot)},sizeof(e)); ${target(row)}($type)e; }');
	}

	/** A value array element's write, inline as `HlArrayLower.lowerValueArrayWrite` writes it. */
	function lowerValueArrayWrite(row:Int, slot:compiler.backend.hl.lower.HlLoweringDecisions.InlineValueSlot,
			name:String):Void {
		requireElement(row, false, name);
		var value = body.operand(row, body.operandCount(row) - 1);
		if (slot.reference) {
			line('hl_gc_store_ref(${slotAddress(row, slot)},(void*)${v(value)},NULL);');
			return;
		}
		var storage = switch slot.width {
			case 8: "unsigned char";
			case 16: "unsigned short";
			default: cTypeOf(typeOf(value));
		};
		line('{ $storage e = ($storage)${v(value)}; memcpy(${slotAddress(row, slot)},&e,sizeof(e)); }');
	}

	/** Marks a value array element written, as `HlArrayLower.lowerValueArrayMark` does. */
	function lowerValueArrayMark(row:Int, name:String):Void {
		var array = body.operand(row, 0), index = body.operand(row, 1);
		if (arrayBounds.isElement(array, index, true))
			return;
		requireElement(row, false, name);
		if (HlLoweringDecisions.hasValidity(body.valueType(array)))
			line('if( !(HLC_LIKELY(${inPrefix(array, index)}) || ${presenceBit(array, index)}) ) ${callOf(row, module.requireSlot(name))};');
		arrayBounds.proveElement(array, index, true);
	}

	/**
	 * `HlCallLower.lowerRuntimeFastPath`'s array push: the common case inline, the native `base` on the slow path, which keeps
	 * allocation and error behavior. A call of the shared helper of one (`IrSharedRuntimeCalls`) is written the same way: in C
	 * the fast path costs no start-up time.
	 */
	function lowerArrayPush(row:Int, base:String):Void {
		var native = module.requireSlot(base), result = target(row);
		var receiver = v(body.operand(row, 0)), id = temporaries++, a = 'a$id', n = 'n$id';
		var element = module.slotArgument(native, 1), cType = cTypeOf(element);
		// The array was checked before the row (`HlLoweringDecisions.receiverOf`).
		open().add("{ varray *")
			.add(a)
			.add(" = (varray*)")
			.add(receiver)
			.add("; if( HLC_LIKELY(")
			.add(a)
			.add("->size < ")
			.add(a)
			.add("->capacity) ) { int ")
			.add(n)
			.add(" = ")
			.add(a)
			.add("->size;\n");
		// A sized integer's array keeps the element at its own width, as `ArraySet` writes it.
		var storage = integerStorageCType(body.valueType(body.operand(row, 0)));
		if (storage == null) {
			beginStore(element);
			out.add("hl_aptr(").add(a).add(",").add(cType).add(")[").add(n).add("]");
			storedValue(element);
			writeOperandAs(row, 1, element);
			endStore(element);
		} else
			line('hl_aptr($a,$storage)[$n] = ($storage)${operandAs(row, 1, element)};');
		open().add(a)
			.add("->size = ")
			.add(n)
			.add(" + 1; ")
			.add(result)
			.add(n)
			.add(" + 1; } else ")
			.add(result);
		writeCallOf(row, native);
		out.add("; }\n");
	}

	/** `HlCallLower.lowerRuntimeFastPath`'s byte read and write, as `lowerArrayPush` writes a push. */
	function lowerBytesAccess(row:Int, base:String, get:Bool):Void {
		var native = module.requireSlot(base), header = module.runtimeHeader(BytesHeader);
		var slow = callOf(row, native), out = target(row);
		var receiver = v(body.operand(row, 0)), id = temporaries++;
		var headerStruct = structNameOf(header),
			data = "",
			length = "";
		for (field in types.fields(header))
			if (field.name == "data")
				data = field.cName;
			else if (field.name == "length")
				length = field.cName;
		var index = v(body.operand(row, 1));
		line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && (unsigned)$index < (unsigned)b$id->$length) ) {');
		if (get)
			line('${out}((vbyte*)b$id->$data)[$index];');
		else
			line('((vbyte*)b$id->$data)[$index] = (vbyte)${v(body.operand(row, 2))}; ${out}true;');
		line('} else ${out}$slow; }');
	}

	/**
	 * Direct C memory reads and writes for `std.bytes.Bytes` intrinsics besides single-byte get/set (`lowerBytesAccess`):
	 * `__bytes_length`, `__bytes_get_data`, and the little-endian 32/64-bit integer and float accessors, matching
	 * `native/runtime/bytes.c` with `memcpy` so clang/gcc emit single load/store instructions without strict-aliasing UB.
	 */
	function lowerDirectBytesCall(row:Int, name:String):Bool {
		if (!isDirectBytesCall(name))
			return false;
		var header = module.runtimeHeader(BytesHeader);
		if (name != "__bytes_length" && name != "__bytes_get_data")
			module.requireSlot(name);
		var headerStruct = structNameOf(header),
			data = "",
			length = "";
		for (field in types.fields(header))
			if (field.name == "data")
				data = field.cName;
			else if (field.name == "length")
				length = field.cName;
		var receiver = v(body.operand(row, 0)), out = target(row), id = temporaries++;
		switch name {
			case "__bytes_length":
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; ${out}(b$id ? b$id->$length : 0); }');
				return true;
			case "__bytes_get_data":
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; ${out}(b$id ? (vbyte*)b$id->$data : NULL); }');
				return true;
			default:
		}
		var native = module.requireSlot(name), slow = callOf(row, native), index = v(body.operand(row, 1));
		switch name {
			case "__bytes_get_i32":
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && $index >= 0 && $index <= b$id->$length - 4) ) { int bv$id; memcpy(&bv$id, ((vbyte*)b$id->$data) + $index, 4); ${out}bv$id; } else ${out}$slow; }');
			case "__bytes_get_float":
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && $index >= 0 && $index <= b$id->$length - 4) ) { float bv$id; memcpy(&bv$id, ((vbyte*)b$id->$data) + $index, 4); ${out}(double)bv$id; } else ${out}$slow; }');
			case "__bytes_get_double":
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && $index >= 0 && $index <= b$id->$length - 8) ) { double bv$id; memcpy(&bv$id, ((vbyte*)b$id->$data) + $index, 8); ${out}bv$id; } else ${out}$slow; }');
			case "__bytes_try_set_i32":
				var val = v(body.operand(row, 2));
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && $index >= 0 && $index <= b$id->$length - 4) ) { int bv$id = $val; memcpy(((vbyte*)b$id->$data) + $index, &bv$id, 4); ${out}true; } else ${out}$slow; }');
			case "__bytes_try_set_float":
				var val = v(body.operand(row, 2));
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && $index >= 0 && $index <= b$id->$length - 4) ) { float bv$id = (float)$val; memcpy(((vbyte*)b$id->$data) + $index, &bv$id, 4); ${out}true; } else ${out}$slow; }');
			case "__bytes_try_set_double":
				var val = v(body.operand(row, 2));
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver; if( HLC_LIKELY(b$id && $index >= 0 && $index <= b$id->$length - 8) ) { double bv$id = $val; memcpy(((vbyte*)b$id->$data) + $index, &bv$id, 8); ${out}true; } else ${out}$slow; }');
			case "__bytes_try_blit":
				var src = v(body.operand(row, 2)), srcPos = v(body.operand(row, 3)), len = v(body.operand(row, 4));
				line('{ $headerStruct *b$id = ($headerStruct*)$receiver, *s$id = ($headerStruct*)$src; if( HLC_LIKELY(b$id && s$id && $len >= 0 && $index >= 0 && $index <= b$id->$length - $len && $srcPos >= 0 && $srcPos <= s$id->$length - $len) ) { if( $len > 0 ) memmove(((vbyte*)b$id->$data) + $index, ((vbyte*)s$id->$data) + $srcPos, (size_t)$len); ${out}true; } else ${out}$slow; }');
			default:
				return false;
		}
		return true;
	}

	/** Whether `name` is a Bytes intrinsic `lowerDirectBytesCall` writes inline, reading the Bytes header's fields. */
	static function isDirectBytesCall(name:String):Bool
		return switch name {
			case "__bytes_length", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float", "__bytes_get_double",
				"__bytes_try_set_i32", "__bytes_try_set_float", "__bytes_try_set_double", "__bytes_try_blit":
				true;
			default: false;
		};

	/**
	 * Direct straight-line C lowering for hot leaf runtime primitives (`strings.c`, `core.c`, `int64.c`, scalar `arrays.c`):
	 * avoids cross-TU function calls on the common paths while preserving exact runtime semantics (null handling, NaN/-0.0,
	 * unsigned overflow wrapping, and slow-path fallbacks).
	 */
	function lowerDirectRuntimeCall(row:Int, base:String):Bool {
		var name = module.runtimeNativeName(base), out = target(row);
		switch name {
			case "__string_equal":
				if (out == "")
					return true;
				var native = module.requireSlot(base), id = temporaries++, l = 'sl$id', r = 'sr$id';
				var left = valueOrNull(body.operand(row, 0)), right = valueOrNull(body.operand(row, 1));
				open().add("{ vstring *").add(l).add(" = (vstring*)").add(left);
				this.out.add(", *").add(r).add(" = (vstring*)").add(right);
				this.out.add("; if( ").add(l).add(" == ").add(r).add(" ) ").add(out);
				this.out.add("true; else if( !").add(l).add(" || !").add(r);
				this.out.add(" || ").add(l).add("->length != ").add(r).add("->length ) ").add(out);
				this.out.add("false; else if( ").add(l).add("->bytes == ").add(r).add("->bytes || ").add(l);
				this.out.add("->length == 0 ) ").add(out).add("true; else if( ((const vbyte*)").add(l);
				this.out.add("->bytes)[0] != ((const vbyte*)").add(r).add("->bytes)[0] ) ").add(out);
				this.out.add("false; else if( ").add(l).add("->length == 1 ) ").add(out);
				this.out.add("true; else ").add(out);
				writeCallOf(row, native);
				this.out.add("; }\n");
				return true;
			case "__string_starts_with":
				if (out != "")
					line('${out}hlc_string_starts_with(${valueOrNull(body.operand(row, 0))}, ${valueOrNull(body.operand(row, 1))});');
				return true;
			case "__string_ends_with":
				if (out != "")
					line('${out}hlc_string_ends_with(${valueOrNull(body.operand(row, 0))}, ${valueOrNull(body.operand(row, 1))});');
				return true;
			case "__string_utf8_length":
				if (out != "")
					line('${out}hlc_string_utf8_length(${valueOrNull(body.operand(row, 0))});');
				return true;
			case "__string_byte_at":
				if (out != "")
					line('${out}hlc_string_byte_at(${valueOrNull(body.operand(row, 0))}, ${v(body.operand(row, 1))});');
				return true;
			case "__bytes_held":
				if (out != "")
					line('${out}hlc_bytes_held(${valueOrNull(body.operand(row, 0))}, ${v(body.operand(row, 1))});');
				return true;
			case "__string_bytes":
				if (out != "")
					line('${out}hlc_string_bytes(${valueOrNull(body.operand(row, 0))});');
				return true;
			case "__std_int_f64":
				if (out != "")
					line('${out}float_to_int(${v(body.operand(row, 0))});');
				return true;
			case "__math_is_nan":
				if (out != "")
					line('${out}(isnan(${v(body.operand(row, 0))}) != 0);');
				return true;
			case "__math_is_finite":
				if (out != "")
					line('${out}(isfinite(${v(body.operand(row, 0))}) != 0);');
				return true;
			case "__math_abs":
				if (out != "")
					line('${out}fabs(${v(body.operand(row, 0))});');
				return true;
			case "__math_sqrt":
				if (out != "")
					line('${out}sqrt(${v(body.operand(row, 0))});');
				return true;
			case "__math_fma":
				if (out != "")
					line('${out}fma(${v(body.operand(row, 0))}, ${v(body.operand(row, 1))}, ${v(body.operand(row, 2))});');
				return true;
			case "__math_floor":
				if (out != "")
					line('${out}float_to_int(floor(${v(body.operand(row, 0))}));');
				return true;
			case "__math_ceil":
				if (out != "")
					line('${out}float_to_int(ceil(${v(body.operand(row, 0))}));');
				return true;
			case "__math_round":
				if (out != "")
					line('${out}float_to_int(floor(${v(body.operand(row, 0))} + 0.5));');
				return true;
			case "__math_min":
				if (out != "") {
					var id = temporaries++, a = v(body.operand(row, 0)), b = v(body.operand(row, 1));
					line('{ double ma$id = $a, mb$id = $b; ${out}((ma$id != ma$id || mb$id != mb$id) ? (double)NAN : (ma$id < mb$id ? ma$id : (mb$id < ma$id ? mb$id : (signbit(ma$id) ? ma$id : mb$id)))); }');
				}
				return true;
			case "__math_max":
				if (out != "") {
					var id = temporaries++, a = v(body.operand(row, 0)), b = v(body.operand(row, 1));
					line('{ double ma$id = $a, mb$id = $b; ${out}((ma$id != ma$id || mb$id != mb$id) ? (double)NAN : (ma$id > mb$id ? ma$id : (mb$id > ma$id ? mb$id : (signbit(ma$id) ? mb$id : ma$id)))); }');
				}
				return true;
			case "__int64_of_int":
				if (out != "")
					line('${out}(int64)${v(body.operand(row, 0))};');
				return true;
			case "__int64_from_float":
				if (out != "")
					line('${out}(int64)float_to_int64(${v(body.operand(row, 0))});');
				return true;
			case "__int64_make":
				if (out != "")
					line('${out}(int64)(((uint64)(uint32_t)${v(body.operand(row, 0))} << 32) | (uint32_t)${v(body.operand(row, 1))});');
				return true;
			case "__int64_add":
				if (out != "")
					line('${out}(int64)((uint64)${v(body.operand(row, 0))} + (uint64)${v(body.operand(row, 1))});');
				return true;
			case "__int64_sub":
				if (out != "")
					line('${out}(int64)((uint64)${v(body.operand(row, 0))} - (uint64)${v(body.operand(row, 1))});');
				return true;
			case "__int64_neg":
				if (out != "")
					line('${out}(int64)(0 - (uint64)${v(body.operand(row, 0))});');
				return true;
			case "__int64_mul":
				if (out != "")
					line('${out}(int64)((uint64)${v(body.operand(row, 0))} * (uint64)${v(body.operand(row, 1))});');
				return true;
			case "__int64_and":
				if (out != "")
					line('${out}(${v(body.operand(row, 0))} & ${v(body.operand(row, 1))});');
				return true;
			case "__int64_or":
				if (out != "")
					line('${out}(${v(body.operand(row, 0))} | ${v(body.operand(row, 1))});');
				return true;
			case "__int64_xor":
				if (out != "")
					line('${out}(${v(body.operand(row, 0))} ^ ${v(body.operand(row, 1))});');
				return true;
			case "__int64_shl":
				if (out != "") {
					var a = v(body.operand(row, 0)), s = v(body.operand(row, 1));
					line('${out}((unsigned)$s >= 64u ? (int64)0 : (int64)((uint64)$a << $s));');
				}
				return true;
			case "__int64_shr":
				if (out != "") {
					var id = temporaries++, a = v(body.operand(row, 0)), s = v(body.operand(row, 1));
					line('{ int64 sv$id = $a; int sh$id = $s; if( (unsigned)sh$id >= 64u ) ${out}(sv$id < 0 ? (int64)-1 : (int64)0); else if( sh$id == 0 ) ${out}sv$id; else { uint64 sr$id = (uint64)sv$id >> sh$id; if( sv$id < 0 ) sr$id |= ~(uint64)0 << (64 - sh$id); ${out}(int64)sr$id; } }');
				}
				return true;
			case "__int64_ushr":
				if (out != "") {
					var a = v(body.operand(row, 0)), s = v(body.operand(row, 1));
					line('${out}((unsigned)$s >= 64u ? (int64)0 : (int64)((uint64)$a >> $s));');
				}
				return true;
			case "__int64_compare":
				if (out != "") {
					var a = v(body.operand(row, 0)), b = v(body.operand(row, 1));
					line('${out}($a < $b ? -1 : $a > $b ? 1 : 0);');
				}
				return true;
			case "__int64_unsigned_compare":
				if (out != "") {
					var a = v(body.operand(row, 0)), b = v(body.operand(row, 1));
					line('${out}((uint64)$a < (uint64)$b ? -1 : (uint64)$a > (uint64)$b ? 1 : 0);');
				}
				return true;
			case "__f64_to_i64_bits":
				if (out != "") {
					var id = temporaries++;
					line('{ double fx$id = ${v(body.operand(row, 0))}; int64 ix$id; memcpy(&ix$id, &fx$id, 8); ${out}ix$id; }');
				}
				return true;
			case "__i64_to_f64_bits":
				if (out != "") {
					var id = temporaries++;
					line('{ int64 ix$id = ${v(body.operand(row, 0))}; double fx$id; memcpy(&fx$id, &ix$id, 8); ${out}fx$id; }');
				}
				return true;
			case "__float_to_f32_bits":
				if (out != "") {
					var id = temporaries++;
					line('{ float fx$id = (float)${v(body.operand(row, 0))}; int ix$id; memcpy(&ix$id, &fx$id, 4); ${out}ix$id; }');
				}
				return true;
			case "__f32_bits_to_float":
				if (out != "") {
					var id = temporaries++;
					line('{ int ix$id = ${v(body.operand(row, 0))}; float fx$id; memcpy(&fx$id, &ix$id, 4); ${out}(double)fx$id; }');
				}
				return true;
			case "__f32_to_i32_bits":
				if (out != "") {
					var id = temporaries++;
					line('{ float fx$id = ${v(body.operand(row, 0))}; int ix$id; memcpy(&ix$id, &fx$id, 4); ${out}ix$id; }');
				}
				return true;
			case "__i32_to_f32_bits":
				if (out != "") {
					var id = temporaries++;
					line('{ int ix$id = ${v(body.operand(row, 0))}; float fx$id; memcpy(&fx$id, &ix$id, 4); ${out}fx$id; }');
				}
				return true;
			default:
				return lowerDirectScalarArrayCall(row, base, name, out);
		}
	}

	/** Direct inline fast paths for scalar (non-pointer) array `resize` and `pop` natives. */
	function lowerDirectScalarArrayCall(row:Int, base:String, name:String, out:String):Bool {
		var isResize = name.startsWith("__array_resize_");
		var isPop = !isResize && name.startsWith("__array_pop_");
		if (!isResize && !isPop)
			return false;
		var suffix = name.removePrefix(isResize ? "__array_resize_" : "__array_pop_");
		var storage = switch suffix {
			case "i32": "int";
			case "i64": "int64";
			case "f64": "double";
			case "f32": "float";
			case "i8": "int8_t";
			case "u8": "uint8_t";
			case "i16": "int16_t";
			case "u16": "uint16_t";
			case "u32": "uint32_t";
			case "u64": "uint64_t";
			case "bool": "bool";
			default: null;
		};
		if (storage == null)
			return false;
		var native = module.requireSlot(base), slow = callOf(row, native), id = temporaries++;
		var receiver = v(body.operand(row, 0));
		if (isResize) {
			var len = v(body.operand(row, 1));
			line('{ varray *a$id = (varray*)$receiver; int nl$id = $len; if( HLC_LIKELY(a$id && (unsigned)nl$id <= (unsigned)a$id->capacity) ) { int ol$id = a$id->size; if( nl$id != ol$id ) { int lo$id = nl$id < ol$id ? nl$id : ol$id, hi$id = nl$id > ol$id ? nl$id : ol$id; memset(hl_aptr(a$id,$storage) + lo$id, 0, (size_t)(hi$id - lo$id) * sizeof($storage)); } a$id->size = nl$id; } else $slow; }');
		} else {
			var resultType = cTypeOf(module.slotResult(native));
			var assignPop = out == "" ? "" : '${out}($resultType)hl_aptr(a$id,$storage)[n$id]; ';
			line('{ varray *a$id = (varray*)$receiver; if( HLC_LIKELY(a$id && a$id->size > 0) ) { int n$id = --a$id->size; ${assignPop}hl_aptr(a$id,$storage)[n$id] = 0; } else ${out}$slow; }');
		}
		return true;
	}

	/** An ordinary C function's call, direct or through the runtime's dispatch as `HlCallLower.lowerCNativeCall` makes it. */
	function lowerCNativeCall(row:Int):Void {
		var sym = body.symbol(row),
			name = sym.name,
			native = module.cNatives.get(sym.symbolId()),
			count = body.operandCount(row);
		if (native == null)
			throw new InternalError('Unknown ordinary C function "$name"');
		var direct = HlLoweringDecisions.directCNative(native);
		if (direct != null) {
			lowerDirectCNativeCall(row, native, direct);
			return;
		}
		var invocation = HlLoweringDecisions.cNativeInvocation(native, count),
			slot = module.requireSlot(invocation.invoker);
		var parameters = module.slotArguments(slot), arguments:Array<String> = [];
		for (text in invocation.strings) {
			for (code in text.codePoints())
				if (code > 126)
					throw unsupported('a non-ASCII C function name or signature');
			arguments.push('USTR(${CModule.quote(text)})');
		}
		if (invocation.nullable != null)
			arguments.push(invocation.nullable ? "true" : "false");
		for (index in 0...count) {
			var value = body.operand(row, index);
			arguments.push(nullValues[value] ? "NULL" : boxed(value));
		}
		if (arguments.length != parameters.length)
			throw new InternalError('Call of ${invocation.invoker} with ${arguments.length} arguments for ${parameters.length} in ${body.name}');
		var call =
			'${functionPointerOf(slot)}(${[for (index in 0...arguments.length) '(${cTypeOf(parameters[index])})${arguments[index]}'].join(",")})';
		var output = body.output(row), result = module.slotResult(slot);
		if (invocation.isVoid || !output.exists() || types.isVoid(typeOf(output)))
			line('$call;');
		else if (!invocation.castsResult)
			assign(row, call, result);
		else {
			var id = temporaries++;
			open().add('{ ${cTypeOf(result)} r$id = $call; ${v(output)} = ');
			writeDynamicCast('r$id', result, typeOf(output));
			out.add("; }\n");
		}
	}

	/**
	 * A direct call of an ordinary C function, as `HlCallLower.lowerDirectCNativeCall` makes it: through the pointer the VM resolved
	 * for its native, with each narrow integer converted to its C type both ways and a managed Bytes object passed as its data
	 * pointer, in the GC's blocking mode unless it is declared `@nonBlocking`.
	 */
	function lowerDirectCNativeCall(row:Int, native:IrCNative,
			direct:DirectCNative):Void {
		var slot = module.requireSlot(native.name), arguments:Array<String> = [];
		for (index in 0...direct.arguments.length) {
			var value = body.operand(row, index);
			arguments.push(nullValues[value] ? "NULL" : switch native.arguments[index] {
				case IrType.Bool: '(${v(value)} ? 1 : 0)';
				case type if (HlLoweringDecisions.isManagedBytes(type)):
					'(${v(value)} == NULL ? NULL : ((vbyte **)${v(value)})[${Math.trunc(HlLoweringDecisions.BYTES_DATA_OFFSET / 8)}])';
				case _: narrowInteger(v(value), direct.arguments[index]);
			});
		}
		var blocking = native.blocking
			? functionPointerOf(module.requireSlot(HlLoweringDecisions.BLOCKING_NATIVE)) : null,
			call = '${functionPointerOf(slot)}(${arguments.join(",")})',
			output = body.output(row);
		if (blocking != null)
			line('$blocking(true);');
		if (direct.result == CValueCode.Void || !output.exists()
			|| types.isVoid(typeOf(output)))
			line('$call;');
		else
			line('${v(output)} = ${switch native.result {
				case IrType.Bool: '$call != 0';
				case _: narrowInteger(call, direct.result);
			}};');
		if (blocking != null)
			line('$blocking(false);');
	}

	/** C expression `expression` as narrow C integer `code` reads it, if it is one. */
	static function narrowInteger(expression:String, code:CValueCode):String
		return switch code {
			case CValueCode.I8: '(int)(signed char)($expression)';
			case CValueCode.U8: '(int)(unsigned char)($expression)';
			case CValueCode.I16: '(int)(short)($expression)';
			case CValueCode.U16: '(int)(unsigned short)($expression)';
			case _: expression;
		};

	/** `value` as a Dynamic, as `ToDyn` makes it. */
	function boxed(value:IrValueId):String {
		var type = typeOf(value);
		return isDynamic(type)
			? '(vdynamic*)${v(value)}' : 'hl_make_dyn((${cTypeOf(type)}[]){${v(value)}},${typeAddress(type)})';
	}

	function lowerClosureCall(row:Int):Void {
		var closure = body.operand(row, 0), arguments = operandsFrom(row, 1), output = body.output(row);
		line('if( !${v(closure)} ) hl_null_access();');
		if (types.kind(typeOf(closure)) == HlType.Dyn) {
			var slot = module.requireSlot("__reflect_is_function");
			var error = module.stringConstant(HlLoweringDecisions.CALL_ERROR);
			line('if( !${callExpression(slot, [v(closure)], [typeOf(closure)])} ) hl_throw((vdynamic*)*${globalAddress(error)});');
			var id = temporaries++;
			line('{ vdynamic *args$id[] = {${[for (value in arguments) '(vdynamic*)${v(value)}'].concat(["NULL"]).join(",")}};');
			var call = 'hl_dyn_call((vclosure*)${v(closure)},args$id,${arguments.length})';
			if (!output.exists() || types.isVoid(typeOf(output)))
				line('$call; }');
			else if (isDynamic(typeOf(output)))
				line('${v(output)} = (${cTypeOf(typeOf(output))})$call; }');
			else {
				open().add('vdynamic *r$id = $call; ${v(output)} = ');
				writeDynamicCast('r$id', module.dyn, typeOf(output));
				out.add("; }\n");
			}
			return;
		}
		var signature = types.signature(typeOf(closure)), result = cTypeOf(signature.result);
		var parameters = [for (type in signature.arguments) cTypeOf(type)];
		var values = [for (index in 0...arguments.length) convert(v(arguments[index]), typeOf(arguments[index]),
			signature.arguments[index])];
		var c = v(closure);
		var bound =
			'(($result (*)(${["void*"].concat(parameters).join(",")}))$c->fun)(${['$c->value'].concat(values).join(",")})';
		var plain =
			'(($result (*)(${parameters.length == 0 ? "void" : parameters.join(",")}))$c->fun)(${values.join(",")})';
		if (types.isVoid(signature.result))
			line('${UNMERGED}if( $c->hasValue ) $bound; else $plain;');
		else
			assign(row, '($c->hasValue ? $bound : $plain)', signature.result, UNMERGED);
	}

	function lowerMethodCall(row:Int):Void {
		var object = body.operand(row, 0),
			name = body.symbol(row).name,
			arguments = operandsFrom(row, 0),
			type = typeOf(object);
		var direct = module.valueMethod(body.valueType(object), name);
		if (direct != null) {
			var slot = module.requireSlot(direct);
			callSlot(row, slot, [for (value in arguments) v(value)], [for (value in arguments) typeOf(value)]);
			return;
		}
		switch types.kind(type) {
			case Obj:
				var slot = module.symbols.requireObjectMethodIndex(irTypeName(object), name),
					function_ = module.prototypeFunction(type, slot);
				var parameters = module.slotArguments(function_), result = module.slotResult(function_);
				var values = [for (index in 0...arguments.length) convert(v(arguments[index]), typeOf(arguments[index]),
					parameters[index])];
				var pointer =
					'((${cTypeOf(result)} (*)(${[for (p in parameters) cTypeOf(p)].join(",")}))${v(object)}->t->vobj_proto[$slot])';
				assign(row, '$pointer(${values.join(",")})', result, UNMERGED);
			default:
				throw unsupported('a method call on ${types.typeName(type)}');
		}
	}

	/**
	 * How far the `PointerOffset` at `row` moves its pointer. A number of elements is scaled as wide as a pointer: in `int`, where
	 * the C may wrap (`-fwrapv`), a C compiler could not tell that a loop's addresses are evenly apart, and would not vectorize it.
	 */
	function byteOffset(row:Int):String {
		var bytes = body.operand(row, 1), scale = body.definingRow(bytes);
		if (body.aux(row) & IrBody.ELEMENT_OFFSET == 0 || scale < 0 || body.opcode(scale) != IrOpcode.Mul)
			return v(bytes);
		var size = body.definingRow(body.operand(scale, 1));
		return size >= 0 && body.opcode(size) == IrOpcode.ConstInt
			? '(int_val)${v(body.operand(scale, 0))} * ${body.aux(size)}' : v(bytes);
	}

	function lowerMakeEnum(row:Int):Void {
		var output = body.output(row), type = typeOf(output), constructor = body.auxInt(row, 1);
		if (isEnumTag(output)) {
			set(output).int(constructor + HlLoweringDecisions.ENUM_TAG_BIAS).add(";\n");
			return;
		}
		var arguments = operandsFrom(row, 0);
		if (HlLoweringDecisions.isEnumConstant(body, row)) {
			var global = module.enumConstant(body.symbol(row).name, constructor);
			set(output).add("(venum*)");
			writeGlobal(global);
			out.add(";\n");
			line('if( !${v(output)} ) { ${v(output)} = hl_alloc_enum(${typeAddress(type)},$constructor); hl_gc_store_ref(${globalAddress(global)},(void*)${v(output)},NULL); }');
			return;
		}
		set(output).add("hl_alloc_enum(").add(typeAddress(type)).add(",").int(constructor).add(");\n");
		for (index in 0...arguments.length) {
			var value = arguments[index];
			open();
			writeEnumField(cTypeOf(typeOf(value)), output, type, constructor, index);
			out.add(" = ").add(valueOrNull(value)).add(";\n");
		}
	}

	function lowerTerminator(block:Int, row:Int):Void {
		var id = body.blockId(block);
		switch body.opcode(row) {
			case IrOpcode.Unreachable:
				line('${functionPointerOf(module.requireSlot("__unreachable"))}();');
				line("HL_UNREACHABLE;");
			case IrOpcode.Return:
				var value = body.operand(row, 0);
				if (types.isVoid(typeOf(value)))
					line("return;");
				else {
					open().add("return ");
					writeOperandAs(row, 0, functionResult);
					out.add(";\n");
				}
			case IrOpcode.Throw:
				line('hl_throw((vdynamic*)${v(body.operand(row, 0))});');
			case IrOpcode.Rethrow:
				line('hl_rethrow((vdynamic*)${v(body.operand(row, 0))});');
			case IrOpcode.Jump:
				open();
				writeEdge(id, body.aux(row), "\n");
			case IrOpcode.Branch:
				var yes = body.auxInt(row, 0), no = body.auxInt(row, 1);
				open().add("if( ").add(v(body.operand(row, 0))).add(" ) { ");
				writeEdge(id, yes, " } else { ");
				writeEdge(id, no, " }\n");
			case IrOpcode.Switch:
				var count = body.successorCount(row);
				line('switch( ${v(body.operand(row, 0))} ) {');
				for (index in 0...count - 1) {
					var target = body.successor(row, index);
					open().add("case ").int(index).add(": ");
					writeEdge(id, target, "\n");
				}
				var otherwise = body.successor(row, count - 1);
				open().add("default: ");
				writeEdge(id, otherwise, "\n");
				line("}");
			default:
				throw new InternalError('IR body row $row of ${body.name} is not a terminator');
		}
	}

	/** Writes the jump from block `from` to block `to`: its phi assignments, as one parallel copy, and the `goto`, then `after`. */
	function writeEdge(from:Int, to:Int, after:String):Void {
		edgeTargets.truncate(0);
		edgeValues.truncate(0);
		var row = body.firstRow(body.blockIndex(to));
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			var output = body.output(row);
			if (!types.isVoid(typeOf(output)))
				for (index in 0...body.operandCount(row))
					if (body.auxInt(row, index) == from) {
						var value = body.operand(row, index);
						if ((value:Int) != (output:Int)) {
							edgeTargets.push(output);
							edgeValues.push(value);
						}
						break;
					}
			row = body.nextRow(row);
		}
		if (edgeTargets.length == 1) {
			out.add(v(edgeTargets[0])).add(" = ");
			writeEdgeValue(0);
			out.add("; ");
		} else if (edgeTargets.length > 1) {
			out.add("{ ");
			for (index in 0...edgeTargets.length) {
				out.add(cTypeOf(typeOf(edgeTargets[index]))).add(" p").int(index).add(" = ");
				writeEdgeValue(index);
				out.add("; ");
			}
			for (index in 0...edgeTargets.length)
				out.add(v(edgeTargets[index])).add(" = p").int(index).add("; ");
			out.add("} ");
		}
		for (index in 0...edgeTargets.length) {
			var statements = mirrors.get(edgeTargets[index]);
			if (statements != null)
				for (statement in statements)
					out.add(statement).add(" ");
		}
		out.add("goto b").int(to).add(";").add(after);
	}

	/** Writes the value phi `index` of the edge being written takes. */
	function writeEdgeValue(index:Int):Void {
		var value = edgeValues[index], type = typeOf(edgeTargets[index]);
		if (nullValues[value] && types.isPointer(type))
			out.add("NULL");
		else
			writeConverted(v(value), typeOf(value), type);
	}
}
