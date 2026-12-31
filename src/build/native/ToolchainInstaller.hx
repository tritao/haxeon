package build.native;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import project.Sdk;
import std.bytes.Bytes;
import std.crypto.Sha256;
import std.fs.Files;
import std.process.Command;
import std.process.Environment;
import std.process.Redirect;

/**
 * Pure-Haxe installers for Haxeon's optional toolchains (`haxeon setup zig` and `haxeon setup android`),
 * replacing `cmake/haxeon-zig-toolchain.cmake` and `cmake/haxeon-android-toolchain.cmake` so `haxeon setup`
 * does not require CMake.
 */
class ToolchainInstaller {
	static final ZIG_SHA256:Map<String, String> = [
		"x86_64-linux" => "24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c",
		"aarch64-linux" => "f7a654acc967864f7a050ddacfaa778c7504a0eca8d2b678839c21eea47c992b",
		"x86_64-windows" => "554f5378228923ffd558eac35e21af020c73789d87afeabf4bfd16f2e6feed2c",
		"aarch64-windows" => "b5aac0ccc40dd91e8311b1f257717d8e3903b5fefb8f659de6d65a840ad1d0e7",
		"x86_64-macos" => "b0f8bdfb9035783db58dd6c19d7dea89892acc3814421853e5752fe4573e5f43",
		"aarch64-macos" => "39f3dc5e79c22088ce878edc821dedb4ca5a1cd9f5ef915e9b3cc3053e8faefa"
	];

	/** Installs the pinned Zig toolchain into `ZigToolchain.root(home)` and writes its wrapper scripts. */
	public static function installZig(home:String):Int {
		var version = ZigToolchain.VERSION,
			zigHome = ZigToolchain.root(home),
			zigExe = ZigToolchain.executable(home),
			arch = hostArch(),
			os = HostSystem.isWindows() ? "windows" : (HostSystem.isMac() ? "macos" : "linux"),
			ext = HostSystem.isWindows() ? "zip" : "tar.xz",
			triple = '$arch-$os',
			stamp = Paths.join([zigHome, ".haxeon-zig-version"]),
			alreadyInstalled = HostFiles.exists(zigExe) && HostFiles.exists(stamp)
				&& HostFiles.readText(stamp).trim() == version;

		if (!alreadyInstalled) {
			var customUrl = Environment.variable("HAXEON_ZIG_URL"),
				hasCustom = customUrl != null && customUrl != "",
				url:String = customUrl != null && customUrl != "" ? customUrl
					: 'https://ziglang.org/download/$version/zig-$triple-$version.$ext',
				expectedSha = hasCustom ? null : ZIG_SHA256.get(triple);
			if (!hasCustom && expectedSha == null)
				throw new UsageError('No pinned Zig $version checksum for $triple');
			var parent = Paths.directory(zigHome),
				archive = Paths.join([parent, '.zig-download-$version.$ext']),
				stage = Paths.join([parent, '.zig-stage-$version']);
			HostFiles.createDirectory(parent);
			println('Downloading Zig $version ($triple) into $zigHome');
			downloadVerified(url, archive, expectedSha);
			removeTreeIfExists(stage);
			HostFiles.createDirectory(stage);
			extractArchive(archive, stage);
			if (HostFiles.exists(archive))
				HostFiles.deleteFile(archive);
			var extracted = Paths.join([stage, 'zig-$triple-$version']);
			if (!HostFiles.exists(extracted)) {
				var entries = HostFiles.readDirectory(stage);
				if (entries.length == 1)
					extracted = Paths.join([stage, entries[0]]);
			}
			if (!HostFiles.exists(extracted)) {
				removeTreeIfExists(stage);
				throw new InternalError("Extracted Zig archive did not contain an expected root directory");
			}
			removeTreeIfExists(zigHome);
			HostFiles.rename(extracted, zigHome);
			removeTreeIfExists(stage);
			if (!HostFiles.exists(zigExe))
				throw new InternalError('Extracted Zig toolchain is missing $zigExe');
			HostFiles.writeText(stamp, version + "\n");
		} else {
			println('Zig $version is already installed at $zigHome');
		}
		if (ZigToolchain.ensureWrappers(home) == null)
			throw new InternalError('Failed to create Zig wrapper scripts under $zigHome');
		println('Zig $version toolchain ready at $zigHome');
		return 0;
	}

	/** Installs the pinned Android command-line tools, platform, build-tools, NDK, and CMake into the Android SDK. */
	public static function installAndroid(home:String):Int {
		var versionsPath = androidVersionsFile(home);
		if (versionsPath == null)
			throw new InternalError('Android versions.txt is missing in $home');
		var pins = parsePins(HostFiles.readText(versionsPath)),
			sdk = androidSdkRoot(home),
			hostTag = HostSystem.isWindows() ? "win" : (HostSystem.isMac() ? "mac" : "linux"),
			sdkmanager = Paths.join([
				sdk,
				"cmdline-tools",
				"latest",
				"bin",
				HostSystem.isWindows() ? "sdkmanager.bat" : "sdkmanager"
			]);
		if (!HostFiles.exists(sdkmanager)) {
			var cmdlineVersion = pins.get("cmdline-tools");
			if (cmdlineVersion == null || cmdlineVersion == "")
				throw new InternalError('No sdkmanager at $sdkmanager and no cmdline-tools pin in $versionsPath');
			var customUrl = Environment.variable("HAXEON_ANDROID_CMDLINE_URL"),
				hasCustom = customUrl != null && customUrl != "",
				url:String = customUrl != null && customUrl != "" ? customUrl
					: 'https://dl.google.com/android/repository/commandlinetools-$hostTag-${cmdlineVersion}_latest.zip',
				expectedSha = hasCustom ? null : pins.get('cmdline-tools-sha256-$hostTag'),
				zipPath = Paths.join([sdk, ".cmdline-tools-download.zip"]),
				stageDir = Paths.join([sdk, ".cmdline-tools-stage"]);
			HostFiles.createDirectory(sdk);
			println('Downloading Android command-line tools ($cmdlineVersion) into $sdk');
			downloadVerified(url, zipPath, expectedSha);
			removeTreeIfExists(stageDir);
			HostFiles.createDirectory(stageDir);
			extractArchive(zipPath, stageDir);
			if (HostFiles.exists(zipPath))
				HostFiles.deleteFile(zipPath);
			var cmdlineParent = Paths.join([sdk, "cmdline-tools"]),
				latest = Paths.join([cmdlineParent, "latest"]);
			HostFiles.createDirectory(cmdlineParent);
			removeTreeIfExists(latest);
			HostFiles.rename(Paths.join([stageDir, "cmdline-tools"]), latest);
			removeTreeIfExists(stageDir);
			if (!HostFiles.exists(sdkmanager))
				throw new InternalError('Extracted Android command-line tools did not produce $sdkmanager');
		}
		println('Installing the pinned Android toolchain into $sdk');
		var licenseStatus = runSdkManagerLicenses(sdkmanager, sdk);
		if (licenseStatus != 0)
			throw new InternalError('sdkmanager --licenses failed ($licenseStatus)');
		var packages = ["platform-tools"];
		var platformPin = pins.get("platform"),
			buildToolsPin = pins.get("build-tools"),
			ndkPin = pins.get("ndk"),
			cmakePin = pins.get("cmake");
		if (platformPin != null)
			packages.push('platforms;android-$platformPin');
		if (buildToolsPin != null)
			packages.push('build-tools;$buildToolsPin');
		if (ndkPin != null)
			packages.push('ndk;$ndkPin');
		if (cmakePin != null)
			packages.push('cmake;$cmakePin');
		var installArgs = ['--sdk_root=$sdk', "--install"].concat(packages);
		var result = new Command(sdkmanager).args(installArgs).status();
		var code = switch result {
			case Ok(status): exitCode(status);
			case Err(error): throw new InternalError('Failed to run $sdkmanager: $error');
		};
		if (code != 0)
			throw new InternalError('sdkmanager --install failed ($code)');
		return 0;
	}

	/** Downloads `url` to `destination` and verifies `expectedSha256` when provided. */
	public static function downloadVerified(url:String, destination:String, expectedSha256:Null<String>):Void {
		HostFiles.createDirectory(Paths.directory(destination));
		var ok = if (HostSystem.isWindows()) {
			succeeded(new Command("powershell").args([
				"-NoProfile",
				"-Command",
				'Invoke-WebRequest -UseBasicParsing -Uri "$url" -OutFile "$destination"'
			]).status());
		} else {
			succeeded(new Command("curl").args(["-fsSL", "-o", destination, url]).status());
		};
		if (!ok || !HostFiles.exists(destination)) {
			if (HostFiles.exists(destination))
				HostFiles.deleteFile(destination);
			throw new UsageError('Failed to download $url');
		}
		if (expectedSha256 != null && expectedSha256 != "") {
			var actual = Sha256.digest(HostFiles.readBytes(destination)).toHex().toLowerCase(),
				wanted = expectedSha256.toLowerCase();
			if (actual != wanted) {
				HostFiles.deleteFile(destination);
				throw new UsageError('Downloaded $url has SHA-256 $actual, expected $wanted');
			}
		}
	}

	/** Extracts a `.zip`, `.tar.xz`, `.tar.gz`, or `.tgz` archive into `destination`. */
	public static function extractArchive(archive:String, destination:String):Void {
		HostFiles.createDirectory(destination);
		var lower = archive.toLowerCase();
		if (lower.endsWith(".zip")) {
			if (HostSystem.isWindows()) {
				if (succeeded(new Command("powershell").args([
					"-NoProfile",
					"-Command",
					'Expand-Archive -Force -Path "$archive" -DestinationPath "$destination"'
				]).status()))
					return;
				throw new UsageError('Failed to extract archive "$archive"');
			}
			if (succeeded(new Command("unzip").args(["-o", "-q", archive, "-d", destination]).status()))
				return;
			if (succeeded(new Command("python3").args([
				"-c",
				"import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])",
				archive,
				destination
			]).status()))
				return;
			throw new UsageError('Failed to extract zip archive "$archive": install unzip or python3');
		}
		if (succeeded(new Command("tar").args(["-xf", archive, "-C", destination]).status()))
			return;
		throw new UsageError('Failed to extract archive "$archive" with tar');
	}

	static function runSdkManagerLicenses(sdkmanager:String, sdk:String):Int {
		var child = switch new Command(sdkmanager).args(['--sdk_root=$sdk', "--licenses"])
			.stdin(Redirect.Pipe)
			.stdout(Redirect.Discard)
			.spawn() {
				case Ok(process): process;
				case Err(error): throw new InternalError('Could not start $sdkmanager: $error');
			};
		defer child.close();
		var input = child.stdin;
		if (input != null) {
			var accepts = "";
			for (_ in 0...20)
				accepts += "y\n";
			_ = input.write(Bytes.ofString(accepts));
			input.close();
		}
		return switch child.wait() {
			case Ok(status): exitCode(status);
			case Err(error): throw new InternalError('Waiting for $sdkmanager failed: $error');
		};
	}

	static function exitCode(status:std.process.ExitStatus):Int {
		return switch status {
			case Exited(code): code;
			case Signaled(signal): 128 + signal;
		};
	}

	static function androidVersionsFile(home:String):Null<String> {
		var source = Sdk.source(home);
		if (source != null) {
			var checkout = Paths.join([source, "native", "android", "versions.txt"]);
			if (HostFiles.exists(checkout))
				return checkout;
		}
		var installed = Paths.join([home, "platforms", "android", "versions.txt"]);
		return HostFiles.exists(installed) ? installed : null;
	}

	static function androidSdkRoot(home:String):String {
		for (variable in ["ANDROID_HOME", "ANDROID_SDK_ROOT"]) {
			var configured = Environment.variable(variable);
			if (configured != null && configured != "")
				return HostFiles.absolutePath(configured);
		}
		var source = Sdk.source(home);
		return Paths.join([source == null ? home : source, ".tools", "android-sdk"]);
	}

	static function parsePins(text:String):Map<String, String> {
		var result = new Map<String, String>();
		for (line in text.split("\n")) {
			var trimmed = line.trim();
			if (trimmed == "" || trimmed.startsWith("#"))
				continue;
			var pair = trimmed.splitOnce("=");
			if (pair != null && !pair.before.trim().isEmpty())
				result.set(pair.before.trim(), pair.after.trim());
		}
		return result;
	}

	static function hostArch():String {
		var raw = HostSystem.isWindows() ? (Environment.variable("PROCESSOR_ARCHITECTURE") ?? "")
			: (HostCommand.text("uname", ["-m"]) ?? "");
		return switch raw.toLowerCase().trim() {
			case "x86_64", "amd64", "x64": "x86_64";
			case "aarch64", "arm64": "aarch64";
			default: throw new UsageError('Unsupported host architecture for Zig toolchain: "$raw"');
		};
	}

	static function removeTreeIfExists(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		switch Files.removeTree(path) {
			case Ok():
			case Err(error):
				throw new InternalError('Could not remove $path: ${error.describe()}');
		}
	}

	static function succeeded(result:Result<std.process.ExitStatus, std.process.ProcessError>):Bool {
		return switch result {
			case Ok(status): status.succeeded();
			case Err(_): false;
		};
	}
}
