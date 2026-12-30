// A String never reflects the hash string maps keep in it. On HashLink its one reflected field is its data, it has no
// `length` to read dynamically, and the Wasm targets reflect no fields.
import runtime.DynamicAccess;

function main():Int {
	var text:Dynamic = "ab" + "c";
	var keys:Map<String, Int> = [];
	keys.set(text, 1);
	var fields = DynamicAccess.fields(text);
	#if !wasm
	if (fields.join(",") != "bytes")
		return 1;
	#end
	return fields.indexOf("hash") < 0
		&& !DynamicAccess.hasField(text, "hash")
		&& DynamicAccess.field(text, "length") == null
		&& keys.get("abc") == 1 ? 42 : 1;
}
