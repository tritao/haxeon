package compiler.core;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;

/** `OverlayMap` keyed by `SymbolId`. */
class OverlaySymbolMap<V> {
	public final base:SymbolMap<V>;

	final delta:Null<SymbolMap<Null<V>>>;
	final deltaSize:Int;

	public function new(base:SymbolMap<V>, ?delta:SymbolMap<Null<V>>, deltaSize = 0) {
		this.base = base;
		this.delta = delta;
		this.deltaSize = deltaSize;
	}

	public inline function get(key:SymbolId):Null<V> {
		var changed = delta;
		return changed != null && changed.exists(key) ? changed.get(key) : base.get(key);
	}

	/** This map with each key of `changes` set to its value, or removed where the value is null. */
	public function updated(changes:SymbolMap<Null<V>>):OverlaySymbolMap<V> {
		if (changes.isEmpty())
			return this;
		var previous = delta,
			next:SymbolMap<Null<V>> = previous == null ? new SymbolMap() : previous.copy(),
			size = deltaSize;
		for (key in changes.keys()) {
			if (!next.exists(key))
				size++;
			next.set(key, changes.get(key));
		}
		if (size <= OverlayMap.MAX_DELTA)
			return new OverlaySymbolMap(base, next, size);
		var flat = base.copy();
		for (key in next.keys()) {
			var value = next.get(key);
			if (value == null)
				flat.remove(key);
			else
				flat.set(key, value);
		}
		return new OverlaySymbolMap(flat);
	}
}
