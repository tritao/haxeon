package cli.dev;

import build.native.ToolchainInstaller;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import platform.ProcessRunner;
import std.crypto.Sha256;
import std.process.Command;
import std.process.Environment;

/**
 * Pure-Haxe compiler self-host bootstrapper (`haxeon dev bootstrap` / `haxeon dev bootstrap-self`),
 * replacing `cmake/haxeon-bootstrap.cmake` and `cmake/haxeon-stage0.cmake` when driven by the CLI.
 */
class BootstrapCompiler {
	static inline final STAGE_LIMIT = 8;

	/**
	 * Resolves the stage0 compiler and either verifies fixed-point self-rebuilding (`selfOnly == true`) or
	 * iterates compilation until two consecutive stages match identically and updates `bootstrap/compiler.hl` +
	 * `bootstrap/stage0.txt`.
	 */
	public static function run(repository:String, hlExecutable:String, selfOnly:Bool, ?seedOverride:String):Int {
		var repo = Paths.normalize(repository),
			work = Paths.join([repo, "out", "bootstrap"]),
			sourcesFile = Paths.join([work, "compiler-sources.txt"]),
			checked = Paths.join([repo, "bootstrap", "compiler.hl"]);
		HostFiles.createDirectory(work);
		var seed = resolveStage0(repo, seedOverride);
		writeSourcesManifest(repo, sourcesFile);

		if (selfOnly) {
			var output = Paths.join([work, "compiler-self.hl"]);
			compileWith(repo, hlExecutable, seed, output, sourcesFile);
			if (!sameCompiler(seed, output))
				throw new InternalError('Self-hosted compiler output differs from the stage0 compiler ($seed)');
			println("PASS: checked-in compiler rebuilt itself identically");
			return 0;
		}

		var current = seed;
		for (stage in 1...STAGE_LIMIT + 1) {
			var next = Paths.join([work, 'compiler-stage-$stage.hl']);
			compileWith(repo, hlExecutable, current, next, sourcesFile);
			if (sameCompiler(current, next)) {
				if (Paths.normalize(current) != Paths.normalize(checked)) {
					HostFiles.copy(next, checked);
					if (HostFiles.exists(next + ".functions"))
						HostFiles.copy(next + ".functions", checked + ".functions");
				}
				writePin(repo, checked);
				println('PASS: bootstrap stages converged after $stage self-host stages');
				return 0;
			}
			current = next;
		}
		throw new InternalError('Bootstrap stages did not converge within $STAGE_LIMIT stages');
	}

	/**
	 * Resolves and verifies the stage0 compiler:
	 * 1. Explicit `seedOverride` or `HAXEON_STAGE0_COMPILER`
	 * 2. `bootstrap/compiler.hl` (warns if SHA-256 differs from `bootstrap/stage0.txt`)
	 * 3. `.tools/stage0/compiler-<sha256>.hl` downloaded from `url=` in `bootstrap/stage0.txt`
	 */
	public static function resolveStage0(repo:String, ?seedOverride:String):String {
		if (seedOverride != null && seedOverride != "") {
			var resolved = HostFiles.absolutePath(seedOverride);
			if (!HostFiles.exists(resolved))
				throw new InternalError('Missing stage0 compiler: $resolved');
			return resolved;
		}
		var envSeed = Environment.variable("HAXEON_STAGE0_COMPILER");
		if (envSeed != null && envSeed != "") {
			if (!HostFiles.exists(envSeed))
				throw new InternalError('HAXEON_STAGE0_COMPILER does not exist: $envSeed');
			return HostFiles.absolutePath(envSeed);
		}
		var pin = readPin(Paths.join([repo, "bootstrap", "stage0.txt"])),
			checked = Paths.join([repo, "bootstrap", "compiler.hl"]);
		if (HostFiles.exists(checked)) {
			if (pin.sha256 != null) {
				var actual = fileSha256(checked);
				if (actual != pin.sha256)
					println('Warning: bootstrap/compiler.hl SHA-256 ($actual) differs from bootstrap/stage0.txt (${pin.sha256})');
			}
			return checked;
		}
		var pinUrl = pin.url, pinSha = pin.sha256;
		if (pinUrl != null && pinUrl != "" && pinSha != null && pinSha != "") {
			var cacheDir = Paths.join([repo, ".tools", "stage0"]),
				cached = Paths.join([cacheDir, 'compiler-$pinSha.hl']);
			if (!HostFiles.exists(cached)) {
				var tmp = cached + ".tmp";
				HostFiles.createDirectory(cacheDir);
				println('Downloading stage0 compiler ($pinSha) from $pinUrl');
				ToolchainInstaller.downloadVerified(pinUrl, tmp, pinSha);
				HostFiles.rename(tmp, cached);
			}
			return cached;
		}
		throw new InternalError("No stage0 compiler found: bootstrap/compiler.hl is absent and bootstrap/stage0.txt has no url=");
	}

	/** Gathers `src/*.hx`, `lib/*.hx`, and `stdlib/*.hx` relative to `repo` in byte order. */
	static function writeSourcesManifest(repo:String, sourcesFile:String):Void {
		var sources:Array<String> = [];
		function walk(relative:String):Void {
			var full = Paths.join([repo, relative]);
			if (!HostFiles.exists(full) || !HostFiles.isDirectory(full))
				return;
			for (entry in HostFiles.readDirectory(full)) {
				var next = '$relative/$entry',
					child = Paths.join([repo, next]);
				if (HostFiles.isDirectory(child))
					walk(next);
				else if (entry.endsWith(".hx"))
					sources.push(next);
			}
		}
		for (root in ["src", "lib", "stdlib"])
			walk(root);
		std.Comparison.sort(sources);
		HostFiles.writeText(sourcesFile, sources.join("\n") + "\n");
	}

	static function compileWith(repo:String, hlExecutable:String, compilerPath:String, outputPath:String,
			sourcesFile:String):Void {
		var before = ["--build-mode=release", "--entry=compiler.driver.CompilerMain"],
			hasCompatRoot = HostFiles.isDirectory(Paths.join([repo, "stdlib", "compat"])),
			after = ["--root=src", "--root=stdlib"];
		if (hasCompatRoot)
			after.push("--root=stdlib/compat");
		after.push('--sources-file=$sourcesFile');
		var args = ["--gc-full-only", compilerPath, '--output=$outputPath']
			.concat(before)
			.concat(hasCompatRoot ? ["--compat=haxe"] : [])
			.concat(after);
		println('[bootstrap] $hlExecutable $compilerPath -> $outputPath');
		var first = new Command(hlExecutable).args(args).directory(repo).output();
		var ok = false, stderrText = "", code = 1;
		switch first {
			case Ok(out):
				if (out.stdout.length > 0)
					print(out.stdout.toString());
				stderrText = out.stderr.toString();
				if (!stderrText.isEmpty())
					platform.Console.writeError(stderrText);
				ok = out.status.succeeded();
				code = out.status.exitCode();
			case Err(error):
				throw new InternalError('Failed to run $hlExecutable: $error');
		}
		if (!ok && hasCompatRoot && stderrText.contains('Unknown compiler option "--compat=haxe"')) {
			var fallbackArgs = ["--gc-full-only", compilerPath, '--output=$outputPath'].concat(before).concat(after);
			code = ProcessRunner.run(hlExecutable, fallbackArgs, repo, new Map(), true);
			ok = code == 0;
		}
		if (!ok)
			throw new InternalError('HashLink compiler failed ($code): $compilerPath -> $outputPath');
	}

	static function sameCompiler(left:String, right:String):Bool {
		if (fileSha256(left) != fileSha256(right))
			return false;
		var leftFns = left + ".functions", rightFns = right + ".functions";
		if (HostFiles.exists(leftFns)) {
			if (!HostFiles.exists(rightFns))
				return false;
			return fileSha256(leftFns) == fileSha256(rightFns);
		}
		return true;
	}

	static function writePin(repo:String, checked:String):Void {
		var pinPath = Paths.join([repo, "bootstrap", "stage0.txt"]),
			existing = readPin(pinPath),
			digest = fileSha256(checked),
			url = existing.url ?? "",
			commitResult = ProcessRunner.capture("git", ["-C", repo, "rev-parse", "--short", "HEAD"]),
			commit = commitResult.status == 0 && commitResult.output.trim() != ""
				? commitResult.output.trim() : "unknown";
		HostFiles.writeText(pinPath, "# Pinned stage0 bootstrap compiler (ADR 0006).\n"
			+ "# Refreshed by scripts/bootstrap-compiler.sh when updating bootstrap/compiler.hl.\n"
			+ "# Set `url=` to a tagged release asset when removing bootstrap/compiler.hl from git.\n"
			+ 'sha256=$digest\n'
			+ 'commit=$commit\n'
			+ 'url=$url\n');
	}

	static function readPin(pinPath:String):{sha256:Null<String>, url:Null<String>} {
		var sha256:Null<String> = null, url:Null<String> = null;
		if (!HostFiles.exists(pinPath))
			return {sha256: null, url: null};
		for (line in HostFiles.readText(pinPath).split("\n")) {
			var trimmed = line.trim();
			if (trimmed.startsWith("sha256="))
				sha256 = trimmed.removePrefix("sha256=").trim().toLowerCase();
			else if (trimmed.startsWith("url="))
				url = trimmed.removePrefix("url=").trim();
		}
		return {sha256: sha256, url: url};
	}

	static function fileSha256(path:String):String
		return Sha256.digest(HostFiles.readBytes(path)).toHex().toLowerCase();
}
