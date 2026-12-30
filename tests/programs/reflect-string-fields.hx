// A String never reflects the hash string maps keep in it. On HashLink its one reflected field is its data, it has no
// `length` to read dynamically, and the Wasm targets reflect no fields.
function main():Int {
	var text:Dynamic = "ab" + "c";
	var keys:Map<String, Int> = [];
	keys.set(text, 1);
	var fields = Reflect.fields(text);
	#if !wasm
	if (fields.join(",") != "bytes")
		return 1;
	#end
	return fields.indexOf("hash") < 0
		&& !Reflect.hasField(text, "hash")
		&& Reflect.field(text, "length") == null
		&& keys.get("abc") == 1 ? 42 : 1;
}
