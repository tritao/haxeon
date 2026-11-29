package std.process;

/** The operating system a program runs on (`Environment.operatingSystem()`). */
enum OperatingSystem {
	/** Windows. */
	Windows;

	/** macOS. */
	MacOs;

	/** iOS and iPadOS. */
	Ios;

	/** Linux other than Android. */
	Linux;

	/** Android. */
	Android;

	/** FreeBSD, NetBSD or OpenBSD. */
	Bsd;

	/** One Haxeon does not tell apart. */
	Unknown;
}
