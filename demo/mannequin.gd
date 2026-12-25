class_name MobMannequin
extends RefCounted
## Builds a small skinned test character in code: 11 bones, box limbs with
## blended joints, and idle / walk / run / wave clips. The demo, the tests and
## the benchmark use it so the repository needs no binary assets.

const BONES := [
	# name, parent, rest origin relative to parent
	["hips", -1, Vector3(0, 0.95, 0)],
	["spine", 0, Vector3(0, 0.15, 0)],
	["head", 1, Vector3(0, 0.45, 0)],
	["arm_l", 1, Vector3(0.24, 0.38, 0)],
	["forearm_l", 3, Vector3(0, -0.3, 0)],
	["arm_r", 1, Vector3(-0.24, 0.38, 0)],
	["forearm_r", 5, Vector3(0, -0.3, 0)],
	["leg_l", 0, Vector3(0.1, -0.05, 0)],
	["shin_l", 7, Vector3(0, -0.45, 0)],
	["leg_r", 0, Vector3(-0.1, -0.05, 0)],
	["shin_r", 9, Vector3(0, -0.45, 0)],
]


## A full character scene: root > Skeleton3D > Body, plus an AnimationPlayer.
## [param influences] below 4 keeps only the heaviest bones of each vertex,
## renormalised: the reference for a far tier that does the same.
static func build(segments := 1, influences := 4) -> Node3D:
	var root := Node3D.new()
	root.name = "Mannequin"
	var skel := Skeleton3D.new()
	skel.name = "Skeleton3D"
	root.add_child(skel)
	for b in BONES:
		var i := skel.add_bone(b[0])
		if b[1] >= 0:
			skel.set_bone_parent(i, b[1])
		skel.set_bone_rest(i, Transform3D(Basis(), b[2]))
	skel.reset_bone_poses()

	var body := MeshInstance3D.new()
	body.name = "Body"
	body.mesh = _mesh(skel, segments, influences)
	body.skin = skel.create_skin_from_rest_transforms()
	skel.add_child(body)
	body.skeleton = NodePath("..")
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.85, 0.82, 0.78)
	mat.roughness = 0.8
	body.set_surface_override_material(0, mat)

	var player := AnimationPlayer.new()
	player.name = "AnimationPlayer"
	root.add_child(player)
	var lib := AnimationLibrary.new()
	lib.add_animation(&"idle", _idle())
	lib.add_animation(&"walk", _gait(1.0, 0.55, 0.02))
	lib.add_animation(&"run", _gait(0.6, 0.95, 0.06))
	lib.add_animation(&"wave", _wave())
	player.add_animation_library(&"", lib)
	return root


static func _mesh(skel: Skeleton3D, segments: int, influences := 4) -> ArrayMesh:
	var st := {"v": PackedVector3Array(), "n": PackedVector3Array(), "b": PackedInt32Array(),
			"w": PackedFloat32Array(), "i": PackedInt32Array(), "uv": PackedVector2Array()}
	var at := func(bone: int) -> Vector3: return skel.get_bone_global_rest(bone).origin
	# centre, size, bone, parent to blend the near end with
	_box(st, at.call(0) + Vector3(0, 0.05, 0), Vector3(0.34, 0.22, 0.2), 0, -1, segments)
	_box(st, at.call(1) + Vector3(0, 0.22, 0), Vector3(0.38, 0.42, 0.22), 1, 0, segments)
	_box(st, at.call(2) + Vector3(0, 0.14, 0), Vector3(0.2, 0.24, 0.22), 2, -1, segments)
	for side in [[3, 4], [5, 6]]:
		_box(st, at.call(side[0]) + Vector3(0, -0.15, 0), Vector3(0.1, 0.3, 0.1), side[0], -1, segments)
		_box(st, at.call(side[1]) + Vector3(0, -0.15, 0), Vector3(0.09, 0.3, 0.09), side[1], side[0], segments)
	for side in [[7, 8], [9, 10]]:
		_box(st, at.call(side[0]) + Vector3(0, -0.225, 0), Vector3(0.15, 0.45, 0.15), side[0], -1, segments)
		_box(st, at.call(side[1]) + Vector3(0, -0.225, 0), Vector3(0.12, 0.45, 0.12), side[1], side[0], segments)
	if influences < 4:
		for v in st.v.size():
			var total := 0.0
			for k in 4:
				if k >= influences:
					st.w[v * 4 + k] = 0.0
					st.b[v * 4 + k] = 0
				total += st.w[v * 4 + k]
			for k in 4:
				st.w[v * 4 + k] /= total
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = st.v
	arrays[Mesh.ARRAY_NORMAL] = st.n
	arrays[Mesh.ARRAY_TEX_UV] = st.uv
	arrays[Mesh.ARRAY_BONES] = st.b
	arrays[Mesh.ARRAY_WEIGHTS] = st.w
	arrays[Mesh.ARRAY_INDEX] = st.i
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## A box whose top ring is half-weighted to [param parent], so joints bend
## smoothly. [param segments] subdivides each face to raise the vertex count.
static func _box(st: Dictionary, centre: Vector3, size: Vector3, bone: int, parent: int, segments: int) -> void:
	var h := size * 0.5
	var faces := [
		[Vector3.RIGHT, Vector3.UP, Vector3.BACK], [Vector3.LEFT, Vector3.UP, Vector3.FORWARD],
		[Vector3.UP, Vector3.BACK, Vector3.RIGHT], [Vector3.DOWN, Vector3.FORWARD, Vector3.RIGHT],
		[Vector3.BACK, Vector3.UP, Vector3.LEFT], [Vector3.FORWARD, Vector3.UP, Vector3.RIGHT],
	]
	for f in faces:
		var n: Vector3 = f[0]
		var u: Vector3 = f[1]
		var w: Vector3 = f[2]
		var base: int = st.v.size()
		for a in segments + 1:
			for c in segments + 1:
				var fu := float(a) / segments * 2.0 - 1.0
				var fw := float(c) / segments * 2.0 - 1.0
				var p := centre + (n + u * fu + w * fw) * h
				st.v.append(p)
				st.n.append(n)
				st.uv.append(Vector2(float(a) / segments, float(c) / segments))
				var top := p.y > centre.y + h.y * 0.99
				if parent >= 0 and top:
					# Four influences, like a real character: with fewer, a
					# shader that drops weights is never put to the test.
					var extra := []
					for other in [0, 1, 2, 3]:
						if other != bone and other != parent and extra.size() < 2:
							extra.append(other)
					st.b.append_array([bone, parent, extra[0], extra[1]])
					st.w.append_array([0.4, 0.3, 0.2, 0.1])
				else:
					st.b.append_array([bone, 0, 0, 0])
					st.w.append_array([1.0, 0.0, 0.0, 0.0])
		var row := segments + 1
		for a in segments:
			for c in segments:
				var i0: int = base + a * row + c
				st.i.append_array([i0, i0 + 1, i0 + row, i0 + 1, i0 + row + 1, i0 + row])


static func _rot(anim: Animation, bone: String, keys: Array) -> void:
	var tr := anim.add_track(Animation.TYPE_ROTATION_3D)
	anim.track_set_path(tr, NodePath("Skeleton3D:" + bone))
	for k in keys:
		anim.rotation_track_insert_key(tr, k[0], Quaternion.from_euler(k[1]))


static func _gait(length: float, swing: float, bob: float) -> Animation:
	var anim := Animation.new()
	anim.length = length
	anim.loop_mode = Animation.LOOP_LINEAR
	var steps := 8
	var legs := {"leg_l": 0.0, "leg_r": PI}
	for bone in legs:
		var thigh := []
		var shin := []
		var arm := []
		for s in steps + 1:
			var ph: float = TAU * s / steps + legs[bone]
			var t := length * s / steps
			thigh.append([t, Vector3(sin(ph) * swing, 0, 0)])
			shin.append([t, Vector3(-maxf(0.0, cos(ph)) * swing * 1.4, 0, 0)])
			arm.append([t, Vector3(-sin(ph) * swing * 0.8, 0, 0)])
		_rot(anim, bone, thigh)
		_rot(anim, bone.replace("leg", "shin"), shin)
		_rot(anim, bone.replace("leg", "arm"), arm)
		_rot(anim, bone.replace("leg", "forearm"), [[0.0, Vector3(swing * 0.9, 0, 0)], [length, Vector3(swing * 0.9, 0, 0)]])
	var pos := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(pos, NodePath("Skeleton3D:hips"))
	for s in steps + 1:
		anim.position_track_insert_key(pos, length * s / steps, Vector3(0, 0.95 + absf(sin(TAU * s / steps)) * bob, 0))
	_rot(anim, "spine", [[0.0, Vector3(swing * 0.15, 0, 0)], [length, Vector3(swing * 0.15, 0, 0)]])
	return anim


static func _idle() -> Animation:
	var anim := Animation.new()
	anim.length = 2.0
	anim.loop_mode = Animation.LOOP_LINEAR
	_rot(anim, "spine", [[0.0, Vector3(0, 0, 0.03)], [1.0, Vector3(0.03, 0, -0.03)], [2.0, Vector3(0, 0, 0.03)]])
	_rot(anim, "head", [[0.0, Vector3(0, 0.2, 0)], [1.0, Vector3(0, -0.2, 0)], [2.0, Vector3(0, 0.2, 0)]])
	_rot(anim, "arm_l", [[0.0, Vector3(0, 0, 0.08)], [1.0, Vector3(0, 0, 0.12)], [2.0, Vector3(0, 0, 0.08)]])
	_rot(anim, "arm_r", [[0.0, Vector3(0, 0, -0.08)], [1.0, Vector3(0, 0, -0.12)], [2.0, Vector3(0, 0, -0.08)]])
	return anim


static func _wave() -> Animation:
	var anim := Animation.new()
	anim.length = 1.2
	anim.loop_mode = Animation.LOOP_NONE
	_rot(anim, "arm_r", [[0.0, Vector3.ZERO], [0.4, Vector3(0, 0, -2.6)], [1.2, Vector3(0, 0, -2.4)]])
	_rot(anim, "forearm_r", [[0.0, Vector3.ZERO], [0.4, Vector3(0, 0, 0.5)], [0.6, Vector3(0, 0, -0.5)],
			[0.8, Vector3(0, 0, 0.5)], [1.0, Vector3(0, 0, -0.5)], [1.2, Vector3(0, 0, 0.3)]])
	return anim
