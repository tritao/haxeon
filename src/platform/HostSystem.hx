package platform;

import std.process.Environment;
import std.process.OperatingSystem;

/** The host the command line runs on. */
class HostSystem {
	public static function isWindows():Bool
		return Environment.operatingSystem() == OperatingSystem.Windows;

	/** macOS or iOS. */
	public static function isMac():Bool {
		var system = Environment.operatingSystem();
		return system == OperatingSystem.MacOs || system == OperatingSystem.Ios;
	}

	/** Linux or Android. */
	public static function isLinux():Bool {
		var system = Environment.operatingSystem();
		return system == OperatingSystem.Linux || system == OperatingSystem.Android;
	}

	public static function isBsd():Bool
		return Environment.operatingSystem() == OperatingSystem.Bsd;

	/** The system's family: "Windows", "Mac", "Linux", "BSD" or "Unknown", as manifests and cache keys name it. */
	public static function systemName():String
		return switch Environment.operatingSystem() {
			case Windows: "Windows";
			case MacOs, Ios: "Mac";
			case Linux, Android: "Linux";
			case Bsd: "BSD";
			case Unknown: "Unknown";
		}
}
