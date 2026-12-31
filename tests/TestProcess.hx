import platform.ProcessStatus;
import std.Exception;
import std.process.CapturedOutput;
import std.process.Child;

/** A child process whose output a test reads to its end, then asks for its exit code. */
class TestProcess {
	public final stdout:TestProcessOutput;
	public final stderr:TestProcessOutput;

	final child:Child;
	var captured:Null<CapturedOutput> = null;

	public function new(command:String, ?arguments:Array<String>) {
		child = ProcessStatus.start(command, arguments);
		stdout = new TestProcessOutput(() -> ended().stdout);
		stderr = new TestProcessOutput(() -> ended().stderr);
	}

	/** Writes `bytes` to the child's standard input and closes it. */
	public function send(bytes:std.bytes.Bytes):Void {
		var input = child.stdin ?? throw new Exception("The child's standard input is not piped");
		input.write(bytes).unwrap();
		input.close();
	}

	/** Waits for the child to end: its exit code. */
	public function exitCode():Int {
		ended();
		return ProcessStatus.wait(child);
	}

	public function close():Void
		child.close();

	/** Both streams read to their ends together, so that a child filling one never waits for the other to be read. */
	function ended():CapturedOutput {
		var known = captured;
		if (known != null)
			return known;
		var result = child.capture();
		captured = result;
		return result;
	}
}

/** One of a `TestProcess`'s output streams. */
class TestProcessOutput {
	final read:() -> std.bytes.Bytes;

	public function new(@:escaping read:() -> std.bytes.Bytes)
		this.read = read;

	/** Everything the stream holds up to its end, as UTF-8 text. */
	public function text():String {
		var bytes = read();
		return bytes.getString(0, bytes.length);
	}
}
