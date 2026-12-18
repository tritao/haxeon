package haxeon.ui.core;

import std.reactive.ReactiveCollector;
import std.reactive.ReactiveSource;

/** A tracking scope that records nothing: code run in it reads untracked, while the write checks still apply. */
internal class DiscardedReads implements ReactiveCollector {
	public static final instance = new DiscardedReads();

	function new() {}

	public function track(source:ReactiveSource):Void {}

	public function trackField(source:ReactiveSource, fieldBit:Int):Void {}
}
