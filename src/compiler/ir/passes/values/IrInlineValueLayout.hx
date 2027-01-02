package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectFieldNativeLayout;
import compiler.ir.Ir.IrType;
import compiler.ir.IrObjectTable;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import runtime.NumberText;
import std.text.StringBuilder;

/** One storage slot in a recursively flattened value. */
typedef IrInlineValueSlot = {
	/** Source field names from the value root; an optional's flag uses the optional's path. */
	final path:Array<String>;
	final type:IrType;
	final isPresence:Bool;
	/** Native scalar storage metadata, if this leaf belongs to a native-layout value. */
	final nativeLayout:Null<IrObjectFieldNativeLayout>;
	/**
	 * The type the slot's field declares, its width type where it has one (docs/design/DECLARED_WIDTHS.md); `type` is the
	 * compute type a value of it is held in. A field made of the slot declares this type.
	 */
	final declared:IrType;
}

/** Cached slot-name trie node (per-thread, immutable strings once populated). */
private class SlotNameNode {
	public var value:Null<String> = null;
	public var present:Null<String> = null;
	public var children:Null<Map<String, SlotNameNode>> = null;

	public function new() {}
}

/**
 * Backend-independent shape of an inline value. References, arrays and ordinary objects stay single slots; nested value
 * objects expand recursively. Optional values contribute a presence slot followed by their payload slots. Keeping the
 * source path separate from the generated physical name lets field-place lowering preserve aliases and diagnostics.
 */
class IrInlineValueLayout {
	@:processWide("per-thread trie of pure deterministic slot-name strings, released by IrThreadScratch")
	static final slotCache = new std.thread.ThreadLocal<Null<Map<String, SlotNameNode>>>();

	/** Releases the calling thread's cached inline-value slot-name trie. */
	public static function releaseThreadScratch():Void
		slotCache.value = null;

	final objects:IrObjectTable;

	public function new(objects:IrObjectTable)
		this.objects = objects;

	/**
	 * The text of the value objects' declarations among `objects`, in their order: what a rewrite reads of the program when it
	 * reads which objects are values and their layouts, so a memoized rewrite states it as one fact (`declarationsFact`).
	 */
	public static function valueDeclarations(objects:Array<IrObject>):String {
		var parts:Array<String> = [];
		for (object in objects)
			if (object.isValue)
				valueDeclaration(object, parts);
		return parts.join("\n");
	}

	/** The lines of `valueDeclarations` of the value object `object`, added to `parts`. */
	public static function valueDeclaration(object:IrObject, parts:Array<String>):Void {
		parts.push('value ${object.name} ${object.base} ${object.nativeLayout}');
		for (field in object.fields)
			parts.push('field ${field.name} ${IrTypeIdentity.text(field.type)} ${field.nativeLayout}');
	}

	/** A fact's value naming `valueDeclarations(objects)` and `extra` in `stageMemos`'s session, computed when asked; 0 without one. */
	public static function declarationsFact(objects:Array<IrObject>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>, extra = ""):() -> Int {
		if (stageMemos == null)
			return () -> 0;
		var knownMemos:compiler.ir.reuse.IrStageMemos = stageMemos;
		var facts = knownMemos.stageFacts;
		return () -> {
			if (extra == "") {
				var cached = knownMemos.valueDeclarationsCache.get();
				if (cached != null && cached.objects == objects)
					return cached.factId;
				var factId = facts.intern(valueDeclarations(objects));
				knownMemos.valueDeclarationsCache.set({objects: objects, factId: factId});
				return factId;
			}
			return facts.intern(valueDeclarations(objects) + extra);
		};
	}

	/**
	 * The text of the layout of the value object `name`: its lines of `valueDeclarations` and those of each value object its
	 * fields hold, by value or optional, transitively, each once in the order first reached; "" when `name` is no value object.
	 * What a rewrite reads of the declarations for a value of type `name` (`slots`, whether it is a value), so a memoized rewrite
	 * states it as one fact per object its types name (`layoutFacts`): an edit of a value object changes only the facts of the
	 * objects that reach it, where `declarationsFact` changes with any.
	 */
	public function layoutText(name:String):String {
		var parts:Array<String> = [], seen:Map<String, Bool> = [];
		function reach(type:IrType):Void
			switch type {
				case Obj(objectSym): var object = objectSym.name();
					var declaration = objects.get(object);
					if (declaration == null || !declaration.isValue || seen.exists(object))
						return;
					seen.set(object, true);
					valueDeclaration(declaration, parts);
					for (field in declaration.fields)
						reach(field.type);
				case Nullable(inner):
					reach(inner);
				default:
			}
		reach(Obj(SymbolTable.intern(name)));
		return parts.join("\n");
	}

	/**
	 * The facts' values of the layouts by object name (`layoutText` of the table `layouts` gives) in `stageMemos`'s session, each
	 * computed once when first asked for; 0 without a session, where nothing checks a fact again. Asked for on one thread only.
	 */
	public static function layoutFacts(@:escaping layouts:() -> IrInlineValueLayout,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):(String) -> Int {
		if (stageMemos == null)
			return _ -> 0;
		var facts = stageMemos.stageFacts, made:Map<String, Int> = [];
		return name -> {
			var id = made.get(name);
			if (id == null)
				made.set(name, id = facts.intern(layouts().layoutText(name)));
			id;
		};
	}

	public function slots(type:IrType):Array<IrInlineValueSlot> {
		var result:Array<IrInlineValueSlot> = [];
		append(type, [], [], null, result);
		return result;
	}

	function append(declared:IrType, path:Array<String>, visiting:Array<String>,
			nativeLayout:Null<IrObjectFieldNativeLayout>, result:Array<IrInlineValueSlot>):Void {
		switch declared {
			case Nullable(Obj(nameSym)) if (isValue(nameSym.name())): var name = nameSym.name();
				result.push({
					path: path.copy(),
					type: Bool,
					isPresence: true,
					nativeLayout: null,
					declared: Bool
				});
				append(Obj(SymbolTable.intern(name)), path, visiting, null, result);
			case Obj(nameSym) if (isValue(nameSym.name())): var name = nameSym.name();
				if (visiting.indexOf(name) >= 0)
					throw new InternalError('Value layout contains a by-value cycle at "$name"');
				var object = objects.get(name);
				if (object == null)
					throw new InternalError('Missing value object "$name"');
				// One path and one list of the objects entered, grown and shrunk as the walk goes; a slot copies its path.
				visiting.push(name);
				for (field in object.fields) {
					path.push(field.name);
					append(field.type, path, visiting, field.nativeLayout, result);
					path.pop();
				}
				visiting.pop();
			default:
				result.push({
					path: path.copy(),
					type: IrTypeTools.valueType(declared),
					isPresence: false,
					nativeLayout: nativeLayout,
					declared: declared
				});
		}
	}

	function isValue(name:String):Bool {
		var object = objects.get(name);
		return object != null && object.isValue;
	}

	/** A collision-free internal identifier, independent of source field spelling. Cached per thread. */
	public static function slotName(prefix:String, path:Array<String>, presence:Bool):String {
		var roots = slotCache.value;
		if (roots == null) {
			roots = new Map<String, SlotNameNode>();
			slotCache.value = roots;
		}
		var current:SlotNameNode;
		var foundRoot = roots.get(prefix);
		if (foundRoot == null) {
			current = new SlotNameNode();
			roots.set(prefix, current);
		} else {
			current = foundRoot;
		}
		for (part in path) {
			var children = current.children;
			if (children == null) {
				children = new Map<String, SlotNameNode>();
				current.children = children;
			}
			var foundChild = children.get(part);
			if (foundChild == null) {
				var created = new SlotNameNode();
				children.set(part, created);
				current = created;
			} else {
				current = foundChild;
			}
		}
		var cached = presence ? current.present : current.value;
		if (cached != null)
			return cached;
		var buf = new StringBuilder();
		buf.appendChar('$'.code);
		buf.append('inline:');
		buf.append('${prefix.byteLength()}');
		buf.append(':');
		buf.append(prefix);
		for (part in path) {
			buf.append(':');
			buf.append('${part.byteLength()}');
			buf.append(':');
			buf.append(part);
		}
		buf.append(presence ? ':present' : ':value');
		var built = buf.toString();
		if (presence)
			current.present = built;
		else
			current.value = built;
		return built;
	}

	/** The flag's (`presence`) or the payload's slot of a field `name` stored as an optional scalar: its own slots, no path. */
	public static function fieldSlot(name:String, presence:Bool):String
		return slotName(name, [], presence);

	/** The field a slot `fieldSlot` named stands for, or "" for any other name. */
	public static function fieldOfSlot(name:String):String {
		var parts = slotParts(name);
		return parts != null && parts.length == 1 ? parts[0] : "";
	}

	/**
	 * The source path a physical field path stands for: each part that `slotName` built is replaced by its prefix and slot
	 * path, so a field flattened into its owner reads as the path through the value it came from.
	 */
	public static function sourcePath(path:Array<String>):Array<String> {
		var result:Array<String> = [];
		for (part in path) {
			var parts = slotParts(part);
			result = result.concat(parts == null ? [part] : sourcePath(parts));
		}
		return result;
	}

	/** The prefix and slot path `name` was built from by `slotName`, or null when `slotName` did not build it. */
	static function slotParts(name:String):Null<Array<String>> {
		var head = '$' + 'inline:';
		if (!name.startsWith(head))
			return null;
		var bytes = name.utf8Bytes(), parts:Array<String> = [], position = head.byteLength();
		while (true) {
			var colon = position;
			while (colon < bytes.length && bytes.get(colon) != ':'.code)
				colon++;
			if (colon == bytes.length)
				return null;
			var length = NumberText.parseIntPrefix(name.slice(bytes.textIndex(position), bytes.textIndex(colon)));
			if (length == null || length < 0 || colon + 1 + length > bytes.length)
				return null;
			parts.push(name.slice(bytes.textIndex(colon + 1), bytes.textIndex(colon + 1 + length)));
			position = colon + 1 + length;
			var rest = name.slice(bytes.textIndex(position));
			if (rest == ':value' || rest == ':present')
				return parts;
			if (position == bytes.length || bytes.get(position) != ':'.code)
				return null;
			position++;
		}
	}
}
