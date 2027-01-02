package compiler.backend.wasm.lower;
import compiler.core.Maps;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;

import compiler.backend.wasm.WasmFunctionMemo;
import compiler.backend.wasm.WasmValueLayout;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.PhiEdges;
import compiler.ir.passes.scalars.IrScalarReplacement;

private typedef FlattenedPlace = {
	final owner:IrValueId;
	final path:Array<String>;
	final typeName:String;
}

private typedef PlaceMethod = {
	final name:String;
	final original:String;
	final owner:String;
	final path:Array<String>;
	final typeName:String;
}

/** Rewrites value field places to physical leaf accesses before Wasm type planning. */
class WasmFlattenValueFields {
	final program:IrProgram;
	var declarations:Null<SymbolMap<IrObject>> = null;
	var values:Null<WasmValueLayout> = null;
	var objects:Null<IrObjectTable> = null;
	var originals:Null<SymbolMap<IrFunction>> = null;
	final methods:Array<PlaceMethod> = [];
	final requested:Map<String, Bool> = [];
	final throwsReceiver:(String) -> Bool;

	/** How many times a rewritten row asked for a place method: a function that asks is rewritten in every build. */
	var placeRequests = 0;

	public function new(program:IrProgram, ?throwsReceiver:(String) -> Bool, ?knownValues:WasmValueLayout) {
		this.program = program;
		this.throwsReceiver = throwsReceiver == null ? _ -> false : throwsReceiver;
		if (knownValues != null) {
			values = knownValues;
			declarations = knownValues.objectMap();
			objects = knownValues.objectTable();
		}
	}

	function ensureTables():Void {
		if (values == null) {
			var layout = new WasmValueLayout(program);
			values = layout;
			declarations = layout.objectMap();
			objects = layout.objectTable();
		}
	}

	function ensureOriginals():SymbolMap<IrFunction> {
		var origs = originals;
		if (origs == null) {
			origs = new SymbolMap<IrFunction>();
			for (fn in program.functions)
				origs.set(fn.symbol.symbolId(), fn);
			originals = origs;
		}
		return origs;
	}

	inline function requireValues():WasmValueLayout {
		var v = values;
		if (v == null) {
			ensureTables();
			v = values;
		}
		if (v == null)
			throw new InternalError("Missing WasmValueLayout");
		return v;
	}

	inline function requireObjects():IrObjectTable {
		var o = objects;
		if (o == null) {
			ensureTables();
			o = objects;
		}
		if (o == null)
			throw new InternalError("Missing IrObjectTable");
		return o;
	}

	inline function declarationOf(name:String):Null<IrObject> {
		ensureTables();
		var decls = declarations;
		var id = SymbolTable.known(name);
		return decls == null || id.isNone() ? null : decls.get(id);
	}

	/**
	 * With memos, a function the last build flattened under the same declarations is taken from them, unless it calls a place
	 * method, which this build has to make.
	 */
	public function rewrite(?replacements:WasmFunctionMemo, ?flattenings:WasmFunctionMemo):IrProgram {
		var functions:Array<IrFunction> = [],
			replaced = new SymbolMap<IrFunction>(),
			scratch:Null<compiler.ir.IrPassScratch> = null,
			builder:Null<IrBodyBuilder> = null,
			edges:Null<PhiEdges> = null;
		for (original in program.functions) {
			var fn = replacements?.find(original);
			if (fn == null) {
				if (scratch == null)
					scratch = new compiler.ir.IrPassScratch();
				fn = replace(original, scratch, replacements);
			}
			replaced.set(original.symbol.symbolId(), fn);
			var flat = flattenings?.find(fn);
			if (flat == null) {
				if (builder == null)
					builder = new IrBodyBuilder();
				if (edges == null)
					edges = new PhiEdges();
				flat = flatten(fn, edges, builder, flattenings);
			}
			functions.push(flat);
		}
		// A place method is the method as scalar replacement left it, its receiver an owner and a path in the owner.
		var methodIndex = 0;
		while (methodIndex < methods.length) {
			if (builder == null)
				builder = new IrBodyBuilder();
			if (edges == null)
				edges = new PhiEdges();
			var method = methods[methodIndex++],
				origId = SymbolTable.known(method.original),
				original = origId.isNone() ? null : replaced.get(origId);
			if (original == null || original.arguments.length == 0)
				throw new InternalError('Missing Wasm GC place method "${method.original}"');
			var source = original.encodedBody(),
				body = source.thawAs(method.name, GeneratedHelper, source.result, original.inlineHint, Reachable,
					builder),
				receiver = body.argument(0),
				owner = body.newValue("$wasm-gc-place-owner", body.typeId(Obj(SymbolTable.intern(method.owner))));
			body.setArguments([owner].concat([for (index in 1...body.argumentCount()) body.argument(index)]));
			while (body.bindingCount() > 0)
				body.removeBinding(body.bindingCount() - 1);
			var place:FlattenedPlace = {owner: owner, path: method.path, typeName: method.typeName};
			functions.push(rewriteFunction(null, body, {id: receiver, place: place}, edges, builder));
		}
		if (edges != null)
			edges.release();
		var result = new IrProgram(program.entryPoint);
		result.natives = program.natives;
		result.cNatives = program.cNatives;
		result.functions = functions;
		result.objects = program.objects;
		result.interfaces = program.interfaces;
		result.enums = program.enums;
		result.staticFields = program.staticFields;
		result.keepFacts(program);
		return result;
	}

	function replace(original:IrFunction, scratch:compiler.ir.IrPassScratch,
			memo:Null<WasmFunctionMemo>):IrFunction {
		var fn = throwsReceiver(original.name) ? original : IrScalarReplacement.rewriteBody(original, requireObjects(),
			scratch, true);
		return memo == null ? fn : memo.keep(original, fn);
	}

	function flatten(fn:IrFunction, edges:PhiEdges, builder:IrBodyBuilder, memo:Null<WasmFunctionMemo>):IrFunction {
		var requestsBefore = placeRequests, flat = rewriteFunction(fn, fn.encodedBody(), null, edges, builder);
		return memo == null || placeRequests != requestsBefore ? flat : memo.keep(fn, flat);
	}

	public function retainOriginals(reachable:compiler.core.Symbol.SymbolMap<Bool>, roots:Array<String>):Bool {
		var added = false;
		for (method in methods)
			if (reachable.exists(compiler.core.Symbol.SymbolTable.intern(method.name))
				&& roots.indexOf(method.original) < 0) {
				roots.push(method.original);
				added = true;
			}
		return added;
	}

	/**
	 * `source` with its value places flattened, as a function: `fn` itself when it is `fn`'s body and nothing changes. `source` is
	 * read, never edited, unless it is a clone of this pass's own (`fn` null).
	 */
	function rewriteFunction(fn:Null<IrFunction>, source:IrBody, seed:Null<{id:IrValueId, place:FlattenedPlace}>,
			edges:PhiEdges, builder:IrBodyBuilder):IrFunction {
		// Materializing a phi input may dereference its holder, so do it only on the selected edge.
		var split = edges.splitBody(source, builder);
		var aliases:Map<Int, FlattenedPlace> = [],
			fresh:Map<Int, Bool> = [],
			changed = true;
		if (seed != null)
			aliases.set(seed.id, seed.place);
		while (changed) {
			changed = false;
			for (row in split.rows()) {
				var out:Int = split.output(row);
				switch split.opcode(row) {
					case IrOpcode.NewObject, IrOpcode.ValueInit:
						fresh.set(out, true);
					case IrOpcode.FieldGet if (requireValues().isValue(split.valueType(split.output(row)))
						&& !aliases.exists(out)):
						var name = switch split.valueType(split.output(row)) {
							case Obj(valueSym): var value = valueSym.name();
								value;
							default: throw new InternalError("Invalid value projection");
						};
						var owner = split.operand(row, 0), field = split.symbol(row).name, parent = aliases.get(owner);
						aliases.set(out, parent == null ? {
							owner: owner, path: [field], typeName: name
						} : {
							owner: parent.owner,
							path: parent.path.concat([field]),
							typeName: name
						});
						changed = true;
					default:
				}
			}
		}
		if (Maps.isEmpty(aliases) && !writesValueField(split))
			return fn != null && split == source ? fn : IrFunction.ofOwnedBody(split);
		var body = split == source && fn != null ? IrBodyEdit.acquireBody(split, builder, false, true) : split,
			cursor = new IrBodyCursor(body),
			limit = body.rowLimit();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				// The rows this pass makes (materializations on an edge) are not rewritten again.
				if (row < limit)
					rewriteRow(body, block, row, aliases, fresh, cursor);
				row = next;
			}
		}
		// A binding of a place names no value any more: its leaves live in the owner.
		var binding = body.bindingCount();
		while (binding-- > 0)
			if (aliases.exists(body.bindingValue(binding)))
				body.removeBinding(binding);
		return IrFunction.ofOwnedBody(body);
	}

	/** Whether `body` writes a whole value into a field, which becomes a write of each of its leaves. */
	function writesValueField(body:IrBody):Bool {
		var layout = requireValues();
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.FieldSet) {
				var declared = findField(body.valueType(body.operand(row, 0)), body.symbol(row).name);
				if (declared != null && layout.isValue(declared.type))
					return true;
			}
		return false;
	}

	function rewriteRow(body:IrBody, block:Int, row:Int, aliases:Map<Int, FlattenedPlace>, fresh:Map<Int, Bool>,
			cursor:IrBodyCursor):Void {
		cursor.at(block, row);
		var opcode = body.opcode(row), out:Int = body.output(row);
		switch opcode {
			case IrOpcode.Phi:
				// An input that is a place is copied at the end of the block it comes from.
				for (index in 0...body.operandCount(row)) {
					var input = body.operand(row, index);
					if (!aliases.exists(input))
						continue;
					var from = body.blockIndex(body.auxInt(row, index));
					cursor.atPosition(from, body.terminatorRow(from), body.position(row));
					body.setOperand(row, index, materialize(cursor, input, aliases));
				}
			case IrOpcode.FieldGet if (aliases.exists(out)):
				// Preserve the original null access point even when the field projection itself has no scalar load.
				var object:Int = body.operand(row, 0);
				if (!fresh.exists(object) && !aliases.exists(object))
					cursor.emit(IrOpcode.FieldGet, cursor.value("$wasm-gc-holder-check", I32),
						IrSymbol.of(IrSymbol.CHECK_FIELD).id, [body.operand(row, 0)]);
				body.removeRow(block, row);
			case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))):
				var place = placeOf(aliases, body.operand(row, 0));
				body.setOperand(row, 0, place.owner);
				body.setAux(row,
					IrSymbol.of(physical(body.valueType(place.owner), place.path.concat([body.symbol(row).name]))).id);
			case IrOpcode.FieldSet:
				var object = body.operand(row, 0),
					field = body.symbol(row).name,
					value = body.operand(row, 1),
					target = aliases.get(object),
					owner = target == null ? object : target.owner,
					path = target == null ? [field] : target.path.concat([field]),
					source = aliases.get(value),
					declared = findField(target == null
						? body.valueType(object) : Obj(SymbolTable.intern(target.typeName)), field);
				if (declared != null && requireValues().isValue(declared.type)) {
					if (!fresh.exists(owner))
						cursor.emit(IrOpcode.FieldGet, cursor.value("$wasm-gc-holder-check", I32),
							IrSymbol.of(IrSymbol.CHECK_FIELD).id, [owner]);
					var snapshot:Array<{field:String, value:IrValueId}> = [];
					for (slot in requireValues().leaves(declared.type)) {
						var loaded = cursor.value("$wasm-gc-copy-field", slot.type),
							sourceOwner = source == null ? value : source.owner,
							sourcePath = source == null ? slot.path : source.path.concat(slot.path);
						cursor.emit(IrOpcode.FieldGet, loaded,
							IrSymbol.of(physical(body.valueType(sourceOwner), sourcePath)).id, [sourceOwner]);
						snapshot.push({field: physical(body.valueType(owner), path.concat(slot.path)), value: loaded});
					}
					for (entry in snapshot)
						cursor.emit(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(entry.field).id, [
							owner,
							entry.value
						]);
					body.removeRow(block, row);
				} else {
					var actual = materialize(cursor, value, aliases);
					if (target != null) {
						body.setOperand(row, 0, owner);
						body.setAux(row, IrSymbol.of(physical(body.valueType(owner), path)).id);
					}
					if ((actual:Int) != (value:Int))
						body.setOperand(row, 1, actual);
				}
			case IrOpcode.MethodCall if (aliases.exists(body.operand(row, 0))):
				var place = placeOf(aliases, body.operand(row, 0)),
					method = body.symbol(row).name,
					target = methodName(place.typeName, method);
				if (target == null)
					throw new InternalError('Missing Wasm GC method "${place.typeName}.$method"');
				var arguments:Array<IrValueId> = [place.owner];
				for (index in 1...body.operandCount(row))
					arguments.push(materialize(cursor, body.operand(row, index), aliases));
				cursor.emit(IrOpcode.Call, body.output(row), IrSymbol.of(requestMethod(body, place, target)).id,
					arguments);
				body.removeRow(block, row);
			case IrOpcode.NullCheck if (aliases.exists(body.operand(row, 0))):
				// A struct is never null, and its holder is checked where the place is read: a copy would be made only to test it.
				body.removeRow(block, row);
			case IrOpcode.Call
				if (body.operandCount(row) > 0
				&& aliases.exists(body.operand(row, 0))
				&& isPlaceMethod(body.symbol(row).name)):
				var place = placeOf(aliases, body.operand(row, 0));
				var arguments:Array<IrValueId> = [place.owner];
				for (index in 1...body.operandCount(row))
					arguments.push(materialize(cursor, body.operand(row, index), aliases));
				cursor.emit(IrOpcode.Call, body.output(row),
					IrSymbol.of(requestMethod(body, place, body.symbol(row).name)).id, arguments);
				body.removeRow(block, row);
			case IrOpcode.InstanceClosure if (aliases.exists(body.operand(row, 0))):
				var place = placeOf(aliases, body.operand(row, 0)), name = body.symbol(row).name;
				if (isPlaceMethod(name)) {
					body.setAux(row, IrSymbol.of(requestMethod(body, place, name)).id);
					body.setOperand(row, 0, place.owner);
				} else
					body.setOperand(row, 0, materialize(cursor, body.operand(row, 0), aliases));
			default:
				// Each place an operand names is copied once, before the row, and read from the copy.
				var substitutions:Map<Int, IrValueId> = [];
				for (index in 0...body.operandCount(row)) {
					var input:Int = body.operand(row, index);
					if (!aliases.exists(input))
						continue;
					var actual = substitutions.get(input);
					if (actual == null) {
						actual = materialize(cursor, body.operand(row, index), aliases);
						substitutions.set(input, actual);
					}
					body.setOperand(row, index, actual);
				}
		}
	}

	/** The place `value` is, which the row's case knows it is. */
	static function placeOf(aliases:Map<Int, FlattenedPlace>, value:IrValueId):FlattenedPlace {
		var place = aliases.get(value);
		if (place == null)
			throw new InternalError('Wasm GC value $value is not a place');
		return place;
	}

	/** Materialize only at a reference-based boundary, after taking a snapshot of every field. */
	function materialize(cursor:IrBodyCursor, value:IrValueId, aliases:Map<Int, FlattenedPlace>):IrValueId {
		var place = aliases.get(value);
		if (place == null)
			return value;
		var body = cursor.body, type = body.valueType(value), copy = cursor.value("$wasm-gc-place-copy", type);
		cursor.emit(IrOpcode.ValueInit, copy, 0, []);
		for (slot in requireValues().leaves(type)) {
			var leaf = cursor.value("$wasm-gc-place-leaf", slot.type);
			cursor.emit(IrOpcode.FieldGet, leaf,
				IrSymbol.of(physical(body.valueType(place.owner), place.path.concat(slot.path))).id, [place.owner]);
			cursor.emit(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(physical(type, slot.path)).id, [copy, leaf]);
		}
		return copy;
	}

	function requestMethod(body:IrBody, place:FlattenedPlace, original:String):String {
		var owner = valueName(body.valueType(place.owner)),
			name = "$wasm-gc-place:" + owner.byteLength() + ":" + owner;
		for (part in place.path)
			name += ":" + part.byteLength() + ":" + part;
		name += ":method:" + original.byteLength() + ":" + original;
		placeRequests++;
		if (!requested.exists(name)) {
			requested.set(name, true);
			methods.push({
				name: name,
				original: original,
				owner: owner,
				path: place.path.copy(),
				typeName: place.typeName
			});
		}
		return name;
	}

	function methodName(owner:String, name:String):Null<String> {
		var current:Null<String> = owner;
		while (current != null) {
			var object = declarationOf(current);
			if (object == null)
				return null;
			for (method in object.methods)
				if (method.name == name)
					return method.functionName.name;
			current = object.base;
		}
		return null;
	}

	/**
	 * Whether the function `name` is a value's method, which works on its receiver's place: every function that takes the value's
	 * `this`. The class's table names one function for a method, not the copies of it with defaults filled or nullable values split.
	 */
	function isPlaceMethod(name:String):Bool {
		var origs = ensureOriginals(), id = SymbolTable.known(name), fn = id.isNone() ? null : origs.get(id);
		return fn != null && fn.arguments.length > 0 && fn.arguments[0].name == "this"
			&& requireValues().isValue(fn.arguments[0].type);
	}

	static function valueName(type:IrType):String
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError('Expected an object type, got $type');
		};

	/** Translate a logical field path to its one physical GC field. */
	function physical(type:IrType, path:Array<String>):String {
		if (path.length == 0)
			throw new InternalError("Empty Wasm GC field path");
		if (path.length == 1)
			return path[0];
		var field = findField(type, path[0]), layout = requireValues();
		if (field == null || !layout.isValue(IrTypeTools.valueType(field.type)))
			throw new InternalError('Invalid Wasm GC field path ${path.join(".")}');
		for (slot in layout.leaves(IrTypeTools.valueType(field.type))) {
			if (slot.path.length != path.length - 1)
				continue;
			var matches = true;
			for (index in 0...slot.path.length)
				if (slot.path[index] != path[index + 1])
					matches = false;
			if (matches)
				return WasmValueLayout.fieldName(path[0], slot);
		}
		throw new InternalError('Missing Wasm GC leaf ${path.join(".")}');
	}

	function findField(type:IrType, field:String):Null<IrObjectField> {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		while (name != null) {
			var object = declarationOf(name);
			if (object == null)
				return null;
			for (candidate in object.fields)
				if (candidate.name == field)
					return candidate;
			name = object.base;
		}
		return null;
	}
}
