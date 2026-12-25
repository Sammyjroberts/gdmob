extends Node3D
## gdmob benchmark and demo.
##
## Run the project, or from a terminal:
##   godot --path . -- --mode=gdmob --count=5000 --frames=300
##   godot --path . -- --mode=skeletons --count=1000 --frames=300
##
## Options: --mode=gdmob|skeletons|budget, --culling=member (per member
## culling), --script (do not use the native core), --count=N, --frames=N (print the
## average and quit), --moving (every member walks each frame), --segments=N
## (subdivide the test character: 1 = 264 vertices, 4 = 1,650),
## --shot=path.png (save a screenshot before quitting).
## In the window: 1/2/3 switch mode, +/- change the count, M toggles movement.

var mode := "gdmob"
var count := 2000
var frames := 0
var moving := false
var segments := 2
var shot := ""
var per_member := false
var native := true
var _packed := PackedFloat32Array()

var _crowd: MobCrowd
var _budget: MobBudget
var _bodies: Array[Node3D] = []
var _ids := PackedInt32Array()
var _label: Label
var _samples := PackedFloat32Array()
var _process_ms := 0.0
var _warmup := 30
var _clock := 0.0
var _last_usec := 0


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		var kv := arg.trim_prefix("--").split("=")
		match kv[0]:
			"mode": mode = kv[1]
			"count": count = int(kv[1])
			"frames": frames = int(kv[1])
			"moving": moving = true
			"segments": segments = int(kv[1])
			"shot": shot = kv[1]
			"culling": per_member = kv[1] == "member"
			"script": native = false
	_label = Label.new()
	_label.position = Vector2(12, 8)
	_label.add_theme_color_override(&"font_color", Color.BLACK)
	var layer := CanvasLayer.new()
	layer.add_child(_label)
	add_child(layer)
	_spawn()


func _spawn() -> void:
	for b in _bodies:
		b.queue_free()
	_bodies.clear()
	if _crowd:
		_crowd.queue_free()
		_crowd = null
	if _budget:
		_budget.queue_free()
		_budget = null
	_ids.clear()
	_samples.clear()
	_warmup = 30
	var side := ceili(sqrt(count))
	var spacing := 1.6
	var cam: Camera3D = $Camera3D
	cam.position = Vector3(0, 6.0 + side * 0.25, side * spacing * 0.5 + 8.0)
	cam.look_at(Vector3(0, 0, -side * spacing * 0.1))
	cam.far = 2000.0
	var clips := [&"walk", &"run", &"idle", &"wave"]
	if mode == "gdmob":
		var src := MobMannequin.build(segments)
		_crowd = MobCrowd.new()
		_crowd.rig = MobBaker.bake(src)
		_crowd.culling = 1 if per_member else 0
		_crowd.use_native = native
		src.free()
		add_child(_crowd)
	elif mode == "budget":
		_budget = MobBudget.new()
		add_child(_budget)
	for i in count:
		var pos := Vector3((i % side - side * 0.5) * spacing, 0, (i / side - side * 0.5) * spacing)
		var clip: StringName = clips[i % 3]
		if _crowd:
			var tint := Color.from_hsv(fmod(i * 0.137, 1.0), 0.35, 1.0)
			_ids.append(_crowd.add_member(Transform3D(Basis(), pos), clip, fmod(i * 0.071, 1.0), tint))
		else:
			var body := MobMannequin.build(segments)
			body.position = pos
			add_child(body)
			var player: AnimationPlayer = body.get_node("AnimationPlayer")
			player.play(clip)
			player.seek(fmod(i * 0.071, 1.0))
			if _budget:
				_budget.register(player, body)
			_bodies.append(body)


func _process(delta: float) -> void:
	_clock += delta
	if moving:
		var side := ceili(sqrt(count))
		if _crowd and per_member:
			# What a game with its own simulation does: one packed array, one call.
			_packed.resize(count * 12)
			for i in count:
				var o := i * 12
				_packed[o] = 1.0
				_packed[o + 5] = 1.0
				_packed[o + 10] = 1.0
				_packed[o + 3] = (i % side - side * 0.5) * 1.6 + sin(_clock * 0.5 + i) * 0.4
				_packed[o + 11] = (i / side - side * 0.5) * 1.6 + cos(_clock * 0.5 + i * 0.7) * 0.4
			_crowd.set_member_transforms(_ids, _packed)
		else:
			for i in count:
				var offset := Vector3(sin(_clock * 0.5 + i) * 0.4, 0, cos(_clock * 0.5 + i * 0.7) * 0.4)
				var pos := Vector3((i % side - side * 0.5) * 1.6, 0, (i / side - side * 0.5) * 1.6) + offset
				if _crowd:
					_crowd.set_member_transform(_ids[i], Transform3D(Basis(), pos))
				else:
					_bodies[i].position = pos
	var now := Time.get_ticks_usec()
	var real := (now - _last_usec) / 1000.0 if _last_usec > 0 else 0.0
	_last_usec = now
	if _warmup > 0:
		_warmup -= 1
	elif real > 0.0:
		_samples.append(real)
		# Script and animation time on the main thread, without the frame cap.
		_process_ms += Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
	var extra := ""
	if _budget:
		extra = "  anim %.2f ms, %d updates, pressure %.2f" % [_budget.last_cost_ms, _budget.last_updates, _budget.pressure]
	_label.text = "%s  %d characters  %.2f ms (%d fps)%s\n1 gdmob  2 skeletons  3 budget   +/- count   M move" % [
		mode, count, real, Engine.get_frames_per_second(), extra]
	if frames > 0 and _samples.size() >= frames:
		_report()


func _report() -> void:
	var sorted := _samples.duplicate()
	sorted.sort()
	var sum := 0.0
	for s in sorted:
		sum += s
	if _crowd and per_member:
		print("PACKER native=%s buckets=%s" % [_crowd.is_native(), _crowd.bucket_counts])
	print("RESULT mode=%s count=%d moving=%s segments=%d renderer=%s frame_avg_ms=%.3f frame_median_ms=%.3f frame_p95_ms=%.3f cpu_process_ms=%.3f draw_calls=%d" % [
		mode, count, moving, segments, RenderingServer.get_current_rendering_method(),
		sum / sorted.size(), sorted[sorted.size() / 2], sorted[int(sorted.size() * 0.95)], _process_ms / sorted.size(),
		RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)])
	if _budget:
		print("BUDGET anim_ms=%.3f updates=%d pressure=%.2f" % [_budget.last_cost_ms, _budget.last_updates, _budget.pressure])
	if shot != "":
		get_viewport().get_texture().get_image().save_png(shot)
	get_tree().quit()


func _unhandled_key_input(event: InputEvent) -> void:
	if not event.pressed or event.echo:
		return
	match event.keycode:
		KEY_1: mode = "gdmob"
		KEY_2: mode = "skeletons"
		KEY_3: mode = "budget"
		KEY_EQUAL, KEY_KP_ADD: count *= 2
		KEY_MINUS, KEY_KP_SUBTRACT: count = maxi(1, count / 2)
		KEY_M:
			moving = not moving
			return
		_: return
	_spawn()
