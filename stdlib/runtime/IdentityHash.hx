package runtime;

/**
 * The identity hash of a managed object (a class or interface instance, a String, an array), for tables keyed by
 * reference identity: well mixed, and the same for as long as the object lives; two objects equal by value hash apart
 * like any two objects. Null hashes to 0. HashLink takes it from the collector (`hl_gc_obj_hash`), which keeps it across
 * a block move; wasm32 mixes the address, which its collector never moves; Wasm GC numbers an object from a counter the
 * first time it is hashed and keeps the number in the object's header. A Wasm GC value outside the class hierarchy (a
 * String, an array) hashes to 0: a table still finds it by identity, after probing past the others.
 */
@:hlNative("haxeon_runtime", "__identity_hash")
extern function of<T>(value:T):Int;
