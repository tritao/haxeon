package compiler.syntax;

import compiler.core.QualifiedName;
import compiler.core.Symbol.SymbolTable;
import std.bytes.Bytes;

/**
 * Identifier names, one `String` per distinct name: a name read again is found from its bytes, without making a string.
 * Names outlive the syntax they are read from (they become the names of fields, functions and types), so sharing them
 * keeps one copy alive instead of one per occurrence; so does sharing the dotted paths made of them (`member`). Identifiers are
 * ASCII, so a name's bytes are its characters.
 */
class NameTable {
	var names:Array<Null<String>>;
	var hashes:Array<Int>;
	var mask:Int;
	var count = 0;

	public function new() {
		var size = 4096;
		names = [for (_ in 0...size) null];
		hashes = [for (_ in 0...size) 0];
		mask = size - 1;
	}

	/** The name spelled by `source`'s bytes from `start` to `end`, made the first time it is read. */
	public function intern(source:Bytes, start:Int, end:Int):String {
		var hash = 0x811c9dc5;
		for (index in start...end)
			hash = (hash ^ source.get(index)) * 0x01000193;
		var slot = hash & mask;
		while (true) {
			var name = names[slot];
			if (name == null)
				break;
			if (hashes[slot] == hash && spells(name, source, start, end))
				return name;
			slot = (slot + 1) & mask;
		}
		var name = SymbolTable.shared(source.getString(start, end - start));
		add(slot, name, hash);
		return name;
	}

	/**
	 * The dotted path `owner + "." + member`, made the first time it is read: a path is read part by part, and each part of one
	 * read before is found from the characters of the two.
	 */
	public function member(owner:String, member:String):String {
		var hash = 0x811c9dc5;
		for (index in 0...owner.byteLength())
			hash = (hash ^ owner.utf8Bytes().get(index)) * 0x01000193;
		hash = (hash ^ ".".code) * 0x01000193;
		for (index in 0...member.byteLength())
			hash = (hash ^ member.utf8Bytes().get(index)) * 0x01000193;
		var slot = hash & mask;
		while (true) {
			var name = names[slot];
			if (name == null)
				break;
			if (hashes[slot] == hash && QualifiedName.isMember(name, owner, member))
				return name;
			slot = (slot + 1) & mask;
		}
		var name = SymbolTable.shared(owner + "." + member);
		add(slot, name, hash);
		return name;
	}

	function add(slot:Int, name:String, hash:Int):Void {
		names[slot] = name;
		hashes[slot] = hash;
		count++;
		if (count * 2 > mask)
			grow();
	}

	static function spells(name:String, source:Bytes, start:Int, end:Int):Bool {
		var length = name.byteLength();
		if (length != end - start)
			return false;
		for (index in 0...length)
			if (name.utf8Bytes().get(index) != source.get(start + index))
				return false;
		return true;
	}

	function allocate(size:Int):Void {
		names = [for (_ in 0...size) null];
		hashes = [for (_ in 0...size) 0];
		mask = size - 1;
	}

	function grow():Void {
		var oldNames = names, oldHashes = hashes;
		allocate(oldNames.length * 2);
		for (index in 0...oldNames.length) {
			var name = oldNames[index];
			if (name == null)
				continue;
			var slot = oldHashes[index] & mask;
			while (names[slot] != null)
				slot = (slot + 1) & mask;
			names[slot] = name;
			hashes[slot] = oldHashes[index];
		}
	}
}
