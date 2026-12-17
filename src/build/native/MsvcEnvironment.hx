package build.native;

import build.Target.TargetArch;
import build.execution.ProcessRunner;
import haxe.io.Bytes;
import haxe.io.Path;
import sys.FileSystem;

/**
 * The MSVC developer environment (`INCLUDE`, `LIB`, `cl` and Ninja on `PATH`) that Ninja builds of CMake packages need on
 * Windows. The Visual Studio generator finds MSVC by itself; Ninja runs `cl` directly.
 *
 * A build started from a developer prompt for the target keeps that prompt's environment. Otherwise, including from a
 * prompt for another architecture (the default Developer Command Prompt targets x86), the newest Visual Studio with the
 * target's C++ tools is found with `vswhere` and its `vcvarsall.bat` is run; the variables it adds or changes are copied
 * into this process, so every CMake and Ninja run after it inherits the same toolchain.
 */
@:nullSafety(Strict)
class MsvcEnvironment {
	/** Targets whose environment could not be loaded, so that a build does not search for Visual Studio again for each package. */
	static final unavailable = new Map<String, Bool>();
	#if (target.threaded && !eval)
	static final ensureMutex = new sys.thread.Mutex();
	#end

	/** Whether MSVC's environment for `target` is in place, loading it when needed; false when Visual Studio cannot provide it. */
	public static function ensure(target:TargetArch):Bool {
		var tools = toolset(hostArch(), target);
		if (tools == null)
			return false;
		if (active(tools))
			return true;
		#if (target.threaded && !eval)
		ensureMutex.acquire();
		var result = false;
		try {
			if (active(tools))
				result = true;
			else if (unavailable.exists(tools.argument))
				result = false;
			else if (load(tools))
				result = true;
			else {
				unavailable.set(tools.argument, true);
				result = false;
			}
		} catch (error:haxe.Exception) {
			ensureMutex.release();
			throw error;
		}
		ensureMutex.release();
		return result;
		#else
		if (unavailable.exists(tools.argument))
			return false;
		if (load(tools))
			return true;
		unavailable.set(tools.argument, true);
		return false;
		#end
	}

	/**
	 * The names vcvarsall and VSCMD use for a host and target, the vcvarsall argument for them (`x64`, or `x64_arm64` for a
	 * cross build), and the Visual Studio component with the target's compilers. Null for an architecture MSVC does not build.
	 */
	static function toolset(host:TargetArch, target:TargetArch):Null<MsvcToolset> {
		var hostName = archName(host), targetName = archName(target);
		if (hostName == null || targetName == null)
			return null;
		return {
			hostName: hostName,
			targetName: targetName,
			argument: hostName == targetName ? targetName : hostName + "_" + targetName,
			component: "Microsoft.VisualStudio.Component.VC.Tools." + (target == TargetArch.Arm64 ? "ARM64" : "x86.x64")
		};
	}

	static function archName(arch:TargetArch):Null<String>
		return arch == TargetArch.X64 ? "x64" : arch == TargetArch.Arm64 ? "arm64" : arch == TargetArch.X86
			? "x86" : null;

	/** The machine's architecture, also from a 32-bit process, which Windows tells through PROCESSOR_ARCHITEW6432. */
	static function hostArch():TargetArch {
		var wow = ProcessRunner.environmentValue("PROCESSOR_ARCHITEW6432"),
			name = wow != null ? wow : ProcessRunner.environmentValue("PROCESSOR_ARCHITECTURE");
		return name == "ARM64" ? TargetArch.Arm64 : name == "x86" ? TargetArch.X86 : TargetArch.X64;
	}

	/** Whether this process already has a developer environment for the host and target. */
	static function active(tools:MsvcToolset):Bool
		return ProcessRunner.environmentValue("VCINSTALLDIR") != null
			&& lower(ProcessRunner.environmentValue("VSCMD_ARG_TGT_ARCH")) == tools.targetName
			&& lower(ProcessRunner.environmentValue("VSCMD_ARG_HOST_ARCH")) == tools.hostName;

	static function lower(value:Null<String>):Null<String>
		return value == null ? null : value.toLowerCase();

	static function load(tools:MsvcToolset):Bool {
		var programs = ProcessRunner.environmentValue("ProgramFiles(x86)");
		if (programs == null)
			return false;
		var vswhere = Path.join([programs, "Microsoft Visual Studio", "Installer", "vswhere.exe"]);
		if (!FileSystem.exists(vswhere))
			return false;
		var install = HostCommand.text(vswhere, [
			"-latest",
			"-products",
			"*",
			"-requires",
			tools.component,
			"-property",
			"installationPath"
		]);
		if (install == null || install.length == 0)
			return false;
		var vcvarsDirectory = StringTools.replace(Path.join([install.split("\n")[0], "VC", "Auxiliary", "Build"]), "/",
			"\\"),
			vcvars = Path.join([vcvarsDirectory, "vcvarsall.bat"]);
		if (!FileSystem.exists(vcvars))
			return false;
		// Run with `cwd` set to `vcvarsDirectory` so the Visual Studio install path never enters `cmd`'s command-line
		// parser (install paths containing `&`, `^`, parentheses, or `%` would otherwise break shell quoting).
		// The inner `cmd /u` makes `set` print UTF-16, so values outside the OEM code page arrive intact.
		var listing = HostCommand.output('cmd /u /d /c "call .\\vcvarsall.bat ${tools.argument} >nul 2>&1 && set"',
			null,
			vcvarsDirectory, 60.0);
		if (listing == null)
			return false;
		var updates = new Map<String, String>();
		for (line in utf16(listing).split("\r\n")) {
			var separator = line.indexOf("=");
			if (separator <= 0)
				continue;
			updates.set(line.substr(0, separator), line.substr(separator + 1));
		}
		ProcessRunner.applyEnvironment(updates);
		return active(tools);
	}

	/** Little-endian UTF-16, as `cmd /u` writes it. */
	static function utf16(bytes:Bytes):String {
		var text = new StringBuf(), index = 0;
		while (index + 1 < bytes.length) {
			var unit = bytes.get(index) | (bytes.get(index + 1) << 8);
			index += 2;
			if (unit >= 0xD800 && unit < 0xDC00 && index + 1 < bytes.length) {
				var low = bytes.get(index) | (bytes.get(index + 1) << 8);
				if (low >= 0xDC00 && low < 0xE000) {
					index += 2;
					unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
				}
			}
			text.addChar(unit);
		}
		return text.toString();
	}
}

/** See `MsvcEnvironment.toolset`. */
typedef MsvcToolset = {
	final hostName:String;
	final targetName:String;
	final argument:String;
	final component:String;
}
