package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumShape;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Select one program-wide representation, then lower eligible enum values to their lane packets. On IR bodies
 * (docs/design/IR_CORE_COLUMNS.md, migration): a function that mentions a selected enum is edited in place, on a copy when a cache
 * holds its body; the helpers, dispatchers and escape adapters it adds are built as functions and encoded. What the lowering reads
 * of the declarations is its setup (`IrInlineEnumSetup`), which a session keeps while the declarations and the selection are the
 * same.
 */
class IrInlineEnumLowering {
	/** The layouts, the mapped tables and the rewrite's caches, as the declarations and the selection give them. */
	final setup:IrInlineEnumSetup;

	/** This build's eligibility: the closures each function may carry and the callable boundaries it lets through. */
	final eligibility:IrInlineEnumEligibility;

	final helper:(name:String, enumName:String, constructor:Int, field:Int, reader:Null<IrFactReader>) -> String;

	/**
	 * The demotion of the structure accesses to fields of a selected enum, which a record stores inline after this stage
	 * (`IrStructureDemotion`); null when the stage runs on no pipeline's program.
	 */
	public var structures:Null<compiler.ir.passes.objects.IrStructureDemotion> = null;

	/** True during parallel cold runs once the setup's caches by type id and `straight` are frozen for read-only worker access. */
	var frozenCaches = false;

	function new(setup:IrInlineEnumSetup, eligibility:IrInlineEnumEligibility,
			@:escaping helper:(name:String, enumName:String, constructor:Int, field:Int,
		reader:Null<IrFactReader>) -> String) {
		this.setup = setup;
		this.eligibility = eligibility;
		this.helper = helper;
	}

	/**
	 * `program` with its selected enums lowered, reading the functions' bodies and encoding a function that has none; a function
	 * it changes or makes is owned by the next stage. In a session the setup is last build's while the declarations it reads and
	 * the eligibility's selection are the same (`IrStageMemos.inlineEnumSetup`), so a body edit pays only the functions it
	 * changed (`IrFunctionStages.run`); with `--check-reuse` it is made again and compared.
	 */
	public static function run(program:IrProgram, target:IrValueLaneTarget, canonicalObjects:Array<IrObject>,
			?reflectableObjects:Array<String>, ?builder:IrBodyBuilder, ?stageMemos:IrStageMemos,
			?scratch:compiler.ir.IrPassScratch, ?createdClasses:Map<String, Bool>,
			?interfaceBoxes:Map<String, Bool>,
			?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):IrProgram {
		// Without a session no run tells what it changed.
		if (stageMemos == null && changes != null)
			changes.clear();
		var kept = stageMemos == null ? null : stageMemos.inlineEnumSetup.get();
		if (kept != null && !kept.reads(program, target, canonicalObjects))
			kept = null;
		var checks = stageMemos != null && stageMemos.checks;
		var decisionLayout = kept != null && !checks
			? kept.decisionLayout
			: new IrInlineEnumLayout(program.enums, program.objects, target == HashLink ? 64 : 32, target,
			canonicalObjects, false, null, stageMemos, IrProgramIndex.of(program).objectsById());
		var cachedGiven = kept != null && !checks ? kept.eligibilityGivenFor(program, reflectableObjects) : null;
		var skipEligibility = kept != null && !checks && changes != null && changes.tablesUnchanged
			&& !IrFunctionStages.IrChangeImpact.intersects(changes.impact,
			IrFunctionStages.IrChangeImpact.TABLES
			| IrFunctionStages.IrChangeImpact.SIGNATURES
			| IrFunctionStages.IrChangeImpact.INLINE_ENUMS)
			&& changes.previous != 0 && changes.current != null && changes.previousPositions == null
			&& kept.selectedShapes.isEmpty();
		if (skipEligibility)
			return program;
		var eligibility = new IrInlineEnumEligibility(program, decisionLayout, reflectableObjects, builder, stageMemos,
			changes == null ? null : changes.outputRun(program.functions.length), cachedGiven);
		if (stageMemos != null && kept == null)
			stageMemos.inlineEnumSetup.set(null);
		if (Maps.isEmpty(eligibility.allowed))
			return program;
		var selected = kept != null && kept.selects(eligibility.allowed) ? kept : null;
		var setup = selected != null && !checks
			? selected
			: new IrInlineEnumSetup(program, target, canonicalObjects, decisionLayout, eligibility.allowed, stageMemos);
		if (selected != null && setup != selected && !setup.sameTables(selected))
			throw new InternalError('--check-reuse: the inline enum lowering reused a setup that differs from making it now');
		if (!checks)
			setup.cacheEligibilityGiven(program, reflectableObjects, cachedGiven);
		// A setup reused is taken, as its layouts keep what they work out in place.
		if (stageMemos != null && setup == kept)
			stageMemos.inlineEnumSetup.changeInPlace();
		else if (stageMemos != null)
			stageMemos.inlineEnumSetup.set(setup);
		var result = new IrProgram(program.entryPoint);
		result.enums = setup.enums;
		result.interfaces = setup.interfaces;
		result.staticFields = setup.staticFields;
		result.objects = setup.objects;
		result.natives = program.natives;
		result.cNatives = program.cNatives;
		result.keepFacts(program);
		IrProgramIndex.of(result).adopt(setup.index);
		var table = setup.table;
		var pass:Null<IrInlineEnumLoweringPass> = null;
		var lowering = new IrInlineEnumLowering(setup, eligibility, (name, enumName, constructor, field, reader) -> {
			var current = pass;
			if (current != null)
				current.ask(name, enumName, constructor, field, reader);
			return name;
		});
		if (scratch != null)
			lowering.structures = new compiler.ir.passes.objects.IrStructureDemotion(scratch);
		var lowered = new IrInlineEnumLoweringPass(lowering, builder, stageMemos, setup.helper);
		pass = lowered;
		// The run keeps the places of the functions (`IrInlineEnumLoweringPass.appendsOnly`): it tells what it changed, and what is
		// appended and set below is told after it.
		result.functions = IrFunctionStages.run(IrInlineEnumLoweringPass.STAGE, lowered, program.functions, stageMemos,
			builder, null, changes);
		var made = lowered.helpers();
		// The functions lowered here call their typed dispatchers already (`lower`); the others did before.
		var dispatched = result.functions.length;
		if (made.length > 0) {
			if (result.functions == program.functions)
				result.functions = result.functions.copy();
			for (fn in made)
				result.functions.push(fn);
		}
		IrTypedDispatch.generate(result.functions, IrProgramIndex.of(result), IrTypedDispatch.AT_LOWERING,
			stageMemos, null, createdClasses, interfaceBoxes, changes);
		var extraStart = dispatched + made.length;
		if (result.functions.length > extraStart)
			made = made.concat(result.functions.slice(extraStart));
		// Lane-array reflection bridges use the logical enum adapter even when this source has no escape.
		// Cached on `setup` so warm builds that reuse `setup` skip re-deriving escape adapters and their word natives.
		var cachedEscapes = setup.escapes, cachedEscapeNatives = setup.escapeWordNatives;
		var escapes:Array<IrFunction>, escapeNatives:Array<String>;
		if (cachedEscapes != null && cachedEscapeNatives != null) {
			escapes = cachedEscapes;
			escapeNatives = cachedEscapeNatives;
		} else {
			escapes = IrInlineEnumEscapes.functions(result.enums, table, setup.planner, lowered.derive);
			var seenNatives = new SymbolMap<Bool>();
			escapeNatives = [];
			for (fn in escapes)
				for (name in lowered.nativesOf(fn)) {
					var nameId = SymbolTable.intern(name);
					if (!seenNatives.exists(nameId)) {
						seenNatives.set(nameId, true);
						escapeNatives.push(name);
					}
				}
			setup.escapes = escapes;
			setup.escapeWordNatives = escapeNatives;
		}
		if (escapes.length > 0) {
			if (result.functions == program.functions)
				result.functions = result.functions.copy();
			for (fn in escapes)
				result.functions.push(fn);
		}
		// The word access natives the functions call: the lowered functions' as their rewrite asked for them, the rest read here.
		for (fn in made)
			for (name in lowered.nativesOf(fn))
				lowered.called.set(SymbolTable.intern(name), true);
		for (name in escapeNatives)
			lowered.called.set(SymbolTable.intern(name), true);
		if (!lowered.called.isEmpty()) {
			var existing:Null<SymbolMap<Bool>> = null;
			var copiedNatives = false;
			for (native in IrInlineEnumWordAccess.natives()) {
				var nativeId = SymbolTable.intern(native.name);
				if (!lowered.called.exists(nativeId))
					continue;
				if (existing == null) {
					existing = new SymbolMap<Bool>();
					for (declared in result.natives)
						existing.set(SymbolTable.intern(declared.name), true);
				}
				if (!existing.exists(nativeId)) {
					if (!copiedNatives) {
						result.natives = result.natives.copy();
						copiedNatives = true;
					}
					result.natives.push(native);
				}
			}
		}
		return result;
	}

	@:allow(compiler.ir.passes.enums.IrInlineEnumSetup)
	static function globalLeaf(name:String, field:String):String
		return "$inline-enum-global:" + name.byteLength() + ":" + name + ":" + field;

	/** Pre-populates type and straight-helper caches so parallel cold workers only read them. */
	public function prepareParallel():Void {
		var total = IrTypeIds.given();
		unknownUpTo(setup.mentions, total);
		unknownUpTo(setup.mappedIds, total);
		for (id in 0...total)
			mappedId(id);
		for (enumId => shape in setup.selectedShapes) {
			var enumName = enumId.name();
			straightBody(enumName, -2, -1);
			straightBody(enumName, -1, -2);
			straightBody(enumName, -1, -3);
			for (constructor in 0...shape.cases.length) {
				straightBody(enumName, constructor, -1);
				for (field in 0...shape.cases[constructor].parameters.length)
					straightBody(enumName, constructor, field);
			}
		}
		frozenCaches = true;
	}

	/** Grows the cache by type id `cache` to `length` entries, each new one not known yet (-1). */
	static function unknownUpTo(cache:Array<Int>, length:Int):Void {
		var from = cache.length;
		if (length <= from)
			return;
		cache.resize(length);
		for (index in from...length)
			cache[index] = -1;
	}

	/**
	 * `fn` (whose body is `body`) lowered: itself when no position of it mentions a selected enum. `reader` takes the helpers it
	 * asks for; `facts`, in a session, also the reads of the program it makes besides the enums (`IrInlineEnumLoweringPass`).
	 */
	public function lower(fn:IrFunction, body:IrBody, builder:Null<IrBodyBuilder>, reader:IrFactReader,
			facts:Null<IrFactReader>):IrFunction {
		if (!mentionsSelected(body))
			return fn;
		var structures = this.structures;
		if (structures != null) {
			var demoted = structures.demote(fn,
				(body, row) -> mentionsId(IrTypeIds.id(compiler.ir.passes.objects.IrStructureDemotion.accessedType(body,
				row))), (shape, field) -> {
					var activeFacts = facts;
					if (activeFacts != null)
						activeFacts.read(IrInlineEnumLoweringPass.STORAGE, storageKey(shape, field));
					return compiler.ir.passes.objects.IrStructureDemotion.storageCode(false,
						setup.splitScalar(shape, field));
				}, builder != null);
			if (demoted != fn) {
				fn = demoted;
				body = demoted.encodedBody();
			}
		}
		var edited = body.forEditing(builder);
		rewrite(edited, reader, facts);
		return IrFunction.ofOwnedBody(edited);
	}

	/** The key of the storage of `shape`'s field `field` (`IrInlineEnumLoweringPass.STORAGE`). */
	static function storageKey(shape:String, field:String):String
		return shape + "\u0001" + field;

	/** The text of how the record of the structure shape and field `key` names (`storageKey`) stores the field. */
	public function storageText(key:String):String {
		var parts = key.splitOnce("\u0001") ?? {before: "", after: key},
			scalar = setup.splitScalar(parts.before, parts.after);
		return scalar == null ? "" : IrTypeIdentity.text(scalar);
	}

	/** The text of the layout of the selected enum `name` (`IrInlineEnumSetup.layoutText`). */
	public function layoutText(name:String):String
		return setup.layoutText(name);

	/** Whether `name` is a value object, read through `facts` in a session. */
	function isValueObject(name:String, facts:Null<IrFactReader>):Bool {
		if (facts != null)
			facts.read(IrInlineEnumLoweringPass.VALUE, name);
		return setup.declares(IrInlineEnumLoweringPass.VALUE, name);
	}

	/** Whether `name` is an interface, read through `facts` in a session. */
	function isContract(name:String, facts:Null<IrFactReader>):Bool {
		if (facts != null)
			facts.read(IrInlineEnumLoweringPass.CONTRACT, name);
		return setup.declares(IrInlineEnumLoweringPass.CONTRACT, name);
	}

	/** The fact of `kind` (`IrInlineEnumLoweringPass.VALUE` or `CONTRACT`) of `name`. */
	public function declares(kind:Int, name:String):Bool
		return setup.declares(kind, name);

	function mentionsId(id:Int):Bool {
		var mentions = setup.mentions;
		if (id < mentions.length && mentions[id] >= 0)
			return mentions[id] == 1;
		if (frozenCaches)
			return setup.containsMapped(IrTypeIds.type(id));
		unknownUpTo(mentions, id + 1);
		mentions[id] = setup.containsMapped(IrTypeIds.type(id)) ? 1 : 0;
		return mentions[id] == 1;
	}

	inline function mentionsValue(body:IrBody, value:IrValueId):Bool
		return mentionsId(body.valueTypeId(value));

	function mappedId(id:Int):Int {
		var mappedIds = setup.mappedIds;
		if (id < mappedIds.length && mappedIds[id] >= 0)
			return mappedIds[id];
		if (frozenCaches)
			return mentionsId(id) ? IrTypeIds.id(setup.mapped(IrTypeIds.type(id))) : id;
		unknownUpTo(mappedIds, id + 1);
		mappedIds[id] = mentionsId(id) ? IrTypeIds.id(setup.mapped(IrTypeIds.type(id))) : id;
		return mappedIds[id];
	}

	/** Whether a position the function names holds a type with a selected enum: its arguments, result, bindings, rows and descriptors. */
	function mentionsSelected(body:IrBody):Bool {
		if (mentionsId(body.result))
			return true;
		for (index in 0...body.argumentCount())
			if (mentionsValue(body, body.argument(index)))
				return true;
		for (index in 0...body.bindingCount())
			if (mentionsValue(body, body.bindingValue(index)))
				return true;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && mentionsValue(body, out))
					return true;
				for (index in 0...body.operandCount(row))
					if (mentionsValue(body, body.operand(row, index)))
						return true;
				if (body.opcode(row) == IrOpcode.TypeValue && mentionsId(body.aux(row)))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	inline function storage(name:String):IrInlineEnumShape
		return setup.storage(name);

	/**
	 * The body of the helper of `enumName`'s `constructor` and `field` (`helperName`) when a call of it can take its rows
	 * (`rewrite`'s `useHelper`): one block that ends in the return of a value, whose rows' auxiliary fields hold no pool entry.
	 * Null for any other.
	 */
	function straightBody(enumName:String, constructor:Int, field:Int):Null<IrBody> {
		var straight = setup.straight,
			name = IrInlineEnumCaseAccess.helperName(enumName, constructor, field),
			nameId = frozenCaches ? SymbolTable.known(name) : SymbolTable.intern(name);
		if (!nameId.isNone() && straight.exists(nameId))
			return straight.get(nameId);
		var body = setup.helper(name, enumName, constructor, field).encodedBody(), found:Null<IrBody> = body;
		if (body.blockCount() != 1)
			found = null;
		else {
			var row = body.firstRow(0);
			while (row >= 0) {
				var opcode = body.opcode(row), last = body.nextRow(row) < 0;
				switch opcode.aux() {
					case Plain, TypeId, SymbolId, SymbolFlag:
					default: found = null;
				}
				if ((opcode == IrOpcode.Return) != last || (last && body.operandCount(row) != 1))
					found = null;
				row = body.nextRow(row);
			}
		}
		if (!frozenCaches)
			straight.set(nameId, found);
		return found;
	}

	/** The text of what the eligibility let the closures of the function `name` carry. */
	public function callablePrint(name:String):String {
		var callable = eligibility.callableDescriptors.get(name);
		if (callable == null)
			return "";
		var values = [for (value in callable.keys()) value];
		values.sort((a, b) -> a - b);
		return values.join(",");
	}

	/** Whether the enum `name` is lowered to a value packet. */
	public function isSelected(name:String):Bool
		return setup.selectedShapes.exists(SymbolTable.intern(name));

	inline function selected(type:IrType):Null<String>
		return switch type {
			case Enum(nameSym) if (setup.selectedShapes.exists(nameSym)): var name = nameSym.name();
				name;
			default: null;
		};

	/**
	 * Lowers `body` in place. The rows are read with their types as they were, which change last.
	 */
	function rewrite(body:IrBody, reader:IrFactReader, facts:Null<IrFactReader>):Void {
		var limit = body.valueLimit(), name = body.name;
		var nulls:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.ConstNull)
					nulls.set(body.output(row), true);
				row = body.nextRow(row);
			}
		}
		inline function fresh(type:IrType):IrValueId
			return body.newValue("$enum-value-load", body.typeId(type));
		function link(block:Int, before:Int, opcode:IrOpcode, output:IrValueId, aux:Int, provenance:IrPosition):Int {
			var row = body.endRow(opcode, output, aux, provenance);
			body.linkBefore(block, before, row);
			return row;
		}
		function symbol(name:String):Int
			return IrSymbol.of(name).id;
		var none = IrValueId.of(-1);
		// The row `row`, whose operands are the arguments of the helper `name`, becomes the helper's rows when it has them in one
		// block (`straightBody`): a construction or a read is a few rows, not a function every later stage keeps. Else a call of it.
		function useHelper(block:Int, row:Int, enumName:String, constructor:Int, field:Int):Void {
			var source = straightBody(enumName, constructor, field);
			if (source == null) {
				var name = IrInlineEnumCaseAccess.helperName(enumName, constructor, field);
				body.setOperation(row, IrOpcode.Call, symbol(helper(name, enumName, constructor, field, reader)));
				return;
			}
			var where = body.position(row), values = [for (_ in 0...source.valueLimit()) -1];
			for (index in 0...source.argumentCount())
				values[source.argument(index)] = body.operand(row, index);
			var item = source.firstRow(0);
			while (item >= 0) {
				if (source.opcode(item) == IrOpcode.Return) {
					body.alias(body.output(row), IrValueId.of(values[source.operand(item, 0)]));
					break;
				}
				var output = source.output(item), made = none;
				if (output.exists()) {
					made = body.newValue(source.valueName(output), source.valueTypeId(output));
					values[output] = made;
				}
				body.beginRow();
				for (index in 0...source.operandCount(item))
					body.pushOperand(IrValueId.of(values[source.operand(item, index)]));
				link(block, row, source.opcode(item), made, source.aux(item), where);
				item = source.nextRow(item);
			}
			body.removeRow(block, row);
		}
		// A copy of a value packet read from `raw` into `output`, before `before`; each row reading `raw` is listed in `reads`,
		// followed by `raw`.
		function copyLoad(block:Int, before:Int, output:IrValueId, raw:IrValueId, enumName:String,
				provenance:IrPosition, ?reads:Array<Int>):Void {
			var shape = storage(enumName), origin = provenance.asGenerated(IrGenerator.ValueCopyReason);
			body.beginRow();
			link(block, before, IrOpcode.ValueInit, output, 0, origin);
			for (field in shape.valueObject.fields) {
				var leaf = fresh(IrTypeTools.valueType(field.type));
				body.beginRow();
				body.pushOperand(raw);
				var read = link(block, before, IrOpcode.FieldGet, leaf, symbol(field.name), origin);
				if (reads != null) {
					reads.push(read);
					reads.push(raw);
				}
				body.beginRow();
				body.pushOperand(output);
				body.pushOperand(leaf);
				link(block, before, IrOpcode.FieldSet, none, symbol(field.name), origin);
			}
		}
		// Mirror the frontend's existing struct parameter copies after making enum parameters physical values: every read of
		// such an argument reads its copy, made at the start of the first block.
		var start = body.blockCount() > 0 ? body.firstRow(0) : -1, argumentReads:Null<Array<Int>> = null;
		for (index in 0...body.argumentCount()) {
			var argument = body.argument(index), enumName = selected(body.valueType(argument));
			if (enumName == null)
				continue;
			if (argumentReads == null)
				argumentReads = [];
			var copied = fresh(setup.mapped(body.valueType(argument)));
			body.alias(argument, copied);
			copyLoad(0, start, copied, argument, enumName, IrPosition.generated(IrGenerator.ValueCopyReason),
				argumentReads);
		}
		var callable = eligibility.callableDescriptors.get(name);
		for (block in 0...body.blockCount()) {
			var row = block == 0 ? start : body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row), opcode = body.opcode(row), out = body.output(row);
				switch opcode {
					case IrOpcode.FieldGet:
						var enumName = selected(body.valueType(out));
						if (enumName != null) {
							var raw = fresh(setup.mapped(body.valueType(out)));
							body.beginRow();
							body.pushOperand(body.operand(row, 0));
							link(block, row, IrOpcode.FieldGet, raw, body.aux(row), body.position(row));
							copyLoad(block, row, out, raw, enumName, body.position(row));
							body.removeRow(block, row);
						}
					case IrOpcode.GlobalGet:
						var enumName = selected(body.valueType(out));
						if (enumName != null) {
							var global = body.symbol(row).name,
								origin = body.position(row).asGenerated(IrGenerator.ValueCopyReason);
							body.beginRow();
							link(block, row, IrOpcode.ValueInit, out, 0, origin);
							for (field in storage(enumName).valueObject.fields) {
								var leaf = fresh(IrTypeTools.valueType(field.type));
								if (IrValueLaneReference.isCarrier(IrTypeTools.valueType(field.type))) {
									var raw = fresh(Dyn);
									body.beginRow();
									link(block, row, IrOpcode.GlobalGet, raw, symbol(globalLeaf(global, field.name)),
										origin);
									body.beginRow();
									body.pushOperand(raw);
									link(block, row, IrOpcode.Call, leaf, symbol(IrValueLaneReference.PACK), origin);
								} else {
									body.beginRow();
									link(block, row, IrOpcode.GlobalGet, leaf, symbol(globalLeaf(global, field.name)),
										origin);
								}
								body.beginRow();
								body.pushOperand(out);
								body.pushOperand(leaf);
								link(block, row, IrOpcode.FieldSet, none, symbol(field.name), origin);
							}
							body.removeRow(block, row);
						}
					case IrOpcode.GlobalSet:
						var value = body.operand(row, 0), enumName = selected(body.valueType(value));
						if (enumName != null) {
							var global = body.symbol(row).name,
								provenance = body.position(row),
								leaves:Array<Int> = [];
							for (field in storage(enumName).valueObject.fields) {
								var leaf = fresh(IrTypeTools.valueType(field.type));
								body.beginRow();
								body.pushOperand(value);
								link(block, row, IrOpcode.FieldGet, leaf, symbol(field.name), provenance);
								if (IrValueLaneReference.isCarrier(IrTypeTools.valueType(field.type))) {
									var raw = fresh(Dyn);
									body.beginRow();
									body.pushOperand(leaf);
									link(block, row, IrOpcode.Call, raw, symbol(IrValueLaneReference.UNPACK),
										provenance);
									leaf = raw;
								}
								leaves.push(symbol(globalLeaf(global, field.name)));
								leaves.push(leaf);
							}
							// Snapshot every leaf before publishing any part of the assignment.
							var index = 0;
							while (index < leaves.length) {
								body.beginRow();
								body.pushOperand(IrValueId.of(leaves[index + 1]));
								link(block, row, IrOpcode.GlobalSet, none, leaves[index], provenance);
								index += 2;
							}
							body.removeRow(block, row);
						}
					case IrOpcode.MakeEnum:
						var enumSym = body.symbol(row), constructor = body.auxInt(row, 1);
						if (setup.selectedShapes.exists(enumSym.symbolId()))
							useHelper(block, row, enumSym.name, constructor, -1);
					case IrOpcode.ConstNull:
						var enumName = selected(body.valueType(out));
						if (enumName != null)
							useHelper(block, row, enumName, -2, -1);
					case IrOpcode.EnumField:
						var enumName = selected(body.valueType(body.operand(row, 0)));
						if (enumName != null) {
							var constructor = body.auxInt(row, 0), field = body.auxInt(row, 1);
							useHelper(block, row, enumName, constructor, field);
						}
					case IrOpcode.EnumIndex:
						var enumName = selected(body.valueType(body.operand(row, 0)));
						if (enumName != null)
							useHelper(block, row, enumName, -1, -2);
					case IrOpcode.Equal
						if (nulls.exists(body.operand(row, 0)) || nulls.exists(body.operand(row, 1))):
						var operand = nulls.exists(body.operand(row, 0)) ? body.operand(row, 1) : body.operand(row, 0),
							enumName = selected(body.valueType(operand));
						if (enumName != null) {
							// The test of the one operand that is not the null literal, as a call of the helper's form.
							body.beginRow();
							body.pushOperand(operand);
							var test = link(block, row, IrOpcode.Equal, out, 0, body.position(row));
							body.removeRow(block, row);
							useHelper(block, test, enumName, -1, -3);
						}
					case IrOpcode.ToDyn, IrOpcode.SafeCast, IrOpcode.Equal:
						checkEscape(body, row);
					case IrOpcode.TypeValue:
						if (callable != null && callable.exists(out))
							body.setAux(row, mappedId(body.aux(row)));
					case IrOpcode.Throw:
						if (mentionsValue(body, body.operand(row, 0)))
							throw new InternalError('Unsupported inline enum throw passed eligibility');
					default:
				}
				row = following;
			}
		}
		// The arguments' copies read the arguments themselves.
		body.sweepAliases();
		if (argumentReads != null) {
			var index = 0;
			while (index < argumentReads.length) {
				body.setOperand(argumentReads[index], 0, IrValueId.of(argumentReads[index + 1]));
				index += 2;
			}
		}
		for (value in 0...limit) {
			var id = body.valueTypeId(IrValueId.of(value));
			if (id >= 0 && mappedId(id) != id)
				body.setValueType(IrValueId.of(value), mappedId(id));
		}
		if (mappedId(body.result) != body.result)
			body.setResult(mappedId(body.result));
		IrTypedDispatch.rewriteBodyValueCalls(body, type -> switch type {
			case Obj(nameSym): var name = nameSym.name();
				isValueObject(name, facts);
			default: false;
		}, name -> isContract(name, facts), true);
	}

	/** The Dynamic and checked boundaries eligibility let through, which never carry a selected enum unadapted. */
	function checkEscape(body:IrBody, row:Int):Void {
		if (body.opcode(row) == IrOpcode.SafeCast
			&& IrInlineEnumEligibility.IrInlineEnumUses.foreignMethodCast(body, row))
			return;
		var opcode = body.opcode(row),
			value = body.valueType(body.operand(row, 0)),
			out = body.valueType(body.output(row));
		inline function container(type:IrType):Bool
			return switch type {
				case Array(_), Iterator(_): true;
				default: false;
			};
		inline function isDyn(type:IrType):Bool
			return switch type {
				case Dyn: true;
				default: false;
			};
		if (opcode == IrOpcode.ToDyn && selected(value) != null)
			throw new InternalError("Eligible enum unexpectedly escapes to Dynamic");
		if (opcode == IrOpcode.SafeCast && selected(out) != null)
			throw new InternalError("Eligible enum unexpectedly enters from Dynamic");
		// Container casts keep their logical descriptor; the shared array pass installs lane storage. The container header is the
		// reference escape; do not box its elements.
		if ((opcode == IrOpcode.SafeCast && container(out)) || (opcode == IrOpcode.ToDyn && container(value)))
			return;
		if (opcode == IrOpcode.Equal)
			switch value {
				case Function(_, _):
					return;
				default:
			}
		// Scalar closure lowering boxes enum arguments only in this Dynamic boundary adapter; the paired closure adapter restores
		// the physical enum packet after its logical signature check.
		if ((opcode == IrOpcode.ToDyn && eligibility.supportsCallableEscape(value))
			|| (opcode == IrOpcode.SafeCast && isDyn(value) && eligibility.supportsCallableEscape(out)))
			return;
		if (setup.containsMapped(value) || setup.containsMapped(out))
			throw new InternalError('Unsupported inline enum escape passed eligibility: row $row of ${body.name}');
	}
}

/**
 * What inline enum lowering reads of the program's declarations (`IrInlineEnumLowering.run`): the layouts the eligibility decides
 * by, and for the enums it selects their layouts, the enum, interface, static and object tables with those enums mapped to their
 * value packets and the packets' objects added, and the rewrite's caches by type id and of the helpers' bodies. It is a function
 * of the enum, object, interface and static tables, the target and its canonical objects (`reads`), and of the eligibility's
 * selection (`selects`): the natives, the entry point and the functions reach it only through that decision, and what else the
 * rewrite reads of the decision (the closures' descriptors) it reads of each build's. So a session keeps the last build's
 * (`IrStageMemos.inlineEnumSetup`), and a body edit that changes no declaration and no selection lowers only the functions it
 * changed against it.
 */
class IrInlineEnumSetup {
	final target:IrValueLaneTarget;
	final canonicalIn:Array<IrObject>;
	final enumsIn:Array<IrEnum>;
	final objectsIn:Array<IrObject>;
	final interfacesIn:Array<IrInterface>;
	final staticsIn:Array<IrStaticField>;

	/** The enums the eligibility selected. */
	final allowed = new SymbolMap<Bool>();

	/** The layouts the eligibility decides by, of every enum (`IrInlineEnumEligibility`). */
	public final decisionLayout:IrInlineEnumLayout;

	/** The layouts of the selected enums. */
	public final planner:IrInlineEnumLayout;

	public final selectedShapes = new SymbolMap<IrInlineEnumShape>();

	/** The tables with the selected enums mapped to their value packets; the objects with the packets' objects added. */
	public final enums:Array<IrEnum>;

	public final interfaces:Array<IrInterface>;
	public final staticFields:Array<IrStaticField>;
	public final objects:Array<IrObject>;

	/** The mapped objects and interfaces by name, which the lowered program's index takes (`IrProgramIndex.adopt`). */
	public final index:IrProgramIndex;

	public final table:IrObjectTable;

	/** The value objects and the interfaces of the mapped tables, by symbol id. */
	final values = new SymbolMap<Bool>();

	final contracts = new SymbolMap<Bool>();

	/** The given enums and objects by symbol id: what an enum's layout is laid out from (`layoutText`). */
	final declarations:SymbolMap<IrEnum>;

	final objectsByName:IrObjectTable;

	/** By type id: 1 when the type contains a selected enum, 0 when not, -1 not known yet. */
	public final mentions:Array<Int> = [];

	/** By type id: the id of the type with its selected enums as their value packets, or -1 not known yet. */
	public final mappedIds:Array<Int> = [];

	/** By symbol id, the body of each helper a call takes the rows of, or null for one it calls (`IrInlineEnumLowering.straightBody`). */
	public final straight = new SymbolMap<Null<IrBody>>();

	/** By selected enum symbol id, the text of its layout (`layoutText`). */
	final layoutTexts = new SymbolMap<String>();

	/** Escape adapter functions derived for this setup's enums, cached across warm builds reusing this setup. */
	public var escapes:Null<Array<IrFunction>> = null;

	/** Word-access native names referenced by `escapes`, cached alongside `escapes`. */
	public var escapeWordNatives:Null<Array<String>> = null;

	/** Cached eligibility `given` inputs for warm builds reusing this setup's decision layout. */
	var eligibilityEntryPoint:Null<String> = null;
	var eligibilityReflectable:Null<Array<String>> = null;
	var eligibilityNatives:Null<Array<IrNative>> = null;
	var eligibilityGiven:Null<Array<String>> = null;

	/** Returns the cached `IrInlineEnumEligibility.givenInputs` when entry point, reflectables, and natives match. */
	public function eligibilityGivenFor(program:IrProgram,
			reflectableObjects:Null<Array<String>>):Null<Array<String>> {
		var cached = eligibilityGiven;
		if (cached == null || eligibilityEntryPoint != program.entryPoint)
			return null;
		var prevRefl = eligibilityReflectable;
		if (reflectableObjects == null) {
			if (prevRefl != null)
				return null;
		} else if (prevRefl == null || (prevRefl != reflectableObjects
			&& !IrDeclarationEquality.sameStringArrays(prevRefl, reflectableObjects)))
			return null;
		var prevNatives = eligibilityNatives;
		if (prevNatives == null || (prevNatives != program.natives
			&& !IrDeclarationEquality.sameNatives(prevNatives, program.natives)))
			return null;
		return cached;
	}

	/** Records the eligibility `given` inputs on this setup for reuse by subsequent warm builds. */
	public function cacheEligibilityGiven(program:IrProgram, reflectableObjects:Null<Array<String>>,
			given:Null<Array<String>>):Void {
		if (given != null && eligibilityGiven == given)
			return;
		eligibilityEntryPoint = program.entryPoint;
		eligibilityReflectable = reflectableObjects == null ? null : reflectableObjects.copy();
		eligibilityNatives = program.natives.copy();
		eligibilityGiven = given != null
			? given : IrInlineEnumEligibility.givenInputs(program, decisionLayout, reflectableObjects);
	}

	/**
	 * The setup of `program`'s declarations for the enums `allowed` selects, laid out by `decisionLayout`'s decisions; in a session
	 * (`stageMemos`) the layouts' lanes are its memos (`IrInlineEnumLayout`).
	 */
	public function new(program:IrProgram, target:IrValueLaneTarget, canonicalObjects:Array<IrObject>,
			decisionLayout:IrInlineEnumLayout, allowed:Map<String, Bool>, ?stageMemos:IrStageMemos) {
		this.target = target;
		canonicalIn = canonicalObjects;
		enumsIn = program.enums;
		objectsIn = program.objects;
		interfacesIn = program.interfaces;
		staticsIn = program.staticFields;
		for (name in allowed.keys())
			this.allowed.set(SymbolTable.intern(name), true);
		this.decisionLayout = decisionLayout;
		var programIndex = IrProgramIndex.of(program);
		declarations = programIndex.enumsById();
		objectsByName = IrObjectTable.ofIndex(programIndex);
		planner = new IrInlineEnumLayout(program.enums, program.objects, target == HashLink ? 64 : 32, target,
			canonicalObjects, false, allowed, stageMemos, programIndex.objectsById(),
			decisionLayout.sharedDecisionPlanner());
		var selectedStorage = new SymbolMap<String>();
		for (entry in program.enums) {
			var entryId = SymbolTable.intern(entry.name);
			if (this.allowed.exists(entryId)) {
				var shape = planner.shape(entry.name);
				if (shape == null)
					throw new InternalError('Missing selected inline enum storage "${entry.name}"');
				selectedStorage.set(entryId, shape.valueObject.name);
				selectedShapes.set(entryId, shape);
			} else
				planner.shape(entry.name);
		}
		var enumsChanged = false;
		for (entry in program.enums)
			if (entry.inlineStorage != selectedStorage.get(SymbolTable.intern(entry.name))) {
				enumsChanged = true;
				break;
			}
		enums = !enumsChanged ? program.enums : [for (entry in program.enums) {
			var nextStorage = selectedStorage.get(SymbolTable.intern(entry.name));
			entry.inlineStorage == nextStorage ? entry : {
				name: entry.name,
				cases: entry.cases,
				isRecursive: entry.isRecursive,
				inlineStorage: nextStorage,
				declaration: entry.declaration
			};
		}];
		interfaces = mapInterfaces(selectedShapes, program.interfaces);
		staticFields = mapStatics(selectedShapes, planner, program.staticFields);
		var mappedObjects = mapObjects(selectedShapes, program.objects), generatedObjects = planner.generatedObjects();
		objects = generatedObjects.length == 0 ? mappedObjects : mappedObjects.concat(generatedObjects);
		index = IrProgramIndex.ofTables(objects, interfaces);
		table = IrObjectTable.ofIndex(index);
		for (object in objects)
			if (object.isValue)
				values.set(SymbolTable.intern(object.name), true);
		for (entry in interfaces)
			contracts.set(SymbolTable.intern(entry.name), true);
	}

	/** Whether this setup is of `program`'s declarations as they are now, for `target` and `canonicalObjects`. */
	public function reads(program:IrProgram, target:IrValueLaneTarget, canonicalObjects:Array<IrObject>):Bool
		return this.target == target
			&& IrDeclarationEquality.sameObjects(canonicalIn, canonicalObjects)
			&& IrDeclarationEquality.sameEnums(enumsIn, program.enums)
			&& IrDeclarationEquality.sameObjects(objectsIn, program.objects)
			&& IrDeclarationEquality.sameInterfaces(interfacesIn, program.interfaces)
			&& IrDeclarationEquality.sameStaticFields(staticsIn, program.staticFields);

	/** Whether this setup is for the selection `allowed`. */
	public function selects(allowed:Map<String, Bool>):Bool {
		var count = 0;
		for (name in allowed.keys()) {
			if (!this.allowed.exists(SymbolTable.intern(name)))
				return false;
			count++;
		}
		var existing = 0;
		for (_ in this.allowed.keys())
			existing++;
		return count == existing;
	}

	/** Whether `other` maps the tables as this setup does (`--check-reuse`). */
	public function sameTables(other:IrInlineEnumSetup):Bool
		return IrDeclarationEquality.sameEnums(enums, other.enums)
			&& IrDeclarationEquality.sameInterfaces(interfaces, other.interfaces)
			&& IrDeclarationEquality.sameStaticFields(staticFields, other.staticFields)
			&& IrDeclarationEquality.sameObjects(objects, other.objects);

	public function storage(name:String):IrInlineEnumShape {
		var shape = selectedShapes.get(SymbolTable.intern(name));
		if (shape == null)
			throw new InternalError('Missing selected inline enum storage "$name"');
		return shape;
	}

	/** Whether `type` names a selected enum where the lowering looks. */
	public function containsMapped(type:IrType):Bool
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				selectedShapes.exists(SymbolTable.intern(name));
			case Array(inner), Iterator(inner), Nullable(inner): containsMapped(inner);
			case Function(arguments, result): arguments.any(containsMapped) || containsMapped(result);
			default: false;
		};

	/** Whether `mapped` changes `type`, for the selected enums `shapes`. */
	static function willMap(shapes:SymbolMap<IrInlineEnumShape>, type:IrType):Bool
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				shapes.exists(SymbolTable.intern(name));
			case Array(_), Iterator(_): false;
			case Function(arguments, result):
				if (willMap(shapes, result))
					true;
				else {
					var found = false;
					for (argument in arguments)
						if (willMap(shapes, argument)) {
							found = true;
							break;
						}
					found;
				}
			case Nullable(inner): willMap(shapes, inner);
			default: false;
		};

	/** `type` with its selected enums as their value packets. */
	public function mapped(type:IrType):IrType
		return mappedBy(selectedShapes, type);

	/** `type` with the selected enums `shapes` as their value packets. */
	static function mappedBy(shapes:SymbolMap<IrInlineEnumShape>, type:IrType):IrType
		return switch type {
			case Enum(nameSym): var name = nameSym.name();
				var shape = shapes.get(SymbolTable.intern(name));
				shape == null ? type : Obj(SymbolTable.intern(shape.valueObject.name));
			case Array(_), Iterator(_): type;
			case Function(arguments, result):
				willMap(shapes, type) ? Function([for (argument in arguments) mappedBy(shapes, argument)],
					mappedBy(shapes, result)) : type;
			case Nullable(inner):
				willMap(shapes, inner) ? Nullable(mappedBy(shapes, inner)) : type;
			default: type;
		};

	static function mapInterfaces(shapes:SymbolMap<IrInlineEnumShape>, given:Array<IrInterface>):Array<IrInterface> {
		var rewritten:Null<Array<IrInterface>> = null;
		for (index in 0...given.length) {
			var entry = given[index], changed = false;
			for (method in entry.methods) {
				if (willMap(shapes, method.result)) {
					changed = true;
					break;
				}
				for (argument in method.arguments)
					if (willMap(shapes, argument)) {
						changed = true;
						break;
					}
				if (changed)
					break;
			}
			if (changed) {
				if (rewritten == null)
					rewritten = given.slice(0, index);
				rewritten.push({
					name: entry.name,
					bases: entry.bases,
					methods: [for (method in entry.methods)
						{
							name: method.name,
							arguments: [for (argument in method.arguments) mappedBy(shapes, argument)],
							result: mappedBy(shapes, method.result)
						}]
				});
			} else if (rewritten != null)
				rewritten.push(entry);
		}
		return rewritten == null ? given : rewritten;
	}

	static function mapStatics(shapes:SymbolMap<IrInlineEnumShape>, planner:IrInlineEnumLayout,
			given:Array<IrStaticField>):Array<IrStaticField> {
		var rewritten:Null<Array<IrStaticField>> = null;
		for (index in 0...given.length) {
			var field = given[index];
			switch IrTypeTools.valueType(field.type) {
				case Enum(nameSym) if (planner.shape(nameSym.name()) != null): var name = nameSym.name();
					if (rewritten == null)
						rewritten = given.slice(0, index);
					var shape = shapes.get(SymbolTable.intern(name));
					if (shape == null)
						throw new InternalError('Missing selected inline enum storage "$name"');
					for (leaf in shape.valueObject.fields)
						rewritten.push({
							name: IrInlineEnumLowering.globalLeaf(field.name, leaf.name),
							type: IrValueLaneReference.isCarrier(leaf.type) ? Dyn : leaf.type
						});
				default:
					var valueType = IrTypeTools.valueType(field.type);
					if (IrTypeTools.declaresWidth(field.type) || willMap(shapes, valueType)) {
						if (rewritten == null)
							rewritten = given.slice(0, index);
						rewritten.push({name: field.name, type: mappedBy(shapes, valueType)});
					} else if (rewritten != null)
						rewritten.push(field);
			}
		}
		return rewritten == null ? given : rewritten;
	}

	static function mapObjects(shapes:SymbolMap<IrInlineEnumShape>, given:Array<IrObject>):Array<IrObject> {
		var rewritten:Null<Array<IrObject>> = null;
		for (index in 0...given.length) {
			var object = given[index], fields = object.fields, changed = false;
			for (field in fields)
				if (willMap(shapes, field.type)) {
					changed = true;
					break;
				}
			if (changed) {
				if (rewritten == null)
					rewritten = given.slice(0, index);
				rewritten.push(IrObjectTools.withFields(object, [for (field in fields) {
					!willMap(shapes, field.type) ? field : {
						name: field.name,
						type: mappedBy(shapes, field.type),
						nativeLayout: field.nativeLayout
					};
				}]));
			} else if (rewritten != null)
				rewritten.push(object);
		}
		return rewritten == null ? given : rewritten;
	}

	/** The helper `name` for `enumName`'s `constructor` and `field` (`caseRole`). */
	public function helper(name:String, enumName:String, constructor:Int, field:Int):IrFunction {
		var shape = storage(enumName),
			access = new IrInlineEnumCaseAccess(shape, table),
			b = new IrBuilder();
		var value:IrValue;
		if (constructor == -2)
			value = access.nullValue(b);
		else if (field == -1)
			value = access.construct(b, constructor, [
				for (index in 0...shape.cases[constructor].parameters.length)
					b.argument('p$index', shape.cases[constructor].parameters[index])
			]);
		else {
			var input = b.argument('value', Obj(SymbolTable.intern(shape.valueObject.name)));
			if (field == -3)
				value = b.equal(b.fieldGet(input, "tag", I32), b.constInt(0));
			else if (field == -2) {
				var tag = b.fieldGet(input, 'tag', I32),
					missing = b.createBlock(),
					present = b.createBlock();
				b.branch(b.equal(tag, b.constInt(0)), missing, present);
				b.select(missing);
				b.throwValue(b.toDyn(b.constString('Null access')));
				b.select(present);
				value = b.sub(tag, b.constInt(1));
			} else
				value = access.field(b, input, constructor, field);
		}
		b.returnValue(value);
		return b.finish(name, value.type,
			InlineEnumCase(Enum(SymbolTable.intern(enumName)), IrInlineEnumCaseAccess.caseRole(constructor, field)));
	}

	/** The fact of `kind` (`IrInlineEnumLoweringPass.VALUE` or `CONTRACT`) of `name`. */
	public function declares(kind:Int, name:String):Bool {
		var id = SymbolTable.intern(name);
		return kind == IrInlineEnumLoweringPass.VALUE ? values.exists(id) : contracts.exists(id);
	}

	/** The scalar a shape's record splits its field `field` into, when it does (`IrNullableScalarFlow.splitScalar`). */
	public function splitScalar(shape:String, field:String):Null<IrType>
		return compiler.ir.passes.nullability.IrNullableScalarFlow.splitScalar(objectsByName, shape, field);

	/**
	 * The text of what lowering a function that names the selected enum `name`, and making the enum's helpers and escape adapters,
	 * reads of the program besides whether each enum it names is selected: the enum's storage and lanes, and the declarations its
	 * payloads reach, which its lanes are laid out from: its cases and those of the enums they hold, with each one's storage, and
	 * the value objects they hold, field by field.
	 */
	public function layoutText(name:String):String {
		var nameId = SymbolTable.intern(name);
		var known = layoutTexts.get(nameId);
		if (known != null)
			return known;
		var shape = storage(name),
			parts = ['storage ${shape.valueObject.name} ${shape.wordBits} ${shape.scalarWords} ${shape.references}'],
			seenEnums = new SymbolMap<Bool>(),
			seenObjects = new SymbolMap<Bool>();
		for (item in shape.cases)
			parts.push('lanes ' + [for (param in item.parameters) IrTypeIdentity.text(param)].join(","));
		function reach(type:IrType):Void
			switch type {
				case Enum(nestedSym): var nested = nestedSym.name();
					var nestedId = SymbolTable.intern(nested);
					if (seenEnums.exists(nestedId))
						return;
					seenEnums.set(nestedId, true);
					var declaration = declarations.get(nestedId), nestedShape = selectedShapes.get(nestedId);
					parts.push('enum $nested ' + (nestedShape == null ? "" : nestedShape.valueObject.name));
					if (declaration != null)
						for (item in declaration.cases) {
							parts.push('case ${item.name} '
								+ [for (param in item.params) IrTypeIdentity.text(param)].join(","));
							for (param in item.params)
								reach(IrTypeTools.valueType(param));
						}
				case Obj(objectSym): var object = objectSym.name();
					var declaration = objectsByName.get(object);
					var objectId = SymbolTable.intern(object);
					if (declaration == null || !declaration.isValue || seenObjects.exists(objectId))
						return;
					seenObjects.set(objectId, true);
					compiler.ir.passes.values.IrInlineValueLayout.valueDeclaration(declaration, parts);
					for (field in declaration.fields)
						reach(IrTypeTools.valueType(field.type));
				case Nullable(inner):
					reach(inner);
				default:
			}
		reach(Enum(SymbolTable.intern(name)));
		var text = parts.join("\n");
		layoutTexts.set(nameId, text);
		return text;
	}
}

/**
 * The lowering of each function (`IrInlineEnumLowering.lower`), per function (`IrFunctionPass`): a local rewrite that reads the
 * summary of the enums the function names, per enum, so an edit that changes no enum's storage relowers only the changed
 * functions. The summary is the eligibility's decision (`IrInlineEnumEligibility.STEP`) with each selected enum's layout. The
 * rewrite reads, for each enum its types name, whether it is lowered (`SELECTED`); one that names a lowered enum also reads, for
 * each such enum, the text of its layout (`LAYOUT`, `IrInlineEnumLowering.layoutText`), what the eligibility let its closures
 * carry (`CALLABLE`), whether each object its method calls pass is a value object (`VALUE`) and each owner of a method it closes
 * over an interface (`CONTRACT`), and how a structure record stores each field it accesses (`STORAGE`). It asks for the enum
 * helpers it calls, by name, and for the word access natives the function it hands on calls (by their place in
 * `IrInlineEnumWordAccess.natives`, with no name). The helpers and the escape adapters are derived (`IrFunctionStages.derived`),
 * each reading its enum's `LAYOUT`.
 */
class IrInlineEnumLoweringPass extends IrFunctionPass {
	public static inline final STAGE = "inline-enum-lowering";

	static inline final SELECTED = 0;

	static inline final LAYOUT = 1;

	static inline final CALLABLE = 2;

	public static inline final VALUE = 3;

	public static inline final CONTRACT = 4;

	public static inline final STORAGE = 5;

	/** A helper request's kind is its constructor and its field, each plus 3, in this many bits and the rest. */
	static inline final CONSTRUCTOR_BITS = 15;

	final lowering:IrInlineEnumLowering;
	final builder:Null<IrBodyBuilder>;
	final stageMemos:Null<IrStageMemos>;
	final helper:(name:String, enumName:String, constructor:Int, field:Int) -> IrFunction;

	/** By selected enum symbol id, the fact of its `LAYOUT`, interned once per run. */
	final layouts = new SymbolMap<Int>();

	/** By helper symbol id, the helpers asked for: the enum, the constructor and the field. */
	final wanted = new SymbolMap<{enumName:String, constructor:Int, field:Int}>();
	final natives:Array<String> = WORD_NATIVE_NAMES;

	@:processWide("names of a fixed list, only ever read")
	static final WORD_NATIVE_NAMES:Array<String> = [for (native in IrInlineEnumWordAccess.natives()) native.name];

	/** The word access natives a function calls (`nativesOf`), by name, kept with the store. */
	@:processWide("a contribution's declaration, only ever read")
	public static final WORD_NATIVES =
		new compiler.ir.reuse.IrContributionKey<std.collections.ReadonlyArray<String>>("ir-word-natives",
		IrObjectTools.sameNames, (names, _, output) -> {
			output.int(names.length);
			for (name in names)
				output.text(name);
		}, (_, input) -> [for (_ in 0...input.int()) input.text()]);

	/** By type id, the enums the type names where the lowering looks, or null when not known yet. */
	final enumNames:Array<Null<Array<String>>> = [];

	/** The word access natives the functions call, by symbol id. */
	public final called = new SymbolMap<Bool>();

	public function new(lowering:IrInlineEnumLowering, builder:Null<IrBodyBuilder>,
			stageMemos:Null<IrStageMemos>,
			@:escaping helper:(name:String, enumName:String, constructor:Int, field:Int) -> IrFunction) {
		this.lowering = lowering;
		this.builder = builder;
		this.stageMemos = stageMemos;
		this.helper = helper;
	}

	/** The lowering asks for the helper `name` (`IrInlineEnumLowering.helper`); `constructor` and `field` are at least -3. */
	public function ask(name:String, enumName:String, constructor:Int, field:Int, reader:Null<IrFactReader>):Void {
		var kind = (constructor + 3) | (field + 3) << CONSTRUCTOR_BITS;
		if (reader == null)
			throw new InternalError('The inline enum helper $name is asked for outside a rewrite');
		reader.request(kind, Enum(SymbolTable.intern(enumName)), name);
	}

	/** The helpers asked for, by name, derived. */
	public function helpers():Array<IrFunction> {
		var names = [for (id in wanted.keys()) id.name()];
		std.Comparison.sort(names);
		var made:Array<IrFunction> = [];
		for (name in names) {
			var found = wanted.get(SymbolTable.intern(name));
			if (found != null) {
				var wish:{enumName:String, constructor:Int, field:Int} = found;
				made.push(derive(name, wish.enumName, () -> helper(name, wish.enumName, wish.constructor, wish.field)));
			}
		}
		return made;
	}

	/** The helper `name` of the enum `enumName`, which `make` makes from the enum's layout alone: derived in a session. */
	public function derive(name:String, enumName:String, make:() -> IrFunction):IrFunction {
		var known = stageMemos;
		return IrFunctionStages.derived(STAGE, name, this, IrFunctionStages.FROM_NAME, known,
			builder, reader -> {
				if (known != null)
					reader.read(LAYOUT, enumName);
				make();
			});
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function prepareParallel():Void
		lowering.prepareParallel();

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return stageMemos == null;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		if (stageMemos == null)
			lowering.prepareParallel();
	}

	override public function fact(kind:Int, key:String):Int {
		var known = stageMemos;
		if (known == null)
			return 0;
		return switch kind {
			case SELECTED: lowering.isSelected(key) ? 1 : 0;
			case VALUE, CONTRACT: lowering.declares(kind, key) ? 1 : 0;
			case LAYOUT:
				// An enum no longer selected has no layout: its readers read `SELECTED` first.
				if (!lowering.isSelected(key))
					return 0;
				var keyId = SymbolTable.intern(key);
				var id = layouts.get(keyId);
				if (id == null)
					layouts.set(keyId, id = known.stageFacts.intern(lowering.layoutText(key)));
				id;
			case STORAGE: known.stageFacts.intern(lowering.storageText(key));
			default: known.stageFacts.intern(lowering.callablePrint(key));
		};
	}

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

	/** Adds the enums the type `id` names to `named`, reading whether each is lowered; nothing for no type (-1). */
	function readEnums(id:Int, reader:IrFactReader, named:Array<String>):Void {
		if (id < 0)
			return;
		// A recording reader runs on the workers of a parallel run, which must not grow the shared cache: it adds to `named`
		// itself, as this is asked of every value and most types name no enum.
		if (reader.isRecording()) {
			var from = named.length;
			addEnums(IrTypeIds.type(id), named);
			for (index in from...named.length)
				reader.read(SELECTED, named[index]);
			return;
		}
		var names = id < enumNames.length ? enumNames[id] : null;
		if (names == null) {
			names = [];
			addEnums(IrTypeIds.type(id), names);
			while (enumNames.length <= id)
				enumNames.push(null);
			enumNames[id] = names;
		}
		for (name in names)
			if (named.indexOf(name) < 0) {
				named.push(name);
				reader.read(SELECTED, name);
			}
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody(), named:Null<Array<String>> = null;
		if (stageMemos != null) {
			var found:Array<String> = [];
			readEnums(body.result, reader, found);
			for (value in 0...body.valueLimit())
				readEnums(body.valueTypeId(IrValueId.of(value)), reader, found);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.TypeValue)
						readEnums(body.aux(row), reader, found);
					row = body.nextRow(row);
				}
			}
			named = found;
		}
		var result = lowering.lower(fn, body, stageMemos == null || reader.isRecording()
			? IrBodyBuilder.worker() : builder, reader, named == null ? null : reader);
		if (result != fn && named != null) {
			for (name in named)
				if (lowering.isSelected(name))
					reader.read(LAYOUT, name);
			reader.read(CALLABLE, fn.name);
		}
		scanNatives(result.encodedBody(), reader);
		return result;
	}

	/** The word access natives `body` calls: asked for through `reader` when given, else noted. */
	/** The word access natives `fn` calls: in a session, kept by the function with the store (`WORD_NATIVES`). */
	public function nativesOf(fn:IrFunction):std.collections.ReadonlyArray<String> {
		var session = stageMemos;
		return session == null ? nativesIn(fn) : WORD_NATIVES.of(session).made(fn, nativesIn);
	}

	static function nativesIn(fn:IrFunction):std.collections.ReadonlyArray<String> {
		var body = fn.encodedBody(), found:Array<String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (WORD_NATIVE_NAMES.indexOf(name) >= 0 && found.indexOf(name) < 0)
						found.push(name);
				}
				row = body.nextRow(row);
			}
		}
		return found;
	}

	public function scanNatives(body:IrBody, reader:Null<IrFactReader>):Void
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var index = natives.indexOf(body.symbol(row).name);
					if (index >= 0) {
						if (reader != null)
							reader.request(index, Void);
						else
							called.set(SymbolTable.intern(natives[index]), true);
					}
				}
				row = body.nextRow(row);
			}
		}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (name == null) {
			called.set(SymbolTable.intern(natives[kind]), true);
			return;
		}
		var enumName = switch type {
			case Enum(enumNameSym): var enumName = enumNameSym.name();
				enumName;
			default: throw new InternalError('The inline enum helper $name is asked for $type');
		};
		wanted.set(SymbolTable.intern(name), {
			enumName: enumName,
			constructor: (kind & ((1 << CONSTRUCTOR_BITS) - 1)) - 3,
			field: (kind >> CONSTRUCTOR_BITS) - 3
		});
	}

	override public function finishAppends():Bool
		return true;

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction>
		return [];
}
