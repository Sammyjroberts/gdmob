extends SceneTree
## Headless test suite. Run with:
##   godot --headless --path . -s tests/run_tests.gd

var _failed := 0
var _checks := 0


func _initialize() -> void:
	await process_frame
	await _test_bake_matches_skeleton()
	_test_resolve_frames()
	await _test_crowd_bookkeeping()
	await _test_crowd_clock()
	await _test_per_member()
	_test_far_parts()
	await _test_blending()
	await _test_motion_scale()
	_test_clip_order()
	await _test_merge()
	_test_real_characters()
	await _test_attachments_and_recording()
	_test_native_matches_script()
	await _test_bone_pose()
	await _test_heroes()
	await _test_budget()
	_test_materials()
	await _test_equipment()
	_test_native_simplifier()
	await _test_overlay()
	print("%d checks, %d failed" % [_checks, _failed])
	quit(1 if _failed > 0 else 0)


func check(ok: bool, what: String) -> void:
	_checks += 1
	if not ok:
		_failed += 1
		printerr("FAIL: " + what)


func near(a: float, b: float, tol: float, what: String) -> void:
	check(absf(a - b) <= tol, "%s: got %f, want %f (tol %f)" % [what, a, b, tol])


## Poses a character with the engine's own AnimationPlayer: the reference.
func _pose(body: Node3D, clip: StringName, t: float) -> void:
	var player: AnimationPlayer = body.get_node("AnimationPlayer")
	# Deterministic: bones the clip does not animate go to rest, not to
	# whatever the last clip left behind.
	player.deterministic = true
	player.play(clip)
	player.seek(t, true)
	player.pause()


## Skins the source mesh on the CPU with true matrices (the reference), and the
## baked mesh with the rig's texture data the way the shader does. Returns the
## largest distance between the two over all vertices.
func _skin_error(body_root: Node3D, rig: MobRig, clip: int, phase: float) -> float:
	var skel: Skeleton3D = body_root.get_node("Skeleton3D")
	var body: MeshInstance3D = skel.get_node("Body")
	var src := body.mesh.surface_get_arrays(0)
	var verts: PackedVector3Array = src[Mesh.ARRAY_VERTEX]
	var bones: PackedInt32Array = src[Mesh.ARRAY_BONES]
	var weights: PackedFloat32Array = src[Mesh.ARRAY_WEIGHTS]
	var baked := rig.parts[0].surface_get_arrays(0)
	var c0: PackedFloat32Array = baked[Mesh.ARRAY_CUSTOM0]
	var c1: PackedFloat32Array = baked[Mesh.ARRAY_CUSTOM1]
	var frames := rig.resolve_frames(clip, phase)
	var worst := 0.0
	for v in verts.size():
		var want := Vector3.ZERO
		var got := Vector3.ZERO
		for k in 4:
			var w := weights[v * 4 + k]
			if w > 0.0:
				var bind := bones[v * 4 + k]
				var m := skel.get_bone_global_pose(body.skin.get_bind_bone(bind)) * body.skin.get_bind_pose(bind)
				want += w * (m * verts[v])
			var bw := c1[v * 4 + k]
			if bw > 0.0:
				var slot := int(c0[v * 4 + k])
				# Same maths as the shader: a linear mix of the two frames' rows.
				var m := MobRig.mix(rig.get_slot_transform(slot, frames[0]), rig.get_slot_transform(slot, frames[1]), frames[2])
				got += bw * (m * verts[v])
		worst = maxf(worst, want.distance_to(got))
	return worst


func _test_bake_matches_skeleton() -> void:
	var body := MobMannequin.build()
	root.add_child(body)
	await process_frame
	var rig := MobBaker.bake(body)
	check(rig != null, "bake returns a rig")
	check(rig.clips.size() == 4, "four clips baked, got %d" % rig.clips.size())
	check(rig.slot_count == 11, "eleven slots, got %d" % rig.slot_count)
	check(rig.bone_image.get_format() == Image.FORMAT_RGBAH, "half-float texture by default")
	check(rig.bone_image.get_width() == 22, "two texels per slot")
	check(rig.aabb.size.y > 1.5 and rig.aabb.size.y < 3.5, "sane bounds %s" % rig.aabb)
	var skel: Skeleton3D = body.get_node("Skeleton3D")
	_pose(body, &"run", 0.2)
	check(skel.get_bone_global_pose(skel.find_bone("leg_l")).basis.get_rotation_quaternion().x > 0.2, "the reference pose really moves")
	for ci in rig.clips.size():
		var clip: Dictionary = rig.clips[ci]
		# On baked frames the only error is half-float rounding.
		for f in [0, clip.frames / 3, clip.frames - 1]:
			_pose(body, clip.name, f / clip.fps)
			near(_skin_error(body, rig, ci, f), 0.0, 0.002, "%s frame %d on-frame error" % [clip.name, f])
		# Between frames the bake interpolates; allow a few millimetres.
		var phase: float = clip.frames * 0.37 + 0.5
		_pose(body, clip.name, phase / clip.fps)
		near(_skin_error(body, rig, ci, phase), 0.0, 0.01, "%s between-frame error" % clip.name)
	# A looping clip wraps from its last frame back to its first.
	var walk := rig.find_clip(&"walk")
	var n: int = rig.clips[walk].frames
	_pose(body, &"walk", (n - 0.5) / rig.clips[walk].fps)
	near(_skin_error(body, rig, walk, n - 0.5), 0.0, 0.01, "walk wrap error")
	var full := MobBaker.bake(body, {"float32": true, "clips": PackedStringArray(["walk"])})
	check(full.clips.size() == 1 and full.bone_image.get_format() == Image.FORMAT_RGBAF, "clip filter and float32 option")
	check(rig.texels_per_slot == 2 and rig.bake_error < 0.002, "uniform rig bakes as quaternions (error %f)" % rig.bake_error)

	# A stretched bone cannot be a quaternion: the baker switches to 3x4 rows.
	var stretchy := MobMannequin.build()
	root.add_child(stretchy)
	await process_frame
	var sp: AnimationPlayer = stretchy.get_node("AnimationPlayer")
	var swalk := sp.get_animation(&"walk")
	var tr := swalk.add_track(Animation.TYPE_SCALE_3D)
	swalk.track_set_path(tr, NodePath("Skeleton3D:spine"))
	swalk.scale_track_insert_key(tr, 0.0, Vector3(1.5, 1.0, 0.7))
	swalk.scale_track_insert_key(tr, 1.0, Vector3(1.5, 1.0, 0.7))
	var srig := MobBaker.bake(stretchy)
	check(srig != null and srig.texels_per_slot == 3, "non-uniform scale picks affine encoding")
	check(srig.bone_image.get_width() == 33, "three texels per slot")
	var swi := srig.find_clip(&"walk")
	_pose(stretchy, &"walk", 10 / 30.0)
	near(_skin_error(stretchy, srig, swi, 10), 0.0, 0.003, "affine on-frame error")
	var crowd := MobCrowd.new()
	crowd.rig = srig
	root.add_child(crowd)
	var sid := crowd.add_member(Transform3D.IDENTITY, &"walk", 10 / 30.0)
	var sskel: Skeleton3D = stretchy.get_node("Skeleton3D")
	near(crowd.get_bone_pose(sid, "head").origin.distance_to(sskel.get_bone_global_pose(sskel.find_bone("head")).origin), 0.0, 0.004, "affine bone pose")
	crowd.queue_free()
	# Forcing quaternions on that rig trips the bake-time gate.
	check(MobBaker.bake(stretchy, {"encoding": "quat"}) == null, "verification gate rejects a bad encoding")
	stretchy.queue_free()

	# Baking outside the tree gives the same texture as inside it.
	var loose := MobMannequin.build()
	check(MobBaker.bake(loose).bone_image.get_data() == rig.bone_image.get_data(), "bake does not depend on the scene tree")
	loose.free()
	body.queue_free()


func _test_resolve_frames() -> void:
	var rig := MobRig.new()
	rig.clips = [
		{"name": "loop", "start": 10, "frames": 4, "fps": 30.0, "loop": true, "length": 4 / 30.0},
		{"name": "once", "start": 14, "frames": 5, "fps": 30.0, "loop": false, "length": 4 / 30.0},
	]
	check(rig.resolve_frames(0, 0.0) == [10, 11, 0.0], "loop start")
	check(rig.resolve_frames(0, 3.5) == [13, 14, 0.5], "loop reads its guard row")
	check(rig.resolve_frames(0, 9.0) == [11, 12, 0.0], "loop phase beyond one cycle")
	check(rig.resolve_frames(0, -1.0) == [13, 14, 0.0], "loop negative phase")
	check(rig.resolve_frames(1, 4.0) == [18, 19, 0.0], "one-shot holds last frame")
	check(rig.resolve_frames(1, 99.0) == [18, 19, 0.0], "one-shot clamps")
	near(rig.get_row(0, 5.5), 11.5, 0.0001, "row of a looping clip")
	near(rig.get_row(1, 99.0), 18.0, 0.0001, "row of a finished one-shot")
	check(rig.find_clip(&"once") == 1 and rig.find_clip(&"nope") == -1, "find_clip")


func _make_crowd() -> MobCrowd:
	var src := MobMannequin.build()
	var crowd := MobCrowd.new()
	crowd.rig = MobBaker.bake(src)
	src.free()
	crowd.cell_size = 10.0
	root.add_child(crowd)
	return crowd


func _test_crowd_bookkeeping() -> void:
	var crowd := _make_crowd()
	var ids := []
	for i in 300:
		ids.append(crowd.add_member(Transform3D(Basis(), Vector3(i % 25, 0, i / 25)), &"walk", i * 0.01))
	check(crowd.get_member_count() == 300, "300 members")
	crowd.flush()
	var drawn := 0
	for cell: MobCrowd.Cell in crowd._cells.values():
		drawn += cell.multimeshes[0].visible_instance_count
		check(cell.multimeshes[0].instance_count >= cell.ids.size(), "cell capacity covers members")
		check(cell.multimeshes.size() == 2, "near and far MultiMesh per cell")
	check(drawn == 300, "every member is drawn once, got %d" % drawn)

	# Moving across a cell border moves the instance, not duplicates it.
	crowd.set_member_transform(ids[0], Transform3D(Basis(), Vector3(95, 0, 95)))
	crowd.flush()
	drawn = 0
	for cell: MobCrowd.Cell in crowd._cells.values():
		drawn += cell.multimeshes[0].visible_instance_count
		for i in cell.ids.size():
			check(crowd._index_in_cell[cell.ids[i]] == i, "member index matches its cell slot")
	check(drawn == 300, "still 300 drawn after a cell change")
	check(crowd._cell_of[ids[0]] == Vector3i(9, 9, 0), "member is in the new cell")

	for i in 100:
		crowd.remove_member(ids[i])
	check(crowd.get_member_count() == 200 and not crowd.is_member(ids[5]), "removal")
	var reused := crowd.add_member(Transform3D.IDENTITY, &"idle")
	check(reused < 300, "ids are reused")
	check(crowd.get_member_clip(reused) == &"idle", "reused member starts on its own clip")

	# Variants: a part tagged with a variant draws only for members wearing it.
	crowd.rig.part_variants = PackedInt32Array([1])
	var plain := crowd.add_member(Transform3D(Basis(), Vector3(500, 0, 500)), &"idle", 0.0, Color.WHITE, 0)
	var dressed := crowd.add_member(Transform3D(Basis(), Vector3(500, 0, 500)), &"idle", 0.0, Color.WHITE, 1)
	check(crowd._cells[crowd._cell_of[plain]].multimeshes.is_empty(), "variant 0 does not draw a variant 1 part")
	check(crowd._cells[crowd._cell_of[dressed]].multimeshes.size() == 2, "variant 1 draws its part, near and far")
	check(crowd._cell_of[plain] != crowd._cell_of[dressed] and crowd.get_member_variant(dressed) == 1, "variants bucket apart")
	crowd.rig.part_variants = PackedInt32Array()

	# The instance buffer carries the member index in custom data.
	var cell: MobCrowd.Cell = crowd._cells[crowd._cell_of[reused]]
	var o: int = crowd._index_in_cell[reused] * MobCrowd.STRIDE
	check(int(cell.buffer[o + 16]) + int(cell.buffer[o + 17]) * 1024 == reused, "custom data holds the member id")
	crowd.set_member_hidden(reused, true)
	check(cell.buffer[o] == 0.0 and cell.buffer[o + 5] == 0.0, "hidden member collapses to zero scale")
	await process_frame
	crowd.queue_free()


func _test_crowd_clock() -> void:
	var crowd := _make_crowd()
	var id := crowd.add_member(Transform3D.IDENTITY, &"walk", 0.25)
	near(crowd.get_member_position(id), 0.25, 0.001, "start phase")
	crowd._time += 0.5
	near(crowd.get_member_position(id), 0.75, 0.001, "phase follows the clock")
	crowd.set_member_speed(id, 2.0)
	near(crowd.get_member_position(id), 0.75, 0.001, "speed change keeps the pose")
	crowd._time += 0.1
	near(crowd.get_member_position(id), 0.95, 0.001, "double speed")
	crowd._time += 0.1
	near(crowd.get_member_position(id), 0.15, 0.001, "loop wraps")

	crowd.play(id, &"wave", 0.3)
	check(crowd.get_member_clip(id) == &"wave", "play switches clip")
	near(crowd._fade_now(id), 0.0, 0.001, "crossfade starts at zero")
	crowd._time += 0.15
	near(crowd._fade_now(id), 0.5, 0.001, "crossfade halfway")
	var before_pos := crowd.get_member_position(id)
	var before_fade := crowd._fade_now(id)
	var before_b := crowd._phase_now(id, 1)
	crowd._rebase()
	near(crowd.get_time(), 0.0, 0.0001, "rebase resets the clock")
	near(crowd.get_member_position(id), before_pos, 0.001, "rebase keeps the clip position")
	near(crowd._fade_now(id), before_fade, 0.001, "rebase keeps the crossfade")
	near(fposmod(crowd._phase_now(id, 1), 30.0), fposmod(before_b, 30.0), 0.01, "rebase keeps the fading clip")
	crowd._time += 5.0
	near(crowd.get_member_position(id), 1.2, 0.001, "one-shot clip holds its last frame")

	# The member texture mirrors the state the shader reads.
	var px := crowd._member_image.get_pixel(id * 3, 0)
	check(int(px.r) == crowd.rig.clips[crowd.rig.find_clip(&"wave")].start, "member texture holds the clip start")
	await process_frame
	crowd.queue_free()


func _test_per_member() -> void:
	var src := MobMannequin.build()
	var crowd := MobCrowd.new()
	crowd.rig = MobBaker.bake(src)
	src.free()
	crowd.culling = 1
	crowd.far_distance = 30.0
	crowd.max_distance = 200.0
	crowd.use_native = false
	root.add_child(crowd)
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.make_current()  # at the origin, looking down -Z
	var near_id := crowd.add_member(Transform3D(Basis(), Vector3(0, -1, -10)), &"walk")
	var far_id := crowd.add_member(Transform3D(Basis(), Vector3(0, -1, -60)), &"walk")
	var behind := crowd.add_member(Transform3D(Basis(), Vector3(0, -1, 40)), &"walk")
	var too_far := crowd.add_member(Transform3D(Basis(), Vector3(0, -1, -400)), &"walk")
	crowd.flush()
	check(crowd.bucket_counts == PackedInt32Array([1, 1]), "one near, one far, rest culled: %s" % crowd.bucket_counts)
	var buf := RenderingServer.multimesh_get_buffer(crowd._pm_multimeshes[1].get_rid())
	near(buf[11], -60.0, 0.001, "far bucket holds the far member")
	check(int(buf[16]) == far_id, "custom data holds the member id")
	check(crowd._pm_multimeshes[0].instance_count == 64, "capacity is allocated once")

	# Bulk move: bring the member behind the camera into view.
	var packed := PackedFloat32Array([1, 0, 0, 2.0, 0, 1, 0, -1.0, 0, 0, 1, -12.0])
	crowd.set_member_transforms(PackedInt32Array([behind]), packed)
	near(crowd.get_member_transform(behind).origin.z, -12.0, 0.001, "bulk transform lands")
	crowd.set_member_hidden(near_id, true)
	crowd.flush()
	check(crowd.bucket_counts == PackedInt32Array([1, 1]), "moved member drawn, hidden member skipped: %s" % crowd.bucket_counts)
	crowd.remove_member(far_id)
	crowd.remove_member(too_far)
	crowd.flush()
	check(crowd.bucket_counts == PackedInt32Array([1, 0]), "removed members leave their buckets")

	# Growth keeps what was there and still never resizes per frame.
	for i in 100:
		crowd.add_member(Transform3D(Basis(), Vector3(i * 0.1 - 5.0, -1, -15)), &"idle")
	crowd.flush()
	check(crowd._pm_multimeshes[0].instance_count == 128, "capacity doubles when needed")
	check(crowd.bucket_counts[0] == 101, "all new members drawn, got %d" % crowd.bucket_counts[0])
	near(crowd.get_member_transform(behind).origin.z, -12.0, 0.001, "growth keeps transforms")
	cam.queue_free()
	await process_frame
	crowd.queue_free()


## The native core and the GDScript packer must agree to the float.
func _test_native_matches_script() -> void:
	if not ClassDB.class_exists(&"MobCore"):
		print("native core not present: skipping its equivalence test")
		return
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var n := 3000
	var packers: Array = [MobPacker.new(), ClassDB.instantiate(&"MobCore")]
	var meshes := []
	var alive := PackedByteArray()
	var skip := PackedByteArray()
	alive.resize(n)
	skip.resize(n)
	for p in packers:
		p.resize(n)
		p.configure(3, 40.0, 150.0, 1.5, 0.9)
		var rids := []
		for b in 6:
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.use_colors = true
			mm.use_custom_data = true
			mm.instance_count = n
			meshes.append(mm)
			rids.append(mm.get_rid())
			p.set_bucket(b, [mm.get_rid()])
		p.set_meta(&"rids", rids)
	var ids := PackedInt32Array()
	var packed := PackedFloat32Array()
	for id in n:
		var xf := Transform3D(Basis(Vector3.UP, rng.randf() * TAU).scaled(Vector3.ONE * rng.randf_range(0.8, 1.2)),
				Vector3(rng.randf_range(-200, 200), rng.randf_range(-5, 5), rng.randf_range(-200, 200)))
		var col := Color(rng.randf(), rng.randf(), rng.randf(), 1.0)
		alive[id] = 1 if rng.randf() > 0.1 else 0
		skip[id] = 1 if rng.randf() > 0.9 else 0
		for p in packers:
			p.set_transform(id, xf)
			p.set_color(id, col)
			p.set_variant(id, id % 4 - 0)  # 3 is out of range on purpose
			p.set_drawn(id, alive[id] == 1 and skip[id] == 0)
		if id % 5 == 0:
			ids.append(id)
			for k in 12:
				packed.append(rng.randf_range(-100, 100) if k % 4 == 3 else float(k % 5 == 0))
	for p in packers:
		p.set_transforms(ids, packed)
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.look_at_from_position(Vector3(10, 3, 20), Vector3(0, 0, -30))
	var planes := PackedFloat32Array()
	for plane: Plane in cam.get_frustum():
		planes.append_array([plane.normal.x, plane.normal.y, plane.normal.z, plane.d])
	var a: PackedInt32Array = packers[0].pack(planes, cam.position)
	var b: PackedInt32Array = packers[1].pack(planes, cam.position)
	cam.queue_free()
	var total := 0
	for c in a:
		total += c
	check(a == b, "native and script bucket counts agree: %s vs %s" % [a, b])
	check(total > 50 and total < n and a[1] > 0 and a[4] > 0, "the scene exercises culling and tiers: %s" % a)
	var same := true
	for bucket in 6:
		var ba := RenderingServer.multimesh_get_buffer(packers[0].get_meta(&"rids")[bucket])
		var bb := RenderingServer.multimesh_get_buffer(packers[1].get_meta(&"rids")[bucket])
		for i in a[bucket] * 20:
			if ba[i] != bb[i] and i % 20 < 18:
				same = false
	check(same, "native and script buffers are identical")
	check(packers[0].get_bounds().is_equal_approx(packers[1].get_bounds()), "bounds agree")
	check(packers[0].get_transform(ids[3]).is_equal_approx(packers[1].get_transform(ids[3])), "transforms agree")
	check(packers[0].nearest(Vector3(1, 0, 2), 60.0, 12, alive, skip) == packers[1].nearest(Vector3(1, 0, 2), 60.0, 12, alive, skip), "nearest agrees")


func _test_far_parts() -> void:
	var src := MobMannequin.build(4)
	var rig := MobBaker.bake(src)
	src.free()
	var report := MobBaker.make_far_parts(rig, 0.3)
	check(rig.far_parts.size() == 1, "one far part per part")
	check(absi(report[0][1] - int(report[0][0] * 0.3)) <= 2, "far part hits the ratio asked for: %s" % [report[0]])
	for want in [820, 200]:
		var exact := []
		MobBaker.simplify_parts(rig, 1.0, exact, want)
		check(absi(exact[0][1] - want) <= 2, "simplifier hits %d triangles, got %d" % [want, exact[0][1]])
	check(report[0][1] < report[0][0] * 0.5 and report[0][1] >= 12, "far part is much lighter: %s" % [report[0]])
	var arrays := rig.far_parts[0].surface_get_arrays(0)
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var c0: PackedFloat32Array = arrays[Mesh.ARRAY_CUSTOM0]
	var c1: PackedFloat32Array = arrays[Mesh.ARRAY_CUSTOM1]
	check(c0.size() == verts.size() * 4 and c1.size() == verts.size() * 4, "far part keeps bone indices and weights")
	var ok := true
	for v in verts.size():
		var total := c1[v * 4] + c1[v * 4 + 1] + c1[v * 4 + 2] + c1[v * 4 + 3]
		if absf(total - 1.0) > 0.001 or c0[v * 4] >= rig.slot_count:
			ok = false
	check(ok, "far part weights are still normalised")
	var full_box := AABB(rig.parts[0].surface_get_arrays(0)[Mesh.ARRAY_VERTEX][0], Vector3.ZERO)
	for v in rig.parts[0].surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
		full_box = full_box.expand(v)
	var far_box := AABB(verts[0], Vector3.ZERO)
	for v in verts:
		far_box = far_box.expand(v)
	check(far_box.size.distance_to(full_box.size) < 0.05, "far part keeps the character's shape")
	check(rig.far_parts[0].surface_get_material(0) != null, "far part keeps its material")


func _test_bone_pose() -> void:
	var crowd := _make_crowd()
	var src := MobMannequin.build()
	root.add_child(src)
	await process_frame
	var skel: Skeleton3D = src.get_node("Skeleton3D")
	var id := crowd.add_member(Transform3D.IDENTITY, &"run", 0.2)
	_pose(src, &"run", 0.2)
	for bone in ["head", "forearm_r", "shin_l"]:
		var want := skel.get_bone_global_pose(skel.find_bone(bone))
		var got := crowd.get_bone_pose(id, bone)
		near(got.origin.distance_to(want.origin), 0.0, 0.004, "%s joint position" % bone)
		near(got.basis.get_rotation_quaternion().angle_to(want.basis.get_rotation_quaternion()), 0.0, 0.01, "%s joint rotation" % bone)
	src.queue_free()
	await process_frame
	crowd.queue_free()


func _test_heroes() -> void:
	var crowd := _make_crowd()
	var packed := PackedScene.new()
	var hero_src := MobMannequin.build()
	for n in hero_src.find_children("*", "", true, false):
		n.owner = hero_src
	packed.pack(hero_src)
	hero_src.free()
	crowd.hero_scene = packed
	crowd.hero_count = 2
	crowd.hero_distance = 5.0
	crowd.hero_interval = 1
	crowd.time_scale = 0.0
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.make_current()
	var near_a := crowd.add_member(Transform3D(Basis(), Vector3(1, 0, 0)), &"walk", 0.4)
	var near_b := crowd.add_member(Transform3D(Basis(), Vector3(2, 0, 0)), &"run", 0.1)
	var near_c := crowd.add_member(Transform3D(Basis(), Vector3(3, 0, 0)), &"idle")
	var far := crowd.add_member(Transform3D(Basis(), Vector3(40, 0, 0)), &"idle")
	await process_frame
	await process_frame
	check(crowd.get_hero(near_a) != null and crowd.get_hero(near_b) != null, "the two nearest are promoted")
	check(crowd.get_hero(near_c) == null and crowd.get_hero(far) == null, "the cap and the distance hold")
	check(crowd._hidden[near_a] == 1 and crowd._hidden[near_c] == 0, "promoted members leave the crowd mesh")
	var hero := crowd.get_hero(near_a)
	var player: AnimationPlayer = hero.get_node("AnimationPlayer")
	check(player.current_animation == "walk", "hero plays the member's clip")
	# The hero has been playing for the frames since it was promoted.
	check(player.current_animation_position >= 0.399 and player.current_animation_position < 0.6, "hero starts at the member's phase (%f)" % player.current_animation_position)

	# Demotion carries the real skeleton's phase back to the baked member.
	player.seek(0.7, true)
	cam.position = Vector3(100, 0, 0)
	await process_frame
	await process_frame
	check(crowd.get_hero(near_a) == null and crowd._hidden[near_a] == 0, "demoted when the camera leaves")
	near(crowd.get_member_position(near_a), 0.7, 0.02, "member resumes at the hero's phase")
	check(crowd._hero_pool.size() == 2, "heroes go back to the pool")
	cam.queue_free()
	await process_frame
	crowd.queue_free()


## A character dressed from parts: body plus one option per slot.
func _test_equipment() -> void:
	var src := MobMannequin.build()
	var skel: Skeleton3D = src.get_node("Skeleton3D")
	var body: MeshInstance3D = skel.get_node("Body")
	for part_name in ["CapA", "HelmetB", "Vest", "Coat", "CoatBelt"]:
		var part := MeshInstance3D.new()
		part.name = part_name
		part.mesh = body.mesh
		part.skin = body.skin
		skel.add_child(part)
		part.skeleton = NodePath("..")
	var equipment := {"head": ["CapA", "HelmetB"], "torso": ["Vest", ["Coat", "CoatBelt"]]}
	var rig := MobBaker.bake(src, {"equipment": equipment})
	var names := []
	for part in rig.parts:
		names.append(part.resource_name)
	check(names == ["Body", "CapA", "HelmetB", "Vest", "torso_1"], "one mesh for the body and one per item: %s" % [names])
	check(Array(rig.equip_slots) == ["head", "torso"] and Array(rig.part_equip) == [-1, 0, 1, 1024, 1025], "slots and options are recorded: %s" % [rig.part_equip])
	check(rig.get_group_count() == 5 and rig.get_equip_group(1, 1) == 4 and rig.get_equip_group(0, 2) == -1, "five draw groups")
	check(rig.get_equip_option_count(0) == 2 and rig.find_equip_slot(&"torso") == 1, "slots can be asked about")
	check(MobBaker.bake(src, {"equipment": {"head": ["Nope"]}}) == null, "an unknown mesh name fails the bake")
	check(MobBaker.bake(src, {"equipment": equipment, "variants": {"CapA": 0}}) == null, "equipment and variants do not mix")
	MobBaker.make_far_parts(rig, 0.5)
	check(rig.far_parts.size() == 5, "far parts line up with the parts")

	for mode in [0, 1, 2]:
		if mode == 2 and not ClassDB.class_exists(&"MobCore"):
			continue
		var label: String = ["cells", "per member", "native core"][mode]
		var crowd := MobCrowd.new()
		crowd.rig = rig
		crowd.culling = 0 if mode == 0 else 1
		crowd.use_native = mode == 2
		crowd.far_distance = 0.0
		root.add_child(crowd)
		# Members worn per mesh name, summed over everything the crowd draws.
		var worn := func() -> Dictionary:
			crowd.flush()
			var out := {}
			if mode == 0:
				for cell in crowd._cells.values():
					for mm: MultiMesh in cell.multimeshes:
						out[mm.mesh.resource_name] = out.get(mm.mesh.resource_name, 0) + cell.ids.size()
			else:
				for g in rig.get_group_count():
					for i in rig.parts.size():
						if rig.get_part_group(i) == g:
							out[rig.parts[i].resource_name] = crowd.bucket_counts[g * 2]
			return out
		var a := crowd.add_member(Transform3D.IDENTITY, &"walk")
		var b := crowd.add_member(Transform3D(Basis(), Vector3(1, 0, 0)), &"walk")
		var c := crowd.add_member(Transform3D(Basis(), Vector3(2, 0, 0)), &"walk")
		crowd.set_member_equipment(b, &"head", 1)
		crowd.set_member_look(c, PackedInt32Array([0, -1]))
		var got: Dictionary = worn.call()
		check(got.get("Body", 0) == 3 and got.get("CapA", 0) == 2 and got.get("HelmetB", 0) == 1 and got.get("Vest", 0) == 2 and got.get("torso_1", 0) == 0,
				"%s: each item is drawn for its wearers only: %s" % [label, got])
		check(crowd.get_member_equipment(b, &"head") == 1 and crowd.get_member_equipment(c, 1) == -1, "%s: equipment can be read back" % label)
		crowd.set_member_equipment(a, &"torso", 1)
		crowd.set_member_transform(b, Transform3D(Basis(), Vector3(500, 0, 500)))
		got = worn.call()
		check(got.get("Body", 0) == 3 and got.get("HelmetB", 0) == 1 and got.get("Vest", 0) == 1 and got.get("torso_1", 0) == 1,
				"%s: changing an item and moving keeps the counts right: %s" % [label, got])
		crowd.set_member_hidden(a, true)
		crowd.set_member_color(b, Color.RED)
		crowd.remove_member(b)
		crowd.set_member_hidden(a, false)
		got = worn.call()
		check(got.get("Body", 0) == 2 and got.get("HelmetB", 0) == 0 and got.get("CapA", 0) == 2 and got.get("torso_1", 0) == 1,
				"%s: a removed member leaves every item: %s" % [label, got])
		var again := crowd.add_member(Transform3D.IDENTITY, &"idle")
		check(crowd.get_member_equipment(again, 0) == 0 and crowd.get_member_equipment(again, 1) == 0, "%s: a reused id starts in the first options" % label)
		crowd.free()

	for case in [[-1, 0, "Body"], [0, 1, "HelmetB"], [1, 1, "torso_1"]]:
		var batch := MobBatch.new()
		batch.rig = rig
		batch.equip_slot = case[0]
		batch.equip_option = case[1]
		batch.capacity = 4
		root.add_child(batch)
		var drawn := []
		for child in batch.get_children():
			drawn.append((child as MultiMeshInstance3D).multimesh.mesh.resource_name)
		check(drawn == [case[2]], "a batch draws one item: %s" % [drawn])
		batch.free()
	src.free()


## The C++ collapse loop is a port of the GDScript one: same mesh out.
func _test_native_simplifier() -> void:
	if not ClassDB.class_exists(&"MobCore"):
		print("native core not loaded: skipping its simplifier check")
		return
	for file in ["Fox.glb", "CesiumMan.glb"]:
		var doc := GLTFDocument.new()
		var state := GLTFState.new()
		doc.append_from_file(ProjectSettings.globalize_path("res://tests/assets/" + file), state)
		var scene: Node3D = doc.generate_scene(state)
		var rig := MobBaker.bake(scene)
		var made := []
		for native in [true, false]:
			MobBaker.use_native = native
			made.append(MobBaker.simplify_parts(rig, 0.3))
		MobBaker.use_native = true
		var same: bool = made[0].size() == made[1].size()
		var tris := 0
		for i in made[0].size():
			for surf in made[0][i].get_surface_count():
				var a: Array = made[0][i].surface_get_arrays(surf)
				var b: Array = made[1][i].surface_get_arrays(surf)
				tris += a[Mesh.ARRAY_INDEX].size() / 3
				for k in [Mesh.ARRAY_VERTEX, Mesh.ARRAY_INDEX, Mesh.ARRAY_TEX_UV, Mesh.ARRAY_CUSTOM0]:
					if a[k] != b[k]:
						same = false
		check(same and tris > 0, "%s: the native simplifier makes the same mesh as the script one (%d triangles)" % [file, tris])
		scene.free()


## Local bone poses of the mannequin for a clip at a time, read from the
## engine's own player.
func _locals(body: Node3D, clip: StringName, t: float) -> Array[Transform3D]:
	var skel: Skeleton3D = body.get_node("Skeleton3D")
	_pose(body, clip, t)
	var out: Array[Transform3D] = []
	for b in skel.get_bone_count():
		out.append(skel.get_bone_pose(b))
	return out


## Model-space joint transforms of a layered pose done the way an engine
## does it: masked bones take their local pose from [param over].
func _layered(skel: Skeleton3D, base: Array[Transform3D], over: Array[Transform3D], root_bone: String) -> Array[Transform3D]:
	var top := skel.find_bone(root_bone)
	var out: Array[Transform3D] = []
	for b in skel.get_bone_count():
		var masked := false
		var at := b
		while at >= 0:
			if at == top:
				masked = true
			at = skel.get_bone_parent(at)
		var local := over[b] if masked else base[b]
		var parent := skel.get_bone_parent(b)
		out.append(out[parent] * local if parent >= 0 else local)
	return out


func _test_overlay() -> void:
	var body := MobMannequin.build()
	root.add_child(body)
	await process_frame
	var skel: Skeleton3D = body.get_node("Skeleton3D")
	check(MobBaker.bake(body, {"masks": {"upper": ["no_such_bone"]}}) == null, "a mask naming a missing bone fails the bake")
	var rig := MobBaker.bake(body, {"masks": {"upper": ["spine"], "soft": {"spine": 0.5, "arm_r": 1.0}}})
	check(rig.masks.size() == 2 and rig.find_mask(&"upper") == 0 and rig.find_mask(&"soft") == 1, "masks are baked")
	var spine := rig.find_slot("spine")
	var hips := rig.find_slot("hips")
	var hand := rig.find_slot("forearm_r")
	check(rig.masks[0].weights[spine] == 1.0 and rig.masks[0].weights[hips] == 0.0 and rig.masks[0].pivots[hand] == hips, "the mask covers the spine and below and hangs from the hips")
	check(rig.masks[1].weights[spine] == 0.5 and rig.masks[1].weights[hand] == 1.0 and rig.masks[1].weights[rig.find_slot("head")] == 0.5, "a feathered mask takes the nearest named bone's weight")
	check(rig.get_mask_texture().get_width() == rig.slot_count and rig.get_mask_texture().get_height() == 2, "the mask texture has a row per mask")

	var crowd := MobCrowd.new()
	crowd.rig = rig
	crowd.time_scale = 0.0
	root.add_child(crowd)
	var id := crowd.add_member(Transform3D.IDENTITY, &"walk", 0.2)
	crowd.play_overlay(id, &"wave", &"upper", 0.0, 1.0, 0.5)
	check(crowd.get_member_overlay(id) == &"wave", "the overlay can be read back")
	var want := _layered(skel, _locals(body, &"walk", 0.2), _locals(body, &"wave", 0.5), "spine")
	var plain := _layered(skel, _locals(body, &"walk", 0.2), _locals(body, &"walk", 0.2), "spine")
	var worst := 0.0
	var moved := 0.0
	for b in skel.get_bone_count():
		var slot := rig.find_slot(skel.get_bone_name(b))
		var got := crowd.get_bone_pose(id, skel.get_bone_name(b))
		worst = maxf(worst, got.origin.distance_to(want[b].origin))
		worst = maxf(worst, (got.basis * Vector3(0.3, 0.2, 0.1)).distance_to(want[b].basis * Vector3(0.3, 0.2, 0.1)))
		var skin := crowd.get_skin_transform(id, slot) * Vector3(0.2, 1.0, 0.1)
		worst = maxf(worst, skin.distance_to(want[b] * rig.slot_rests[slot].affine_inverse() * Vector3(0.2, 1.0, 0.1)))
		moved = maxf(moved, want[b].origin.distance_to(plain[b].origin))
	near(worst, 0.0, 0.003, "the upper body waves while the legs walk, as an engine would layer it")
	check(moved > 0.2, "the layered pose really differs from the plain walk (%f m)" % moved)

	# Changing the main clip or rebasing the clock does not jump the overlay.
	var before := crowd._overlay_phase(id)
	crowd._time += 0.1
	crowd.play(id, &"run", 0.0, 1.0, 0.3)
	near(crowd._overlay_phase(id), before + 0.1 * 30.0, 0.001, "a new main clip leaves the overlay where it was")
	crowd.set_member_speed(id, 2.0)
	near(crowd._overlay_phase(id), before + 0.1 * 30.0, 0.001, "a speed change leaves the overlay where it was")
	var skin_before := crowd.get_skin_transform(id, hand) * Vector3.ONE
	crowd._rebase()
	near((crowd.get_skin_transform(id, hand) * Vector3.ONE).distance_to(skin_before), 0.0, 0.0001, "rebasing the clock does not move the overlay")

	# Fades: half way in is between the two, stopping returns to the main clip.
	var other := crowd.add_member(Transform3D.IDENTITY, &"walk", 0.2)
	crowd.set_member_speed(other, 0.0)  # hold the main pose still under the fades
	var base_at := crowd.get_skin_transform(other, hand) * Vector3.ONE
	crowd.play_overlay(other, &"wave", &"upper", 1.0, 0.0, 0.5)
	near((crowd.get_skin_transform(other, hand) * Vector3.ONE).distance_to(base_at), 0.0, 0.0001, "an overlay starts from the main pose")
	crowd._time += 0.5
	var half := crowd.get_skin_transform(other, hand) * Vector3.ONE
	crowd._time += 0.5
	var full := crowd.get_skin_transform(other, hand) * Vector3.ONE
	near(half.distance_to((base_at + full) * 0.5), 0.0, 0.002, "half way through the fade is half way between")
	crowd.stop_overlay(other, 0.4)
	near((crowd.get_skin_transform(other, hand) * Vector3.ONE).distance_to(full), 0.0, 0.0001, "stopping starts from the full overlay")
	crowd._time += 0.2
	crowd.play_overlay(other, &"wave", &"upper", 0.4, 0.0, 0.5)
	near((crowd.get_skin_transform(other, hand) * Vector3.ONE).distance_to((base_at + full) * 0.5), 0.0, 0.002, "playing again mid fade-out turns round in place")
	crowd.stop_overlay(other, 0.4)
	crowd._time += 0.5
	near((crowd.get_skin_transform(other, hand) * Vector3.ONE).distance_to(base_at), 0.0, 0.0001, "a stopped overlay ends on the main pose")
	check(crowd.get_member_overlay(other) == &"", "and reads back as none")
	crowd.free()
	body.queue_free()


func _test_materials() -> void:
	var tex := ImageTexture.create_from_image(Image.create(4, 4, false, Image.FORMAT_RGBA8))
	var plain := StandardMaterial3D.new()
	plain.albedo_texture = tex
	plain.roughness = 0.4
	var cheap := MobBaker.make_material(plain)
	check(cheap.shader.resource_path.ends_with("gdmob_standard.gdshader"), "a plain material gets the cheap shader")
	var rich := StandardMaterial3D.new()
	rich.albedo_texture = tex
	rich.normal_enabled = true
	rich.normal_texture = tex
	rich.normal_scale = 0.7
	rich.roughness_texture = tex
	rich.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
	rich.metallic = 1.0
	rich.metallic_texture = tex
	rich.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_BLUE
	rich.ao_enabled = true
	rich.ao_texture = tex
	rich.emission_enabled = true
	rich.emission = Color(1, 0.5, 0)
	rich.emission_energy_multiplier = 2.0
	var kept := MobBaker.make_material(rich)
	check(kept.shader.resource_path.ends_with("gdmob_standard_maps.gdshader"), "a material with maps gets the shader that keeps them")
	check(kept.get_shader_parameter(&"normal_texture") == tex and is_equal_approx(kept.get_shader_parameter(&"normal_scale"), 0.7), "normal map kept")
	check(kept.get_shader_parameter(&"roughness_texture") == tex and kept.get_shader_parameter(&"roughness_channel") == Vector4(0, 1, 0, 0), "roughness map and channel kept")
	check(kept.get_shader_parameter(&"metallic_texture") == tex and kept.get_shader_parameter(&"metallic_channel") == Vector4(0, 0, 1, 0), "metallic map and channel kept")
	check(kept.get_shader_parameter(&"ao_texture") == tex, "occlusion map kept")
	check(kept.get_shader_parameter(&"emission") == Color(1, 0.5, 0) and is_equal_approx(kept.get_shader_parameter(&"emission_energy"), 2.0), "emission kept")
	var orm := ORMMaterial3D.new()
	orm.orm_texture = tex
	var packed := MobBaker.make_material(orm)
	check(packed.get_shader_parameter(&"roughness_channel") == Vector4(0, 1, 0, 0) and packed.get_shader_parameter(&"metallic_channel") == Vector4(0, 0, 1, 0), "an ORM material reads green and blue of its one map")
	# Every tier and mode keeps the maps variant.
	var body := MobMannequin.build()
	body.get_node("Skeleton3D/Body").set_surface_override_material(0, rich)
	var rig := MobBaker.bake(body)
	for far in [false, true]:
		for direct in [false, true]:
			var path: String = (rig.instance_mesh(rig.parts[0], far, direct).surface_get_material(0) as ShaderMaterial).shader.resource_path
			var want := "gdmob_%s_maps%s.gdshader" % ["direct" if direct else "standard", "_far" if far else ""]
			check(path.ends_with(want), "maps survive on %s (got %s)" % [want, path.get_file()])
	body.free()


func _test_budget() -> void:
	var budget := MobBudget.new()
	budget.budget_ms = 0.0
	budget.rescore_per_frame = 1000
	root.add_child(budget)
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.make_current()
	cam.rotation.y = PI  # look down +Z
	var players: Array[AnimationPlayer] = []
	var bodies := []
	for z in [3.0, 20.0, 40.0, 80.0, 300.0, -40.0]:
		var body := MobMannequin.build()
		body.position = Vector3(0, 0, z)
		root.add_child(body)
		var p: AnimationPlayer = body.get_node("AnimationPlayer")
		p.play(&"walk")
		budget.register(p, body, body.get_node("Skeleton3D"))
		players.append(p)
		bodies.append(body)
	check(players[0].callback_mode_process == AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL, "budget owns the clock")
	var starts := []
	for p in players:
		starts.append(p.current_animation_position)
	var elapsed := 0.0
	for i in 64:
		await process_frame
		elapsed += root.get_process_delta_time() if false else budget.get_process_delta_time()
	check(budget.get_interval(players[0]) == 1, "close character updates every frame")
	check(budget.get_interval(players[1]) == 2, "second tier, got %d" % budget.get_interval(players[1]))
	check(budget.get_interval(players[2]) == 4, "third tier")
	check(budget.get_interval(players[3]) == 8, "fourth tier")
	check(budget.get_interval(players[4]) == 16, "beyond the last tier")
	check(budget.get_interval(players[5]) == 16, "behind the camera is slowed, got %d" % budget.get_interval(players[5]))
	# No time is lost: each player advanced by the elapsed time, give or take
	# the frames still pending for it.
	for i in players.size():
		var moved := fposmod(players[i].current_animation_position - starts[i] + 64.0, 1.0)
		var lag := fposmod(elapsed - moved + 0.5, 1.0) - 0.5
		check(lag > -0.02 and lag < 0.4, "player %d keeps real time (lag %f)" % [i, lag])

	# A glance away costs nothing; staying away does.
	var glance := MobMannequin.build()
	glance.position = Vector3(0, 0, -40)
	root.add_child(glance)
	var glance_player: AnimationPlayer = glance.get_node("AnimationPlayer")
	budget.register(glance_player, glance)
	for i in 5:
		await process_frame
	check(budget.get_interval(glance_player) == 4, "just out of view keeps its rate for a moment, got %d" % budget.get_interval(glance_player))
	for i in 20:
		await process_frame
	check(budget.get_interval(glance_player) == 16, "out of view for a while is slowed, got %d" % budget.get_interval(glance_player))

	# The whole body counts, not one point: a character whose middle is just
	# past the edge of the view is still on screen.
	var edge_x := 40.0 * tan(deg_to_rad(cam.fov) * 0.5) * (float(root.size.x) / root.size.y)
	glance.position = Vector3(-(edge_x + 0.6), 0, 40)
	check(not cam.is_position_in_frustum(glance.position + Vector3.UP), "the edge test body's middle is off screen")
	for i in 20:
		await process_frame
	check(budget.get_interval(glance_player) == 4, "a body half on screen is on screen, got %d" % budget.get_interval(glance_player))
	glance.position = Vector3(-(edge_x + 3.0), 0, 40)
	for i in 20:
		await process_frame
	check(budget.get_interval(glance_player) == 16, "a body wholly past the edge is not, got %d" % budget.get_interval(glance_player))

	# No flipping on a tier line: slower only once clearly past it.
	glance.position = Vector3(0, 0, 24)
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 2, "inside the second tier")
	glance.position = Vector3(0, 0, 26)
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 2, "just past the limit keeps the faster rate, got %d" % budget.get_interval(glance_player))
	glance.position = Vector3(0, 0, 29)
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 4, "clearly past it drops a tier, got %d" % budget.get_interval(glance_player))
	glance.position = Vector3(0, 0, 24.5)
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 2, "back inside comes back at once")

	# Zoom: a scoped camera makes a far target count as near.
	glance.position = Vector3(0, 0, 300)
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 16, "300 m away, unscoped, is the slowest tier")
	var old_fov := cam.fov
	cam.fov = 7.5  # about 12x
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 4, "zoomed in on it, it updates like a body 25 m away, got %d" % budget.get_interval(glance_player))
	budget.reference_fov = 0.0
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 16, "reference_fov 0 goes back to plain distance")
	budget.reference_fov = 75.0
	cam.fov = old_fov
	# A scope drawn by its own camera in a SubViewport.
	var scope_view := SubViewport.new()
	scope_view.size = Vector2i(64, 64)
	root.add_child(scope_view)
	var scope := Camera3D.new()
	scope.fov = 3.0
	scope_view.add_child(scope)
	scope.global_position = Vector3(0, 1.0, 0)
	scope.rotation.y = PI
	budget.add_camera(scope)
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 1, "seen through a scope camera it runs every frame, got %d" % budget.get_interval(glance_player))
	scope.rotation.y = 0.0
	await process_frame
	await process_frame
	check(budget.get_interval(glance_player) == 16, "a scope pointed elsewhere earns it nothing, got %d" % budget.get_interval(glance_player))
	budget.remove_camera(scope)
	scope_view.queue_free()
	budget.unregister(glance_player)
	glance.queue_free()

	budget.set_forced_interval(players[4], 1)
	check(budget.get_interval(players[4]) == 1, "forced interval")
	budget.set_significance(players[3], 0.1)
	await process_frame
	await process_frame
	check(budget.get_interval(players[3]) == 1, "significance pulls a character closer, got %d" % budget.get_interval(players[3]))

	# Under a tiny budget, pressure rises and far characters slow down.
	budget.budget_ms = 0.000001
	for i in 40:
		await process_frame
	check(budget.pressure > 1.5, "pressure rises over budget (%f)" % budget.pressure)
	check(budget.get_interval(players[0]) == 1, "protected distance survives pressure")
	check(budget.get_interval(players[1]) > 2, "pressure slows the second tier")

	budget.unregister(players[0])
	check(players[0].callback_mode_process != AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL, "unregister restores the clock")
	for b in bodies:
		b.queue_free()
	cam.queue_free()
	budget.queue_free()
	await process_frame


## Positions of the baked mesh's vertices skinned by one transform per slot.
func _skin_with(rig: MobRig, slot_xf: Callable) -> PackedVector3Array:
	var baked := rig.parts[0].surface_get_arrays(0)
	var verts: PackedVector3Array = baked[Mesh.ARRAY_VERTEX]
	var c0: PackedFloat32Array = baked[Mesh.ARRAY_CUSTOM0]
	var c1: PackedFloat32Array = baked[Mesh.ARRAY_CUSTOM1]
	var cache := {}
	var out := PackedVector3Array()
	for v in verts.size():
		var p := Vector3.ZERO
		for k in 4:
			if c1[v * 4 + k] > 0.0:
				var slot := int(c0[v * 4 + k])
				if not cache.has(slot):
					cache[slot] = slot_xf.call(slot)
				p += c1[v * 4 + k] * (cache[slot] * verts[v])
		out.append(p)
	return out


## Half way between two frames, and half way through a crossfade between two
## very different poses, every vertex must sit between where the poses put
## it. Blending quaternions and translations of these transforms separately
## threw limbs more than a metre away.
func _test_blending() -> void:
	var src := MobMannequin.build()
	var rigs := [MobBaker.bake(src, {"encoding": "quat"}), MobBaker.bake(src, {"encoding": "affine"})]
	src.free()
	for rig: MobRig in rigs:
		var label := "affine" if rig.texels_per_slot == 3 else "quat"
		var crowd := MobCrowd.new()
		crowd.rig = rig
		crowd.time_scale = 0.0
		root.add_child(crowd)
		await process_frame
		for pair in [[&"wave", &"walk"], [&"run", &"wave"], [&"idle", &"run"]]:
			var id := crowd.add_member(Transform3D.IDENTITY, pair[0], 0.31)
			crowd.play(id, pair[1], 1.0, 1.0, 0.17)
			for step in [0.25, 0.25, 0.25]:
				crowd._time += step
				var fade := crowd._fade_now(id)
				var fa := rig.resolve_frames(crowd._clip_a[id], crowd._phase_now(id, 0))
				var fb := rig.resolve_frames(crowd._clip_b[id], crowd._phase_now(id, 1))
				check(fade > 0.05 and fade < 0.95 and fa[2] > 0.0, "%s crossfade is under way" % label)
				# Reference: skin each of the four baked poses on its own, then
				# mix the positions.
				var a0 := _skin_with(rig, func(slot): return rig.get_slot_transform(slot, fa[0]))
				var a1 := _skin_with(rig, func(slot): return rig.get_slot_transform(slot, fa[1]))
				var b0 := _skin_with(rig, func(slot): return rig.get_slot_transform(slot, fb[0]))
				var b1 := _skin_with(rig, func(slot): return rig.get_slot_transform(slot, fb[1]))
				var got := _skin_with(rig, func(slot): return crowd.get_skin_transform(id, slot))
				var worst := 0.0
				for v in got.size():
					var want := b0[v].lerp(b1[v], fb[2]).lerp(a0[v].lerp(a1[v], fa[2]), fade)
					worst = maxf(worst, got[v].distance_to(want))
				near(worst, 0.0, 0.0005, "%s %s to %s at fade %.2f" % [label, pair[0], pair[1], fade])
				# The joint a weapon would hang from stays where the mesh is.
				var slot := rig.find_slot("forearm_r")
				var joint := crowd.get_bone_pose(id, "forearm_r")
				var skin_joint: Vector3 = crowd.get_skin_transform(id, slot) * rig.slot_rests[slot].origin
				near(joint.origin.distance_to(skin_joint), 0.0, 0.0005, "%s joint follows the mesh mid-fade" % label)
				near(joint.basis.determinant(), 1.0, 0.01, "%s joint stays rigid mid-fade" % label)
			crowd.remove_member(id)
		crowd.queue_free()
	# The two encodings draw the same thing.
	var qa: MobRig = rigs[0]
	var worst := 0.0
	for slot in qa.slot_count:
		for f in qa.frame_total:
			var q := qa.get_slot_transform(slot, f)
			var m: Transform3D = rigs[1].get_slot_transform(slot, f)
			worst = maxf(worst, (q * Vector3(0.3, 1.0, 0.2)).distance_to(m * Vector3(0.3, 1.0, 0.2)))
	near(worst, 0.0, 0.002, "quat and affine bakes agree on every frame")
	check(load("res://addons/gdmob/plugin.gd") != null, "editor plugin script compiles")


## Retargeted humanoid rigs set Skeleton3D.motion_scale, and the engine
## multiplies bone position tracks by it. The bake has to do the same or the
## character floats.
func _test_motion_scale() -> void:
	var body := MobMannequin.build()
	root.add_child(body)
	await process_frame
	var skel: Skeleton3D = body.get_node("Skeleton3D")
	skel.motion_scale = 0.8
	var rig := MobBaker.bake(body)
	for clip_name in [&"walk", &"run"]:
		var ci := rig.find_clip(clip_name)
		_pose(body, clip_name, 6 / 30.0)
		await process_frame
		near(_skin_error(body, rig, ci, 6), 0.0, 0.002, "%s with motion scale 0.8 matches the engine" % clip_name)
	var plain := MobMannequin.build()
	var plain_rig := MobBaker.bake(plain)
	plain.free()
	var slot := rig.find_slot("head")
	var row: int = rig.clips[rig.find_clip(&"walk")].start
	var drop: float = (plain_rig.get_slot_transform(slot, row) * Vector3(0, 1.6, 0)).y - (rig.get_slot_transform(slot, row) * Vector3(0, 1.6, 0)).y
	check(drop > 0.1, "motion scale really lowers the hips (%.3f m)" % drop)
	body.queue_free()


func _test_clip_order() -> void:
	var src := MobMannequin.build()
	var rig := MobBaker.bake(src, {"clips": PackedStringArray(["wave", "idle", "slide", "run"]), "aliases": {"slide": "run", "sprint": "run"}})
	var names := []
	for c in rig.clips:
		names.append(c.name)
	check(names == ["wave", "idle", "slide", "run", "sprint"], "clips keep the order asked for: %s" % [names])
	check(rig.clips[2].start == rig.clips[3].start and rig.clips[2].frames == rig.clips[3].frames, "an alias shares its clip's rows")
	check(rig.frame_total == rig.clips[0].frames + rig.clips[1].frames + rig.clips[3].frames + 3, "aliases add no rows")
	var manifest := rig.get_manifest()
	check(manifest.clips[2].name == "slide" and manifest.clips[2].index == 2 and manifest.clips[2].start_row == rig.clips[3].start, "manifest lists the alias at its index")
	check(manifest.tex_height == rig.bone_image.get_height() and manifest.tex_width == rig.bone_image.get_width(), "manifest gives the texture size")
	src.free()


## Characters made of many meshes (outfits of six to nine parts) become one
## mesh per variant, so each variant is a single MultiMesh.
func _test_merge() -> void:
	var src := MobMannequin.build()
	var skel: Skeleton3D = src.get_node("Skeleton3D")
	var body: MeshInstance3D = skel.get_node("Body")
	var body_tris: int = body.mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX].size() / 3
	var cloth := StandardMaterial3D.new()
	for part_name in ["HatA", "CoatA", "HatB"]:
		var part := MeshInstance3D.new()
		part.name = part_name
		# Two surfaces: one shares the body's material, one has its own.
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, body.mesh.surface_get_arrays(0))
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, body.mesh.surface_get_arrays(0))
		part.mesh = mesh
		part.skin = body.skin
		skel.add_child(part)
		part.skeleton = NodePath("..")
		part.set_surface_override_material(0, body.get_active_material(0))
		part.set_surface_override_material(1, cloth)
	var variants := {"HatA": 0, "CoatA": 0, "HatB": 1}
	var rig := MobBaker.bake(src, {"variants": variants})
	check(rig.parts.size() == 2 and Array(rig.part_variants) == [0, 1], "one mesh per variant, got %d %s" % [rig.parts.size(), rig.part_variants])
	check(rig.parts[0].get_surface_count() == 2 and rig.parts[1].get_surface_count() == 2, "one surface per material")
	var tris := [0, 0]
	for i in 2:
		for s in rig.parts[i].get_surface_count():
			tris[i] += rig.parts[i].surface_get_arrays(s)[Mesh.ARRAY_INDEX].size() / 3
	check(tris == [body_tris * 5, body_tris * 3], "merged meshes hold every triangle: %s" % [tris])
	check(rig.bake_error < 0.002, "every surface passed the bake check (%f)" % rig.bake_error)
	var loose := MobBaker.bake(src, {"variants": variants, "merge": false})
	check(loose.parts.size() == 4 and Array(loose.part_variants) == [-1, 0, 0, 1], "merge off keeps the source meshes: %s" % [loose.part_variants])
	var report := MobBaker.make_far_parts(rig, 0.2)
	check(rig.far_parts.size() == 2 and absi(report[0][1] - int(report[0][0] * 0.2)) <= 2, "merged far parts hit their target: %s" % [report])

	for case in [[rig, 0, 1], [rig, 1, 1], [loose, 0, 3], [loose, 1, 2]]:
		var batch := MobBatch.new()
		batch.rig = case[0]
		batch.variant = case[1]
		batch.capacity = 4
		root.add_child(batch)
		check(batch.get_multimesh_count() == case[2] and batch.get_multimesh_rids().size() == case[2], "variant %d draws %d MultiMesh" % [case[1], case[2]])
		batch.queue_free()
	# A custom mesh list that does not line up with the rig is drawn whole.
	var custom := MobBatch.new()
	custom.rig = loose
	custom.variant = 1
	custom.meshes = [loose.parts[0], loose.parts[1]] as Array[Mesh]
	root.add_child(custom)
	check(custom.get_multimesh_count() == 2, "custom meshes are not filtered by variant")
	custom.queue_free()
	var aligned := MobBatch.new()
	aligned.rig = loose
	aligned.variant = 1
	aligned.meshes = MobBaker.simplify_parts(loose, 0.5)
	root.add_child(aligned)
	check(aligned.get_multimesh_count() == 2, "a full simplify_parts list is filtered by variant")
	aligned.queue_free()
	var crowd := MobCrowd.new()
	crowd.rig = rig
	root.add_child(crowd)
	await process_frame
	var id := crowd.add_member(Transform3D.IDENTITY, &"walk", 0.0, Color.WHITE, 1)
	check(crowd.get_member_variant(id) == 1, "crowd accepts a merged rig's variants")
	await process_frame
	crowd.queue_free()
	src.free()


func _load_glb(file: String) -> Node3D:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	if doc.append_from_file(ProjectSettings.globalize_path("res://tests/assets/" + file), state) != OK:
		return null
	return doc.generate_scene(state) as Node3D


## Box mannequins hide bugs that real art shows: four weights per vertex,
## UV seams, odd scales. These are freely licensed characters from Khronos.
func _test_real_characters() -> void:
	for file in ["Fox.glb", "CesiumMan.glb"]:
		var scene := _load_glb(file)
		check(scene != null, "%s loads" % file)
		if scene == null:
			continue
		var rig := MobBaker.bake(scene)
		check(rig != null, "%s bakes" % file)
		if rig == null:
			scene.free()
			continue
		var height := rig.aabb.size.y
		check(rig.bake_error < height * 0.002, "%s bake error %.4f for a height of %.1f" % [file, rig.bake_error, height])
		var arrays := rig.parts[0].surface_get_arrays(0)
		var c1: PackedFloat32Array = arrays[Mesh.ARRAY_CUSTOM1]
		var many := 0
		for v in c1.size() / 4:
			if c1[v * 4 + 2] > 0.0:
				many += 1
		check(many > 20, "%s has vertices with three or more weights (%d)" % [file, many])
		# Simplify, then make sure no triangle mixes UVs from two islands.
		var report := []
		var simple := MobBaker.simplify_parts(rig, 0.2, report)
		check(absi(report[0][1] - int(report[0][0] * 0.2)) <= 2, "%s simplifies to the target: %s" % [file, report[0]])
		var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
		var index: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
		var parent := PackedInt32Array(range(uvs.size()))
		var find := func(i: int) -> int:
			while parent[i] != i:
				i = parent[i]
			return i
		for t in index.size() / 3:
			for k in [1, 2]:
				var a: int = find.call(index[t * 3])
				var b: int = find.call(index[t * 3 + k])
				parent[maxi(a, b)] = mini(a, b)
		var islands_of := {}
		var roots := {}
		for v in uvs.size():
			var key := uvs[v].snappedf(0.00001)
			if not islands_of.has(key):
				islands_of[key] = {}
			islands_of[key][find.call(v)] = true
			roots[find.call(v)] = true
		var out := simple[0].surface_get_arrays(0)
		var out_uv: PackedVector2Array = out[Mesh.ARRAY_TEX_UV]
		var out_index: PackedInt32Array = out[Mesh.ARRAY_INDEX]
		var mixed := 0
		for t in out_index.size() / 3:
			var shared: Dictionary = islands_of.get(out_uv[out_index[t * 3]].snappedf(0.00001), {})
			var ok := false
			for isl in shared:
				if islands_of.get(out_uv[out_index[t * 3 + 1]].snappedf(0.00001), {}).has(isl) \
						and islands_of.get(out_uv[out_index[t * 3 + 2]].snappedf(0.00001), {}).has(isl):
					ok = true
			if not ok:
				mixed += 1
		check(roots.size() > 1, "%s has UV seams (%d islands)" % [file, roots.size()])
		check(mixed == 0, "%s: %d of %d simplified triangles mix UV islands" % [file, mixed, out_index.size() / 3])
		scene.free()


## Hats and pouches on BoneAttachment3D nodes are baked in, and a clip
## recorded from the live skeleton bakes the same as the clip itself.
func _test_attachments_and_recording() -> void:
	var body := MobMannequin.build()
	root.add_child(body)
	var skel: Skeleton3D = body.get_node("Skeleton3D")
	var holder := BoneAttachment3D.new()
	skel.add_child(holder)
	holder.bone_name = "head"
	var hat := MeshInstance3D.new()
	hat.name = "Hat"
	hat.mesh = BoxMesh.new()
	hat.mesh.size = Vector3(0.3, 0.1, 0.3)
	hat.transform = Transform3D(Basis(Vector3.UP, 0.4), Vector3(0, 0.3, 0.02))
	holder.add_child(hat)
	var hidden := MeshInstance3D.new()
	hidden.name = "Hidden"
	hidden.mesh = BoxMesh.new()
	hidden.visible = false
	holder.add_child(hidden)
	await process_frame
	var plain := MobBaker.bake(body, {"attachments": false})
	var rig := MobBaker.bake(body)
	var body_tris: int = plain.parts[0].surface_get_arrays(0)[Mesh.ARRAY_INDEX].size() / 3
	var tris := 0
	for s in rig.parts[0].get_surface_count():
		tris += rig.parts[0].surface_get_arrays(s)[Mesh.ARRAY_INDEX].size() / 3
	check(rig.parts.size() == 1 and tris == body_tris + 12, "the hat is baked into the character (%d triangles, body %d)" % [tris, body_tris])
	check(rig.slot_count == plain.slot_count and rig.bake_error < 0.002, "the hat shares the head's slot (%d slots, body alone %d)" % [rig.slot_count, plain.slot_count])
	check(MobBaker.bake(body, {"exclude": PackedStringArray(["Hat"])}).slot_count == plain.slot_count, "exclude leaves a mesh out")
	# The hat's corners follow the head bone exactly.
	var loose := MobBaker.bake(body, {"merge": false})
	var hat_part: Mesh = loose.parts[1]
	var hv: PackedVector3Array = hat_part.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var slot := int(hat_part.surface_get_arrays(0)[Mesh.ARRAY_CUSTOM0][0])
	var run := loose.find_clip(&"run")
	_pose(body, &"run", 7 / 30.0)
	await process_frame
	var head := skel.get_bone_global_pose(skel.find_bone("head"))
	var src: PackedVector3Array = hat.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var worst := 0.0
	for v in hv.size():
		var got: Vector3 = loose.get_slot_transform(slot, loose.clips[run].start + 7) * hv[v]
		worst = maxf(worst, got.distance_to(head * (hat.transform * src[v])))
	near(worst, 0.0, 0.002, "hat follows the head")
	# Stored where it sits at rest, not in the head bone's own space.
	var hat_at := skel.get_bone_global_rest(skel.find_bone("head")) * hat.transform.origin
	var hat_mid := Vector3.ZERO
	for v in hv:
		hat_mid += v / hv.size()
	near(hat_mid.distance_to(hat_at), 0.0, 0.01, "hat vertices are stored at the head")
	check(hat_part.get_aabb().position.y > 1.0, "hat bounds sit at head height (%s)" % hat_part.get_aabb())

	# A hidden group hides the skinned meshes in it, like it hides attachments.
	var group := Node3D.new()
	group.visible = false
	skel.add_child(group)
	var spare := MeshInstance3D.new()
	spare.name = "Spare"
	spare.mesh = skel.get_node("Body").mesh
	spare.skin = skel.get_node("Body").skin
	group.add_child(spare)
	spare.skeleton = spare.get_path_to(skel)
	var pouch_holder := BoneAttachment3D.new()
	group.add_child(pouch_holder)
	pouch_holder.use_external_skeleton = true
	pouch_holder.external_skeleton = pouch_holder.get_path_to(skel)
	pouch_holder.bone_name = "head"
	var pouch := MeshInstance3D.new()
	pouch.mesh = BoxMesh.new()
	pouch_holder.add_child(pouch)
	var tris_hidden := 0
	var with_hidden := MobBaker.bake(body)
	for s in with_hidden.parts[0].get_surface_count():
		tris_hidden += with_hidden.parts[0].surface_get_arrays(s)[Mesh.ARRAY_INDEX].size() / 3
	check(tris_hidden == tris, "meshes under a hidden parent are left out (%d triangles, want %d)" % [tris_hidden, tris])
	group.visible = true
	var tris_shown := 0
	var with_shown := MobBaker.bake(body)
	for s in with_shown.parts[0].get_surface_count():
		tris_shown += with_shown.parts[0].surface_get_arrays(s)[Mesh.ARRAY_INDEX].size() / 3
	check(tris_shown == tris + body_tris + 12, "shown again, both are baked, the attachment on another skeleton path too (%d)" % tris_shown)
	group.free()

	# A mirrored attachment keeps its faces pointing out.
	var facing := func(mesh: Mesh) -> int:
		var arrays := mesh.surface_get_arrays(0)
		var pv: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var pn: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
		var pi: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
		var agree := 0
		for t in pi.size() / 3:
			var face := (pv[pi[t * 3 + 1]] - pv[pi[t * 3]]).cross(pv[pi[t * 3 + 2]] - pv[pi[t * 3]])
			agree += 1 if face.dot(pn[pi[t * 3]]) > 0.0 else -1
		return agree
	var straight: int = facing.call(hat_part)
	hat.scale = Vector3(-1, 1, 1)
	var flipped: int = facing.call(MobBaker.bake(body, {"merge": false}).parts[1])
	check(absi(straight) == 12 and flipped == straight, "a mirrored attachment is wound the right way (%d, plain %d)" % [flipped, straight])
	hat.scale = Vector3.ONE

	# Outside the scene tree an attachment has not resolved its bone yet.
	var loose_body := MobMannequin.build()
	var loose_holder := BoneAttachment3D.new()
	loose_holder.bone_name = "head"
	loose_body.get_node("Skeleton3D").add_child(loose_holder)
	var loose_hat := MeshInstance3D.new()
	loose_hat.mesh = hat.mesh
	loose_holder.add_child(loose_hat)
	var packed := PackedScene.new()
	for n in [loose_holder, loose_hat]:
		n.owner = loose_body
	for n in loose_body.find_children("*", "", true, false):
		n.owner = loose_body
	packed.pack(loose_body)
	loose_body.free()
	var fresh: Node3D = packed.instantiate()
	var fresh_holder: BoneAttachment3D = fresh.get_node("Skeleton3D").find_children("*", "BoneAttachment3D", true, false)[0]
	var off_tree := MobBaker.bake(fresh)
	var off_tris := 0
	if off_tree:
		for s in off_tree.parts[0].get_surface_count():
			off_tris += off_tree.parts[0].surface_get_arrays(s)[Mesh.ARRAY_INDEX].size() / 3
	check(off_tris == body_tris + 12, "an attachment is baked from a scene that is not in the tree (%d triangles)" % off_tris)
	fresh.free()

	# Record the walk from the live skeleton and bake the recording.
	var player: AnimationPlayer = body.get_node("AnimationPlayer")
	player.callback_mode_process = AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
	player.play(&"walk")
	player.seek(0.0, true)
	await process_frame
	var rec := MobRecorder.new(skel)
	rec.start("walk")
	rec.capture()
	for i in 44:
		player.advance(1.0 / 30.0)
		await process_frame
	var anim := rec.stop(true)
	var walk_len: float = player.get_animation(&"walk").length
	near(anim.length, walk_len, 0.035, "the recording is cut to one walk cycle")
	var recorded := MobBaker.bake(body, {"animations": rec.animations, "attachments": false})
	check(recorded != null and recorded.clips.size() == 1 and recorded.clips[0].loop, "a recording bakes on its own")
	var walk := plain.find_clip(&"walk")
	worst = 0.0
	for f in mini(recorded.clips[0].frames, plain.clips[walk].frames):
		for sl in plain.slot_count:
			var a := plain.get_slot_transform(sl, plain.clips[walk].start + f) * Vector3(0.2, 1.0, 0.1)
			var b := recorded.get_slot_transform(sl, recorded.clips[0].start + f) * Vector3(0.2, 1.0, 0.1)
			worst = maxf(worst, a.distance_to(b))
	near(worst, 0.0, 0.004, "the recorded walk matches the clip")

	# record() steps and waits; stepping without waiting records nothing.
	player.play(&"walk")
	player.seek(0.0, true)
	var helper := MobRecorder.new(skel)
	var by_helper: Animation = await helper.record("walk", 44, player.advance, true)
	check(by_helper != null and absf(by_helper.length - walk_len) < 0.035, "record() makes the same one-cycle walk")
	helper.start("rushed")
	for i in 20:
		player.advance(1.0 / 30.0)
	check(helper.stop() == null and not helper.animations.has("rushed"), "stepping without waiting for a frame records nothing, and says so")
	await process_frame
	body.queue_free()
