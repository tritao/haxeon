package compiler.ir.reuse;

import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIdentity;
import std.bytes.BytesWriter;

/**
 * What a whole-program walk reads of the program besides its functions: copies of its tables (classes, interfaces, natives, C
 * natives, static fields, enums), whose entries are never changed once made, since a later stage may add to a list; and what it
 * reads of a function it does not follow, its declaration (`sameDeclaration`). A walk kept across builds holds while the program's
 * tables are the same (`holds`) (`IrWalkMemo`).
 */
/** A class whose fields changed between two programs and still hold every type they held, or that has more methods. */
typedef IrWidenedClass = {
	final object:IrObject;

	/** The types its fields hold now and did not. */
	final gained:Array<IrType>;

	/** The methods it has now and did not. */
	final methods:Array<IrObjectMethod>;
}

class IrWalkTables {
	final objects:Array<IrObject>;
	final interfaces:Array<IrInterface>;
	final natives:Array<IrNative>;
	final cNatives:Array<IrCNative>;
	final staticFields:Array<IrStaticField>;
	final enums:Array<IrEnum>;

	var heldObjects:Null<Array<IrObject>> = null;
	var heldObjectsLen = -1;
	var heldInterfaces:Null<Array<IrInterface>> = null;
	var heldInterfacesLen = -1;
	var heldNatives:Null<Array<IrNative>> = null;
	var heldNativesLen = -1;
	var heldCNatives:Null<Array<IrCNative>> = null;
	var heldCNativesLen = -1;
	var heldStaticFields:Null<Array<IrStaticField>> = null;
	var heldStaticFieldsLen = -1;
	var heldEnums:Null<Array<IrEnum>> = null;
	var heldEnumsLen = -1;

	@:processWide("last walk-tables snapshot; reused when all six program table arrays and lengths match")
	static var lastOf:Null<IrWalkTables> = null;

	public static function of(program:IrProgram):IrWalkTables {
		var prev = lastOf;
		if (prev != null && prev.heldObjects == program.objects && prev.heldObjectsLen == program.objects.length
			&& prev.heldInterfaces == program.interfaces && prev.heldInterfacesLen == program.interfaces.length
			&& prev.heldNatives == program.natives && prev.heldNativesLen == program.natives.length
			&& prev.heldCNatives == program.cNatives && prev.heldCNativesLen == program.cNatives.length
			&& prev.heldStaticFields == program.staticFields && prev.heldStaticFieldsLen == program.staticFields.length
			&& prev.heldEnums == program.enums && prev.heldEnumsLen == program.enums.length)
			return prev;
		var made = new IrWalkTables(program);
		lastOf = made;
		return made;
	}

	public function new(program:IrProgram) {
		objects = program.objects.copy();
		interfaces = program.interfaces.copy();
		natives = program.natives.copy();
		cNatives = program.cNatives.copy();
		staticFields = program.staticFields.copy();
		enums = program.enums.copy();
		recordHeld(program);
	}

	inline function recordHeld(program:IrProgram):Void {
		heldObjects = program.objects;
		heldObjectsLen = program.objects.length;
		heldInterfaces = program.interfaces;
		heldInterfacesLen = program.interfaces.length;
		heldNatives = program.natives;
		heldNativesLen = program.natives.length;
		heldCNatives = program.cNatives;
		heldCNativesLen = program.cNatives.length;
		heldStaticFields = program.staticFields;
		heldStaticFieldsLen = program.staticFields.length;
		heldEnums = program.enums;
		heldEnumsLen = program.enums.length;
	}

	/**
	 * A digest of the tables, which a walk loaded from a query store compares with the program's (`digestOf`) where it has no
	 * tables to compare.
	 */
	public function digest():std.bytes.Bytes {
		var known = digested;
		if (known != null)
			return known;
		var last = lastDigested;
		if (last != null && sameIdentity(last.tables)) {
			digested = last.digest;
			return last.digest;
		}
		var combined = std.bytes.Bytes.alloc(192);
		combined.blit(0,
			nativesSection.digest(natives, n -> n.name, compiler.ir.codec.CanonicalIrCodec.writeNativeEntry),
			0, 32);
		combined.blit(32,
			cNativesSection.digest(cNatives, n -> n.name, compiler.ir.codec.CanonicalIrCodec.writeCNativeEntry), 0, 32);
		combined.blit(64,
			objectsSection.digest(objects, o -> o.name, compiler.ir.codec.CanonicalIrCodec.writeObjectEntry), 0, 32);
		combined.blit(96,
			interfacesSection.digest(interfaces, i -> i.name, compiler.ir.codec.CanonicalIrCodec.writeInterfaceEntry),
			0,
			32);
		combined.blit(128, enumsSection.digest(enums, e -> e.name, compiler.ir.codec.CanonicalIrCodec.writeEnumEntry),
			0,
			32);
		combined.blit(160,
			staticFieldsSection.digest(staticFields, f -> f.name,
			compiler.ir.codec.CanonicalIrCodec.writeStaticFieldEntry),
			0, 32);
		var made = std.crypto.Sha256.digest(combined);
		digested = made;
		lastDigested = {tables: this, digest: made};
		return made;
	}

	/** `digest`, once worked out: the tables never change. */
	var digested:Null<std.bytes.Bytes> = null;

	/** The last tables digested, reused by walks seeing identical immutable table entries. */
	@:processWide("a single digest memo over immutable table entries; a miss recomputes the digest")
	static var lastDigested:Null<{
		tables:IrWalkTables,
		digest:std.bytes.Bytes
	}> = null;

	@:processWide("per-section encoded byte cache over immutable walk table entries")
	static final nativesSection = new WalkSectionCache<IrNative>();

	@:processWide("per-section encoded byte cache over immutable walk table entries")
	static final cNativesSection = new WalkSectionCache<IrCNative>();

	@:processWide("per-section encoded byte cache over immutable walk table entries")
	static final objectsSection = new WalkSectionCache<IrObject>();

	@:processWide("per-section encoded byte cache over immutable walk table entries")
	static final interfacesSection = new WalkSectionCache<IrInterface>();

	@:processWide("per-section encoded byte cache over immutable walk table entries")
	static final enumsSection = new WalkSectionCache<IrEnum>();

	@:processWide("per-section encoded byte cache over immutable walk table entries")
	static final staticFieldsSection = new WalkSectionCache<IrStaticField>();

	function sameIdentity(other:IrWalkTables):Bool
		return sameList(objects, other.objects) && sameList(interfaces, other.interfaces)
			&& sameList(natives, other.natives) && sameList(cNatives, other.cNatives)
			&& sameList(staticFields, other.staticFields) && sameList(enums, other.enums);

	static function sameList<T>(left:Array<T>, right:Array<T>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** The digest of `program`'s tables (`digest`). */
	public static function digestOf(program:IrProgram):std.bytes.Bytes
		return of(program).digest();

	/** Whether two functions of one name declare the same to a walk: provider row, retention and signature. */
	public static function sameDeclaration(left:IrFunction, right:IrFunction):Bool
		return sameRole(left, right) && sameSignature(left, right);

	/** Whether two functions of one name have the same role in a walk: retention and provider row. */
	public static function sameRole(left:IrFunction, right:IrFunction):Bool {
		if (left.retention != right.retention || left.nonNullMask != right.nonNullMask)
			return false;
		return switch [left.provides, right.provides] {
			case [None, None]: true;
			case [Serves(leftType, leftOperation), Serves(rightType, rightOperation)]:
				leftOperation == rightOperation && IrTypeIdentity.same(leftType, rightType);
			default: false;
		};
	}

	/** Whether two functions of one name have the same argument and result types. */
	public static function sameSignature(left:IrFunction, right:IrFunction):Bool {
		if (left.arguments.length != right.arguments.length || !IrTypeIdentity.same(left.result, right.result))
			return false;
		for (index in 0...left.arguments.length)
			if (!IrTypeIdentity.same(left.arguments[index].type, right.arguments[index].type))
				return false;
		return true;
	}

	/**
	 * The last two lists of objects found the same shape, the kept one and the program's: the records kept at one place in the
	 * pipeline hold the same objects, so each after the first compares them by identity.
	 */
	@:processWide("a pair of lists whose objects are never changed, replaced whole; a stale pair only costs a full comparison")
	static var sameShapes:Null<{
		kept:Array<IrObject>,
		now:Array<IrObject>,
		nowRef:Array<IrObject>,
		nowLen:Int
	}> = null;

	/** Whether two object lists have the same shape (O(1) when matching the last verified pair). */
	public static function sameObjectList(kept:Array<IrObject>, now:Array<IrObject>):Bool {
		if (kept.length != now.length)
			return false;
		// One pass answers for the lists of the same objects; the last verified pair is for lists that are not.
		var first = 0, count = kept.length;
		while (first < count && kept[first] == now[first])
			first++;
		if (first == count)
			return true;
		var shapes = sameShapes;
		if (shapes != null && (shapes.kept == kept || sameEntries(shapes.kept, kept))
			&& ((shapes.nowRef == now && shapes.nowLen == now.length) || sameEntries(shapes.now, now)))
			return true;
		for (index in first...count)
			if (kept[index] != now[index] && !IrObjectTools.sameShape(now[index], kept[index]))
				return false;
		sameShapes = {kept: kept, now: now.copy(), nowRef: now, nowLen: now.length};
		return true;
	}

	/** Whether two object lists have identical shapes ignoring each class's pruned `methods` table. */
	public static function sameObjectListBesideMethods(kept:Array<IrObject>, now:Array<IrObject>):Bool {
		if (kept.length != now.length)
			return false;
		for (index in 0...kept.length)
			if (!IrObjectTools.sameShapeBesideMethods(kept[index], now[index]))
				return false;
		return true;
	}

	/**
	 * Whether `program`'s tables differ from these only in class `methods` entries (a method-addition or method-removal
	 * liveness flip), collecting every added and removed `(object, method)` pair.
	 */
	public function methodChanges(program:IrProgram,
			added:Array<{object:IrObject, method:IrObjectMethod}>,
			removed:Array<{object:IrObject, method:IrObjectMethod}>):Bool {
		var pObjects = program.objects;
		if (pObjects.length != objects.length || !holdsBesideClasses(program))
			return false;
		for (index in 0...objects.length) {
			var held = objects[index], now = pObjects[index];
			if (held == now || IrObjectTools.sameShape(held, now))
				continue;
			if (!IrObjectTools.methodChanges(held, now, added, removed))
				return false;
		}
		return true;
	}

	/** Whether two interface lists have identical entries (names, bases, and signatures). */
	public static function sameInterfaceList(left:Array<IrInterface>, right:Array<IrInterface>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var a = left[index], b = right[index];
			if (a == b)
				continue;
			if (a.name != b.name || !IrObjectTools.sameNames(a.bases, b.bases)
				|| a.methods.length != b.methods.length)
				return false;
			for (method in 0...a.methods.length) {
				var am = a.methods[method], bm = b.methods[method];
				if (am.name != bm.name || !IrTypeIdentity.same(am.result, bm.result)
					|| !IrTypeIdentity.sameList(am.arguments, bm.arguments))
					return false;
			}
		}
		return true;
	}

	/** Whether `program`'s tables give a walk what these gave it. */
	public function holds(program:IrProgram):Bool {
		var pObjects = program.objects,
			pInterfaces = program.interfaces,
			pNatives = program.natives,
			pCNatives = program.cNatives,
			pStaticFields = program.staticFields,
			pEnums = program.enums;
		if (pObjects == heldObjects && pObjects.length == heldObjectsLen
			&& pInterfaces == heldInterfaces && pInterfaces.length == heldInterfacesLen
			&& pNatives == heldNatives && pNatives.length == heldNativesLen
			&& pCNatives == heldCNatives && pCNatives.length == heldCNativesLen
			&& pStaticFields == heldStaticFields && pStaticFields.length == heldStaticFieldsLen
			&& pEnums == heldEnums && pEnums.length == heldEnumsLen)
			return true;
		if (!sameObjectList(objects, pObjects) || !holdsBesideClasses(program))
			return false;
		recordHeld(program);
		return true;
	}

	/**
	 * What `program`'s classes add to these, when nothing else sets its tables apart: the classes it has beyond these, into
	 * `joined`, and the ones with other fields that still hold every type they held, or with more methods (`widenedBy`), into `widened`. It has every
	 * class of these in the same order, each of the same shape or widened. False when anything else differs.
	 */
	public function grownClasses(program:IrProgram, joined:Array<IrObject>, widened:Array<IrWidenedClass>):Bool {
		var at = 0;
		for (object in program.objects) {
			var held = at < objects.length ? objects[at] : null;
			if (held != null && (object == held || (object.name == held.name && IrObjectTools.sameShape(object, held))))
				at++;
			else {
				var wider = held == null || object.name != held.name ? null : widenedBy(held, object);
				if (wider != null) {
					widened.push(wider);
					at++;
				} else
					joined.push(object);
			}
		}
		return at == objects.length && holdsBesideClasses(program);
	}

	/**
	 * What `now` has over `held`, when it is `held` with other fields that hold every type they held and with every method it had: a
	 * walk that read which types the class's fields hold and which methods it has found all it found, and the types and methods
	 * gained are what it may find more by. Null when the classes differ in anything else, for a value class, whose fields are its layout, or when the optional fields changed.
	 */
	public static function widenedBy(held:IrObject, now:IrObject):Null<IrWidenedClass> {
		var methods = IrObjectTools.gainedMethods(held, now);
		if (held.isValue || now.isValue || held.nativeLayout != null || now.nativeLayout != null
			|| !IrObjectTools.sameOptionalFields(held.optionalFields, now.optionalFields)
			|| methods == null)
			return null;
		var gained:Array<IrType> = [];
		for (field in held.fields) {
			var kept = false;
			for (other in now.fields)
				if (IrTypeIdentity.same(field.type, other.type)) {
					kept = true;
					break;
				}
			if (!kept)
				return null;
		}
		for (field in now.fields) {
			var had = false;
			for (other in held.fields)
				if (IrTypeIdentity.same(field.type, other.type)) {
					had = true;
					break;
				}
			if (!had)
				gained.push(field.type);
		}
		return {object: now, gained: gained, methods: methods};
	}

	/** Whether `program`'s tables but its classes give a walk what these gave it. */
	function holdsBesideClasses(program:IrProgram):Bool {
		var pNatives = program.natives,
			pCNatives = program.cNatives,
			pStaticFields = program.staticFields,
			pEnums = program.enums;
		if (pNatives.length != natives.length || pCNatives.length != cNatives.length
			|| pStaticFields.length != staticFields.length || pEnums.length != enums.length
			|| !sameInterfaceList(interfaces, program.interfaces))
			return false;
		for (index in 0...natives.length) {
			var left = pNatives[index], right = natives[index];
			if (left != right
				&& (left.name != right.name || left.symbol != right.symbol
				|| !IrTypeIdentity.same(left.result, right.result)
				|| !IrTypeIdentity.sameList(left.arguments, right.arguments)
				|| !sameOptionalNames(left.generatedFunctionDependencies, right.generatedFunctionDependencies)))
				return false;
		}
		for (index in 0...cNatives.length) {
			var left = pCNatives[index], right = cNatives[index];
			if (left != right
				&& (left.name != right.name || !IrTypeIdentity.same(left.result, right.result)
				|| !IrTypeIdentity.sameList(left.arguments, right.arguments)))
				return false;
		}
		for (index in 0...staticFields.length) {
			var left = pStaticFields[index], right = staticFields[index];
			if (left != right && (left.name != right.name || !IrTypeIdentity.same(left.type, right.type)))
				return false;
		}
		for (index in 0...enums.length) {
			var left = pEnums[index], right = enums[index];
			if (left == right)
				continue;
			if (left.name != right.name || left.inlineStorage != right.inlineStorage
				|| left.declaration != right.declaration || left.cases.length != right.cases.length)
				return false;
			for (item in 0...left.cases.length)
				if (!IrTypeIdentity.sameList(left.cases[item].params, right.cases[item].params))
					return false;
		}
		return true;
	}

	/** Whether two lists hold the same objects, in order. */
	static function sameEntries(left:Array<IrObject>, right:Array<IrObject>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameOptionalNames(left:Null<Array<String>>, right:Null<Array<String>>):Bool
		return left == null || right == null ? left == right : IrObjectTools.sameNames(left, right);
}

/**
 * Incrementally digests a walk-table section (`IrObject`, `IrInterface`, `IrEnum`, `IrNative`, `IrCNative`, `IrStaticField`)
 * as a 2-level Merkle digest of its canonical per-entry encodings, reusing the 32-byte entry digest of every entry whose
 * immutable reference is unchanged from the last digested list.
 *
 */
private class WalkSectionCache<T> {
	var items:Array<T> = [];
	var entryDigests:Null<std.bytes.Bytes> = null;
	var cachedDigest:Null<std.bytes.Bytes> = null;
	var byName:Null<Map<String, Int>> = null;

	public function new() {}

	public function digest(nextItems:Array<T>, nameOf:(T) -> String,
			writeEntry:(BytesWriter, T) -> Void):std.bytes.Bytes {
		var prevDigests = entryDigests, prevDigest = cachedDigest, prevItems = items, count = nextItems.length;
		if (prevDigests != null && prevDigest != null && prevItems.length == count) {
			var allSame = true;
			for (i in 0...count)
				if (prevItems[i] != nextItems[i]) {
					allSame = false;
					break;
				}
			if (allSame)
				return prevDigest;
		}
		var nextDigests = std.bytes.Bytes.alloc(4 + count * 32);
		nextDigests.setInt32(0, count);
		var prevCount = prevItems.length;
		var i = 0;
		while (i < count) {
			if (prevDigests != null && i < prevCount && nextItems[i] == prevItems[i]) {
				var j = i + 1;
				while (j < count && j < prevCount && nextItems[j] == prevItems[j])
					j++;
				nextDigests.blit(4 + i * 32, prevDigests, 4 + i * 32, (j - i) * 32);
				i = j;
				continue;
			}
			var item = nextItems[i];
			if (prevDigests != null && prevCount > 0) {
				var indexMap = byName;
				if (indexMap == null) {
					indexMap = [];
					for (p in 0...prevCount)
						indexMap.set(nameOf(prevItems[p]), p);
					byName = indexMap;
				}
				var found = indexMap.get(nameOf(item));
				if (found != null && prevItems[found] == item) {
					nextDigests.blit(4 + i * 32, prevDigests, 4 + found * 32, 32);
					i++;
					continue;
				}
			}
			var output = new BytesWriter();
			writeEntry(output, item);
			var entryDigest = std.crypto.Sha256.digest(output.toBytes());
			nextDigests.blit(4 + i * 32, entryDigest, 0, 32);
			i++;
		}
		var sectionDigest = std.crypto.Sha256.digest(nextDigests);
		items = nextItems.copy();
		entryDigests = nextDigests;
		cachedDigest = sectionDigest;
		byName = null;
		return sectionDigest;
	}
}
