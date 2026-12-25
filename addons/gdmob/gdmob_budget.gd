@icon("res://addons/gdmob/icon.svg")
class_name MobBudget
extends Node
## Spends a fixed slice of each frame on real skeleton animation.
##
## Register any [AnimationPlayer] or [AnimationTree]. The budget takes over
## its clock and advances it every frame when it matters and every Nth frame
## when it does not, by distance to the camera and whether it is on screen.
## Skipped time is not lost: each update advances by the time since the last
## one. Updates are staggered so they never pile onto the same frame, and when
## the measured cost goes over [member budget_ms] the far characters slow down
## first.
##
## It works on its own; nothing has to be baked.

## Milliseconds of animation work allowed per frame. 0 means no limit, so only
## the distance tiers apply.
@export var budget_ms := 1.0
## Distance limits in metres, nearest first.
@export var tier_distances := PackedFloat32Array([12.0, 25.0, 50.0, 100.0])
## Frames between updates inside each limit, then one more for beyond the last.
@export var tier_intervals := PackedInt32Array([1, 2, 4, 8, 16])
## Interval multiplier for characters outside the camera view.
@export var offscreen_factor := 4
## No character waits longer than this many frames.
@export var max_interval := 30
## Characters this close always update every frame, whatever the load.
@export var protect_distance := 6.0
## Camera to measure from. Empty uses the viewport's current 3D camera.
@export var camera: Camera3D
## How many characters have their tier re-checked each frame.
@export var rescore_per_frame := 32

## Time spent advancing animation last frame, in milliseconds.
var last_cost_ms := 0.0
## Characters advanced last frame.
var last_updates := 0
## Above 1 the budget is under pressure and tiers are pulled closer.
var pressure := 1.0

var _entries: Array[Entry] = []
var _lookup := {}
var _frame := 0
var _cursor := 0
var _serial := 0


class Entry:
	var mixer: AnimationMixer
	var anchor: Node3D
	var skeleton: Skeleton3D
	var significance := 1.0
	var forced := 0
	var interval := 1
	var offset := 0
	var pending := 0.0
	var old_mode := 0
	var old_modifier_mode := -1


## Hands a mixer's clock to the budget. [param anchor] is where the character
## is; it defaults to the mixer's parent. Pass [param skeleton] to throttle
## its modifiers (IK and the like) at the same rate, on Godot 4.5 or later.
func register(mixer: AnimationMixer, anchor: Node3D = null, skeleton: Skeleton3D = null) -> void:
	if _lookup.has(mixer):
		return
	var e := Entry.new()
	e.mixer = mixer
	e.anchor = anchor if anchor else mixer.get_parent() as Node3D
	e.skeleton = skeleton
	e.old_mode = mixer.callback_mode_process
	mixer.callback_mode_process = AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
	if skeleton and &"modifier_callback_mode_process" in skeleton and skeleton.has_method(&"advance"):
		e.old_modifier_mode = skeleton.get(&"modifier_callback_mode_process")
		skeleton.set(&"modifier_callback_mode_process", 2)  # MANUAL
	_serial += 1
	e.offset = _serial
	_lookup[mixer] = e
	_entries.append(e)
	_score(e, _camera())


## Gives the mixer its own clock back.
func unregister(mixer: AnimationMixer) -> void:
	var e: Entry = _lookup.get(mixer)
	if e == null:
		return
	_lookup.erase(mixer)
	_entries.erase(e)
	if is_instance_valid(mixer):
		mixer.callback_mode_process = e.old_mode
		if e.old_modifier_mode >= 0 and is_instance_valid(e.skeleton):
			e.skeleton.set(&"modifier_callback_mode_process", e.old_modifier_mode)


## Scales a character's distance: 0.5 treats it as half as far (a boss, the
## player's target), 2.0 as twice as far.
func set_significance(mixer: AnimationMixer, significance: float) -> void:
	var e: Entry = _lookup.get(mixer)
	if e:
		e.significance = maxf(0.001, significance)


## Forces a fixed interval in frames (1 = every frame), for a character in a
## fight or a cutscene. 0 returns it to the automatic tiers.
func set_forced_interval(mixer: AnimationMixer, interval: int) -> void:
	var e: Entry = _lookup.get(mixer)
	if e:
		e.forced = interval
		if interval > 0:
			e.interval = interval


## Frames between updates for a mixer right now, or 0 if it is not registered.
func get_interval(mixer: AnimationMixer) -> int:
	var e: Entry = _lookup.get(mixer)
	return e.interval if e else 0


func _process(delta: float) -> void:
	_frame += 1
	var n := _entries.size()
	if n == 0:
		last_cost_ms = 0.0
		last_updates = 0
		return

	# Re-check a slice of the tiers each frame, round robin.
	var cam := _camera()
	for _k in mini(rescore_per_frame, n):
		_cursor = (_cursor + 1) % n
		_score(_entries[_cursor], cam)

	var start := Time.get_ticks_usec()
	var updates := 0
	var i := 0
	while i < n:
		var e := _entries[i]
		if not is_instance_valid(e.mixer):
			_lookup.erase(e.mixer)
			_entries.remove_at(i)
			n -= 1
			continue
		i += 1
		e.pending += delta
		if (_frame + e.offset) % e.interval != 0:
			continue
		e.mixer.advance(e.pending)
		if e.old_modifier_mode >= 0 and is_instance_valid(e.skeleton):
			e.skeleton.call(&"advance", e.pending)
		e.pending = 0.0
		updates += 1
	last_cost_ms = (Time.get_ticks_usec() - start) / 1000.0
	last_updates = updates

	# Lean on the far tiers when over budget, relax slowly when under.
	if budget_ms > 0.0:
		if last_cost_ms > budget_ms * 2.0:
			pressure = minf(pressure * 1.3, 64.0)
		elif last_cost_ms > budget_ms:
			pressure = minf(pressure * 1.08, 64.0)
		elif last_cost_ms < budget_ms * 0.7:
			pressure = maxf(pressure * 0.98, 1.0)
	else:
		pressure = 1.0


func _camera() -> Camera3D:
	if camera and is_instance_valid(camera):
		return camera
	var vp := get_viewport()
	return vp.get_camera_3d() if vp else null


func _score(e: Entry, cam: Camera3D) -> void:
	if e.forced > 0:
		e.interval = e.forced
		return
	if cam == null or e.anchor == null or not is_instance_valid(e.anchor) or not e.anchor.is_inside_tree():
		e.interval = 1
		return
	var pos := e.anchor.global_position
	var real := pos.distance_to(cam.global_position)
	var interval := 1
	if real > protect_distance:
		var d := real * e.significance * pressure
		interval = tier_intervals[tier_intervals.size() - 1]
		for t in tier_distances.size():
			if d <= tier_distances[t]:
				interval = tier_intervals[t]
				break
		# A point 2 m up stands in for the body; cheap and good enough.
		if not cam.is_position_in_frustum(pos + Vector3.UP):
			interval *= offscreen_factor
	e.interval = clampi(interval, 1, max_interval)
