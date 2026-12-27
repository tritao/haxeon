import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.semantic.AliasTable;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationTable;
import compiler.types.DeclarationIndex.DeclarationId;

class SymbolTableMain {
	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw 'FAIL: $message';
	}

	static function testNoneAndBasics():Void {
		assert(SymbolId.NONE.toInt() == 0, "SymbolId.NONE must have underlying int 0");
		assert(SymbolId.NONE.isNone(), "SymbolId.NONE.isNone() must be true");
		assert(SymbolId.NONE.name() == "", "SymbolId.NONE.name() must be empty string");
		assert(SymbolTable.nameOf(SymbolId.NONE) == "", "SymbolTable.nameOf(NONE) must be empty string");
		assert(SymbolId.NONE.toString() == "", "SymbolId.NONE.toString() must be empty string");

		var empty = SymbolTable.intern("");
		assert(empty == SymbolId.NONE, "intern(\"\") must return SymbolId.NONE");
		assert(empty.eq(SymbolId.NONE), "intern(\"\").eq(NONE) must be true");
		assert(SymbolTable.known("") == SymbolId.NONE, "known(\"\") must return SymbolId.NONE");

		var beforeCount = SymbolTable.count();
		assert(SymbolTable.known("__never_interned_symbol__").isNone(), "known() on unknown name must return NONE");
		assert(SymbolTable.count() == beforeCount, "known() must not intern unknown names");

		var foo1 = SymbolTable.intern("foo");
		var foo2 = SymbolTable.intern("foo");
		var bar = SymbolTable.intern("bar");
		assert(!foo1.isNone(), "non-empty interned symbol must not be NONE");
		assert(foo1 == foo2, "interning same name must return equal SymbolId");
		assert(foo1.eq(foo2), "eq() must match ==");
		assert(!(foo1 != foo2), "!= must be false for identical SymbolId");
		assert(foo1 != bar, "distinct names must yield distinct SymbolId");
		assert(!foo1.eq(bar), "eq() must be false for distinct names");
		assert(foo1.name() == "foo", "name() must round-trip");
		assert(SymbolTable.nameOf(foo1) == "foo", "nameOf() must round-trip");
		assert(foo1.toString() == "foo", "toString() must round-trip");
		assert(bar.name() == "bar", "bar.name() must round-trip");
		assert(SymbolId.fromInt(foo1.toInt()) == foo1, "fromInt(toInt()) must round-trip");
		assert(SymbolTable.known("foo") == foo1, "known() must find interned symbol");
		assert(SymbolTable.known("bar") == bar, "known() must find bar");
	}

	static function testOverflowChunks():Void {
		// Exceed FAST_SIZE (4096) to verify chunked storage and lock-free slowNameOf reads.
		var total = 4500;
		var ids:Array<SymbolId> = [];
		for (i in 0...total) {
			var name = 'sym_overflow_$i';
			var id = SymbolTable.intern(name);
			assert(!id.isNone(), 'overflow symbol $i must not be NONE');
			assert(SymbolTable.nameOf(id) == name, 'nameOf mismatch for $name');
			ids.push(id);
		}
		var countAfter = SymbolTable.count();
		assert(countAfter >= total + 1, "count() must reflect all interned symbols plus NONE");
		for (i in 0...total) {
			var name = 'sym_overflow_$i';
			var again = SymbolTable.intern(name);
			assert(again == ids[i], 're-interning $name must return same id');
			assert(ids[i].name() == name, 'id.name() mismatch for $name');
		}
		assert(SymbolTable.count() == countAfter, "re-interning must not grow SymbolTable.count()");
	}

	static function testInvalidIds():Void {
		var threwNegative = false;
		try {
			SymbolTable.nameOf(SymbolId.fromInt(-1));
		} catch (_:InternalError) {
			threwNegative = true;
		}
		assert(threwNegative, "nameOf(-1) must throw InternalError");

		var threwMissing = false;
		try {
			SymbolTable.nameOf(SymbolId.fromInt(999999));
		} catch (_:InternalError) {
			threwMissing = true;
		}
		assert(threwMissing, "nameOf(999999) must throw InternalError");
	}

	static function testSymbolMap():Void {
		var map = new SymbolMap<Int>();
		assert(map.isEmpty(), "new SymbolMap must be empty");

		var sAlpha = SymbolTable.intern("alpha");
		var sBeta = SymbolTable.intern("beta");
		var sGamma = SymbolTable.intern("gamma");

		map.set(sAlpha, 10);
		map[sBeta] = 20;
		map.set(SymbolId.NONE, 0);

		assert(!map.isEmpty(), "populated SymbolMap must not be empty");
		assert(map.exists(sAlpha), "alpha must exist");
		assert(map.exists(sBeta), "beta must exist");
		assert(map.exists(SymbolId.NONE), "NONE key must exist");
		assert(!map.exists(sGamma), "gamma must not exist");
		assert(map.get(sAlpha) == 10, "get(alpha) == 10");
		assert(map[sBeta] == 20, "map[beta] == 20");
		assert(map.get(SymbolId.NONE) == 0, "get(NONE) == 0");
		assert(map.get(sGamma) == null, "get(gamma) == null");

		// Overwrite existing entry.
		map[sAlpha] = 15;
		assert(map[sAlpha] == 15, "overwrite alpha == 15");

		// Iterate keys, values, and key => value pairs.
		var keySum = 0;
		var valSum = 0;
		for (k in map.keys())
			keySum += k.toInt();
		for (v in map)
			valSum += v;
		assert(keySum == sAlpha.toInt() + sBeta.toInt() + SymbolId.NONE.toInt(), "keys() sum mismatch");
		assert(valSum == 35, "iterator() sum mismatch");

		var kvCount = 0;
		var kvSum = 0;
		for (k => v in map) {
			kvCount++;
			kvSum += v;
			assert(map.get(k) == v, "keyValueIterator value mismatch");
		}
		assert(kvCount == 3 && kvSum == 35, "keyValueIterator count/sum mismatch");

		// Independent copy.
		var clone = map.copy();
		assert(clone.get(sAlpha) == 15, "copy must retain alpha");
		clone.set(sGamma, 30);
		assert(!map.exists(sGamma), "mutating copy must not affect original");
		assert(clone.get(sGamma) == 30, "copy must hold gamma");

		// Remove and clear.
		assert(map.remove(sBeta), "remove(beta) must return true");
		assert(!map.remove(sBeta), "second remove(beta) must return false");
		assert(!map.exists(sBeta), "beta must be removed");
		map.clear();
		assert(map.isEmpty(), "clear() must empty SymbolMap");
		assert(map.get(sAlpha) == null, "cleared map must not contain alpha");
	}

	static function testParallelInterning():Void {
		var taskCount = 64;
		var sharedCount = 128;
		var sharedNames = [for (i in 0...sharedCount) 'parallel_shared_$i'];
		var sharedResults:Array<Array<SymbolId>> = [for (_ in 0...taskCount) []];
		var uniqueResults:Array<SymbolId> = [for (_ in 0...taskCount) SymbolId.NONE];

		Parallel.forEach(taskCount, 8, function(taskIndex:Int):Void {
			var localIds:Array<SymbolId> = [];
			for (i in 0...sharedCount) {
				var name = sharedNames[(i + taskIndex * 7) % sharedCount];
				var id = SymbolTable.intern(name);
				if (SymbolTable.nameOf(id) != name)
					throw 'Concurrent nameOf mismatch for $name';
				localIds.push(id);
			}
			sharedResults[taskIndex] = localIds;
			var uniqueName = 'parallel_unique_$taskIndex';
			var uniqueId = SymbolTable.intern(uniqueName);
			if (uniqueId.name() != uniqueName)
				throw 'Concurrent unique nameOf mismatch for $uniqueName';
			uniqueResults[taskIndex] = uniqueId;
		});

		var canonicalShared = [for (name in sharedNames) SymbolTable.intern(name)];
		for (taskIndex in 0...taskCount) {
			var localIds = sharedResults[taskIndex];
			assert(localIds.length == sharedCount, "parallel task result length mismatch");
			for (i in 0...sharedCount) {
				var expected = canonicalShared[(i + taskIndex * 7) % sharedCount];
				assert(localIds[i] == expected, 'parallel interning diverged for task $taskIndex item $i');
			}
		}

		var seenUnique = new SymbolMap<Int>();
		for (taskIndex in 0...taskCount) {
			var uid = uniqueResults[taskIndex];
			assert(!uid.isNone(), "unique parallel symbol must not be NONE");
			assert(!seenUnique.exists(uid), 'duplicate id for unique symbol $taskIndex');
			seenUnique.set(uid, taskIndex);
			assert(uid.name() == 'parallel_unique_$taskIndex', "unique parallel symbol name mismatch");
		}
		Parallel.releaseWorkers();
	}

	static function testIrProgramIndexSymbolLookups():Void {
		// IrTypeIds.symbolId returns interned SymbolId for named types and NONE for unnamed types.
		assert(IrTypeIds.symbolId(IrTypeIds.id(I32)).isNone(), "I32 must map to SymbolId.NONE");
		assert(IrTypeIds.symbolId(IrTypeIds.id(Dyn)).isNone(), "Dyn must map to SymbolId.NONE");
		assert(IrTypeIds.symbolId(IrTypeIds.id(Array(I32))).isNone(), "Array(I32) must map to SymbolId.NONE");

		var baseSym = SymbolTable.intern("SymIdxBase");
		var subSym = SymbolTable.intern("SymIdxSub");
		var ifaceSym = SymbolTable.intern("SymIdxIface");
		var enumSym = SymbolTable.intern("SymIdxEnum");
		var globalSym = SymbolTable.intern("SymIdxGlobal");

		assert(IrTypeIds.symbolId(IrTypeIds.id(Obj(SymbolTable.intern("SymIdxBase")))) == baseSym,
			"Obj type id must map to baseSym");
		assert(IrTypeIds.symbolId(IrTypeIds.id(Enum(SymbolTable.intern("SymIdxEnum")))) == enumSym,
			"Enum type id must map to enumSym");
		assert(IrTypeIds.symbolId(IrTypeIds.id(EnumTag(SymbolTable.intern("SymIdxEnum")))) == enumSym,
			"EnumTag type id must map to enumSym");
		assert(IrTypeIds.symbolId(IrTypeIds.id(Virtual(SymbolTable.intern("SymIdxIface")))) == ifaceSym,
			"Virtual type id must map to ifaceSym");

		var program = new IrProgram("main");
		var baseObj:IrObject = {
			name: "SymIdxBase",
			isValue: false,
			base: null,
			interfaces: ["SymIdxIface"],
			fields: [],
			methods: [{name: "ping", functionName: IrSymbol.of("SymIdxBase.ping")}]
		};
		var subObj:IrObject = {
			name: "SymIdxSub",
			isValue: false,
			base: "SymIdxBase",
			interfaces: [],
			fields: [],
			methods: []
		};
		program.objects = [baseObj, subObj];
		program.interfaces = [{name: "SymIdxIface", bases: [], methods: []}];
		program.enums = [{name: "SymIdxEnum", cases: []}];
		program.staticFields = [{name: "SymIdxGlobal", type: I32}];

		var index = IrProgramIndex.of(program);
		assert(index.objectById(baseSym) == baseObj, "objectById(baseSym) must return baseObj");
		assert(index.objectById(subSym) == subObj, "objectById(subSym) must return subObj");
		assert(index.objectById(SymbolId.NONE) == null, "objectById(NONE) must return null");
		assert(index.interfaceById(ifaceSym) != null, "interfaceById(ifaceSym) must find interface");
		assert(index.enumById(enumSym) != null, "enumById(enumSym) must find enum");
		assert(index.staticFieldById(globalSym) != null, "staticFieldById(globalSym) must find staticField");

		assert(index.isObjectSubtypeId(subSym, baseSym), "SymIdxSub must be subtype of SymIdxBase");
		assert(!index.isObjectSubtypeId(baseSym, subSym), "SymIdxBase must not be subtype of SymIdxSub");
		assert(index.inheritanceDepthId(baseSym) == 0, "base inheritance depth must be 0");
		assert(index.inheritanceDepthId(subSym) == 1, "sub inheritance depth must be 1");
		assert(index.findMethodById(subSym, "ping") == "SymIdxBase.ping",
			"findMethodById must resolve inherited method");

		// IrObjectTable.ofIndex fast SymbolId path
		var objTable = IrObjectTable.ofIndex(index);
		assert(objTable.getById(baseSym) == baseObj, "IrObjectTable.getById must resolve baseObj");
		assert(objTable.getById(subSym) == subObj, "IrObjectTable.getById must resolve subObj");

		// adopt() shares SymbolMap tables across program handoffs
		var adoptedProgram = new IrProgram("main");
		adoptedProgram.objects = program.objects;
		adoptedProgram.interfaces = program.interfaces;
		var adoptedIndex = IrProgramIndex.of(adoptedProgram).adopt(index);
		assert(adoptedIndex.objectById(subSym) == subObj, "adopted index must resolve subObj by SymbolId");

		// Devirtualization prepares this table once before workers query distinct missing interfaces.
		var implementors = index.implementors(), empty = implementors.get("Missing");
		assert(empty.length == 0 && adoptedIndex.implementors() == implementors,
			"adopted indexes must share the prepared implementors");
		Parallel.forEach(2048, 8, i -> {
			var absent = implementors.get('Missing$i'), present = implementors.get("SymIdxIface");
			if (absent != empty || absent.length != 0)
				throw "missing interfaces must share the empty result";
			if (present.length != 2 || present[0] != baseObj || present[1] != subObj)
				throw "parallel lookups must preserve direct and inherited implementors in order";
		});
		Parallel.releaseWorkers();

		// Invalidation when program.objects grows
		var extraSym = SymbolTable.intern("SymIdxExtra");
		var extraObj:IrObject = {
			name: "SymIdxExtra",
			isValue: false,
			base: "SymIdxSub",
			interfaces: [],
			fields: [],
			methods: []
		};
		program.objects.push(extraObj);
		assert(index.implementorsOf("SymIdxIface").length == 3 && implementors.get("SymIdxIface").length == 2,
			"growing the program must rebuild the lookup without changing the previous table");
		assert(index.objectById(extraSym) == extraObj, "objectById must rebuild when program.objects grows");
		assert(index.inheritanceDepthId(extraSym) == 2, "inheritanceDepthId must rebuild when program.objects grows");
	}

	static function testFrontendTables():Void {
		// AliasTable: lazy layers/local, small-local promotion (> 8), remove, and dotted/plain layer filtering.
		var dottedLayer:Map<String, String> = ["pack.Mod" => "pack.Mod", "pack.Sub.Type" => "pack.Type"];
		var plainLayer:Map<String, String> = ["Type" => "pack.Type", "String" => "std.String"];
		var root = new AliasTable();
		root.attachDotted(dottedLayer);
		root.attachPlain(plainLayer);
		assert(root.get("pack.Mod") == "pack.Mod", "dotted layer must resolve dotted name");
		assert(root.get("Type") == "pack.Type", "plain layer must resolve plain name");
		assert(root.get("Missing") == null, "missing plain name must return null");
		assert(root.get("missing.Dotted") == null, "missing dotted name must return null");

		// Child table with <= 8 local entries (inline array path) and removal.
		var child = root.child();
		assert(child.get("Type") == "pack.Type", "empty child must delegate to parent");
		child.set("T", "T");
		child.set("K", "K");
		assert(child.setsOwn("T") && !child.setsOwn("Type"), "setsOwn must distinguish local vs inherited");
		assert(child.get("T") == "T" && child.get("K") == "K", "small child local entries must resolve");
		child.set("T", "T2");
		assert(child.get("T") == "T2", "updating small local entry must overwrite");
		child.remove("Type");
		assert(child.get("Type") == null && root.get("Type") == "pack.Type",
			"removing inherited entry must hide only in child");
		child.set("Type", "local.Type");
		assert(child.get("Type") == "local.Type", "re-setting removed entry must unhide it");

		// Promote child local storage past SMALL_LOCAL_LIMIT (8) into localMap.
		for (i in 0...12)
			child.set('P$i', 'Param$i');
		for (i in 0...12)
			assert(child.get('P$i') == 'Param$i', 'promoted AliasTable entry P$i must resolve');
		child.remove("P5");
		assert(child.get("P5") == null, "removing promoted local entry must succeed");

		// DeclarationId.symbol and DeclarationTable SymbolMap fast path.
		var declId = DeclarationId.of("test.pkg.Widget");
		assert(declId.symbol == SymbolTable.intern("test.pkg.Widget"), "DeclarationId.symbol must match SymbolTable");
		var table = new DeclarationTable<DeclarationId>(FactAspect.Shape, FactAspect.Shape, "test", null, true);
		table.set("test.pkg.Widget", declId);
		assert(table.existsById(declId.symbol), "DeclarationTable.existsById must find registered entry");
		assert(table.getById(declId.symbol) == declId, "DeclarationTable.getById must return registered value");
		assert(table.headerById(declId.symbol) == declId, "DeclarationTable.headerById must return registered value");
		assert(table.entryById(declId.symbol) == declId, "DeclarationTable.entryById must return registered value");
		assert(table.hasById(declId.symbol), "DeclarationTable.hasById must return true");
		var shared = table.withReads(null);
		assert(shared.getById(declId.symbol) == declId, "withReads must share SymbolMap entries");
		var copied = table.copy();
		table.remove("test.pkg.Widget");
		assert(!table.existsById(declId.symbol), "remove must clear SymbolMap entry");
		assert(copied.getById(declId.symbol) == declId, "copy must remain independent after remove");
	}

	static function main():Void {
		testNoneAndBasics();
		testOverflowChunks();
		testInvalidIds();
		testSymbolMap();
		testParallelInterning();
		testIrProgramIndexSymbolLookups();
		testFrontendTables();
		Sys.println("PASS: SymbolTable and SymbolMap unit + concurrency checks succeeded");
	}
}
