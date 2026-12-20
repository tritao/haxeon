package state;

/** Persistent values controlled by the Explorer's controls and text demos. */
class ControlsDemoState implements Observable {
	public var nameValue:String = "Haxeon UI";
	public var notesValue:String = "مرحبا Haxeon — שלום — こんにちは 👋";
	public var checked:Bool = true;
	public var enabled:Bool = true;
	public var volume:Float = 0.68;
	public var progress:Float = 0.72;
	public var spinnerRunning:Bool = true;
	public var primaryClicks:Int = 0;
	public var selectedToggle:Bool = true;
	public var searchClicks:Int = 0;
	public var lastButtonAction:String = "No button activated yet";
	public var radioValue:String = "comfortable";
	public var selectValue:String = "accent";
	public var comboValue:String = "active";
	public var selectedTab:String = "preview";
	public var menuSelection:String = "No command selected";

	public function new() {}
}
