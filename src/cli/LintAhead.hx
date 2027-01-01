package cli;

import build.execution.CompilerClient;
import build.execution.CompilerClient.ServedLint;
import compiler.protocol.CompilerServerProtocol;
import compiler.protocol.CompilerServerProtocol.WorkspaceLintRequest;
import platform.BuildOutput;
import std.thread.Semaphore;

/** A line a lint printed, and whether it goes to standard error. */
private typedef PrintedLine = {
	final text:String;
	final error:Bool;
}

/** A request under way: `done` is released once `status`, or `failure`, is set. */
private typedef StartedLint = {
	final key:String;
	final request:WorkspaceLintRequest;
	final lines:Array<PrintedLine>;
	final done:Semaphore;
	var status:Null<Int>;
	var failure:Null<Exception>;
}

/**
 * The typed rules a workspace's compile server lints while `haxeon lint` reads the files for the others, which takes about as
 * long. The requests are made one after another on a thread of their own, which touches nothing else the command does; what they
 * print is kept until the command comes to the rule (`take`), so its output is that of a run that asks for each in turn.
 */
class LintAhead {
	final home:String;
	final directory:String;
	final started:Array<StartedLint> = [];

	/** For the compile server of the workspace in `directory` (`CompilerClient.lintWorkspace`). */
	public function new(home:String, directory:String) {
		this.home = home;
		this.directory = directory;
	}

	public function start(requests:Array<WorkspaceLintRequest>):Void {
		for (request in requests)
			started.push({
				key: CompilerServerProtocol.workspaceLintKey(request),
				request: request,
				lines: [],
				done: new Semaphore(),
				status: null,
				failure: null
			});
		var queue = started.copy();
		std.thread.Thread.spawn("sys.thread", () -> {
			for (entry in queue) {
				try
					entry.status = serve(home, directory, entry.request,
						(text, error) -> entry.lines.push({text: text, error: error}))
				catch (failure:Exception)
					entry.failure = failure;
				entry.done.release();
			}
		});
	}

	/** Prints what `request` found, once it has, and gives its status as `serve` does; asks now if it was not started. */
	public function take(request:WorkspaceLintRequest):Null<Int> {
		var key = CompilerServerProtocol.workspaceLintKey(request);
		for (entry in started)
			if (entry.key == key) {
				started.remove(entry);
				entry.done.acquire();
				var failure = entry.failure;
				if (failure != null)
					throw failure;
				for (line in entry.lines)
					if (line.error)
						BuildOutput.error(line.text);
					else
						BuildOutput.line(line.text);
				return entry.status;
			}
		return serve(home, directory, request);
	}

	/** Lints as `request` asks in the workspace's server, giving `output` what it prints; null when no server lints it. */
	static function serve(home:String, directory:String, request:WorkspaceLintRequest,
			?output:(text:String, error:Bool) -> Void):Null<Int> {
		var lint = new ServedLint(_ -> LintWorkspace(request), output),
			status = CompilerClient.lintWorkspace(home, directory, lint);
		return lint.served ? status : null;
	}
}
