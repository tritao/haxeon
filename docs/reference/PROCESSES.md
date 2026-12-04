# Processes

`std.process` starts programs, writes their input, reads what they write and waits for them to exit. Starting and
waiting fail with a `ProcessError` in a `Result`: a program that is not there, a working directory that is missing, a
wait that ran out of time. A child's streams fail as every stream does, with a `std.io.IoError` ([Streams](IO.md)): a
child that stopped reading its input is `Closed`.

```haxe
import std.process.Command;

function branch(repository:String):Result<String, String> {
	var output = try new Command("git").args(["branch", "--show-current"]).directory(repository)
		.output().mapErr(error -> error.describe());
	if (!output.succeeded())
		return Err(output.status.describe() + ": " + output.stderrText());
	return Ok(output.stdoutText().trim());
}
```

The program is found as the system finds it: a path, or a name looked up on the `PATH`. Its arguments reach it exactly
as given, each as one argument, with no shell in between, so they need no quoting. `Command.shell(line)` runs a command
line through the system's shell instead (`/bin/sh -c`, or `cmd.exe /d /s /c` on Windows), for pipes and redirections.
`std.process` is not available on the Wasm targets: importing it there is a compile error.

## Commands

A `Command` is set up before it runs, and can be run any number of times:

| Method | Sets |
| --- | --- |
| `arg(value)`, `args(values)` | the next arguments |
| `directory(path)` | the working directory; `DirectoryNotFound` when it is not one |
| `env(name, value)`, `removeEnv(name)`, `clearEnv()` | the environment, over what the program inherits |
| `stdin(redirect)`, `stdout(redirect)`, `stderr(redirect)` | each stream, a `Redirect`: `Pipe`, `Inherit` (this program's) or `Discard` |
| `detached()` | lets the program outlive its `Child` and this process |
| `group()` | a process group of its own on POSIX, so stopping it stops what it started too |

Three ways to run it:

| Method | Runs | Streams not set otherwise |
| --- | --- | --- |
| `spawn()` | starts it and answers the `Child` | inherited |
| `output(timeout)` | to its end, answering a `ProcessOutput`: the exit status and all it wrote | output and error piped, input empty |
| `status(timeout)` | to its end, answering the `ExitStatus` | inherited |

An `ExitStatus` is `Exited(code)` or, on POSIX, `Signaled(signal)`; `succeeded()` is `Exited(0)`. `describe()` says how it
ended in a few words, `exit code 1` or `signal 9 (SIGKILL)`, naming the signals whose numbers POSIX fixes.
A nonzero exit still returns `Ok`: the command started and the wait succeeded. Check the status separately.

## Children

A `Child` has its piped streams as `stdin` (a `ChildInput`), `stdout` and `stderr` (`ChildOutput`s), each null when the
stream is inherited or discarded.

- `stdout` and `stderr` are `Reader`s ([Streams](IO.md)): `read(buffer, offset, length)` answers how many bytes it
  read, waiting as long as it takes, and 0 at the stream's end; `readAll()` and `readText()` read to the end.
  `readWithin(timeout, buffer, offset, length)` gives up with `TimedOut` instead; a timeout of 0 reads only what is
  there. `stdin` is a `Writer`.
- `stdin.write(buffer)` gives the child every byte, waiting while the pipe is full; `Closed` when the child no
  longer reads. `close()` lets the child read its end.
- `wait(timeout)` closes the child's input and waits for it to exit; `exitStatus()` asks without waiting.
  `waitForOutput(timeout)` reads both piped outputs as they come, so a child filling one never stalls on the other.
- `terminate()` asks the child to stop (SIGTERM, which it may handle); `kill()` ends it at once. On Windows both end the
  child and what it started.

A child belongs to its `Child`: `close()`, a `scoped` binding or the collector ends it if it still runs, with its
group, and reaps it, so no process outlives its owner by accident. A `detached` child is left running.

## This process

`Environment` answers for the program itself: `arguments()`, `variable(name)`, `variables()`, `setVariable` and
`removeVariable` (which the children it starts afterwards inherit), `executablePath()`, `programPath()`, `id()` and
`exit(code)`. `isRunning(id)` says whether a process with that id runs (an id is reused once its process ends), and
`leaveSession()` makes a process meant to outlive its starter leave the session and process group it started in, so
stopping that group does not stop it. The working directory is `std.fs.Files.workingDirectory()`, set with `Files.setWorkingDirectory(path)`.

`operatingSystem()` is the system the program runs on, an `OperatingSystem`: `Windows`, `MacOs`, `Ios`, `Linux`,
`Android`, `Bsd` or `Unknown`. `temporaryDirectory()` is the directory for temporary files as the system names it: on
Windows the first of `TMP`, `TEMP` and `USERPROFILE` that is set, elsewhere `TMPDIR`, or `/tmp`.
`configurationDirectory()` is where the user's programs keep their configuration, each in a directory of its name: `APPDATA`
on Windows, `Library/Application Support` in `HOME` on macOS and iOS, elsewhere `XDG_CONFIG_HOME` when it is absolute, else
`.config` in `HOME`; null when that variable is unset or empty. `cacheDirectory()` is the same for caches, files a program
can make again: `LOCALAPPDATA` on Windows, `Library/Caches` in `HOME` on macOS and iOS, elsewhere `XDG_CACHE_HOME` when it is
absolute, else `.cache` in `HOME`. Haxe's
`Sys.systemName()` keeps its coarser names (`"Mac"` for iOS too, `"Linux"` for Android).

## Haxe's API

`sys.io.Process` is Haxe's interface over `std.process`. It differs from Haxe's in two places: `close()` ends a child
that still runs, as a `Child` does, and arguments on Windows are quoted for the program's C runtime, not escaped for
`cmd.exe`.
