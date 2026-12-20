/** Unified entry point for desktop (`ShowcaseDesktop`) and web (`ShowcaseWeb`). */
#if wasm
function main():Void
	ShowcaseWeb.main();
#else
function main():Int
	return ShowcaseDesktop.main();
#end
