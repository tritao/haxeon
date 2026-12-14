package compiler.core;

/**
 * A map seen only to read: the map counterpart of `haxe.ds.ReadOnlyArray`, which stock Haxe has no map for. An empty value shared by
 * every owner without entries has this type, so no owner can write into what the others see. Like `ReadOnlyArray` it forwards to
 * the map, so it reads and loops as the map does. `copy` gives a map of its own to write to.
 */
@:forward(get, exists, keys, iterator, keyValueIterator, copy, size)
@:arrayAccess
@:nullSafety(Strict)
abstract ReadOnlyMap<K, V>(Map<K, V>) from Map<K, V> {}
