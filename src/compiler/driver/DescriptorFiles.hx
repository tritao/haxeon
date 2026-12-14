package compiler.driver;

import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptorCodec;
import sys.FileSystem;
import sys.io.File;

/**
 * Writes the `.descriptors` and `.descriptors.json` files beside a module, and leaves them unwritten when the module's
 * published files are those the session wrote last, from descriptors with the same hashes in the same order: an edit seldom
 * changes a struct, and each descriptor's `hash` covers all it encodes. A compile server stages a build's files and publishes
 * those written (`CompilerServer`), so files left unwritten keep the published ones. Only the hashes are kept; the published
 * files are the encodings.
 */
@:nullSafety(Strict)
class DescriptorFiles {
	var published:Null<String> = null;
	var hashes:Array<String> = [];

	public function new() {}

	/**
	 * Writes the descriptor files of the module at `output`, published at `published` (the same path outside a server), unless
	 * the published ones are already those of `descriptors`.
	 */
	public function write(output:String, published:String, descriptors:Array<NativeTypeDescriptorData>):Void {
		if (published == this.published && same(descriptors) && FileSystem.exists(published + ".descriptors")
			&& FileSystem.exists(published + ".descriptors.json"))
			return;
		this.published = null;
		File.saveBytes(output + ".descriptors", NativeTypeDescriptorCodec.encode(descriptors));
		File.saveContent(output + ".descriptors.json", NativeTypeDescriptorCodec.toJson(descriptors));
		this.published = published;
		hashes = [for (descriptor in descriptors) descriptor.hash];
	}

	/** Forgets what was written: a build that failed did not publish its files. */
	public function forget():Void
		published = null;

	function same(descriptors:Array<NativeTypeDescriptorData>):Bool {
		if (descriptors.length != hashes.length)
			return false;
		for (index in 0...descriptors.length)
			if (descriptors[index].hash != hashes[index])
				return false;
		return true;
	}
}
