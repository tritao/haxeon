package state;

import haxeon.ui.widgets.navigation.NavigationController;

/** Visibility and demo state for the showcase's modal, transient, and navigation overlays. */
class OverlayState implements Observable {
	public var dialogOpen:Bool = false;
	public var popupOpen:Bool = false;
	public var popupAnchorX:Float = -1.0;
	public var popupAnchorTop:Float = -1.0;
	public var popupAnchorBottom:Float = -1.0;
	public var menuOpen:Bool = false;
	public var menuAnchorX:Float = -1.0;
	public var menuAnchorTop:Float = -1.0;
	public var menuAnchorBottom:Float = -1.0;

	public var bottomSheetOpen:Bool = false;
	public var snackbarVisible:Bool = false;
	public var snackbarMessage:String = "Workspace snapshot saved.";
	public var snackbarUndoCount:Int = 0;
	public var activeChips:Array<String> = ["components", "reactive"];
	public var selectedChoices:Array<String> = ["hl-linux", "wasm-gc"];
	/** Made on the page's first build and kept; the controller tracks its own stack, so it is no reactive state. */
	@:unobservable public var navController:Null<NavigationController> = null;

	public function new() {}
}
