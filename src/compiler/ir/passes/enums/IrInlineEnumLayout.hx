package compiler.ir.passes.enums;

import compiler.ir.IrObjectTable;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.values.IrValueLaneLayout;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneShape;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.TargetCapabilities;
import compiler.ir.reuse.IrStageMemos;

/** Overlapping payload lanes for one enum case. The tag is stored separately. */
typedef IrInlineEnumCaseShape = {
	final name:String;
	final parameters:Array<IrType>;
	final payload:IrValueLaneShape;
}

/** A one-based case tag, scalar words, and managed reference slots. Tag zero denotes null. */
typedef IrInlineEnumShape = {
	final name:String;
	final wordBits:Int;
	final scalarWords:Int;
	final references:Int;
	final cases:Array<IrInlineEnumCaseShape>;
	final valueObject:IrObject;
}

/** Plans inline enum payloads using the same packing rules as struct arrays. */
class IrInlineEnumLayout {
	public static inline final CANONICAL_ABI = TargetCapabilities.PORTABLE_ABI_64;
	public static inline final VALUE_PREFIX = "$inline-enum:";

	/** The enum whose inline storage is the value object `name` (`VALUE_PREFIX` and the enum's name), or null for another object. */
	public static function enumOfStorage(name:String):Null<String>
		return name.startsWith(VALUE_PREFIX) ? name.removePrefix(VALUE_PREFIX) : null;
	final declarations:Map<String, IrEnum>;
	/** Read-only program objects map (shared with `IrProgramIndex.objectsByName` when passed); never mutated. */
	final baseObjects:SymbolMap<IrObject>;
	/** Generated case/packet records and mapped value-object copies overlaid on `baseObjects`. */
	final localObjects = new SymbolMap<IrObject>();
	final pointerBits:Int;
	final target:IrValueLaneTarget;
	final canonical:Bool;
	final classificationObjects:Null<Array<IrObject>>;
	final eligible:Null<Map<String, Bool>>;
	final results:Map<String, IrInlineEnumShape> = [];
	final rejected:Map<String, Bool> = [];
	final valueCopies:Map<String, String> = [];
	var decisionPlanner:Null<IrInlineEnumLayout>;
	var cachedInputs:Null<String> = null;

	/** The session's stage memos and their kind of the lanes this layout lays out (`lanesOf`); null without a session. */
	final stageMemos:Null<IrStageMemos>;

	final laneMemos:Null<compiler.query.ComputedQueryKind<IrInlineEnumLanes>>;

	/**
	 * classificationObjects retains the canonical Flat layouts independently of the selected target ABI. In a session
	 * (`stageMemos`) an enum's lanes are last build's while the objects they read are the same.
	 */
	public function new(enums:Array<IrEnum>, objects:Array<IrObject>, pointerBits:Int, target:IrValueLaneTarget,
			?classificationObjects:Array<IrObject>, canonical:Bool = false, ?eligible:Map<String, Bool>,
			?stageMemos:IrStageMemos, ?objectsById:SymbolMap<IrObject>,
			?sharedDecisionPlanner:IrInlineEnumLayout) {
		if (classificationObjects != null && classificationObjects != objects && sharedDecisionPlanner == null) {
			var values = [for (object in classificationObjects) if (object.isValue) object.name => true];
			for (object in objects)
				if (object.isValue && !values.exists(object.name))
					throw new InternalError('Missing canonical value object "${object.name}" for inline enum classification');
		}
		declarations = [for (declaration in enums) declaration.name => declaration];
		if (objectsById != null)
			this.baseObjects = objectsById;
		else {
			var map = new SymbolMap<IrObject>();
			for (object in objects)
				map.set(SymbolTable.intern(object.name), object);
			this.baseObjects = map;
		}
		this.pointerBits = pointerBits;
		this.target = target;
		this.canonical = canonical;
		this.classificationObjects = classificationObjects;
		this.eligible = eligible;
		this.stageMemos = stageMemos;
		this.decisionPlanner = sharedDecisionPlanner;
		laneMemos = stageMemos == null
			? null : stageMemos.inlineEnumLanes(configuration(pointerBits, target, canonical));
	}

	/** Inline enum layout configured from an immutable `TargetCapabilities` descriptor. */
	public static function forCapabilities(enums:Array<IrEnum>, objects:Array<IrObject>,
			capabilities:TargetCapabilities, ?classificationObjects:Array<IrObject>, canonical:Bool = false,
			?eligible:Map<String, Bool>, ?stageMemos:IrStageMemos, ?objectsById:SymbolMap<IrObject>,
			?sharedDecisionPlanner:IrInlineEnumLayout):IrInlineEnumLayout
		return new IrInlineEnumLayout(enums, objects, capabilities.pointerBits, capabilities.lanes(),
			classificationObjects, canonical, eligible, stageMemos, objectsById, sharedDecisionPlanner);

	/** The configuration lanes are laid out in, as text: the pointer width, the target, whether the layouts are canonical. */
	static function configuration(pointerBits:Int, target:IrValueLaneTarget, canonical:Bool):String
		return '$pointerBits $target $canonical';

	/**
	 * Every configuration a build lays lanes out in: each target's own, at its pointer width, and the canonical layouts the
	 * eligibility decides by (HashLink's, at 64 bits).
	 */
	public static function configurations():Array<String> {
		var all = [
			for (caps in TargetCapabilities.laneProfiles())
				configuration(caps.pointerBits, caps.lanes(), false)
		];
		var canonicalCaps = TargetCapabilities.canonical;
		all.push(configuration(canonicalCaps.pointerBits, canonicalCaps.lanes(), true));
		return all;
	}

	/** The canonical decision planner built for this layout, reusable by a second pass over the same declarations. */
	public function sharedDecisionPlanner():Null<IrInlineEnumLayout>
		return decisionPlanner;

	inline function objectOf(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var local = localObjects.get(id);
		return local != null ? local : baseObjects.get(id);
	}

	/**
	 * What the layouts read besides the program's enums and objects, as text: the pointer width, the target, whether the layouts
	 * are canonical, and the classification objects' value layouts.
	 */
	public function inputs():String {
		var known = cachedInputs;
		if (known != null)
			return known;
		var parts = [configuration(pointerBits, target, canonical)];
		var classification = classificationObjects;
		if (classification != null)
			for (object in classification)
				if (object.isValue)
					parts.push(object.name + (object.nativeLayout != null ? " native " : " ")
						+ [for (field in object.fields) field.name + ":"
						+ compiler.ir.IrTypeIdentity.text(IrTypeTools.valueType(field.type))].join(","));
		return cachedInputs = parts.join("\n");
	}

	/** Recursive and disproportionately large enum payloads remain boxed. */
	public function shape(name:String):Null<IrInlineEnumShape> {
		if (rejected.exists(name)) return null;
		if (eligible != null && !eligible.exists(name)) return reject(name);
		var existing = results.get(name);
		if (existing != null) return existing;
		var declaration = declarations.get(name);
		if (declaration == null || declaration.isRecursive == true
			|| recursive(name, name, [], [])) return reject(name);
		if (!canonical) {
			if (decisionPlanner == null)
				decisionPlanner = forCapabilities([for (entry in declarations) entry],
					classificationObjects == null ? [for (object in baseObjects) object] : classificationObjects,
					TargetCapabilities.canonical, null, true, null, stageMemos,
					classificationObjects == null ? baseObjects : null);
			if (decisionPlanner.shape(name) == null) return reject(name);
		}
		var cases:Array<{name:String, object:IrObject}> = [];
		for (index in 0...declaration.cases.length) {
			var constructor = declaration.cases[index], caseName = '$' + 'inline-enum-case:$name:$index';
			var fields:Array<IrObjectField> = [];
			for (parameter in 0...constructor.params.length)
				fields.push({name: '$parameter', type: payloadType(constructor.params[parameter])});
			var object:IrObject = {
				name: caseName,
				isValue: true,
				base: null,
				interfaces: [],
				fields: fields,
				methods: []
			};
			localObjects.set(SymbolTable.intern(caseName), object);
			cases.push({name: constructor.name, object: object});
		}
		var lanes = lanesOf(name, cases), wordBits = lanes.wordBits;
		var mapped:Array<IrInlineEnumCaseShape> = [], scalarWords = 0, references = 0, largest = 0, second = 0;
		for (index in 0...cases.length) {
			var entry = cases[index], payload = lanes.payloads[index];
			mapped.push({
				name: entry.name,
				parameters: [for (field in entry.object.fields) IrTypeTools.valueType(field.type)],
				payload: payload
			});
			if (payload.scalarWords > scalarWords) scalarWords = payload.scalarWords;
			if (payload.references > references) references = payload.references;
			var size = payload.scalarWords + payload.references;
			if (size > largest) {
				second = largest;
				largest = size;
			} else if (size > second) second = size;
		}
		if (canonical && largest > 8 && largest > 2 * (second < 1 ? 1 : second)) return reject(name);
		var fields:Array<IrObjectField> = [{name: "tag", type: I32}];
		for (index in 0...scalarWords) fields.push({name: 'scalar$index', type: wordBits == 64 ? I64 : I32});
		for (index in 0...references) fields.push({name: 'reference$index', type: IrValueLaneReference.type()});
		var valueObject:IrObject = {
			name: VALUE_PREFIX + name,
			isValue: true,
			base: null,
			interfaces: [],
			fields: fields,
			methods: [],
			inlineEnum: name
		};
		localObjects.set(SymbolTable.intern(valueObject.name), valueObject);
		var result:IrInlineEnumShape = {
			name: name,
			wordBits: wordBits,
			scalarWords: scalarWords,
			references: references,
			cases: mapped,
			valueObject: valueObject
		};
		results.set(name, result);
		return result;
	}

	/**
	 * The lanes of the cases of the enum `name`, each case's object in `cases`: in a session last build's while every object they
	 * read is the same shape (`IrInlineEnumLanes.holds`), as they read nothing else but the pointer width and the target; with
	 * `--check-reuse` laid out again and compared.
	 */
	function lanesOf(name:String, cases:Array<{name:String, object:IrObject}>):IrInlineEnumLanes {
		var memos = stageMemos,
			kind = laneMemos,
			key = compiler.ir.IrTypeIds.id(Enum(SymbolTable.intern(name))),
			kept:Null<IrInlineEnumLanes> = kind == null ? null : kind.kept(key);
		if (memos != null && kind != null && kept != null && kept.holds(objectOf, cases.length) && !memos.checks)
			return kind.put(memos.database, key, kept);
		var table = IrObjectTable.ofSymbolMap(baseObjects, localObjects), consulted:Map<String, Bool> = [];
		if (kind != null)
			table.consulted = consulted;
		var lanes = new IrValueLaneLayout(table, pointerBits, target), wordBits = canonical ? 64 : 32;
		for (entry in cases) if (lanes.shape(Obj(SymbolTable.intern(entry.object.name))).scalarWordBits == 64)
			wordBits = 64;
		var payloads = [for (entry in cases) lanes.shape(Obj(SymbolTable.intern(entry.object.name)), wordBits)];
		if (memos == null || kind == null)
			return new IrInlineEnumLanes(wordBits, payloads, [], []);
		var names = [for (read in consulted.keys()) read],
			made = new IrInlineEnumLanes(wordBits, payloads, names, [for (read in names) objectOf(read)]);
		if (kept != null && kept.holds(objectOf, cases.length)) {
			if (!made.same(kept))
				throw new InternalError('--check-reuse: the inline enum layout reused lanes of "$name" that differ from laying them out now');
			return kind.put(memos.database, key, kept);
		}
		return kind.put(memos.database, key, made);
	}

	function reject(name:String):Null<IrInlineEnumShape> {
		rejected.set(name, true);
		return null;
	}

	/** Enum value declarations created while planning the requested shapes, in deterministic order. */
	public function generatedObjects():Array<IrObject> {
		var generated = [for (object in localObjects)
			if (object.inlineEnum != null) object];
		generated.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		return generated;
	}

	/** The mapped form of a source value used in a planned enum payload. */
	public function mappedObject(name:String):Null<IrObject> return objectOf(name);

	/** Nested inline enum values contribute their complete tag and payload as value fields. */
	public function payloadType(type:IrType):IrType return switch type {
		case Enum(nameSym): var name = nameSym.name();
			var nested = shape(name);
			nested == null ? type : Obj(SymbolTable.intern(nested.valueObject.name));
		case Nullable(Enum(nameSym)): var name = nameSym.name();
			var nested = shape(name);
			nested == null ? type : Obj(SymbolTable.intern(nested.valueObject.name));
		// Containers and closures are reference leaves. Preserve their semantic element
		// and call types; a private payload record must not become their public ABI.
		case Array(_), Iterator(_), Function(_, _): type;
		case Obj(nameSym): var name = nameSym.name();
			var object = objectOf(name);
			if (object == null || !object.isValue) type;
			else Obj(SymbolTable.intern(payloadValueObject(object)));
		case Nullable(Obj(nameSym)): var name = nameSym.name();
			var object = objectOf(name);
			if (object == null || !object.isValue) type;
			else Nullable(Obj(SymbolTable.intern(payloadValueObject(object))));
		case Nullable(inner): Nullable(payloadType(inner));
		// A sized payload is held in its compute type.
		default: IrTypeTools.valueType(type);
	};

	/** The mapped type of `object`'s field. An enum in a C layout has no payload (`ProgramNativeLayouts`), and the layout holds its tag. */
	function fieldType(object:IrObject, field:IrObjectField):IrType
		return switch field.type {
			case Enum(name) if (object.nativeLayout != null): EnumTag(name);
			default: payloadType(field.type);
		};

	function payloadValueObject(object:IrObject):String {
		// Reusing a Wasm C layout here would count nine pointers as five 64-bit words.
		// The frontend supplies the independently calculated canonical C layouts; never
		// try to reconstruct them from target-specific offsets or erase their padding.
		if (canonical && object.nativeLayout != null && object.nativeLayout.target != CANONICAL_ABI)
			throw new InternalError('Inline enum classification requires the canonical $CANONICAL_ABI layout for "${object.name}"');
		var existing = valueCopies.get(object.name);
		if (existing != null) return existing;
		var name = object.name;
		valueCopies.set(object.name, name);
		var fields:Array<IrObjectField> = [for (field in object.fields) {
		// A record's field keeps its declared width; only a payload is held in its compute type.
		name: field.name, type: IrTypeTools.declaresWidth(field.type) ? field.type : fieldType(object, field),
			nativeLayout: field.nativeLayout}];
		localObjects.set(SymbolTable.intern(name), {
			name: name,
			isValue: true,
			nativeLayout: object.nativeLayout,
			base: object.base,
			interfaces: object.interfaces,
			fields: fields,
			methods: object.methods,
			boxedValue: object.boxedValue,
			inlineEnum: object.inlineEnum,
			optionalComponents: object.optionalComponents,
			nullableResult: object.nullableResult
		});
		return name;
	}

	function recursive(root:String, current:String, seenEnums:Array<String>, seenObjects:Array<String>):Bool {
		if (seenEnums.indexOf(current) >= 0) return current == root;
		var declaration = declarations.get(current);
		if (declaration == null) return false;
		var next = seenEnums.concat([current]);
		for (constructor in declaration.cases) for (parameter in constructor.params)
			if (contains(root, parameter, next, seenObjects)) return true;
		return false;
	}

	function contains(root:String, type:IrType, seenEnums:Array<String>,
			seenObjects:Array<String>):Bool return switch type {
				case Enum(nameSym): var name = nameSym.name();
					name == root
						|| (seenEnums.indexOf(name) < 0 && recursive(root, name, seenEnums, seenObjects));
				case Nullable(inner): contains(root, inner, seenEnums, seenObjects);
				case Obj(nameSym): var name = nameSym.name();
					var object = objectOf(name), found = false;
					if (object != null && object.isValue && seenObjects.indexOf(name) < 0)
						for (field in object.fields) if (contains(root, IrTypeTools.valueType(field.type), seenEnums,
							seenObjects.concat([name]))) found = true;
					found;
				default: false;
			};
}

/**
 * The lanes `IrInlineEnumLayout.shape` laid out for the cases of one enum: the payload word width, each case's payload, and the
 * objects the layout read by name (null where none was found), which it is a function of besides the pointer width and target.
 */
class IrInlineEnumLanes {
	public final wordBits:Int;
	public final payloads:Array<IrValueLaneShape>;

	final names:Array<String>;
	final objects:Array<Null<IrObject>>;

	public function new(wordBits:Int, payloads:Array<IrValueLaneShape>, names:Array<String>,
			objects:Array<Null<IrObject>>) {
		this.wordBits = wordBits;
		this.payloads = payloads;
		this.names = names;
		this.objects = objects;
	}

	/** Whether the enum's `cases` objects, laid out against `lookup`, would read what these were laid out from. */
	public function holds(lookup:(String) -> Null<IrObject>, cases:Int):Bool {
		if (cases != payloads.length)
			return false;
		for (index in 0...names.length) {
			var now = lookup(names[index]), then = objects[index];
			if (now == null || then == null ? now != then : !IrObjectTools.sameShape(now, then))
				return false;
		}
		return true;
	}

	/** Whether two layouts of an enum's lanes are the same, for `--check-reuse`. */
	public function same(other:IrInlineEnumLanes):Bool {
		if (wordBits != other.wordBits || payloads.length != other.payloads.length)
			return false;
		for (index in 0...payloads.length)
			if (!IrValueLaneLayout.sameShape(payloads[index], other.payloads[index]))
				return false;
		return true;
	}
}
