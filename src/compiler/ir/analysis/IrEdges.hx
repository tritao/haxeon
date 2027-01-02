package compiler.ir.analysis;

import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/** What an edge says of its subject (`IrEdges`): a type for the kinds `IrEdges.namesType` accepts, else a name. */
enum abstract IrEdgeKind(Int) from Int to Int {
	/** The function calls it, a function or a native. */
	var Call = 0;

	/** It closes over it, with and without a receiver. */
	var StaticClosure = 1;

	var InstanceClosure = 2;

	/** It calls a native the target adds for one of its instructions, which names none. */
	var Use = 3;

	/** It constructs an instance of the class. */
	var Construct = 4;

	/** It calls a method through a class, or through an interface: a pair (`IrEdges.siteType`, `IrEdges.siteMethod`). */
	var ClassSite = 5;

	var InterfaceSite = 6;

	/** It has a value of the type that an instruction makes. */
	var Value = 7;

	/** It makes an enum of the type, or converts a value of it to or from `Dynamic`. */
	var Convert = 8;

	/** It names the type without making a value of it. */
	var Name = 9;

	/** It reads the static field. */
	var GlobalRead = 10;

	/** It reads or writes the static field. */
	var GlobalAccess = 11;

	/** A block of it ends unreachable, which a module lowers to a call of the fatal native. */
	var Fatal = 12;

	/** It throws a value whose class it does not tell, which the runtime may print (`IrEdges.addThrows`). */
	var Thrown = 13;
}

/**
 * What one function gives a reachability walk, read once from its body: its edges, each a kind and a subject in one number, and
 * each listed once. They depend on the function alone, and the walk resolves them against the program, so a session keeps them while
 * the function is the same (`IrWalkMemo`). Symbol and type ids are the process's: a store gets the names and the types (`write`).
 *
 * A session keeps one of these per function and stage that reads them, about a hundred thousand in the compiler's own, so the
 * edges are the list itself, with no object around it. What making a list takes besides is `IrEdgeReader`'s.
 */
abstract IrEdges(Array<Int>) {
	static inline final KIND_BITS = 4;
	static inline final KIND_MASK = (1 << KIND_BITS) - 1;

	/** Parts the class or interface from the method in a site's name. */
	static inline final SITE_SEPARATOR = SymbolTable.PAIR_SEPARATOR;

	/** The edges of a function that has none, shared. */
	@:processWide("an empty list of edges, only ever read")
	static final NONE = new IrEdges([]);

	public var length(get, never):Int;

	inline function get_length():Int
		return this.length;

	inline function new(list:Array<Int>)
		this = list;

	/** A reader to read functions into one after the other, for a walk that keeps no edges, or keeps copies (`copyOfTypes`). */
	public static function scratch():IrEdgeReader
		return new IrEdgeReader();

	/** Materializes an `IrEdges` list from a packed `IntColumn` slice. */
	public static function fromColumnSlice(source:IntColumn, start:Int, count:Int):IrEdges {
		if (count <= 0)
			return NONE;
		var out:Array<Int> = [];
		out.resize(count);
		for (i in 0...count)
			out[i] = source[start + i];
		return new IrEdges(out);
	}

	public inline function at(index:Int):Int
		return this[index];

	/** The list itself, for what reads all of it. */
	inline function listed():Array<Int>
		return this;

	/** The edge of `kind` to the symbol or type with id `subject`. */
	public static inline function edge(kind:IrEdgeKind, subject:Int):Int
		return (subject << KIND_BITS) | (kind:Int);

	public static inline function kindOf(edge:Int):IrEdgeKind
		return edge & KIND_MASK;

	/** The id of what `edge` goes to: a type's (`IrTypeIds`), a symbol's, or a site's name's. */
	public static inline function subject(edge:Int):Int
		return edge >>> KIND_BITS;

	/** The name `edge` goes to: for a site, of the class or interface and the method. */
	public static inline function nameOf(edge:Int):String
		return compiler.core.Symbol.SymbolId.fromInt(subject(edge)).name();

	/** The function, native, class or static field `edge` goes to. */
	public static inline function symbolOf(edge:Int):IrSymbol
		return IrSymbol.ofSymbol(compiler.core.Symbol.SymbolId.fromInt(subject(edge)));

	/** The class or interface through which the site `edge` calls... */
	public static function siteType(edge:Int):String {
		var name = nameOf(edge);
		return name.slice(name.startIndex(), name.find(SITE_SEPARATOR));
	}

	/** ...and the method it calls. */
	public static function siteMethod(edge:Int):String {
		var name = nameOf(edge);
		var separator = name.find(SITE_SEPARATOR);
		return separator == null ? name : name.slice(name.indexAfter(separator));
	}

	/** The edge of a call of `method` through the class or interface `typeName`. */
	public static function site(typeName:String, method:String, isInterface:Bool):Int
		return edge(isInterface ? InterfaceSite : ClassSite,
			SymbolTable.internPair(SymbolTable.intern(typeName), SymbolTable.intern(method)).toInt());

	/** `site` of a class or interface and a method that are symbols already. */
	public static inline function siteOf(type:SymbolId, method:SymbolId, isInterface:Bool):Int
		return edge(isInterface ? InterfaceSite : ClassSite, SymbolTable.internPair(type, method).toInt());

	/** Whether `edge` goes to a function or native by name: a call or a closure. */
	public static inline function references(edge:Int):Bool
		return (kindOf(edge):Int) <= (InstanceClosure:Int);

	static inline function namesType(kind:IrEdgeKind):Bool
		return kind == Value || kind == Convert || kind == Name;

	public inline function gives(edge:Int):Bool
		return this.contains(edge);

	/** Whether the function calls or closes over any function or native. */
	public function referencesAny():Bool {
		for (edge in this)
			if (references(edge))
				return true;
		return false;
	}

	/** What the type-aware walk follows of `fn` (`IrTypeAwareWalk`), read into `into` or a list of its own. */
	public static function ofTypes(fn:IrFunction, ?into:IrEdgeReader):IrEdges {
		var edges = emptied(into), body = fn.encodedBody();
		eachRow(body, (row, opcode) -> {
			var output = body.output(row);
			if (output.exists()) {
				var type = body.valueTypeId(output);
				if (type >= IrTypeIds.SIMPLE_COUNT && IrTypeIds.type(type).match(Obj(_)))
					edges.add(Value, type);
			}
			switch opcode {
				case IrOpcode.NewObject:
					edges.add(Construct, body.symbol(row).id);
				case IrOpcode.TypeDescriptor:
					edges.add(Construct, SymbolTable.intern(StdlibNames.TYPE_DESCRIPTOR).toInt());
				case IrOpcode.MakeEnum:
					edges.add(Convert, IrTypeIds.id(Enum(body.symbol(row).symbolId())));
				case IrOpcode.ToDyn:
					edges.add(Convert, body.valueTypeId(body.operand(row, 0)));
				case IrOpcode.SafeCast:
					edges.add(Convert, body.valueTypeId(output));
				// What `IrStructureAccess` expands it to after the walk: the object to `Dynamic` and the by-name reader or writer for
				// any other object, which casts the field's value from `Dynamic` or boxes it, and a split field's helper.
				case IrOpcode.StructureGet, IrOpcode.StructureSet:
					edges.addStructureHelpers(body, row);
					edges.add(Convert, body.valueTypeId(body.operand(row, 0)));
					edges.add(Convert,
						body.valueTypeId(opcode == IrOpcode.StructureGet ? output : body.operand(row, 1)));
				case IrOpcode.FieldGet:
					if (body.valueType(body.operand(row, 0)).match(Dyn))
						edges.add(Call, IrSymbol.of("__reflect_field").id);
				case IrOpcode.FieldSet:
					if (body.valueType(body.operand(row, 0)).match(Dyn))
						edges.add(Call, IrSymbol.of("__reflect_set_field").id);
				case IrOpcode.GlobalGet:
					edges.add(GlobalRead, body.symbol(row).id);
				case IrOpcode.MethodCall:
					edges.addSite(body, row);
				default:
					edges.addReference(body, row, opcode);
			}
		});
		edges.addThrows(body);
		return finished(edges, into);
	}

	/** `ofTypes`, read into `scratch` and copied from it, so that making the list leaves no garbage: for many functions' edges kept. */
	public static function copyOfTypes(fn:IrFunction, scratch:IrEdgeReader):IrEdges {
		var list = ofTypes(fn, scratch).listed();
		return list.length == 0 ? NONE : new IrEdges(list.copy());
	}

	/**
	 * What a walk follows that reaches a method once a class it is called through has instances (`IrReachabilityWalk`), read into
	 * `into` or a list of its own.
	 */
	public static function ofDispatch(body:IrBody, ?into:IrEdgeReader):IrEdges {
		var edges = emptied(into);
		eachRow(body, (row, opcode) -> edges.addDispatchRow(body, row, opcode));
		edges.addThrows(body);
		return finished(edges, into);
	}

	/** `ofDispatch`, read into `scratch` and copied from it (`copyOfTypes`). */
	public static function copyOfDispatch(body:IrBody, scratch:IrEdgeReader):IrEdges {
		var list = ofDispatch(body, scratch).listed();
		return list.length == 0 ? NONE : new IrEdges(list.copy());
	}

	/**
	 * What a walk follows that keeps the methods of each class a function has a value of, and what the tables of the module it
	 * leaves are trimmed by (`IrReachability.trimTables`), read into `into` or a list of its own.
	 */
	public static function ofModule(fn:IrFunction, ?into:IrEdgeReader):IrEdges {
		var edges = emptied(into), body = fn.encodedBody();
		eachRow(body, (row, opcode) -> {
			var output = body.output(row);
			if (output.exists())
				edges.add(Value, body.valueTypeId(output));
			switch opcode {
				// A call through a class gives no edge: the walk keeps the methods with the class.
				case IrOpcode.MethodCall:
				case IrOpcode.TypeValue:
					edges.add(Name, IrTypeIds.id(body.typeOperand(row)));
				case IrOpcode.GlobalGet, IrOpcode.GlobalSet:
					edges.add(GlobalAccess, body.symbol(row).id);
				case IrOpcode.TypeDescriptor:
					edges.add(GlobalAccess,
						SymbolTable.intern(IrTypeDescriptors.global(body.symbol(row).name)).toInt());
				case IrOpcode.StructureGet, IrOpcode.StructureSet:
					// It tests its object against the structure's record, which a `Dynamic` alone may have reached.
					switch body.valueType(body.operand(row, 0)) {
						case Structure(shape): edges.add(Name, IrTypeIds.id(Obj(shape)));
						default:
					}
					edges.addDispatchRow(body, row, opcode);
				default:
					edges.addDispatchRow(body, row, opcode);
			}
		});
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator >= 0 && body.opcode(terminator) == IrOpcode.Unreachable)
				edges.add(Fatal, 0);
		}
		return finished(edges, into);
	}

	/** Visits the rows of `body` but the terminators, which go to no function. */
	static inline function eachRow(body:IrBody, visit:(Int, IrOpcode) -> Void):Void
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				visit(row, body.opcode(row));
				row = body.nextRow(row);
			}
		}

	static inline function emptied(into:Null<IrEdgeReader>):IrEdgeReader {
		if (into == null)
			return new IrEdgeReader();
		into.empty();
		return into;
	}

	/** The list a reader read: a reader of one's own leaves it to stand alone, one passed in lends it until its next read. */
	static inline function finished(reader:IrEdgeReader, into:Null<IrEdgeReader>):IrEdges
		return into == null && reader.list.length == 0 ? NONE : new IrEdges(reader.list);

	/** Whether two functions give a walk the same edges, in the same order. */
	public static function same(left:IrEdges, right:IrEdges):Bool
		return left.listed() == right.listed() || IrTypeIds.sameList(left.listed(), right.listed());

	/** Writes `edges` to a store, types through the segment's identities (`IrFunctionTable.typeIndex`), so a restart reads no body. */
	public static function write(edges:IrEdges, table:IrFunctionTable, output:QueryStoreWriter):Void {
		output.int(edges.length);
		for (edge in edges.listed()) {
			var kind = kindOf(edge);
			output.int(kind);
			if (namesType(kind))
				output.int(table.typeIndex(IrTypeIds.type(subject(edge))));
			else
				output.text(nameOf(edge));
		}
	}

	public static function read(table:IrFunctionTable, input:QueryStoreReader):IrEdges {
		var edges:Array<Int> = [];
		for (_ in 0...input.count()) {
			var kind:IrEdgeKind = input.int();
			if ((kind:Int) < 0 || (kind:Int) > (Thrown:Int))
				throw new InternalError("invalid walk edge in query store");
			edges.push(edge(kind,
				namesType(kind)
				? IrTypeIds.id(table.typeAt(input.int())) : SymbolTable.intern(input.text()).toInt()));
		}
		return edges.length == 0 ? NONE : new IrEdges(edges);
	}
}

/** What reading a function's edges takes besides the list itself (`IrEdges`), used again for the next function when kept. */
class IrEdgeReader {
	/** Past this many edges a repeat is found by a map, not by looking through the list. */
	static inline final SCANNED = 32;

	/** The method the runtime makes a value's text with: a class's `toString()`, under HashLink's name for it. */
	static inline final STRING_METHOD = "__string";

	public final list:Array<Int> = [];

	/** The edges of a long list, so that each is listed once (`add`). */
	var seen:Null<Map<Int, Bool>> = null;

	/** The sites found so far, as pairs of the receiver's type id and the method's symbol id, so each is named once (`addSite`). */
	var sites:Null<Array<Int>> = null;

	public function new() {}

	/** Forgets the last function's edges, keeping the arrays. */
	public function empty():Void {
		list.resize(0);
		seen = null;
		var known = sites;
		if (known != null)
			known.resize(0);
	}

	public function addDispatchRow(body:IrBody, row:Int, opcode:IrOpcode):Void
		switch opcode {
			case IrOpcode.NewObject:
				add(Construct, body.symbol(row).id);
			// Dynamic and structure iterators read through the Array<Dynamic> element reader, as Wasm reads shared references.
			case IrOpcode.IteratorNext:
				if (body.valueType(body.output(row)).match(Dyn | SharedRef | Structure(_)))
					add(Use, IrSymbol.of("__array_get_any").id);
			case IrOpcode.ToDyn:
				addClosureEnumHelpers(body.valueType(body.operand(row, 0)));
			case IrOpcode.SafeCast:
				if (body.valueType(body.operand(row, 0)).match(Dyn))
					addClosureEnumHelpers(body.valueType(body.output(row)));
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				addStructureHelpers(body, row);
			case IrOpcode.MethodCall:
				addSite(body, row);
			default:
				addReference(body, row, opcode);
		}

	/**
	 * What nothing catches the runtime prints, for a program or for the host that called a live module: a throw is a call of
	 * `toString` through the class of the value. A value thrown again is one thrown before.
	 */
	public function addThrows(body:IrBody):Void
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator < 0 || body.opcode(terminator) != IrOpcode.Throw)
				continue;
			var boxed = body.definingRow(body.operand(terminator, 0));
			if (boxed < 0 || body.opcode(boxed) != IrOpcode.ToDyn) {
				add(Thrown, 0);
				continue;
			}
			switch body.valueType(body.operand(boxed, 0)) {
				case Obj(name):
					addEdge(IrEdges.site(name.name(), STRING_METHOD, false));
				case Dyn, Virtual(_):
					add(Thrown, 0);
				default:
			}
		}

	public inline function addReference(body:IrBody, row:Int, opcode:IrOpcode):Void
		switch opcode {
			case IrOpcode.Call:
				add(Call, body.symbol(row).id);
			case IrOpcode.StaticClosure:
				add(StaticClosure, body.symbol(row).id);
			case IrOpcode.InstanceClosure:
				add(InstanceClosure, body.symbol(row).id);
			default:
		}

	/** A structure access reads any other object by name, and a split field through its helper. */
	public function addStructureHelpers(body:IrBody, row:Int):Void
		IrStructureAccess.eachRequiredHelper(body, row, name -> add(Call, IrSymbol.of(name).id));

	/**
	 * A closure that crosses a Dynamic boundary (`ToDyn` of one, `SafeCast` of Dynamic to one) with an enum stored inline in its
	 * signature is adapted after this walk (`WasmScalarClosureEscapes`), and the adapter boxes and unboxes that enum: an
	 * edge to each of those helpers, for every such enum of `type`.
	 */
	function addClosureEnumHelpers(type:IrType):Void
		switch type {
			case Function(arguments, result), Nullable(Function(arguments, result)):
				for (argument in arguments)
					addEnumHelpers(argument);
				addEnumHelpers(result);
			default:
		}

	function addEnumHelpers(type:IrType):Void {
		var storage = switch type {
			case Obj(name), Nullable(Obj(name)): IrInlineEnumLayout.enumOfStorage(name.name());
			default: null;
		};
		if (storage != null) {
			add(Call, IrSymbol.of(IrInlineEnumEscapes.boxName(storage)).id);
			add(Call, IrSymbol.of(IrInlineEnumEscapes.unboxName(storage)).id);
		}
	}

	public function addSite(body:IrBody, row:Int):Void {
		var receiver = body.operand(row, 0), type = body.valueTypeId(receiver), method = body.symbol(row);
		var known = sites;
		if (known == null)
			sites = known = [];
		var index = 0;
		while (index < known.length) {
			if (known[index] == type && known[index + 1] == method.id)
				return;
			index += 2;
		}
		// A long list is not looked through for each call: what it would find, `add` does.
		if (known.length < 2 * SCANNED) {
			known.push(type);
			known.push(method.id);
		}
		switch IrTypeIds.type(type) {
			case Obj(name):
				addEdge(IrEdges.siteOf(name, SymbolId.fromInt(method.id), false));
			case Virtual(name):
				addEdge(IrEdges.siteOf(name, SymbolId.fromInt(method.id), true));
			default:
		}
	}

	public inline function add(kind:IrEdgeKind, subject:Int):Void
		addEdge(IrEdges.edge(kind, subject));

	public function addEdge(edge:Int):Void {
		var known = seen;
		if (known == null) {
			if (list.indexOf(edge) >= 0)
				return;
			list.push(edge);
			if (list.length > SCANNED)
				seen = [for (found in list) found => true];
			return;
		}
		if (known.exists(edge))
			return;
		known.set(edge, true);
		list.push(edge);
	}
}

/**
 * The edges a walk followed, each with the function that gave it first. Every function a walk follows is reached through edges other
 * functions gave before it was, or through a root, so while the first givers give their edges, all the walk found is found again.
 */
class IrEdgeGivers {
	/** Two per slot, a power of two of slots, two thirds of them taken at most: an edge, and its giver's key plus one or 0 for none. */
	var slots = new IntColumn();

	var count = 0;

	public function new()
		slots.resize(32);

	/** Where the slot is that holds `edge`, or the free one it goes in. */
	function slotOf(edge:Int):Int {
		var mask = slots.length - 1, mixed = edge * -1640531535, at = ((mixed ^ (mixed >>> 15)) << 1) & mask;
		while (slots[at + 1] != 0 && slots[at] != edge)
			at = at + 2 & mask;
		return at;
	}

	function widen():Void {
		var held = slots, wider = new IntColumn();
		wider.reserve(held.length * 2);
		wider.resize(held.length * 2);
		slots = wider;
		var at = 0;
		while (at < held.length) {
			if (held[at + 1] != 0) {
				var to = slotOf(held[at]);
				wider[to] = held[at];
				wider[to + 1] = held[at + 1];
			}
			at += 2;
		}
		held.release();
	}

	/** Moves the edges out of the heap when a waiting server does so (`compiler.core.ColdArena`). */
	public function keepCold():Void
		slots.keepCold();

	/** Notes that the function with the key `giver` gives `edge`; whether none gave it before, so the walk has it to follow. */
	public function take(edge:Int, giver:Int):Bool {
		if (giver < 0)
			throw new InternalError('A function cannot have the key $giver');
		var at = slotOf(edge);
		if (slots[at + 1] != 0)
			return false;
		if ((count + 1) * 3 > slots.length) {
			widen();
			at = slotOf(edge);
		}
		slots[at] = edge;
		slots[at + 1] = giver + 1;
		count++;
		return true;
	}

	public inline function has(edge:Int):Bool
		return slots[slotOf(edge) + 1] != 0;

	/**
	 * Whether the walk finds the same when the function with the key `giver`, which it followed, gives `now` in place of `before`:
	 * it gives no edge the walk did not follow, and still gives each one it gave first.
	 */
	public function hold(giver:Int, before:IrEdges, now:IrEdges):Bool {
		// An edit leaves most edges of a function as they were: only those between the first and the last it changed are looked up.
		var shorter = before.length < now.length ? before.length : now.length, start = 0, end = 0;
		while (start < shorter && before.at(start) == now.at(start))
			start++;
		while (end < shorter - start && before.at(before.length - 1 - end) == now.at(now.length - 1 - end))
			end++;
		for (index in start...now.length - end)
			if (!has(now.at(index)))
				return false;
		return keeps(giver, before, now);
	}

	/** Whether the function with the key `giver` still gives, in `now`, each edge it gave first in `before`. */
	public function keeps(giver:Int, before:IrEdges, now:IrEdges):Bool {
		for (index in 0...before.length) {
			var edge = before.at(index);
			if (slots[slotOf(edge) + 1] == giver + 1 && !now.gives(edge))
				return false;
		}
		return true;
	}
}
