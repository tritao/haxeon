package compiler.backend.hl.lower;

import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.backend.hl.lower.HlLower;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import runtime.ValueText;

/** Object, enum and interface types: the declarations functions refer to. */
@:allow(compiler.backend.hl.lower)
class HlDeclarationLower {
	/**
	 * Lowers the program's declarations into the tables, before any function: its enum, interface and object types, its globals and
	 * the natives, with `runtimeEnums` the enums that need boxed descriptors.
	 */
	static function lowerDeclarations(lower:HlLower, program:IrProgram, runtimeEnums:Array<compiler.ir.Ir.IrEnum>,
			runtimeNatives:Array<IrNative>):Void {
		// Patches cannot add object types, so every base module carries String.
		HlSymbolLower.internType(lower, IrType.Bytes);
		var boxedEnums = [for (declaration in runtimeEnums) declaration.name => true];
		for (declaration in program.enums)
			if (!boxedEnums.exists(declaration.name))
				lower.symbols.internScalarEnumTag(declaration.name);
		for (enumDecl in runtimeEnums)
			lower.symbols.reserveEnum(enumDecl);
		for (interfaceDecl in program.interfaces) {
			lower.symbols.reserveInterface(interfaceDecl.name);
			lower.interfaceBases.set(interfaceDecl.name, interfaceDecl.bases);
		}
		for (object in program.objects)
			lower.symbols.reserveObject(object.name);
		if (lower.fieldReserve > 0)
			lower.nativeVisible = nativeVisibleObjects(program.objects, [runtimeNatives, lower.cCallNatives]);
		var enumById = new SymbolMap<Int>();
		for (enumDecl in runtimeEnums) {
			var idx = lower.symbols.internEnum(enumDecl);
			lower.enumTypeIndices.set(enumDecl.name, idx);
			// A tag type names the enum's constants, so it goes with the declaration, whichever functions hold a tag.
			if (compiler.ir.passes.enums.IrEnumTagStorage.eligible(enumDecl))
				HlSymbolLower.internType(lower, IrType.EnumTag(SymbolTable.intern(enumDecl.name)));
			enumById.set(SymbolTable.intern(enumDecl.name), idx);
		}
		lower.enumTypeIndicesById = enumById;
		var pendingInterfaces = program.interfaces.copy();
		while (pendingInterfaces.length > 0) {
			var progressed = false;
			var remainingInterfaces:Array<compiler.ir.Ir.IrInterface> = [];
			for (interfaceDecl in pendingInterfaces) {
				var ready = true;
				for (base in interfaceDecl.bases)
					if (!lower.symbols.hasInterface(base))
						ready = false;
				if (ready) {
					lower.symbols.internInterface(interfaceDecl);
					progressed = true;
				} else
					remainingInterfaces.push(interfaceDecl);
			}
			if (!progressed)
				throw new InternalError('Unable to order interface bases');
			pendingInterfaces = remainingInterfaces;
		}
		defineObjects(lower, program.objects, valueObjectsOf(program));
		var objectById = new SymbolMap<Int>();
		for (name => index in lower.objectTypeIndices)
			objectById.set(SymbolTable.intern(name), index);
		lower.objectTypeIndicesById = objectById;
		for (field in program.staticFields)
			lower.symbols.internGlobal(field.name, field.type);
		HlNativeLower.lowerNatives(lower, runtimeNatives, true);
	}

	/**
	 * Takes away the globals lowering made for functions of `extended` that no function of this build names, `lowered` with the
	 * indices `indices`, of which the ones at `changed` are others than there: a build that makes its own tables has none of them,
	 * and a section would still own them.
	 */
	static function dropUnnamedGlobals(lower:HlLower,
			extended:compiler.backend.hl.incremental.HlRelocations.HlLoweredTables,
			lowered:Array<compiler.backend.hl.incremental.HlLoweredFunction>, indices:Array<Int>,
			changed:Null<Array<Int>>, answers:compiler.backend.hl.incremental.HlRequestAnswers):Void {
		var before = extended.functionIndices;
		if (before == null)
			return;
		// By request, the global it made when a function no longer asks it, or null.
		var names:Array<Null<String>> = [], left = 0;
		function compare(was:compiler.backend.hl.incremental.HlLoweredFunction,
				kept:Null<compiler.backend.hl.incremental.HlLoweredFunction>):Void {
			if (kept != null && kept.requests.isSame(was.requests))
				return;
			for (index in 0...was.requests.length) {
				var key = was.requests.key(index);
				if (lower.requestKeys.table(key) == compiler.backend.hl.incremental.HlRequestKeys.GLOBALS
					&& (key >= names.length || names[key] == null)) {
					var name = switch lower.requestKeys.request(key) {
						case GlobalSlot(name, _, _): name;
						case EnumValue(enumName, constructor, _) if (!lower.symbols.hasEnumTag(enumName)):
							HlSymbolTable.enumConstant(enumName, constructor);
						default: null;
					};
					if (name != null) {
						if (key >= names.length)
							names.resize(key + 1);
						names[key] = name;
						left++;
					}
				}
			}
		}
		if (before == indices && changed != null)
			for (position in changed)
				compare(extended.lowered[position], lowered[position]);
		else {
			var now:Array<Null<compiler.backend.hl.incremental.HlLoweredFunction>> = [];
			for (position in 0...lowered.length) {
				var index = indices[position];
				if (index >= now.length)
					now.resize(index + 1);
				now[index] = lowered[position];
			}
			for (position in 0...before.length) {
				var index = before[position];
				compare(extended.lowered[position], index < now.length ? now[index] : null);
			}
		}
		if (left == 0)
			return;
		for (entry in lowered) {
			if (left == 0)
				return;
			for (index in 0...entry.requests.length) {
				var key = entry.requests.key(index);
				if (key < names.length && names[key] != null) {
					names[key] = null;
					left--;
				}
			}
		}
		var gone:Array<String> = [];
		for (key in 0...names.length) {
			var name = names[key];
			if (name != null) {
				gone.push(name);
				answers.forget(key);
			}
		}
		lower.symbols.retireGlobals(gone);
	}

	/** Takes what lowering made of declarations that read the same as this build's, or that it goes on from (`extendDeclarations`). */
	static function takeDeclarations(lower:HlLower,
			kept:compiler.backend.hl.incremental.HlRelocations.HlLoweredDeclarations):Void {
		lower.objectTypeIndices = kept.objectTypes;
		lower.enumTypeIndices = kept.enumTypes;
		lower.interfaceBases = kept.interfaceBases;
		lower.view.share(kept.objectsByName);
		lower.nativeVisible = kept.nativeVisible;
	}

	/**
	 * Lowers what `changes` says this build's declarations add to or change of those it took (`takeDeclarations`), into tables that
	 * start as `extended`. Returns the types that are defined otherwise than there, or no more. Under `--check-reuse` it lowers every object
	 * again, and one that `changes` leaves out must have the type it had.
	 */
	static function extendDeclarations(lower:HlLower, program:IrProgram,
			changes:compiler.backend.hl.incremental.HlRelocations.HlDeclarationChanges,
			extended:HlSymbolTable, runtimeNatives:Array<IrNative>):Array<Int> {
		var defined = lower.view.defined().copy(),
			types = lower.objectTypeIndices.copy(),
			objects = lower.checkingLinks ? program.objects : changes.objects,
			redefined:Array<Int> = [];
		for (name in changes.retired) {
			var index = types.get(name);
			if (index != null)
				redefined.push(index);
			lower.symbols.retireObject(name);
			defined.remove(SymbolTable.intern(name));
			types.remove(name);
		}
		for (object in objects) {
			lower.symbols.reopenObject(object.name);
			types.remove(object.name);
		}
		lower.objectTypeIndices = types;
		lower.view.share(defined);
		for (object in objects)
			lower.symbols.reserveObject(object.name);
		var string = lower.symbols.renumberString();
		if (string >= 0)
			redefined.push(string);
		defineObjects(lower, objects, valueObjectsOf(program));
		lower.symbols.retireGlobals(changes.retiredFields);
		for (field in changes.staticFields)
			lower.symbols.internGlobal(field.name, field.type);
		var listed:Map<String, Bool> = [for (object in changes.objects) object.name => true];
		for (object in objects) {
			var index = lower.objectTypeIndices.get(object.name);
			// A type these tables add is new to every reader of them.
			if (index == null || index >= extended.types.length
				|| HlSymbolTable.sameType(lower.symbols.types[index], extended.types[index]))
				continue;
			if (!listed.exists(object.name))
				throw new InternalError('--check-reuse: ${object.name} reads as it did, but its type differs');
			redefined.push(index);
		}
		return redefined;
	}

	static function valueObjectsOf(program:IrProgram):SymbolMap<Bool> {
		var valueObjects = new SymbolMap<Bool>();
		for (object in program.objects)
			if (object.isValue)
				valueObjects.set(SymbolTable.intern(object.name), true);
		return valueObjects;
	}

	/** Defines the types of `objects`, each once its base and the objects its fields hold are known. */
	static function defineObjects(lower:HlLower, objects:Array<IrObject>, valueObjects:SymbolMap<Bool>):Void {
		var pending = objects;
		while (pending.length > 0) {
			var progressed = false;
			var remaining:Array<IrObject> = [];
			for (object in pending) {
				var ready = true;
				if (object.base != null) {
					var baseName = ValueText.of(object.base);
					ready = lower.objectTypeIndices.exists(baseName) || lower.symbols.hasObjectMethods(baseName);
				}
				var fieldsReady = true;
				for (field in object.fields)
					if (!HlObjectLower.objectTypeReady(lower, field.type))
						fieldsReady = false;
				if (ready && fieldsReady) {
					lower.view.defineWithId(object, SymbolTable.intern(object.name));
					lower.objectTypeIndices.set(object.name,
						lower.symbols.internObject(object, lower.functionIndices, valueObjects,
						implementedInterfaces(lower, object),
						reservedSlots(lower, object),
						lower.typedInterfaces.entries.get(object.name)));
					progressed = true;
				} else
					remaining.push(object);
			}
			if (!progressed) {
				var sample = pending[0];
				throw new InternalError('Unable to order object metadata dependencies (first: ${sample.name}, base: ${sample.base})');
			}
			pending = remaining;
		}
	}

	/**
	 * A live build reserves slots in every object a patch can add fields to: not value objects, which other objects hold
	 * inline, not objects natives lay out, and not closure environments, whose captures a patch cannot change.
	 */
	static function reservedSlots(lower:HlLower, object:IrObject):Int {
		if (lower.fieldReserve <= 0
			|| object.isValue
			|| object.nativeLayout != null
			|| object.name.startsWith(compiler.semantic.LambdaName.ENVIRONMENT_PREFIX)
			|| {
				var id = SymbolTable.known(object.name);
				!id.isNone() && lower.nativeVisible.exists(id);
			})
				return 0;
		for (field in object.fields)
			if (field.nativeLayout != null)
				return 0;
		return lower.fieldReserve;
	}

	/**
	 * The objects a native's arguments or result reach. HashLink checks a native's signature when it loads a module, and
	 * the signature spells out every field of an object it reaches, through bases, fields, nullables and functions
	 * (`append_type` in module.c), so reserved slots there would not match the library's declared signature.
	 */
	public static function nativeVisibleObjects(objects:Array<IrObject>,
			natives:Array<Array<IrNative>>):SymbolMap<Bool> {
		var byId = new SymbolMap<IrObject>(),
			visible = new SymbolMap<Bool>(),
			pending:Array<IrType> = [];
		for (object in objects)
			byId.set(SymbolTable.intern(object.name), object);
		for (group in natives)
			for (native in group) {
				for (argument in native.arguments)
					pending.push(argument);
				pending.push(native.result);
			}
		while (pending.length > 0) {
			var type = pending.pop();
			switch type {
				case Obj(id):
					var object = id.isNone() ? null : byId.get(id);
					while (object != null && !visible.exists(id)) {
						visible.set(id, true);
						for (field in object.fields)
							pending.push(field.type);
						var base = object.base;
						if (base == null)
							object = null;
						else {
							id = SymbolTable.known(base);
							object = id.isNone() ? null : byId.get(id);
						}
					}
				case Nullable(element):
					pending.push(element);
				case Function(arguments, result):
					for (argument in arguments)
						pending.push(argument);
					pending.push(result);
				default:
			}
		}
		return visible;
	}

	/**
	 * Every interface `object` implements, directly or through interface bases, that its base class does not already provide: what its
	 * type lists for the runtime's reflective test (`hx_implements` walks the bases for theirs).
	 */
	static function implementedInterfaces(lower:HlLower, object:IrObject):Array<String> {
		var inherited = new SymbolMap<Bool>();
		var baseName = object.base == null ? "" : ValueText.of(object.base);
		while (!baseName.isEmpty() && lower.view.hasObject(baseName)) {
			var base = lower.view.object(baseName);
			if (base == null)
				break;
			for (name in closeInterfaces(lower, base.interfaces))
				inherited.set(SymbolTable.intern(name), true);
			baseName = base.base == null ? "" : ValueText.of(base.base);
		}
		return [
			for (name in closeInterfaces(lower, object.interfaces))
				if (!inherited.exists(SymbolTable.intern(name))) name
		];
	}

	static function closeInterfaces(lower:HlLower, names:Array<String>):Array<String> {
		var result:Array<String> = [], seen = new SymbolMap<Bool>();
		function visit(name:String):Void {
			var id = SymbolTable.intern(name);
			if (seen.exists(id))
				return;
			seen.set(id, true);
			result.push(name);
			var bases = lower.interfaceBases.get(name);
			if (bases != null)
				for (base in bases)
					visit(base);
		}
		for (name in names)
			visit(name);
		return result;
	}
}
