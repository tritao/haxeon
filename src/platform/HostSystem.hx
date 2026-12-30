package platform;

#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end

/** The host the command line runs on. */
class HostSystem {
	public static function isWindows():Bool {
		#if wasm
		return false;
		#else
		return Environment.operatingSystem() == OperatingSystem.Windows;
		#end
	}

	/** macOS or iOS. */
	public static function isMac():Bool {
		#if wasm
		return false;
		#else
		var system = Environment.operatingSystem();
		return system == OperatingSystem.MacOs || system == OperatingSystem.Ios;
		#end
	}

	/** Linux or Android. */
	public static function isLinux():Bool {
		#if wasm
		return false;
		#else
		var system = Environment.operatingSystem();
		return system == OperatingSystem.Linux || system == OperatingSystem.Android;
		#end
	}

	public static function isBsd():Bool {
		#if wasm
		return false;
		#else
		return Environment.operatingSystem() == OperatingSystem.Bsd;
		#end
	}

	/** The system's family: "Windows", "Mac", "Linux", "BSD" or "Unknown", as manifests and cache keys name it. */
	public static function systemName():String {
		#if wasm
		return "Unknown";
		#else
		return switch Environment.operatingSystem() {
			case Windows: "Windows";
			case MacOs, Ios: "Mac";
			case Linux, Android: "Linux";
			case Bsd: "BSD";
			case Unknown: "Unknown";
		}
		#end
	}
}
