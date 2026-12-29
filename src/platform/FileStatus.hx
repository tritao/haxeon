package platform;

/** A file's status (`HostFiles.status`); times are whole seconds since the Unix epoch, given here in milliseconds. */
class FileStatus {
	public final modifiedMilliseconds:Float;
	public final changedMilliseconds:Float;
	public final size:Int;
	public final dev:Int;
	public final ino:Int;
	public final mode:Int;

	public function new(values:Array<Int>) {
		modifiedMilliseconds = values[3] * 1000.0;
		changedMilliseconds = values[4] * 1000.0;
		size = values[5];
		dev = values[6];
		ino = values[7];
		mode = values[10];
	}
}
