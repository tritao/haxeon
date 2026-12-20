// A generic extern's native takes and gives its type parameters erased, and each call reads the result back as the type it
// instantiates; a module function's type parameter the arguments do not give is the expected result's.
typedef Node = {name:String, depth:Int};

@:only(hl) @:hlNative("std", "hoalloc")
extern function alloc():runtime.NativeHandle<"hl_obj_map">;

@:only(hl) @:hlNative("std", "hoset")
extern function put<K, V>(map:runtime.NativeHandle<"hl_obj_map">, key:K, value:V):Void;

@:only(hl) @:hlNative("std", "hoget")
extern function take<K, V>(map:runtime.NativeHandle<"hl_obj_map">, key:K):Null<V>;

function empty<T>():Array<T>
	return [];

function main():Int {
	var map = alloc();
	var first:Node = {name: "first", depth: 1}, second:Node = {name: "second", depth: 2};
	put(map, first, 40);
	put(map, second, second);
	var count:Null<Int> = take(map, first), node:Null<Node> = take(map, second);
	if (count == null || node == null || node != second)
		return 1;
	var nodes:Array<Node> = empty();
	nodes.push(node);
	return count + nodes[0].depth;
}
