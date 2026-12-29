package platform;

/** A file's status (`HostFiles.status`); times are whole seconds since the Unix epoch, given here in milliseconds. */
class FileStatus {
	public function new(public final modifiedMilliseconds:Float, public final changedMilliseconds:Float,
			public final size:Int,
			public final dev:Int, public final ino:Int, public final mode:Int) {}
}
