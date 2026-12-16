package haxeon.platform;


/** Detach after manual disposal; release invokes the owner's cleanup first. */
class DisposalRegistration {
	var owner:Null<DisposalRegistry>;
	var action:Null<Void->Void>;
	@:allow(haxeon.platform.DisposalRegistry) var prev:Null<DisposalRegistration> = null;
	@:allow(haxeon.platform.DisposalRegistry) var next:Null<DisposalRegistration> = null;

	@:allow(haxeon.platform.DisposalRegistry)
	private function new(owner:DisposalRegistry, @:escaping action:Void->Void) {
		this.owner = owner;
		this.action = action;
	}

	/** Removes the registration without running its callback. */
	public function detach():Void {
		if (owner != null) owner.remove(this);
		owner = null;
		action = null;
	}

	@:allow(haxeon.platform.DisposalRegistry)
	function release():Void {
		if (action == null) return;
		action();
		detach();
	}
}
