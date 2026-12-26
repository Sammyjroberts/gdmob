class_name MobRecorder
extends RefCounted
## Records what a skeleton really does into plain [Animation]s that
## [MobBaker] can bake: the output of an AnimationTree, blend spaces, IK and
## any other [SkeletonModifier3D], not just the clips of an AnimationPlayer.
##
## [codeblock]
## var rec := MobRecorder.new(skeleton)
## rec.start("walk")
## for i in 90:                      # drive the character however the game does
##     await get_tree().process_frame
## rec.stop(true)                    # true: trim to one loop
## var rig := MobBaker.bake(character, {"animations": rec.animations})
## [/codeblock]
##
## A frame is taken each time the skeleton finishes updating, modifiers
## included, so advance the character at a steady step (one frame per
## [member fps]) while recording.
##
## The skeleton only finishes updating at the end of a frame. A loop that
## calls [code]advance()[/code] many times without waiting for a frame in
## between records nothing, and [method stop] then returns null with a
## warning. [method record] does the stepping and the waiting for you:
##
## [codeblock]
## tree.callback_mode_process = AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
## await rec.record("walk", 90, tree.advance, true)
## [/codeblock]

## Frames per second the recording is stepped at.
var fps := 30.0
## Finished clips, name to Animation. Hand this to [method MobBaker.bake] as
## the [code]animations[/code] option.
var animations := {}

var _skeleton: Skeleton3D
var _name := ""
var _frames: Array = []  # one Array[Transform3D] of local bone poses per frame


func _init(skeleton: Skeleton3D, frames_per_second := 30.0) -> void:
	_skeleton = skeleton
	fps = frames_per_second


## Begins a clip. Every skeleton update from now on is one frame of it.
func start(clip: String) -> void:
	_name = clip
	_frames = []
	if not _skeleton.skeleton_updated.is_connected(capture):
		_skeleton.skeleton_updated.connect(capture)


## Takes one frame now. Called for you on every skeleton update between
## [method start] and [method stop]; call it yourself to record by hand.
func capture() -> void:
	var pose: Array[Transform3D] = []
	for b in _skeleton.get_bone_count():
		pose.append(_skeleton.get_bone_pose(b))
	_frames.append(pose)


## Records a whole clip: [param frames] frames, waiting one rendered frame
## for each so the skeleton has really updated. [param step] is called with
## the frame time (1 / [member fps]) before each wait; pass an
## AnimationMixer's [code]advance[/code] when it is in manual mode, or
## nothing when the game animates the character itself. Await it.
## The skeleton must be inside the scene tree.
func record(clip: String, frames: int, step := Callable(), loop := false, min_length := 0.3) -> Animation:
	if not _skeleton.is_inside_tree():
		push_error("MobRecorder: the skeleton must be in the scene tree to record")
		return null
	var tree := _skeleton.get_tree()
	if step.is_valid():
		step.call(0.0)
		await tree.process_frame
	start(clip)
	for i in frames:
		if step.is_valid():
			step.call(1.0 / fps)
		await tree.process_frame
	return stop(loop, min_length)


## Ends the clip and returns it, or null if no frame was taken (see the note
## on waiting for frames at the top). With [param loop], the recording is cut
## where the pose comes back closest to its first frame (after at least
## [param min_length] seconds), so a walk recorded for a few seconds becomes
## exactly one cycle.
func stop(loop := false, min_length := 0.3) -> Animation:
	if _skeleton.skeleton_updated.is_connected(capture):
		_skeleton.skeleton_updated.disconnect(capture)
	var count := _frames.size()
	if count == 0:
		push_warning("MobRecorder: '%s' has no frames. A skeleton updates at the end of a frame, so wait for one (await get_tree().process_frame) after each step, or use record()." % _name)
		return null
	if loop and count > 2:
		var best := count
		var best_d := INF
		for f in range(maxi(2, ceili(min_length * fps)), count):
			var d := _distance(_frames[0], _frames[f])
			# Prefer the first good match: later ones are whole multiples.
			if d < best_d * 0.9:
				best_d = d
				best = f
		count = best
	var anim := Animation.new()
	anim.length = count / fps if loop else maxf(count - 1, 1) / fps
	anim.loop_mode = Animation.LOOP_LINEAR if loop else Animation.LOOP_NONE
	var scale := _skeleton.motion_scale if _skeleton.motion_scale != 0.0 else 1.0
	for b in _skeleton.get_bone_count():
		var path := NodePath("%s:%s" % [_skeleton.name, _skeleton.get_bone_name(b)])
		var pos := anim.add_track(Animation.TYPE_POSITION_3D)
		var rot := anim.add_track(Animation.TYPE_ROTATION_3D)
		var scl := anim.add_track(Animation.TYPE_SCALE_3D)
		for tr in [pos, rot, scl]:
			anim.track_set_path(tr, path)
		for f in count:
			var xf: Transform3D = _frames[f][b]
			var t := f / fps
			# The engine multiplies position tracks by the motion scale.
			anim.position_track_insert_key(pos, t, xf.origin / scale)
			anim.rotation_track_insert_key(rot, t, xf.basis.orthonormalized().get_rotation_quaternion())
			anim.scale_track_insert_key(scl, t, xf.basis.get_scale())
	animations[_name] = anim
	_frames = []
	return anim


## How far apart two poses are: rotation of every bone plus root travel.
func _distance(a: Array, b: Array) -> float:
	var total := 0.0
	for i in a.size():
		total += (a[i] as Transform3D).basis.orthonormalized().get_rotation_quaternion().angle_to((b[i] as Transform3D).basis.orthonormalized().get_rotation_quaternion())
		total += (a[i] as Transform3D).origin.distance_to((b[i] as Transform3D).origin) * 4.0
	return total
