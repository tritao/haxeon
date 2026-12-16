package haxeon.platform;

import haxeon.platform.BindingError;
import haxeon.platform.DisposalRegistration;

/**
 * The cleanups of what one owner (a renderer, a window) has created: each is registered when its resource is made and run
 * when the owner releases everything, latest first. A registration that releases or detaches early leaves the registry, so
 * released resources are not kept alive.
 */
class DisposalRegistry {
	var head:Null<DisposalRegistration> = null;
	var tail:Null<DisposalRegistration> = null;
	var entryCount:Int = 0;

	/** An empty registry. */
	public function new() {}

	/**
	 * Registers `release` to run when the registry releases its entries. The registration it returns detaches it, for a
	 * resource disposed of on its own. Throws when `release` is null.
	 */
	public function register(@:escaping release:Void->Void):DisposalRegistration {
		if (release == null) throw BindingError.invalidArgument("DisposalRegistry.register",
			"Release callback cannot be null");
		var entry = new DisposalRegistration(this, release);
		var previousTail = tail;
		entry.prev = previousTail;
		entry.next = null;
		if (previousTail != null) previousTail.next = entry;
		else head = entry;
		tail = entry;
		entryCount++;
		return entry;
	}

	/** Runs every registered release, latest first; one that throws stays registered, and the first error is rethrown. */
	public function releaseAll():Void {
		var failure:Dynamic = null, failed = false;
		var current = tail;
		while (current != null) {
			var previous = current.prev;
			try current.release() catch (error:Dynamic) {
				if (!failed) {
					failed = true;
					failure = error;
				}
			}
			current = previous;
		}
		if (failed) throw failure;
	}

	/** How many registrations are still held. */
	public function count():Int return entryCount;

	@:allow(haxeon.platform.DisposalRegistration)
	function remove(entry:DisposalRegistration):Void {
		var prev = entry.prev;
		var next = entry.next;
		if (prev != null) prev.next = next;
		else head = next;
		if (next != null) next.prev = prev;
		else tail = prev;
		entry.prev = null;
		entry.next = null;
		entryCount--;
	}
}
