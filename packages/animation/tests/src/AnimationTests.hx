import haxeon.animation.AnimationAsset;
import haxeon.animation.AnimationInstance;
import haxeon.animation.ClipPlayer;
import haxeon.animation.rig.HumanBone;
import haxeon.animation.rig.HumanPose;
import haxeon.animation.rig.HumanoidRig;
import std.bytes.Bytes;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.test.Expect;

/** Playback, crossfade, pose-only evaluation, buffer reads and ownership, on a small skinned character. */
@:test function clipPlayback():Void {
	var asset = AnimationAsset.load("assets/character-soldier.glb");
	var instance = new AnimationInstance(asset);
	var player = new ClipPlayer(instance);
	Expect.that(player.playNamed("walk"), "walk clip missing");
	var before = instance.readPositions(0);
	player.pose(0.2);
	Expect.that(before.compare(instance.readPositions(0)) == 0, "pose-only evaluation skinned vertices");
	// The skin palette matches its joint mapping.
	Expect.equal(instance.readSkinMatrices(0).length, asset.readSkinJoints(0).length * 16);
	Expect.equal(asset.readBindPositions(0).length, asset.primitives[0].vertexCount * 12);
	// Four weights a vertex.
	Expect.equal(asset.readJointWeights(0).length, asset.primitives[0].vertexCount * 16);
	instance.evaluate();
	Expect.that(before.compare(instance.readPositions(0)) != 0, "walk did not deform mesh");
	player.playNamed("idle");
	player.pose(0.1);
	Expect.that(player.fading(), "crossfade missing");
	asset.dispose();
	player.pose(0.1);
	Expect.that(instance.readSkinMatrices(0).length > 0, "instance lost released asset");
	instance.dispose();
	instance.dispose();
}

/** A namespaced humanoid rig exercises the shared mapping and pose layer without SceneKit. */
@:test function humanoidRig():Void {
	var names = [
		"Hips",
		"Spine2",
		"Neck",
		"Head",
		"LeftArm",
		"LeftForeArm",
		"LeftHand",
		"RightArm",
		"RightForeArm",
		"RightHand",
		"LeftUpLeg",
		"LeftLeg",
		"LeftFoot",
		"RightUpLeg",
		"RightLeg",
		"RightFoot"
	];
	function object(fields:Array<JsonField>):JsonValue
		return Object(JsonObject.of(fields));
	var nodes = [
		for (i in 0...names.length) object([
			new JsonField("name", Text("mixamorig:" + names[i])),
			new JsonField("translation", List([Number(0.0), Number(i * 0.1), Number(0.0)]))
		])
	];
	var document = Json.print(object([
		new JsonField("asset", object([new JsonField("version", Text("2.0"))])),
		new JsonField("scene", Integer(0)),
		new JsonField("scenes",
			List([object([new JsonField("nodes", List([for (i in 0...names.length) Integer(i)]))])])),
		new JsonField("nodes", List(nodes))
	]));
	var human = AnimationAsset.fromBytes(Bytes.ofString(document));
	var rig = HumanoidRig.detect(human);
	Expect.equal(rig.mapping.name, "mixamo");
	for (bone in HumanBone.REQUIRED)
		Expect.that(rig.has(bone), "missing required bone");
	var posed = new AnimationInstance(human);
	var pose = new HumanPose(rig, posed.readJointMatrices());
	var head = pose.bonePosition(HumanBone.Head);
	if (head == null)
		Expect.fail("missing head position");
	else
		Expect.that((head[2] - 0.3).abs() < 0.001, "humanoid landmark axis conversion");
	var hand = pose.boneFrame(HumanBone.HandR);
	if (hand == null)
		Expect.fail("missing hand frame");
	else
		Expect.equal(hand.length, 16);
	posed.dispose();
	human.dispose();
}
