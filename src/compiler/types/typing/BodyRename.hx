package compiler.types.typing;

import compiler.types.TypedAst.TypedLocal;

/**
 * The names a generic body's one typing gave after its declaration (`GenericBody`), given after the function one of its
 * representations is instead. Typing writes the name of the function it types into the names of what it makes for it: its
 * lambdas (`$lambda:<name>:...`), their environments and the cells they share, the adapters and temporaries it generates
 * (`$<kind>:<name>:...`), and into the origin of what it asks for. A name is renamed where the declaration's name is a whole
 * segment of it, between colons; anything else keeps its name, and a local that keeps its name stays the same local.
 */
class BodyRename {
	/** The declaration's name, which the body's typing wrote. */
	public final from:String;

	/** The name of the function the representation is. */
	public final to:String;

	/** The locals renamed so far: a local renamed twice is one local. */
	final locals = new haxe.ds.ObjectMap<TypedLocal, TypedLocal>();

	public function new(from:String, to:String) {
		this.from = from;
		this.to = to;
	}

	/** `name` with each whole segment that is the declaration's name replaced by the function's. */
	public function name(name:String):String {
		var found = name.find(from);
		if (found == null)
			return name;
		var bytes = name.utf8Bytes(), length = from.byteLength();
		var renamed:Null<StringBuf> = null, kept = name.startIndex();
		while (found != null) {
			var at = name.slice(name.startIndex(), found).byteLength(), end = at + length;
			var next = name.indexAfter(found);
			if ((at == 0 || bytes.get(at - 1) == ":".code) && (end == bytes.length || bytes.get(end) == ":".code)) {
				if (renamed == null)
					renamed = new StringBuf();
				renamed.add(name.slice(kept, found));
				renamed.add(to);
				kept = bytes.textIndex(end);
				next = kept;
			}
			found = name.find(from, next);
		}
		if (renamed == null)
			return name;
		renamed.add(name.slice(kept));
		return renamed.toString();
	}

	/** `local` renamed as `name` renames its text: itself where the text keeps its name. */
	public function local(local:TypedLocal):TypedLocal {
		var known = locals.get(local);
		if (known != null)
			return known;
		var text = name(local.text), made = text == local.text ? local : new TypedLocal(text, local.sourceName);
		made.asyncSlot = local.asyncSlot;
		locals.set(local, made);
		return made;
	}
}
