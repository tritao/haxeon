package compiler.driver;

import compiler.core.Diagnostic.CompileError;
import compiler.core.UsageError;
import compiler.driver.DiagnosticFormat;
import sys.io.File;

/** Normal command-line entry point for Haxeon compilation. */
class CompilerMain {
	public static function main():Void
		Sys.exit(run(Sys.args()));

	/**
	 * `--batch FILE`: compiles every request of FILE in this process, one after the other, rather than one process for each, which
	 * would start the compiler again each time. A request is its log's path (empty for this process's standard output), the
	 * number of its arguments and those arguments, each on a line of its own. A request's output, standard error included, goes
	 * whole to its log once it is done, or else is printed whole. The process fails when a request without a log fails; a request with a log is its
	 * caller's to judge, by the log and what the compile wrote.
	 */
	public static inline final BATCH = "--batch";

	/**
	 * Compiles once with the compiler's command-line `arguments` (`CompilerArguments`), in a process that then exits with the
	 * returned status: 0, 1 when the compile fails, 2 for a usage error, 3 when the compiler itself fails. Or, with `BATCH`, the
	 * compiles a file lists.
	 */
	public static function run(arguments:Array<String>):Int {
		ProcessMemory.oneShotCompile();
		if (arguments.length == 2 && arguments[0] == BATCH)
			return batch(arguments[1]);
		return compile(arguments, Sys.println, text -> {
			Sys.stdout().flush();
			Sys.stderr().writeString(text);
		});
	}

	static function batch(path:String):Int {
		var lines = File.getContent(path).split("\n"), next = 0, failed = false;
		// The file ends with a line break, after which `split` gives one empty string.
		while (next + 1 < lines.length) {
			var log = lines[next], count = Std.parseInt(lines[next + 1]);
			if (count == null || next + 2 + count > lines.length)
				throw new UsageError('$path: a request without its count of arguments, or with fewer arguments than its count');
			// A log takes both outputs in the order they came; without one, each goes where a compile of its own would print it.
			var arguments = lines.slice(next + 2, next + 2 + count),
				output = new StringBuf(),
				errors = log == "" ? new StringBuf() : output;
			next += 2 + count;
			var status = compile(arguments, line -> output.add(line + "\n"), text -> errors.add(text));
			if (log != "")
				File.saveContent(log, output.toString());
			else {
				Sys.print(output.toString());
				Sys.stdout().flush();
				Sys.stderr().writeString(errors.toString());
				failed = failed || status != 0;
			}
			ProcessMemory.betweenRequests();
		}
		return failed ? 1 : 0;
	}

	/** One compile, which prints a line on standard output with `printLine` and text on standard error with `printError`. */
	static function compile(arguments:Array<String>, @:escaping printLine:String->Void,
			@:escaping printError:String->Void):Int {
		// Nothing is kept for a next build, even when one follows in this process (`BATCH`), but a query store (`queryStore`).
		var request:CompilerRequest;
		try
			request = CompilerArguments.parse(arguments.concat([compiler.CompileOptions.NO_KEEP_SESSION]))
		catch (error:UsageError) {
			printError("haxeon compiler: " + error.message + "\n");
			return 2;
		}
		var full = request.diagnosticFormat == DiagnosticFormat.Full;
		// The full format is for people, on standard error; the short one stays on standard output, where tools read it.
		function printed(text:String):Void {
			if (full)
				printError(text + "\n");
			else
				printLine(text);
		}
		// A failure's diagnostics give their paths as the session placed the files.
		var session = new CompilerSession();
		try {
			if (request.noOutput)
				CompilerDriver.check(request, printLine, session, null, printed);
			else
				CompilerDriver.compileOnce(request, printLine, session, printed);
			Sys.stdout().flush();
			Sys.stderr().flush();
			session.saveOneShotQueryStore(request);
		} catch (failure:CompileError) {
			// The diagnostics are the whole report: a failed compile is not a crash, so it gets no exception trace.
			printed(new DiagnosticPrinter(request, session.sourcePlaces).errors(failure.diagnostics));
			return 1;
		} catch (error:UsageError) {
			// The command line names something the compile cannot use, such as a source root that is not a directory.
			printError("haxeon compiler: " + error.message + "\n");
			return 2;
		} catch (error:haxe.Exception) {
			// The stack is the one the error was thrown with: stages that catch to restore state throw it on, from elsewhere.
			#if haxeon
			var report = "haxeon compiler: internal error: " + error.message + std.StackTrace.format(error.stackTrace);
			#else
			var report = "haxeon compiler: internal error: " + error.message + haxe.CallStack.toString(error.stack);
			#end
			// A wrapping error keeps the one it wraps, whose stack is where the failure is.
			var cause = error.previous;
			while (cause != null) {
				#if haxeon
				report += "\nCaused by: " + cause.message + std.StackTrace.format(cause.stackTrace);
				#else
				report += "\nCaused by: " + cause.message + haxe.CallStack.toString(cause.stack);
				#end
				cause = cause.previous;
			}
			printError(report + "\n");
			return 3;
		}
		return 0;
	}
}
