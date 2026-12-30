import platform.ProcessStatus;
import std.Exception;
import std.io.Reader;
import std.process.Child;

/** A child process whose output a test reads to its end, then asks for its exit code. */
class TestProcess {
	public final stdout:TestProcessOutput;
	public final stderr:TestProcessOutput;

	final child:Child;

	public function new(command:String, ?arguments:Array<String>) {
		child = ProcessStatus.start(command, arguments);
		stdout = new TestProcessOutput(ProcessStatus.output(child));
		stderr = new TestProcessOutput(ProcessStatus.errors(child));
	}

	/** Writes `bytes` to the child's standard input and closes it. */
	public function send(bytes:std.bytes.Bytes):Void {
		var input = child.stdin ?? throw new Exception("The child's standard input is not piped");
		input.write(bytes).unwrap();
		input.close();
	}

	/** Waits for the child to end: its exit code. */
	public function exitCode():Int
		return ProcessStatus.wait(child);

	public function close():Void
		child.close();
}

/** One of a `TestProcess`'s output streams. */
class TestProcessOutput {
	final stream:Reader;

	public function new(stream:Reader)
		this.stream = stream;

	/** Everything the stream holds up to its end, as UTF-8 text. */
	public function text():String {
		var bytes = ProcessStatus.readAll(stream);
		return bytes.getString(0, bytes.length);
	}
}
