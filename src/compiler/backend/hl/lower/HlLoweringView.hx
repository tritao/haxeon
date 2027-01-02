package compiler.backend.hl.lower;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrObjectTools;
import compiler.ir.codec.CanonicalIrCodec;
import runtime.ValueText;

/** The tables and settings that determine all HashLink lowering facts for a run. */
typedef HlLoweringInputs = {
	final objects:SymbolMap<IrObject>;
	final typedKeys:SymbolMap<String>;
	final settings:String;
	final fields:compiler.ir.analysis.IrNonNullFields;
}

/**
 * The answers lowering's facts were last worked out from, by fact (`IrStageFacts`), typed: an object, one of its fields, a class's
 * non-null field names (`IrNonNullFields.namesOf`), or a key's text. The session
 * keeps them with its lowered functions (`HlFunctionQueries`): a fact keeps its value while its answer is the same, and takes another
 * when it is not.
 */
class HlLoweringAnswers implements compiler.ir.reuse.IrStageFacts.IrFactPrints {
	public final objects = new Map<Int, Null<IrObject>>();

	/** By fact id, the field of a `FIELD` fact, null when its class declares none of that name. */
	public final fields = new Map<Int, Null<IrObjectField>>();

	/** By fact id, the non-null field names for `NON_NULL` facts. */
	public final fieldNames = new Map<Int, std.collections.ReadonlyArray<String>>();
	public final texts = new Map<Int, String>();

	/** By fact id, whether this process has the fact's answer, which for an object fact may be null. */
	public final answered = new Map<Int, Bool>();

	public function new() {}

	public function dropAnswer(id:Int, kind:Int):Void {
		answered.remove(id);
		switch kind {
			case HlLoweringView.OBJECT | HlLoweringView.SHAPE:
				objects.remove(id);
			case HlLoweringView.FIELD:
				fields.remove(id);
			case HlLoweringView.NON_NULL:
				fieldNames.remove(id);
			case _:
				texts.remove(id);
		}
	}

	public function printOf(id:Int, kind:Int, output:compiler.ir.codec.DigestOutput):Bool {
		if (!answered.exists(id))
			return false;
		switch kind {
			case HlLoweringView.OBJECT | HlLoweringView.SHAPE:
				var object = objects.get(id);
				output.writeUInt8(object == null ? 0 : 1);
				if (object != null && kind == HlLoweringView.OBJECT)
					CanonicalIrCodec.writeObjectEntry(output, object);
				else if (object != null)
					CanonicalIrCodec.writeObjectBesideFields(output, object);
			case HlLoweringView.FIELD:
				var field = fields.get(id);
				output.writeUInt8(field == null ? 0 : 1);
				if (field != null)
					CanonicalIrCodec.writeObjectField(output, field);
			case HlLoweringView.NON_NULL:
				var names = fieldNames.get(id) ?? [];
				output.writeInt32(names.length);
				for (name in names)
					output.text(name);
			case _:
				var text = texts.get(id);
				if (text == null)
					return false;
				output.text(text);
		}
		return true;
	}
}

/**
 * The only way lowering a function sees an entity other than that function: an object type (whole, or its shape and the fields
 * asked for by name), the typed-method key of a dispatch function, the non-null fields of a class, the arguments of a function never null on
 * entry, and the settings it lowers with.
 * Lowering holds neither the program nor the object table, so it reads nothing about them that is not one of these.
 *
 * In a session each read made while a function is lowered is a fact of lowering's space of the session's `IrStageFacts`, read
 * through the database into the memo of what lowering made of the function (`HlFunctionQueries.lowered`), so that memo holds while
 * every fact it read has the value it read. A fact's value is a number that keeps while its answer is the same part by part as the
 * one it was last worked out from (`IrDeclarationEquality.sameObject`, or a text), and changes otherwise.
 */
class HlLoweringView extends compiler.ir.pipeline.IrFunctionPass.IrFactSource {
	/**
	 * The kinds of fact: an object type, the typed-method key of a dispatch function, the non-null fields of a class, the settings,
	 * the arguments of a function never null on entry, whether a function's return is never null, whether a static field is, an
	 * object type apart from its fields, and one field of an object type.
	 *
	 * Code that asks for a class's base, methods or kind (`shape`) and for the fields it names (`field`) reads nothing of the
	 * class's other fields, so it stays as lowered when the class gains, loses or changes one of those. Code that lays out every
	 * field (a value object's locals) reads the whole object.
	 */
	public static inline final OBJECT = 0;

	static inline final TYPED = 1;
	public static inline final NON_NULL = 2;
	static inline final SETTINGS = 3;
	static inline final ARGUMENTS = 4;
	static inline final RETURNS = 5;
	static inline final GLOBALS = 6;
	public static inline final SHAPE = 7;
	public static inline final FIELD = 8;

	/** Between a class's name and a field's in the key of a `FIELD` fact: no field's name holds one. */
	static inline final FIELD_OF = " ";

	public static inline final SPACE = "hl-lowering";

	var objects:SymbolMap<IrObject>;
	final typedKeys:SymbolMap<String>;

	/** The session's kinds, or null for a lowering that records nothing. */
	final queries:Null<compiler.backend.hl.incremental.HlFunctionQueries>;

	/** What a lowered function depends on besides the program: the build's settings, as one text. */
	final settings:String;

	/** Compare the texts of two objects, shapes or fields found the same, and fail if they differ (`--check-reuse`). */
	final checkObjects:Bool;

	/** The fields of the program never null once constructed, by class (`IrNonNullFields`); null when lowering has none. */
	var nonNullFields:Null<compiler.ir.analysis.IrNonNullFields> = null;

	/** Whether a function is being lowered, whose reads are recorded. */
	var recording = false;

	/** Non-null on parallel relocatable workers: intercepts fact reads into a per-worker log instead of mutating `queries`. */
	var workerFactLog:Null<HlLowerOverlay.HlWorkerFactLog> = null;

	/** The ids of the facts by kind and `SymbolId`, as `IrStageFacts.id` gave them, so a key is interned once per lowering. */
	final known:Array<SymbolMap<Int>> = [for (_ in 0...9) new SymbolMap()];

	/** By class and field name, the key of the field's fact, made once per lowering. */
	final fieldKeys:SymbolMap<SymbolMap<SymbolId>> = new SymbolMap();

	/** Whether `queries.facts.run` has been started for this view (deferred until facts are actually read or marked). */
	var factRunStarted = false;

	/**
	 * A view over `objects` as they are filled in (lowering) or as they stand (a pass asking what lowering would see); with
	 * `queries`, a run of lowering's facts in the session's database is started lazily when first needed.
	 */
	public function new(typedKeys:SymbolMap<String>, ?objects:SymbolMap<IrObject>,
			?queries:compiler.backend.hl.incremental.HlFunctionQueries, settings = "", checkObjects = false) {
		this.typedKeys = typedKeys;
		this.objects = objects == null ? new SymbolMap() : objects;
		this.queries = queries;
		this.settings = settings;
		this.checkObjects = checkObjects;
	}

	/** Starts this view's `IrStageFacts` run lazily on first use and returns its space id. */
	public function ensureFactRun():Int {
		if (!factRunStarted && queries != null) {
			factRunStarted = true;
			queries.facts.run(queries.database, SPACE, this);
		}
		return space;
	}

	/** Keep just the inputs to `factOf`, without retaining this run's per-function lookup caches. */
	public function inputs():Null<HlLoweringInputs> {
		var fields = nonNullFields;
		return fields == null ? null : {objects: objects, typedKeys: typedKeys, settings: settings, fields: fields};
	}

	/** Metadata lowering shares the immutable class table. Dispatcher keys are rebuilt, so compare their contents. */
	public function sameFacts(previous:HlLoweringInputs):Bool {
		var fields = nonNullFields;
		if (fields == null)
			return false;
		if (settings != previous.settings
			|| (cast objects:Map<Int, IrObject>) != (cast previous.objects:Map<Int, IrObject>)
			|| !fields.sharesSolution(previous.fields))
			return false;
		if (compiler.core.Maps.size((cast typedKeys:Map<Int, String>))
			!= compiler.core.Maps.size((cast previous.typedKeys:Map<Int, String>)))
			return false;
		for (sym => key in typedKeys)
			if (previous.typedKeys.get(sym) != key)
				return false;
		return true;
	}

	/** Makes `object` known: metadata lowering does this while it orders object types, before any fact is read. */
	public function define(object:IrObject):Void
		defineWithId(object, SymbolTable.intern(object.name));

	/** Same as `define`, taking a pre-interned `SymbolId` to avoid a second `SymbolTable.intern` call. */
	public function defineWithId(object:IrObject, id:SymbolId):Void {
		objects.set(id, object);
	}

	/** The objects made known so far (`define`), by `SymbolId`. */
	public function defined():SymbolMap<IrObject>
		return objects;

	/** Makes known the objects `defined` gave in an earlier lowering of the same declarations, which neither changes. */
	public function share(objects:SymbolMap<IrObject>):Void {
		this.objects = objects;
	}

	/** Starts recording what the function being lowered reads, in the database's frame of its memo. */
	public function beginFunction():Void {
		recording = queries != null;
		readById(SETTINGS, SymbolId.NONE);
	}

	public function endFunction():Void
		recording = false;

	/** Creates an isolated worker view sharing read-only tables and recording fact reads into `log`. */
	public function createWorkerView(log:HlLowerOverlay.HlWorkerFactLog):HlLoweringView {
		var worker = new HlLoweringView(typedKeys, objects, null, "", false);
		worker.nonNullFields = nonNullFields;
		worker.workerFactLog = log;
		worker.recording = true;
		return worker;
	}

	/** Replays a recorded fact read into `queries` during Phase 3 sequential merge. */
	public inline function recordRead(kind:Int, symbol:SymbolId):Void
		recordById(kind, symbol);

	inline function readById(kind:Int, symbol:SymbolId):Void
		if (recording) {
			var log = workerFactLog;
			if (log != null)
				log.record(kind, symbol);
			else
				recordById(kind, symbol);
		}

	function recordById(kind:Int, symbol:SymbolId):Void {
		var kept = queries;
		if (kept == null)
			return;
		var sp = ensureFactRun();
		var table = known[kind], id = table.get(symbol);
		if (id == null) {
			id = kept.facts.idBySymbol(sp, kind, symbol);
			table.set(symbol, id);
		}
		kept.facts.read(kept.database, id);
	}

	public function object(name:String):Null<IrObject> {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		if (recording)
			readById(OBJECT, id);
		return id.isNone() ? null : objects.get(id);
	}

	public function hasObject(name:String):Bool
		return object(name) != null;

	/** Object `name` for what it is apart from its fields: its base, methods, interfaces and kind. The caller reads no field of it. */
	public function shape(name:String):Null<IrObject> {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		if (recording)
			readById(SHAPE, id);
		return id.isNone() ? null : objects.get(id);
	}

	/** `shape` of the object `id` names. */
	public inline function shapeById(id:SymbolId):Null<IrObject> {
		readById(SHAPE, id);
		return id.isNone() ? null : objects.get(id);
	}

	/** The field `name` that object `type` itself declares, or null when it declares none or is not an object of the program. */
	public function field(type:SymbolId, name:String):Null<IrObjectField> {
		if (type.isNone())
			return null;
		if (recording) {
			var nameId = SymbolTable.intern(name), byName = fieldKeys.get(type);
			if (byName == null) {
				byName = new SymbolMap();
				fieldKeys.set(type, byName);
			}
			var key = byName.get(nameId);
			if (key == null) {
				key = SymbolTable.intern(type.name() + FIELD_OF + name);
				byName.set(nameId, key);
			}
			readById(FIELD, key);
		}
		return IrObjectTools.declaredField(objects.get(type), name);
	}

	/** Gives lowering the program's non-null fields (`nonNullFields`). */
	public function useNonNullFields(fields:compiler.ir.analysis.IrNonNullFields):Void
		nonNullFields = fields;

	/** The program's non-null fields analysis, or null when lowering has none. */
	public inline function nonNullFieldsTable():Null<compiler.ir.analysis.IrNonNullFields>
		return nonNullFields;

	/** Pre-populates lazy caches so concurrent read-only lowering threads never mutate this view. */
	public function warmForParallel():Void {
		var fields = nonNullFields;
		if (fields != null)
			fields.warm();
	}

	/** The fields of class `id` never null once constructed (`IrNonNullFields.fieldsOfId`). */
	public function nonNullById(id:SymbolId):SymbolMap<Bool> {
		readById(NON_NULL, id);
		var fields = nonNullFields;
		return fields == null ? NO_FIELDS : fields.fieldsOfId(id);
	}

	/** The fields of class `name` never null once constructed (`IrNonNullFields.fieldsOf`). */
	public function nonNull(name:String):SymbolMap<Bool> {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		return nonNullById(id);
	}

	static final NO_FIELDS:SymbolMap<Bool> = new SymbolMap();

	/** The indices of the arguments of function `id` never null on entry (`IrNonNullFields.argumentsOfId`). */
	public function nonNullArgumentsById(id:SymbolId):std.collections.ReadonlyArray<Int> {
		readById(ARGUMENTS, id);
		var fields = nonNullFields;
		return fields == null ? NO_ARGUMENTS : fields.argumentsOfId(id);
	}

	/** The indices of the arguments of function `name` never null on entry (`IrNonNullFields.argumentsOf`). */
	public function nonNullArguments(name:String):std.collections.ReadonlyArray<Int> {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		return nonNullArgumentsById(id);
	}

	/** Whether function `id` is proven to always return a non-null reference (`IrNonNullFields.returnsNonNullId`). */
	public function nonNullReturnById(id:SymbolId):Bool {
		readById(RETURNS, id);
		var fields = nonNullFields;
		return fields != null && fields.returnsNonNullId(id);
	}

	/** Whether function `name` is proven to always return a non-null reference (`IrNonNullFields.returnsNonNull`). */
	public function nonNullReturn(name:String):Bool {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		return nonNullReturnById(id);
	}

	/** Whether static field `id` is proven non-null (`IrNonNullFields.isNonNullGlobalId`). */
	public function nonNullGlobalById(id:SymbolId):Bool {
		readById(GLOBALS, id);
		var fields = nonNullFields;
		return fields != null && fields.isNonNullGlobalId(id);
	}

	/** Whether static field `name` is proven non-null (`IrNonNullFields.isNonNullGlobal`). */
	public function nonNullGlobal(name:String):Bool {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		return nonNullGlobalById(id);
	}

	static final NO_ARGUMENTS:std.collections.ReadonlyArray<Int> = [];

	/** `nonNullArguments(name)` as a fact's answer: the indices, comma-separated. */
	function argumentsText(name:String):String {
		var fields = nonNullFields;
		if (fields == null)
			return "";
		var proven = fields.argumentsOf(name);
		return proven.length == 0 ? "" : proven.join(",");
	}

	/** The key under which dispatch function `id` registers its method table, or null for any other function. */
	public function typedInterfaceKeyById(id:SymbolId):Null<String> {
		readById(TYPED, id);
		return id.isNone() ? null : typedKeys.get(id);
	}

	/** The key under which dispatch function `name` registers its method table, or null for any other function. */
	public function typedInterfaceKey(name:String):Null<String> {
		var id = recording ? SymbolTable.intern(name) : SymbolTable.known(name);
		return typedInterfaceKeyById(id);
	}

	/**
	 * A fact's value keeps while its answer is the same as the one kept for it (`HlLoweringAnswers`), and changes otherwise. A query
	 * store holds the facts as the prints of their answers (`HlLoweringAnswers.printOf`): a fact loaded from one, of which this process
	 * has no answer, compares the print of the answer it gets with the one stored.
	 */
	override public function factOf(id:Int, kind:Int, key:String, known:Bool, last:Int):Int {
		var kept = queries;
		if (kept == null)
			return 0;
		var answers = kept.loweringAnswers,
			held = answers.answered;
		var loaded = known && !held.exists(id);
		held.set(id, true);
		if (kind == OBJECT) {
			var keyId = SymbolTable.known(key);
			var objectAnswers = answers.objects,
				before = objectAnswers.get(id),
				after = keyId.isNone() ? null : objects.get(keyId);
			objectAnswers.set(id, after);
			if (loaded)
				return kept.facts.settlePrinted(answers, id, kind, last);
			if (!known || before == null || after == null)
				return known && before == after ? last : last + 1;
			var same = compiler.ir.IrDeclarationEquality.sameObject(before, after);
			if (same && checkObjects && before != after && ValueText.of(before) != ValueText.of(after))
				throw new compiler.core.InternalError('--check-reuse: object ${after.name} compares the same as the one lowering read, but is not');
			return same ? last : last + 1;
		}
		if (kind == SHAPE) {
			var keyId = SymbolTable.known(key);
			var objectAnswers = answers.objects,
				before = objectAnswers.get(id),
				after = keyId.isNone() ? null : objects.get(keyId);
			objectAnswers.set(id, after);
			if (loaded)
				return kept.facts.settlePrinted(answers, id, kind, last);
			if (!known || before == null || after == null)
				return known && before == after ? last : last + 1;
			var same = before == after || IrObjectTools.sameBesideFields(before, after);
			if (same && checkObjects && before != after
				&& ValueText.of(IrObjectTools.withFields(before, []))
				!= ValueText.of(IrObjectTools.withFields(after, [])))
				throw new compiler.core.InternalError('--check-reuse: the shape of ${after.name} compares the same as the one lowering read, but is not');
			return same ? last : last + 1;
		}
		if (kind == FIELD) {
			var fieldAnswers = answers.fields;
			var parts = key.splitOnceLast(FIELD_OF) ?? {before: "", after: key},
				owner = SymbolTable.known(parts.before),
				before = fieldAnswers.get(id),
				after = owner.isNone() ? null : IrObjectTools.declaredField(objects.get(owner), parts.after);
			fieldAnswers.set(id, after);
			if (loaded)
				return kept.facts.settlePrinted(answers, id, kind, last);
			if (!known || before == null || after == null)
				return known && before == after ? last : last + 1;
			var same = before == after || compiler.ir.IrDeclarationEquality.sameField(before, after);
			if (same && checkObjects && before != after && ValueText.of(before) != ValueText.of(after))
				throw new compiler.core.InternalError('--check-reuse: field $key compares the same as the one lowering read, but is not');
			return same ? last : last + 1;
		}
		if (kind == NON_NULL) {
			// Compared in place: the names are made only when they changed.
			var fields = nonNullFields,
				fieldNameAnswers = answers.fieldNames;
			var before = fieldNameAnswers.get(id);
			var same = !loaded && before != null
				&& (fields == null ? before.length == 0 : fields.hasNames(key, before));
			if (!same) {
				var names:std.collections.ReadonlyArray<String> = fields == null ? [] : fields.namesOf(key);
				fieldNameAnswers.set(id, names);
			}
			if (loaded)
				return kept.facts.settlePrinted(answers, id, kind, last);
			return known && same ? last : last + 1;
		}
		var text = kind == TYPED ? {
			var keyId = SymbolTable.known(key);
			keyId.isNone() ? null : typedKeys.get(keyId);
		}
			: kind == ARGUMENTS ? argumentsText(key)
			: kind == RETURNS ? (nonNullFields != null && nonNullFields.returnsNonNull(key) ? "1" : "0")
			: kind == GLOBALS ? (nonNullFields != null && nonNullFields.isNonNullGlobal(key) ? "1" : "0") : settings,
			after = text == null ? "-" : text,
			textAnswers = answers.texts,
			before = textAnswers.get(id);
		textAnswers.set(id, after);
		if (loaded)
			return kept.facts.settlePrinted(answers, id, kind, last);
		return known && before == after ? last : last + 1;
	}
}
