extends SceneTree
## GPU check: draws a real skinned character and a gdmob member at the same
## clip and time, and compares the two pictures. Needs a display, for example:
##   xvfb-run godot --path . --rendering-driver opengl3 -s tests/render_check.gd -- out_dir

const CASES := [["walk", 0.3], ["run", 0.2], ["wave", 0.5], ["idle", 1.0], ["walk", 29.5 / 30.0]]

var _out := ""
var _failed := 0


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if not args.is_empty():
		_out = args[0]
	root.size = Vector2i(512, 512)
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.look_at_from_position(Vector3(1.6, 1.3, 3.0), Vector3(0, 0.95, 0))
	cam.make_current()
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color(0.1, 0.3, 0.9)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color = Color.WHITE
	root.add_child(env)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.8, 0.6, 0)
	root.add_child(sun)

	var body := MobMannequin.build(2)
	root.add_child(body)
	var player: AnimationPlayer = body.get_node("AnimationPlayer")
	player.deterministic = true
	var rig := MobBaker.bake(body)
	# The far tier keeps two influences per vertex; its reference is the same
	# character skinned by the engine with only those two.
	var body2 := MobMannequin.build(2, 2)
	root.add_child(body2)
	body2.visible = false
	var player2: AnimationPlayer = body2.get_node("AnimationPlayer")
	player2.deterministic = true
	await process_frame

	var affine_rig := MobBaker.bake(body, {"encoding": "affine"})
	for mode in ["near", "far", "affine", "per-member"]:
		var far: bool = mode == "far"
		var crowd := MobCrowd.new()
		crowd.rig = affine_rig if mode == "affine" else rig
		crowd.culling = 1 if mode == "per-member" else 0
		crowd.time_scale = 0.0
		# A tiny far distance puts the only cell in the far tier.
		crowd.far_distance = 0.01 if far else 1000.0
		root.add_child(crowd)
		var id := crowd.add_member(Transform3D.IDENTITY, &"idle", 0.0, Color.WHITE)
		for c in CASES:
			var clip: StringName = c[0]
			var t: float = c[1]
			if far:
				# The far tier snaps to baked frames, so compare on a frame.
				t = floorf(t * 30.0) / 30.0
			crowd.visible = false
			var ref: Node3D = body2 if far else body
			var ref_player := player2 if far else player
			ref.visible = true
			ref_player.play(clip)
			ref_player.seek(t, true)
			ref_player.pause()
			var want := await _grab()
			ref.visible = false
			crowd.visible = true
			crowd.play(id, clip, 0.0, 1.0, t)
			var got := await _grab()
			_compare(want, got, "%s %s at %.2f s" % [mode, clip, t])
		crowd.queue_free()
	# Direct mode: the game packs rows itself and MobBatch only draws.
	for far in [false, true]:
		var batch := MobBatch.new()
		batch.rig = rig
		batch.far = far
		batch.capacity = 4
		root.add_child(batch)
		var buffer := PackedFloat32Array()
		buffer.resize(4 * 20)
		for c in CASES:
			var clip: StringName = c[0]
			var t: float = floorf(c[1] * 30.0) / 30.0 if far else c[1]
			batch.visible = false
			var ref: Node3D = body2 if far else body
			var ref_player := player2 if far else player
			ref.visible = true
			ref_player.play(clip)
			ref_player.seek(t, true)
			ref_player.pause()
			var want := await _grab()
			ref.visible = false
			batch.visible = true
			var ci := rig.find_clip(clip)
			# Fully faded to pose b proves the second row and the weight work.
			MobBatch.write(buffer, 0, Transform3D.IDENTITY, Color.WHITE, rig.get_row(0, 3.0), rig.get_row(ci, t * 30.0), 0.0 if far else 1.0)
			if far:
				MobBatch.write(buffer, 0, Transform3D.IDENTITY, Color.WHITE, rig.get_row(ci, t * 30.0))
			batch.set_buffer(buffer, 1)
			var got := await _grab()
			_compare(want, got, "direct%s %s at %.2f s" % [" far" if far else "", clip, t])
		batch.queue_free()
	# Half way through a crossfade between very different poses, and half way
	# between frames, the quaternion bake must draw what the matrix bake draws.
	for direct in [false, true]:
		var shots := []
		for r: MobRig in [affine_rig, rig]:
			var node: Node3D
			if direct:
				var batch := MobBatch.new()
				batch.rig = r
				batch.capacity = 4
				root.add_child(batch)
				var buffer := PackedFloat32Array()
				buffer.resize(4 * 20)
				MobBatch.write(buffer, 0, Transform3D.IDENTITY, Color.WHITE,
						r.get_row(r.find_clip(&"wave"), 14.5), r.get_row(r.find_clip(&"run"), 5.5), 0.5)
				batch.set_buffer(buffer, 1)
				node = batch
			else:
				var crowd := MobCrowd.new()
				crowd.rig = r
				crowd.time_scale = 0.0
				root.add_child(crowd)
				var id := crowd.add_member(Transform3D.IDENTITY, &"wave", 0.4)
				crowd.play(id, &"run", 1.0, 1.0, 0.15)
				crowd._time += 0.5
				node = crowd
			body.visible = false
			shots.append(await _grab())
			node.queue_free()
			await process_frame
		_compare(shots[0], shots[1], "%s mid-crossfade quat vs affine" % ("direct" if direct else "crowd"))
		if _out != "":
			shots[1].save_png("%s/crossfade_%s.png" % [_out, "direct" if direct else "crowd"])
	await _overlay(body, player)
	body.queue_free()
	body2.queue_free()
	await _real_characters(cam)
	print("render check: %d failed" % _failed)
	quit(1 if _failed > 0 else 0)


## A masked overlay must draw what an engine draws when it layers the two
## clips bone by bone: wave on the spine and everything below it, walk on the
## rest. Also with the main clip mid crossfade.
func _overlay(body: Node3D, player: AnimationPlayer) -> void:
	var skel: Skeleton3D = body.get_node("Skeleton3D")
	var rig := MobBaker.bake(body, {"masks": {"upper": ["spine"]}})
	var top := skel.find_bone("spine")
	var locals := {}
	for clip: StringName in [&"walk", &"wave"]:
		player.play(clip)
		player.seek(0.5 if clip == &"wave" else 0.2, true)
		player.pause()
		var pose: Array[Transform3D] = []
		for b in skel.get_bone_count():
			pose.append(skel.get_bone_pose(b))
		locals[clip] = pose
	player.stop()
	player.active = false
	for b in skel.get_bone_count():
		var masked := false
		var at := b
		while at >= 0:
			masked = masked or at == top
			at = skel.get_bone_parent(at)
		var local: Transform3D = locals[&"wave" if masked else &"walk"][b]
		skel.set_bone_pose_position(b, local.origin)
		skel.set_bone_pose_rotation(b, local.basis.get_rotation_quaternion())
		skel.set_bone_pose_scale(b, local.basis.get_scale())
	body.visible = true
	var want := await _grab()
	body.visible = false
	for per_member in [false, true]:
		var crowd := MobCrowd.new()
		crowd.rig = rig
		crowd.time_scale = 0.0
		crowd.culling = 1 if per_member else 0
		crowd.far_distance = 0.0
		root.add_child(crowd)
		var id := crowd.add_member(Transform3D.IDENTITY, &"walk", 0.2)
		crowd.play_overlay(id, &"wave", &"upper", 0.0, 1.0, 0.5)
		var got := await _grab()
		_compare(want, got, "overlay: wave on the upper body over walk%s" % (", per member" if per_member else ""))
		if _out != "":
			got.save_png("%s/overlay.png" % _out)
		# Without the overlay it must not look like that.
		crowd.stop_overlay(id, 0.0)
		var plain := await _grab()
		var differs := 0
		for y in range(0, plain.get_height(), 2):
			for x in range(0, plain.get_width(), 2):
				if not plain.get_pixel(x, y).is_equal_approx(got.get_pixel(x, y)):
					differs += 1
		print("%s overlay changes the picture (%d sampled pixels differ)" % ["ok  " if differs > 200 else "FAIL", differs])
		if differs <= 200:
			_failed += 1
		crowd.queue_free()
		await process_frame
	player.active = true


## Real art: four weights per vertex, UV seams, textures, odd scales. The far
## tier drops to two weights, so it is allowed to differ a little more.
func _real_characters(cam: Camera3D) -> void:
	for file in ["Fox.glb", "CesiumMan.glb"]:
		var doc := GLTFDocument.new()
		var state := GLTFState.new()
		if doc.append_from_file(ProjectSettings.globalize_path("res://tests/assets/" + file), state) != OK:
			print("FAIL could not load " + file)
			_failed += 1
			continue
		var scene: Node3D = doc.generate_scene(state)
		root.add_child(scene)
		var player: AnimationPlayer = scene.find_children("*", "AnimationPlayer", true, false)[0]
		player.deterministic = true
		if file == "CesiumMan.glb":
			# Give it the maps a plain bake used to drop: a glow and a
			# roughness map. Losing either shows up as a shading difference.
			for mi: MeshInstance3D in scene.find_children("*", "MeshInstance3D", true, false):
				for s in mi.mesh.get_surface_count():
					var mat := mi.get_active_material(s) as BaseMaterial3D
					if mat == null or mat.albedo_texture == null:
						continue
					mat.emission_enabled = true
					mat.emission_texture = mat.albedo_texture
					mat.emission_energy_multiplier = 0.6
					mat.roughness_texture = mat.albedo_texture
					mat.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
		var rig := MobBaker.bake(scene)
		if file == "CesiumMan.glb":
			var kept := (rig.parts[0].surface_get_material(0) as ShaderMaterial).shader.resource_path.contains("_maps")
			print("%s CesiumMan bakes with the map-keeping material" % ("ok  " if kept else "FAIL"))
			if not kept:
				_failed += 1
		MobBaker.make_far_parts(rig, 0.5)
		var centre := rig.aabb.get_center()
		var reach := rig.aabb.size.length()
		cam.far = reach * 10.0
		cam.near = reach * 0.01
		cam.look_at_from_position(centre + Vector3(0.7, 0.25, 1.0).normalized() * reach * 1.1, centre)
		for far in [false, true]:
			var batch := MobBatch.new()
			batch.rig = rig
			batch.far = far
			batch.meshes = rig.parts if far else ([] as Array[Mesh])
			batch.capacity = 4
			batch.bounds = AABB(centre - Vector3.ONE * reach * 4.0, Vector3.ONE * reach * 8.0)
			root.add_child(batch)
			var buffer := PackedFloat32Array()
			buffer.resize(4 * 20)
			for ci in rig.clips.size():
				var clip: Dictionary = rig.clips[ci]
				var frame := floorf(clip.frames * 0.4)
				batch.visible = false
				scene.visible = true
				player.play(clip.name)
				player.seek(frame / clip.fps, true)
				player.pause()
				var want := await _grab()
				scene.visible = false
				batch.visible = true
				MobBatch.write(buffer, 0, Transform3D.IDENTITY, Color.WHITE, rig.get_row(ci, frame))
				batch.set_buffer(buffer, 1)
				var got := await _grab()
				_compare(want, got, "%s %s%s" % [file.get_basename(), clip.name, " far (two weights)" if far else ""], 0.03 if far else 0.01, 0.06)
				if _out != "":
					got.save_png("%s/%s_%s%s.png" % [_out, file.get_basename(), clip.name, "_far" if far else ""])
			batch.queue_free()
		# The simplified mesh must still look like the character.
		var lod := MobBatch.new()
		lod.rig = rig
		lod.meshes = rig.far_parts
		lod.capacity = 4
		lod.bounds = AABB(centre - Vector3.ONE * reach * 4.0, Vector3.ONE * reach * 8.0)
		root.add_child(lod)
		var lod_buffer := PackedFloat32Array()
		lod_buffer.resize(4 * 20)
		var clip0: Dictionary = rig.clips[0]
		scene.visible = true
		player.play(clip0.name)
		player.seek(0.0, true)
		player.pause()
		lod.visible = false
		var full := await _grab()
		scene.visible = false
		lod.visible = true
		MobBatch.write(lod_buffer, 0, Transform3D.IDENTITY, Color.WHITE, rig.get_row(0, 0.0))
		lod.set_buffer(lod_buffer, 1)
		var half := await _grab()
		_compare(full, half, "%s at half the triangles" % file.get_basename(), 0.04, 0.08)
		if _out != "":
			half.save_png("%s/%s_half.png" % [_out, file.get_basename()])
			full.save_png("%s/%s_full.png" % [_out, file.get_basename()])
		lod.queue_free()
		scene.queue_free()
		await process_frame


func _grab() -> Image:
	for i in 3:
		await process_frame
	await RenderingServer.frame_post_draw
	return root.get_texture().get_image()


func _compare(want: Image, got: Image, label: String, max_outline := 0.01, max_shade := 0.03) -> void:
	var bg := want.get_pixel(2, 2)
	var body_px := 0
	var mismatch := 0
	var colour_off := 0.0
	for y in want.get_height():
		for x in want.get_width():
			var a := want.get_pixel(x, y)
			var b := got.get_pixel(x, y)
			var a_in := absf(a.r - bg.r) + absf(a.g - bg.g) + absf(a.b - bg.b) > 0.05
			var b_in := absf(b.r - bg.r) + absf(b.g - bg.g) + absf(b.b - bg.b) > 0.05
			if a_in:
				body_px += 1
			if a_in != b_in:
				mismatch += 1
			elif a_in:
				colour_off += absf(a.r - b.r) + absf(a.g - b.g) + absf(a.b - b.b)
	var ratio := float(mismatch) / maxf(1.0, body_px)
	var shade := colour_off / maxf(1.0, body_px) / 3.0
	var ok := body_px > 2000 and ratio < max_outline and shade < max_shade
	print("%s %s: %d body pixels, silhouette differs by %.2f%%, shading by %.3f" % [
		"ok  " if ok else "FAIL", label, body_px, ratio * 100.0, shade])
	if not ok:
		_failed += 1
		if _out != "":
			want.save_png("%s/%s_want.png" % [_out, label.replace(" ", "_")])
			got.save_png("%s/%s_got.png" % [_out, label.replace(" ", "_")])
	elif _out != "":
		want.save_png(_out + "/sample_want.png")
		got.save_png(_out + "/sample_got.png")
