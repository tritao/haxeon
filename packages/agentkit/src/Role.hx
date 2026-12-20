package haxeon.agent;

/** Who sent a message. */
enum Role:String {
	/** The user, or the host on its behalf, including tool results. */
	User = "user";

	/** The model. */
	Assistant = "assistant";
}
