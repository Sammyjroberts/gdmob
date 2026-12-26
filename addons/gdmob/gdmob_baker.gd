class_name MobBaker
extends RefCounted
## Bakes a skinned character into a [MobRig].
##
## Give it the root of any scene that holds a [Skeleton3D], one or more skinned
## [MeshInstance3D] nodes and an [AnimationPlayer] (an imported glTF works as
## is). Clips are sampled straight from the [Animation] tracks, so the scene
## does not need to be in the tree and no mixer has to run.

const MAX_ROWS := 4096
## Use the native core for mesh simplifying when its binary is present. The
## GDScript path gives the same kind of result, some thirty times slower.
static var use_native := true

const STANDARD_SHADER := "res://addons/gdmob/shaders/gdmob_standard.gdshader"
const MAPS_SHADER := "res://addons/gdmob/shaders/gdmob_standard_maps.gdshader"
## Masks for BaseMaterial3D.TextureChannel: red, green, blue, alpha, grey.
const _CHANNELS: Array[Vector4] = [Vector4(1, 0, 0, 0), Vector4(0, 1, 0, 0), Vector4(0, 0, 1, 0), Vector4(0, 0, 0, 1), Vector4(1, 1, 1, 0) / 3.0]


## Bakes [param root]. Options:
## [br]- [code]fps[/code] (float, default 30): sample rate.
## [br]- [code]clips[/code] (PackedStringArray): clip names to bake, in the
##   order their indices should have; default all, in the player's order.
## [br]- [code]aliases[/code] (Dictionary, new name to clip name): extra clip
##   entries that reuse another clip's rows. Put the new name in
##   [code]clips[/code] to give it a fixed index; otherwise it goes last.
## [br]- [code]merge[/code] (bool, default true): join the character's meshes
##   into one mesh per variant, with one surface per material, so each variant
##   is one MultiMesh. Meshes worn by all variants are copied into each. Keeps
##   position, normal, tangent, colour, UV and UV2; turn off to keep the
##   source meshes one to one with [member MobRig.parts].
## [br]- [code]float32[/code] (bool): full float texture. Left out, the
##   baker uses half floats (about 1 mm at 2 m) and switches to full floats
##   by itself when a large character needs them.
## [br]- [code]encoding[/code] (String, default "auto"): "quat" stores a
##   quaternion, translation and uniform scale in two texels per bone;
##   "affine" stores a 3x4 matrix in three, for non-uniform or mirrored bone
##   scale; "auto" picks quat unless the rig needs affine.
## [br]- [code]offset[/code] (Transform3D): baked into every pose, for a model
##   that faces the wrong way or needs lifting to stand on the ground.
## [br]- [code]variants[/code] (Dictionary, mesh node name to int): which
##   outfit or body type wears each mesh. Unlisted meshes are worn by all.
## [br]- [code]equipment[/code] (Dictionary, slot name to Array of options):
##   for characters dressed from parts. Each option is a mesh node name, or
##   an Array of names for an item made of several meshes:
##   [code]{"head": ["CapA", "HelmetB"], "torso": ["Vest", ["Coat", "CoatBelt"]]}[/code].
##   Unlisted meshes are the body. A member wears the body and one option
##   per slot ([method MobCrowd.set_member_equipment]); every option is one
##   mesh and draws in one MultiMesh however the options are combined. Not
##   together with [code]variants[/code].
## [br]- [code]masks[/code] (Dictionary, mask name to bones): body parts
##   that can play a second clip over the main one
##   ([method MobCrowd.play_overlay]), such as an upper body that aims or
##   reloads while the legs walk. A mask is an Array of bone names, each
##   standing for that bone and everything below it:
##   [code]{"upper": ["Spine"]}[/code]. Give a Dictionary of bone name to
##   weight instead to feather the join:
##   [code]{"upper": {"Spine": 0.5, "Chest": 1.0}}[/code].
## [br]- [code]verify[/code] (bool, default true) and [code]max_error[/code]
##   (metres, default 0.005): fail the bake if the texture does not reproduce
##   the true skinning.
## [br]- [code]animations[/code] (Dictionary, name to Animation): clips to
##   bake instead of an AnimationPlayer's, for example ones recorded from an
##   AnimationTree with [MobRecorder].
## [br]- [code]attachments[/code] (bool, default true): also bake plain meshes
##   that hang from a [BoneAttachment3D] (hats, pouches, a held weapon). They
##   become part of the character, moving rigidly with their bone.
## [br]- [code]exclude[/code] (PackedStringArray): names of mesh nodes to
##   leave out. Hidden meshes are always left out.
## [br]- [code]player[/code] (AnimationPlayer): overrides the search.
## [br]- [code]skeleton[/code] (Skeleton3D): overrides the search.
static func bake(root: Node, options: Dictionary = {}) -> MobRig:
	var skeleton: Skeleton3D = options.get("skeleton", _find(root, "Skeleton3D"))
	if skeleton == null:
		push_error("MobBaker: no Skeleton3D under %s" % root.name)
		return null
	var library: Dictionary = options.get("animations", {})
	var player: AnimationPlayer = null
	if library.is_empty():
		player = options.get("player", _find(root, "AnimationPlayer"))
		if player == null:
			push_error("MobBaker: no AnimationPlayer under %s" % root.name)
			return null
		library = {}
		for clip_name in player.get_animation_list():
			library[String(clip_name)] = player.get_animation(clip_name)
	var fps: float = options.get("fps", 30.0)

	var rig := MobRig.new()
	var offset: Transform3D = options.get("offset", Transform3D.IDENTITY)
	var root_from_skel := offset * _relative(skeleton, root)

	# Slots: one per (bone, bind pose) pair that a mesh uses.
	var slot_key := {}
	var slot_bone := PackedInt32Array()
	var slot_bind: Array[Transform3D] = []
	var reach := 0.0
	var part_variants: Dictionary = options.get("variants", {})
	var equipment: Dictionary = options.get("equipment", {})
	var equip_of := {}  # mesh node name -> slot * 1024 + option
	if not equipment.is_empty():
		if not part_variants.is_empty():
			push_error("MobBaker: use either 'variants' or 'equipment', not both")
			return null
		for slot_name in equipment:
			var choices: Array = equipment[slot_name]
			for o in choices.size():
				var names: Array = choices[o] if choices[o] is Array else [choices[o]]
				for mesh_name in names:
					equip_of[String(mesh_name)] = rig.equip_slots.size() * 1024 + o
			rig.equip_slots.append(String(slot_name))
	var sources := []
	var remaps := []
	var materials := {}
	var exclude: PackedStringArray = options.get("exclude", PackedStringArray())
	for mi: MeshInstance3D in _skinned_meshes(root, skeleton):
		if not _shown(mi, root) or exclude.has(String(mi.name)):
			continue
		var remap := _slots_for(mi, skeleton, slot_key, slot_bone, slot_bind)
		var surfaces := []
		for s in mi.mesh.get_surface_count():
			surfaces.append(mi.mesh.surface_get_arrays(s))
		sources.append(surfaces)
		remaps.append(remap)
		var baked := _bake_mesh(mi, remap, skeleton, slot_bone, slot_bind, materials)
		rig.parts.append(baked[0])
		rig.part_variants.append(part_variants.get(String(mi.name), -1))
		rig.part_equip.append(equip_of.get(String(mi.name), -1))
		reach = maxf(reach, baked[1])
	if options.get("attachments", true):
		for found in _attached_meshes(root, skeleton):
			var mi: MeshInstance3D = found[0]
			if not _shown(mi, root) or exclude.has(String(mi.name)):
				continue
			# Vertices are stored where they sit at rest, like a skinned
			# mesh's, on the same slot a skinned mesh bound to this bone at
			# rest uses. Bounds stay sane and the simplifier sees the mesh in
			# its real place, not piled up at the origin.
			var rest := skeleton.get_bone_global_rest(found[1])
			var bind := rest.affine_inverse()
			var key := "%d|%s" % [found[1], str(bind)]
			if not slot_key.has(key):
				slot_key[key] = slot_bone.size()
				slot_bone.append(found[1])
				slot_bind.append(bind)
			var baked := _bake_attachment(mi, rest * found[2], slot_key[key], materials)
			rig.parts.append(baked[0])
			rig.part_variants.append(part_variants.get(String(mi.name), -1))
			rig.part_equip.append(equip_of.get(String(mi.name), -1))
			sources.append(baked[1])
			remaps.append(PackedInt32Array([slot_key[key]]))
			reach = maxf(reach, baked[2])
	if rig.parts.is_empty():
		push_error("MobBaker: no skinned MeshInstance3D uses %s" % skeleton.name)
		return null
	if equipment.is_empty():
		rig.part_equip = PackedInt32Array()
	else:
		var baked_names := {}
		for part in rig.parts:
			baked_names[part.resource_name] = true
		for mesh_name in equip_of:
			if not baked_names.has(mesh_name):
				push_error("MobBaker: equipment names '%s', which is not a baked mesh of this character" % mesh_name)
				return null
	# Masks. A masked bone takes the overlay clip's pose relative to the bone
	# above the mask (its pivot), so that bone needs a slot of its own.
	var mask_plans := []
	var wanted_masks: Dictionary = options.get("masks", {})
	for mask_name in wanted_masks:
		var given = wanted_masks[mask_name]
		var roots := {}  # bone index -> weight
		for bone_name in given:
			var bone := skeleton.find_bone(bone_name)
			if bone < 0:
				push_error("MobBaker: mask '%s' names bone '%s', which the skeleton does not have" % [mask_name, bone_name])
				return null
			roots[bone] = float(given[bone_name]) if given is Dictionary else 1.0
		for bone: int in roots:
			var above := skeleton.get_bone_parent(bone)
			if above >= 0 and not roots.has(above):
				var bind := skeleton.get_bone_global_rest(above).affine_inverse()
				var key := "%d|%s" % [above, str(bind)]
				if not slot_key.has(key):
					slot_key[key] = slot_bone.size()
					slot_bone.append(above)
					slot_bind.append(bind)
		mask_plans.append([String(mask_name), roots])
	for plan in mask_plans:
		var roots: Dictionary = plan[1]
		var weights := PackedFloat32Array()
		var pivots := PackedInt32Array()
		for s in slot_bone.size():
			# The nearest named bone above gives the weight, the topmost one
			# gives the pivot.
			var weight := -1.0
			var top := -1
			var at := slot_bone[s]
			while at >= 0:
				if roots.has(at):
					if weight < 0.0:
						weight = roots[at]
					top = at
				at = skeleton.get_bone_parent(at)
			var pivot := -1
			if top >= 0:
				var above := skeleton.get_bone_parent(top)
				if above >= 0:
					pivot = slot_key["%d|%s" % [above, str(skeleton.get_bone_global_rest(above).affine_inverse())]]
			weights.append(maxf(weight, 0.0))
			pivots.append(pivot)
		rig.masks.append({"name": plan[0], "weights": weights, "pivots": pivots})
	var slots := slot_bone.size()
	rig.slot_count = slots
	for s in slots:
		rig.slot_bones.append(skeleton.get_bone_name(slot_bone[s]))
		rig.slot_rests.append(slot_bind[s].affine_inverse())

	# Clip table.
	var wanted: PackedStringArray = options.get("clips", PackedStringArray())
	var aliases: Dictionary = options.get("aliases", {})
	var names := wanted.duplicate()
	if names.is_empty():
		for clip_name in library:
			if clip_name != "RESET":
				names.append(clip_name)
	for alias in aliases:
		if not names.has(alias):
			names.append(alias)
	var anims: Array[Animation] = []
	var anim_clip := PackedInt32Array()
	for clip_name in names:
		if aliases.has(clip_name):
			# Filled in below, once the clip it points at has its rows.
			rig.clips.append({"name": String(clip_name), "alias": String(aliases[clip_name])})
			continue
		if not library.has(String(clip_name)):
			push_error("MobBaker: no animation named '%s'" % clip_name)
			return null
		var anim: Animation = library[String(clip_name)]
		var loop := anim.loop_mode != Animation.LOOP_NONE
		var frames := maxi(1, roundi(anim.length * fps)) if loop else maxi(1, ceili(anim.length * fps - 0.0001) + 1)
		rig.clips.append({
			"name": String(clip_name), "start": rig.frame_total, "frames": frames,
			"fps": fps, "loop": loop, "length": anim.length,
		})
		# One guard row after each clip (its first frame if it loops, else its
		# last) lets the shader read frame + 1 without wrapping.
		rig.frame_total += frames + 1
		anims.append(anim)
		anim_clip.append(rig.clips.size() - 1)
	if anims.is_empty():
		push_error("MobBaker: no animations to bake")
		return null
	for i in rig.clips.size():
		if rig.clips[i].has("alias"):
			var target := -1
			for k in rig.clips.size():
				if rig.clips[k].name == rig.clips[i].alias and not rig.clips[k].has("alias"):
					target = k
			if target < 0:
				push_error("MobBaker: alias '%s' points at '%s', which is not baked" % [rig.clips[i].name, rig.clips[i].alias])
				return null
			var entry: Dictionary = rig.clips[target].duplicate()
			entry.name = rig.clips[i].name
			rig.clips[i] = entry

	# Remember the pose so baking leaves the scene as it was.
	var saved: Array[Transform3D] = []
	for b in skeleton.get_bone_count():
		saved.append(skeleton.get_bone_pose(b))

	# Pass 1: skinning matrix of every slot at every frame.
	var mats: Array[Transform3D] = []
	mats.resize(rig.frame_total * slots)
	var lo := Vector3.INF
	var hi := -Vector3.INF
	var skew := 0.0
	var mirrored := false
	var skel_path: Node = player.get_node_or_null(player.root_node) if player else null
	# Bones a clip does not animate take the RESET pose if there is one, else
	# the rest pose. That is what a deterministic AnimationPlayer does.
	var reset: Animation = library.get("RESET")
	var reset_tracks := _bone_tracks(reset, skeleton, skel_path) if reset else []
	for ci in anims.size():
		var anim := anims[ci]
		var clip: Dictionary = rig.clips[anim_clip[ci]]
		var tracks := _bone_tracks(anim, skeleton, skel_path)
		for f in clip.frames:
			var t := minf(float(f) / fps, anim.length)
			skeleton.reset_bone_poses()
			if reset:
				_apply(skeleton, reset, reset_tracks, 0.0)
			_apply(skeleton, anim, tracks, t)
			# Global poses are built here from the local ones, because a
			# Skeleton3D outside the tree does not refresh its own.
			var globals: Array[Transform3D] = []
			globals.resize(skeleton.get_bone_count())
			var done := PackedByteArray()
			done.resize(skeleton.get_bone_count())
			for s in slots:
				var joint := root_from_skel * _global_pose(skeleton, slot_bone[s], globals, done)
				var m := joint * slot_bind[s]
				mats[(clip.start + f) * slots + s] = m
				var sc := m.basis.get_scale()
				var uni := (sc.x + sc.y + sc.z) / 3.0
				skew = maxf(skew, maxf(absf(sc.x - uni), maxf(absf(sc.y - uni), absf(sc.z - uni))))
				if m.basis.determinant() < 0.0:
					mirrored = true
				lo = lo.min(joint.origin)
				hi = hi.max(joint.origin)
		var guard_from: int = clip.start if clip.loop else clip.start + clip.frames - 1
		for s in slots:
			mats[(clip.start + clip.frames) * slots + s] = mats[guard_from * slots + s]
	for b in skeleton.get_bone_count():
		skeleton.set_bone_pose(b, saved[b])

	# Quaternions are a third smaller, but only hold rotation, translation
	# and uniform scale. Anything else needs full rows.
	var encoding: String = options.get("encoding", "auto")
	var affine := encoding == "affine" or (encoding == "auto" and (skew > 0.002 or mirrored))
	if not affine and (skew > 0.002 or mirrored):
		push_warning("MobBaker: non-uniform or mirrored bone scale needs encoding 'affine'")
	var per := 3 if affine else 2
	rig.texels_per_slot = per

	# Pass 2: write the texture.
	rig.rows = mini(rig.frame_total, MAX_ROWS)
	var blocks := ceili(float(rig.frame_total) / rig.rows)
	var width := slots * per * blocks
	if width > 16384:
		push_error("MobBaker: %d frames x %d bones does not fit one texture" % [rig.frame_total, slots])
		return null
	var data := PackedFloat32Array()
	data.resize(width * rig.rows * 4)
	for frame in rig.frame_total:
		var block := frame / rig.rows
		var row := frame - block * rig.rows
		for s in slots:
			var m := mats[frame * slots + s]
			var o := (row * width + block * slots * per + s * per) * 4
			if affine:
				var bx := m.basis.x
				var by := m.basis.y
				var bz := m.basis.z
				data[o] = bx.x
				data[o + 1] = by.x
				data[o + 2] = bz.x
				data[o + 3] = m.origin.x
				data[o + 4] = bx.y
				data[o + 5] = by.y
				data[o + 6] = bz.y
				data[o + 7] = m.origin.y
				data[o + 8] = bx.z
				data[o + 9] = by.z
				data[o + 10] = bz.z
				data[o + 11] = m.origin.z
			else:
				var sc := m.basis.get_scale()
				var q := m.basis.orthonormalized().get_rotation_quaternion()
				data[o] = q.x
				data[o + 1] = q.y
				data[o + 2] = q.z
				data[o + 3] = q.w
				data[o + 4] = m.origin.x
				data[o + 5] = m.origin.y
				data[o + 6] = m.origin.z
				data[o + 7] = (sc.x + sc.y + sc.z) / 3.0

	var full := Image.create_from_data(width, rig.rows, false, Image.FORMAT_RGBAF, data.to_byte_array())
	var img := full
	if not options.get("float32", false):
		img = full.duplicate()
		img.convert(Image.FORMAT_RGBAH)
	rig.bone_image = img
	rig.aabb = AABB(lo, hi - lo).grow(reach)

	# Gate: skin a sample of vertices from the texture and from the true
	# matrices. A broken rig fails here, not as spaghetti in the game.
	if options.get("verify", true):
		var worst := _verify(rig, mats, sources, remaps)
		var limit: float = options.get("max_error", 0.005)
		if worst > limit and img != full and not options.has("float32"):
			# Half floats run out of precision on big characters (a model in
			# centimetres, a giant). Full floats cost twice the memory.
			rig.bone_image = full
			rig._cpu = PackedFloat32Array()
			var retry := _verify(rig, mats, sources, remaps)
			if retry <= limit:
				print("MobBaker: half-float texture was off by %.1f mm, using full float" % (worst * 1000.0))
			worst = retry
		if worst > limit:
			push_error("MobBaker: baked skinning is off by %.1f mm (limit %.1f). Try {\"float32\": true} or {\"encoding\": \"affine\"}." % [worst * 1000.0, limit * 1000.0])
			return null
		rig.bake_error = worst
	if options.get("merge", true):
		_merge_parts(rig)
	return rig


## Joins the rig's parts into one mesh per variant with one surface per
## material. Parts worn by every variant are copied into each variant's mesh.
## With equipment it is one mesh for the body and one per option instead.
static func _merge_parts(rig: MobRig) -> void:
	var equipped := rig.uses_equipment()
	var tags := rig.part_equip if equipped else rig.part_variants
	var ids := []
	for v in tags:
		if v >= 0 and not ids.has(v):
			ids.append(v)
	ids.sort()
	if ids.is_empty() or (equipped and tags.has(-1)):
		ids.push_front(-1)
	var parts: Array[Mesh] = []
	var kept := PackedInt32Array()
	for id in ids:
		var groups := {}  # [material, primitive] -> list of surface arrays
		var names := PackedStringArray()
		for pi in rig.parts.size():
			if tags[pi] != id and (equipped or tags[pi] >= 0):
				continue
			var part := rig.parts[pi]
			names.append(part.resource_name)
			for s in part.get_surface_count():
				var key := [part.surface_get_material(s), (part as ArrayMesh).surface_get_primitive_type(s)]
				if not groups.has(key):
					groups[key] = []
				groups[key].append(part.surface_get_arrays(s))
		var mesh := ArrayMesh.new()
		if names.size() == 1:
			mesh.resource_name = names[0]
		elif id < 0:
			mesh.resource_name = "body"
		elif equipped:
			mesh.resource_name = "%s_%d" % [rig.equip_slots[id / 1024], id % 1024]
		else:
			mesh.resource_name = "variant_%d" % id
		var flags := (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT) \
				| (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT)
		for key in groups:
			mesh.add_surface_from_arrays(key[1], _join(groups[key]), [], {}, flags)
			mesh.surface_set_material(mesh.get_surface_count() - 1, key[0])
		parts.append(mesh)
		kept.append(id)
	rig.parts = parts
	if equipped:
		rig.part_equip = kept
		rig.part_variants = PackedInt32Array()
		rig.part_variants.resize(kept.size())
		rig.part_variants.fill(-1)
	else:
		rig.part_variants = kept


## Concatenates surface arrays. An array missing from some of them is filled
## with a neutral value.
static func _join(list: Array) -> Array:
	var out := []
	out.resize(Mesh.ARRAY_MAX)
	var kept := [Mesh.ARRAY_VERTEX, Mesh.ARRAY_NORMAL, Mesh.ARRAY_TANGENT, Mesh.ARRAY_COLOR,
			Mesh.ARRAY_TEX_UV, Mesh.ARRAY_TEX_UV2, Mesh.ARRAY_CUSTOM0, Mesh.ARRAY_CUSTOM1]
	var indices := PackedInt32Array()
	var base := 0
	for arrays in list:
		var count: int = arrays[Mesh.ARRAY_VERTEX].size()
		var idx = arrays[Mesh.ARRAY_INDEX]
		if idx == null:
			idx = range(count)
		for i in idx:
			indices.append(base + i)
		base += count
	for a in kept:
		var any := false
		for arrays in list:
			any = any or arrays[a] != null
		if not any:
			continue
		var joined: Variant = null
		for arrays in list:
			var count: int = arrays[Mesh.ARRAY_VERTEX].size()
			var piece: Variant = arrays[a]
			if piece == null:
				match a:
					Mesh.ARRAY_NORMAL:
						piece = PackedVector3Array()
						piece.resize(count)
						piece.fill(Vector3.UP)
					Mesh.ARRAY_TANGENT:
						piece = PackedFloat32Array()
						for i in count:
							piece.append_array([1.0, 0.0, 0.0, 1.0])
					Mesh.ARRAY_COLOR:
						piece = PackedColorArray()
						piece.resize(count)
						piece.fill(Color.WHITE)
					_:
						piece = PackedVector2Array()
						piece.resize(count)
			if joined == null:
				joined = piece.duplicate()
			else:
				joined.append_array(piece)
		out[a] = joined
	out[Mesh.ARRAY_INDEX] = indices
	return out


## Largest distance between vertices skinned from the baked texture and from
## the true matrices: a sample of vertices from every surface of every mesh, at
## the first, middle and last frame of every clip and half way between two
## frames, where the result must be the mix of its two neighbours.
static func _verify(rig: MobRig, mats: Array[Transform3D], sources: Array, remaps: Array) -> float:
	var worst := 0.0
	var slots := rig.slot_count
	var frames := PackedFloat32Array()
	var seen := {}
	for clip in rig.clips:
		if seen.has(clip.start):
			continue
		seen[clip.start] = true
		for f in [0.0, float(clip.frames / 2), float(clip.frames / 2) + 0.5, float(clip.frames - 1)]:
			frames.append(clip.start + f)
	for pi in sources.size():
		var remap: PackedInt32Array = remaps[pi]
		for si in sources[pi].size():
			var arrays: Array = sources[pi][si]
			var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var bones: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
			var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
			var per := bones.size() / verts.size()
			var baked := rig.parts[pi].surface_get_arrays(si)
			var c0: PackedFloat32Array = baked[Mesh.ARRAY_CUSTOM0]
			var c1: PackedFloat32Array = baked[Mesh.ARRAY_CUSTOM1]
			var step := maxi(1, verts.size() / 200)
			for row in frames:
				var f0 := int(row)
				var fr := row - f0
				for v in range(0, verts.size(), step):
					var want := Vector3.ZERO
					var total := 0.0
					for k in per:
						var w := weights[v * per + k]
						var slot := remap[bones[v * per + k]] if w > 0.0 else -1
						if slot >= 0:
							var p := mats[f0 * slots + slot] * verts[v]
							if fr > 0.0:
								p = p.lerp(mats[(f0 + 1) * slots + slot] * verts[v], fr)
							want += w * p
							total += w
					if total <= 0.0:
						continue
					want /= total
					var got := Vector3.ZERO
					for k in 4:
						var w := c1[v * 4 + k]
						if w > 0.0:
							var slot := int(c0[v * 4 + k])
							var m := rig.get_slot_transform(slot, f0)
							if fr > 0.0:
								m = MobRig.mix(m, rig.get_slot_transform(slot, f0 + 1), fr)
							got += w * (m * verts[v])
					worst = maxf(worst, want.distance_to(got))
	return worst


## Fills [member MobRig.far_parts] with simplified copies of the rig's
## meshes: about [param ratio] of the triangles (0.3 = 30%), or exactly
## [param triangles] per mesh if that is given.
## Returns the triangle counts as [code][[before, after], ...][/code].
static func make_far_parts(rig: MobRig, ratio := 0.3, triangles := 0) -> Array:
	var report := []
	rig.far_parts = simplify_parts(rig, ratio, report, triangles)
	rig.far_part_variants = rig.part_variants.duplicate()
	return report


## Simplified copies of the rig's meshes without storing them, for games with
## more than two distance tiers (draw them with [member MobBatch.meshes]).
## One mesh per entry of [member MobRig.parts], in the same order. Triangle
## counts are appended to [param report].
##
## The simplifier is gdmob's own (quadric error edge collapse). It works on
## positions, so the split vertices that game-ready characters have along
## every hard edge, UV seam and material border do not stop it, and it reaches
## the triangle count asked for. Bone weights always come from a real vertex.
## Error is measured in the bind pose and in poses taken from the baked
## clips, so the loops a joint needs in order to bend are the last to go.
static func simplify_parts(rig: MobRig, ratio: float, report: Array = [], triangles := 0) -> Array[Mesh]:
	var made: Array[Mesh] = []
	var flags := (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT) \
			| (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT)
	# Poses to measure error in: a spread of frames from the baked clips.
	var frames := PackedInt32Array()
	var starts := {}
	for clip in rig.clips:
		if not starts.has(clip.start):
			starts[clip.start] = true
			frames.append(clip.start + clip.frames / 4)
			frames.append(clip.start + clip.frames * 3 / 4)
	while frames.size() > 5:
		frames.remove_at(frames.size() / 2)
	for part in rig.parts:
		var surfaces := []
		var posed := []
		var before := 0
		for s in part.get_surface_count():
			var arrays := part.surface_get_arrays(s)
			if arrays[Mesh.ARRAY_INDEX] == null:
				arrays[Mesh.ARRAY_INDEX] = PackedInt32Array(range(arrays[Mesh.ARRAY_VERTEX].size()))
			before += arrays[Mesh.ARRAY_INDEX].size() / 3
			surfaces.append(arrays)
		for frame in frames:
			var pose := []
			for arrays in surfaces:
				var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
				var c0: PackedFloat32Array = arrays[Mesh.ARRAY_CUSTOM0]
				var c1: PackedFloat32Array = arrays[Mesh.ARRAY_CUSTOM1]
				var moved := PackedVector3Array()
				moved.resize(verts.size())
				for v in verts.size():
					var p := Vector3.ZERO
					for k in 4:
						if c1[v * 4 + k] > 0.0:
							p += c1[v * 4 + k] * (rig.get_slot_transform(int(c0[v * 4 + k]), frame) * verts[v])
					moved[v] = p
				pose.append(moved)
			posed.append(pose)
		var target := triangles if triangles > 0 else int(before * ratio)
		var simple := _simplify(surfaces, maxi(4, target), posed)
		var out := ArrayMesh.new()
		out.resource_name = part.resource_name + "_far"
		var after := 0
		for s in simple.size():
			var count: int = simple[s][Mesh.ARRAY_INDEX].size() / 3
			if count == 0:
				continue
			after += count
			out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, simple[s], [], {}, flags)
			out.surface_set_material(out.get_surface_count() - 1, part.surface_get_material(s))
		made.append(out)
		report.append([before, after])
	return made


## Quadric error edge collapse over all the surfaces of one mesh at once.
## Returns surface arrays in the same order with about [param target]
## triangles in total.
##
## Collapses move one position onto a neighbouring one (no new positions), so
## every vertex that survives keeps real skinning data. Vertices are "wedges":
## a position can carry several (one per UV island or material), and a
## collapsed corner takes the wedge of its own island at the new position.
##
## [param posed] holds extra poses to measure error in: one entry per pose,
## each a list of vertex positions per surface.
static func _simplify(surfaces: Array, target: int, posed: Array = []) -> Array:
	# Wedges: every source vertex of every surface, numbered in one range.
	var offsets := PackedInt32Array()
	var wedge_surf := PackedInt32Array()
	var wedge_pos := PackedInt32Array()   # position id
	var wedge_geo := PackedInt32Array()   # wedge that gives position, normal, skin
	var wedge_att := PackedInt32Array()   # wedge that gives UVs and colour
	var points := PackedVector3Array()
	var point_wedge := PackedInt32Array()
	var uvs := PackedVector2Array()
	var seen := {}
	var tris := PackedInt32Array()
	for s in surfaces.size():
		var verts: PackedVector3Array = surfaces[s][Mesh.ARRAY_VERTEX]
		var uv = surfaces[s][Mesh.ARRAY_TEX_UV]
		offsets.append(wedge_surf.size())
		for v in verts.size():
			var key := verts[v].snappedf(0.00001)
			var id: int = seen.get(key, -1)
			if id < 0:
				id = points.size()
				seen[key] = id
				points.append(verts[v])
				point_wedge.append(wedge_surf.size())
			wedge_pos.append(id)
			wedge_geo.append(wedge_surf.size())
			wedge_att.append(wedge_surf.size())
			wedge_surf.append(s)
			uvs.append(uv[v] if uv != null else Vector2.ZERO)
		for i in surfaces[s][Mesh.ARRAY_INDEX]:
			tris.append(offsets[s] + i)

	# UV islands: wedges joined by triangles. A corner must never borrow UVs
	# from another island, or the texture smears across the seam.
	var island := PackedInt32Array(range(wedge_surf.size()))
	for t in tris.size() / 3:
		for k in [1, 2]:
			var a := tris[t * 3]
			var b := tris[t * 3 + k]
			while island[a] != a:
				island[a] = island[island[a]]
				a = island[a]
			while island[b] != b:
				island[b] = island[island[b]]
				b = island[b]
			island[maxi(a, b)] = mini(a, b)
	for w in island.size():
		var r := w
		while island[r] != r:
			r = island[r]
		island[w] = r

	# Positions of every point in every pose; pose 0 is the bind pose.
	var poses: Array[PackedVector3Array] = [points]
	for pose in posed:
		var moved := PackedVector3Array()
		moved.resize(points.size())
		for i in points.size():
			var w := point_wedge[i]
			moved[i] = pose[wedge_surf[w]][w - offsets[wedge_surf[w]]]
		poses.append(moved)
	var done: Dictionary
	if use_native and ClassDB.class_exists(&"MobCore"):
		var flat := PackedVector3Array()
		for pose in poses:
			flat.append_array(pose)
		done = ClassDB.instantiate(&"MobCore").simplify(flat, poses.size(), wedge_pos, wedge_surf, island, uvs, tris, target)
	else:
		done = _collapse(poses, wedge_pos, wedge_surf, island, uvs, tris, target)
	tris = done.tris
	var alive: PackedByteArray = done.alive
	wedge_surf = done.wedge_surf
	wedge_geo = done.wedge_geo
	wedge_att = done.wedge_att
	var tri_count := tris.size() / 3

	# Rebuild each surface from the wedges still in use.
	var geo_arrays := [Mesh.ARRAY_VERTEX, Mesh.ARRAY_NORMAL, Mesh.ARRAY_TANGENT, Mesh.ARRAY_CUSTOM0, Mesh.ARRAY_CUSTOM1]
	var out := []
	for s in surfaces.size():
		var used := {}
		var order := PackedInt32Array()
		var indices := PackedInt32Array()
		for t in tri_count:
			if alive[t] == 0 or wedge_surf[tris[t * 3]] != s:
				continue
			for k in 3:
				var w := tris[t * 3 + k]
				if not used.has(w):
					used[w] = order.size()
					order.append(w)
				indices.append(used[w])
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		var own_count: int = surfaces[s][Mesh.ARRAY_VERTEX].size()
		for a in Mesh.ARRAY_MAX:
			var own: Variant = surfaces[s][a]
			if own == null or a == Mesh.ARRAY_INDEX:
				continue
			var per: int = own.size() / own_count
			var made: Variant = own.duplicate()
			made.resize(order.size() * per)
			for i in order.size():
				var from: int = wedge_geo[order[i]] if a in geo_arrays else wedge_att[order[i]]
				var fs := wedge_surf[from]
				var source: Variant = surfaces[fs][a]
				if source == null:
					continue
				var o := (from - offsets[fs]) * per
				for k in per:
					made[i * per + k] = source[o + k]
			arrays[a] = made
		arrays[Mesh.ARRAY_INDEX] = indices
		out.append(arrays)
	return out


## The collapse loop of [method _simplify], in GDScript. MobCore.simplify is
## the same code in C++ and is used instead when the native core is present.
## Returns the new triangles and wedges.
static func _collapse(poses: Array[PackedVector3Array], wedge_pos: PackedInt32Array, wedge_surf: PackedInt32Array,
		island: PackedInt32Array, uvs: PackedVector2Array, tris: PackedInt32Array, target: int) -> Dictionary:
	var points := poses[0]
	var wedge_geo := PackedInt32Array(range(wedge_surf.size()))
	var wedge_att := PackedInt32Array(range(wedge_surf.size()))
	var tri_count := tris.size() / 3
	var alive := PackedByteArray()
	alive.resize(tri_count)
	var point_tris: Array[PackedInt32Array] = []
	point_tris.resize(points.size())
	var stride := poses.size() * 10
	var quadrics := PackedFloat64Array()
	quadrics.resize(points.size() * stride)
	var edge_use := {}
	var live := 0
	for t in tri_count:
		var a := wedge_pos[tris[t * 3]]
		var b := wedge_pos[tris[t * 3 + 1]]
		var c := wedge_pos[tris[t * 3 + 2]]
		if a == b or b == c or a == c:
			continue
		alive[t] = 1
		live += 1
		for pi in poses.size():
			var at := poses[pi]
			var n := (at[b] - at[a]).cross(at[c] - at[a])
			var area := n.length()
			if area > 0.0:
				n /= area
				for p in [a, b, c]:
					_add_plane(quadrics, p * stride + pi * 10, n, -n.dot(at[a]), area)
		for e in [[a, b], [b, c], [c, a]]:
			point_tris[e[0]].append(t)
			var key := Vector2i(mini(e[0], e[1]), maxi(e[0], e[1]))
			edge_use[key] = edge_use.get(key, 0) + 1
	# Open borders: a plane through the edge, square to its triangle, keeps
	# the outline from being eaten while still letting it simplify.
	for t in tri_count:
		if alive[t] == 0:
			continue
		var ids := [wedge_pos[tris[t * 3]], wedge_pos[tris[t * 3 + 1]], wedge_pos[tris[t * 3 + 2]]]
		for k in 3:
			var a: int = ids[k]
			var b: int = ids[(k + 1) % 3]
			if edge_use[Vector2i(mini(a, b), maxi(a, b))] != 1:
				continue
			for pi in poses.size():
				var at := poses[pi]
				var n := (at[ids[1]] - at[ids[0]]).cross(at[ids[2]] - at[ids[0]]).normalized()
				var edge := at[b] - at[a]
				var side := edge.cross(n).normalized()
				var weight := edge.length_squared() * 10.0
				_add_plane(quadrics, a * stride + pi * 10, side, -side.dot(at[a]), weight)
				_add_plane(quadrics, b * stride + pi * 10, side, -side.dot(at[a]), weight)

	# Heap of candidate collapses (cost, from, to, version of each end).
	var version := PackedInt32Array()
	version.resize(points.size())
	var heap_cost := PackedFloat64Array()
	var heap_data := PackedInt32Array()
	for key: Vector2i in edge_use:
		_push_edge(heap_cost, heap_data, quadrics, poses, version, key.x, key.y)

	while live > target and not heap_cost.is_empty():
		var top := _pop(heap_cost, heap_data)
		var u: int = top[0]
		var v: int = top[1]
		if version[u] != top[2] or version[v] != top[3]:
			continue
		# Refuse a collapse that would flip or flatten a triangle.
		var ok := true
		var dying := PackedInt32Array()
		for t in point_tris[u]:
			if alive[t] == 0:
				continue
			var ids := [wedge_pos[tris[t * 3]], wedge_pos[tris[t * 3 + 1]], wedge_pos[tris[t * 3 + 2]]]
			if ids.has(v):
				dying.append(t)
				continue
			var before := (points[ids[1]] - points[ids[0]]).cross(points[ids[2]] - points[ids[0]])
			ids[ids.find(u)] = v
			var after := (points[ids[1]] - points[ids[0]]).cross(points[ids[2]] - points[ids[0]])
			if before.dot(after) <= 0.05 * before.length() * after.length():
				ok = false
				break
		if not ok or dying.is_empty():
			continue
		# Which wedge at v each wedge at u turns into.
		var turn := {}
		for t in dying:
			var wu := -1
			var wv := -1
			for k in 3:
				var w := tris[t * 3 + k]
				if wedge_pos[w] == u:
					wu = w
				elif wedge_pos[w] == v:
					wv = w
			turn[wu] = wv
			alive[t] = 0
			live -= 1
		var at_v := PackedInt32Array()
		for t in point_tris[v]:
			if alive[t]:
				for k in 3:
					var w := tris[t * 3 + k]
					if wedge_pos[w] == v and not at_v.has(w):
						at_v.append(w)
		for t in point_tris[u]:
			if alive[t] == 0:
				continue
			for k in 3:
				var w := tris[t * 3 + k]
				if wedge_pos[w] != u:
					continue
				if not turn.has(w):
					# A different UV island or material from the collapsing
					# edge: take the closest wedge of its own island at v, or
					# make one that keeps its own UVs.
					var best := -1
					var best_d := INF
					for c in at_v:
						if wedge_surf[c] == wedge_surf[w] and island[wedge_att[c]] == island[wedge_att[w]]:
							var d := uvs[wedge_att[c]].distance_squared_to(uvs[wedge_att[w]])
							if d < best_d:
								best_d = d
								best = c
					if best < 0:
						best = wedge_surf.size()
						wedge_surf.append(wedge_surf[w])
						wedge_pos.append(v)
						wedge_geo.append(wedge_geo[at_v[0]] if not at_v.is_empty() else wedge_geo[turn.values()[0]])
						wedge_att.append(wedge_att[w])
						at_v.append(best)
					turn[w] = best
				tris[t * 3 + k] = turn[w]
			point_tris[v].append(t)
		for i in stride:
			quadrics[v * stride + i] += quadrics[u * stride + i]
		version[u] = -1
		version[v] += 1
		var pushed := {}
		for t in point_tris[v]:
			if alive[t] == 0:
				continue
			for k in 3:
				var n := wedge_pos[tris[t * 3 + k]]
				if n != v and not pushed.has(n):
					pushed[n] = true
					_push_edge(heap_cost, heap_data, quadrics, poses, version, v, n)

	return {"tris": tris, "alive": alive, "wedge_surf": wedge_surf, "wedge_pos": wedge_pos, "wedge_geo": wedge_geo, "wedge_att": wedge_att}


static func _add_plane(q: PackedFloat64Array, o: int, n: Vector3, d: float, weight: float) -> void:
	q[o] += weight * n.x * n.x
	q[o + 1] += weight * n.x * n.y
	q[o + 2] += weight * n.x * n.z
	q[o + 3] += weight * n.x * d
	q[o + 4] += weight * n.y * n.y
	q[o + 5] += weight * n.y * n.z
	q[o + 6] += weight * n.y * d
	q[o + 7] += weight * n.z * n.z
	q[o + 8] += weight * n.z * d
	q[o + 9] += weight * d * d


## Error of merging points a and b at [param to], summed over every pose.
static func _quadric_error(q: PackedFloat64Array, poses: Array[PackedVector3Array], a: int, b: int, to: int) -> float:
	var stride := poses.size() * 10
	var total := 0.0
	for pi in poses.size():
		var p := poses[pi][to]
		var oa := a * stride + pi * 10
		var ob := b * stride + pi * 10
		total += (q[oa] + q[ob]) * p.x * p.x + 2.0 * (q[oa + 1] + q[ob + 1]) * p.x * p.y \
				+ 2.0 * (q[oa + 2] + q[ob + 2]) * p.x * p.z + 2.0 * (q[oa + 3] + q[ob + 3]) * p.x \
				+ (q[oa + 4] + q[ob + 4]) * p.y * p.y + 2.0 * (q[oa + 5] + q[ob + 5]) * p.y * p.z \
				+ 2.0 * (q[oa + 6] + q[ob + 6]) * p.y + (q[oa + 7] + q[ob + 7]) * p.z * p.z \
				+ 2.0 * (q[oa + 8] + q[ob + 8]) * p.z + q[oa + 9] + q[ob + 9]
	return total


## Queues the cheaper direction of collapsing the edge between a and b.
static func _push_edge(cost: PackedFloat64Array, data: PackedInt32Array, q: PackedFloat64Array,
		poses: Array[PackedVector3Array], version: PackedInt32Array, a: int, b: int) -> void:
	var to_b := _quadric_error(q, poses, a, b, b)
	var to_a := _quadric_error(q, poses, a, b, a)
	var from := a if to_b <= to_a else b
	var to := b if to_b <= to_a else a
	# A touch of edge length breaks ties on flat areas towards short edges.
	var c := maxf(0.0, minf(to_a, to_b)) + 1e-9 * poses[0][a].distance_squared_to(poses[0][b])
	var i := cost.size()
	cost.append(c)
	data.append_array([from, to, version[from], version[to]])
	while i > 0:
		var parent := (i - 1) / 2
		if cost[parent] <= cost[i]:
			break
		_swap(cost, data, i, parent)
		i = parent


static func _pop(cost: PackedFloat64Array, data: PackedInt32Array) -> PackedInt32Array:
	var top := data.slice(0, 4)
	var last := cost.size() - 1
	_swap(cost, data, 0, last)
	cost.resize(last)
	data.resize(last * 4)
	var i := 0
	while true:
		var l := i * 2 + 1
		var r := l + 1
		var m := i
		if l < last and cost[l] < cost[m]:
			m = l
		if r < last and cost[r] < cost[m]:
			m = r
		if m == i:
			break
		_swap(cost, data, i, m)
		i = m
	return top


static func _swap(cost: PackedFloat64Array, data: PackedInt32Array, a: int, b: int) -> void:
	var c := cost[a]
	cost[a] = cost[b]
	cost[b] = c
	for k in 4:
		var d := data[a * 4 + k]
		data[a * 4 + k] = data[b * 4 + k]
		data[b * 4 + k] = d


## Standard crowd material that looks like a source material. A plain one
## keeps colour, albedo map, roughness and metallic and uses the cheapest
## shader. One with a normal, roughness, metallic, occlusion or emission map
## (StandardMaterial3D or ORMMaterial3D) gets the variant that keeps them.
## Not carried over: transparency, UV scale and offset, detail and other
## extras; give the mesh your own ShaderMaterial for those.
static func make_material(source: Material) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	var base := source as BaseMaterial3D
	if base == null:
		mat.shader = load(STANDARD_SHADER)
		return mat
	var maps := {}
	if base is ORMMaterial3D:
		if base.orm_texture:
			maps[&"roughness_texture"] = base.orm_texture
			maps[&"roughness_channel"] = _CHANNELS[1]
			maps[&"metallic_texture"] = base.orm_texture
			maps[&"metallic_channel"] = _CHANNELS[2]
			if base.ao_enabled:
				maps[&"ao_texture"] = base.orm_texture
				maps[&"ao_channel"] = _CHANNELS[0]
	else:
		if base.roughness_texture:
			maps[&"roughness_texture"] = base.roughness_texture
			maps[&"roughness_channel"] = _CHANNELS[base.roughness_texture_channel]
		if base.metallic_texture:
			maps[&"metallic_texture"] = base.metallic_texture
			maps[&"metallic_channel"] = _CHANNELS[base.metallic_texture_channel]
		if base.ao_enabled and base.ao_texture:
			maps[&"ao_texture"] = base.ao_texture
			maps[&"ao_channel"] = _CHANNELS[base.ao_texture_channel]
	if base.ao_enabled and maps.has(&"ao_texture"):
		maps[&"ao_light_affect"] = base.ao_light_affect
	if base.normal_enabled and base.normal_texture:
		maps[&"normal_texture"] = base.normal_texture
		maps[&"normal_scale"] = base.normal_scale
	if base.emission_enabled:
		maps[&"emission"] = base.emission
		maps[&"emission_energy"] = base.emission_energy_multiplier
		if base.emission_texture:
			maps[&"emission_texture"] = base.emission_texture
			maps[&"emission_multiply"] = 1.0 if base.emission_operator == BaseMaterial3D.EMISSION_OP_MULTIPLY else 0.0
	mat.shader = load(STANDARD_SHADER if maps.is_empty() else MAPS_SHADER)
	mat.set_shader_parameter(&"albedo", base.albedo_color)
	if base.albedo_texture:
		mat.set_shader_parameter(&"albedo_texture", base.albedo_texture)
	mat.set_shader_parameter(&"roughness", base.roughness)
	mat.set_shader_parameter(&"metallic", base.metallic)
	for key: StringName in maps:
		mat.set_shader_parameter(key, maps[key])
	return mat


static func _apply(skeleton: Skeleton3D, anim: Animation, tracks: Array, t: float) -> void:
	for tr in tracks:
		match tr[1]:
			Animation.TYPE_POSITION_3D:
				# The engine scales bone position tracks by the skeleton's
				# motion scale (retargeted humanoid rigs set it), so do the same.
				skeleton.set_bone_pose_position(tr[2], anim.position_track_interpolate(tr[0], t) * skeleton.motion_scale)
			Animation.TYPE_ROTATION_3D:
				skeleton.set_bone_pose_rotation(tr[2], anim.rotation_track_interpolate(tr[0], t))
			Animation.TYPE_SCALE_3D:
				skeleton.set_bone_pose_scale(tr[2], anim.scale_track_interpolate(tr[0], t))


static func _global_pose(skeleton: Skeleton3D, bone: int, globals: Array[Transform3D], done: PackedByteArray) -> Transform3D:
	if done[bone] == 0:
		var parent := skeleton.get_bone_parent(bone)
		var local := skeleton.get_bone_pose(bone)
		globals[bone] = _global_pose(skeleton, parent, globals, done) * local if parent >= 0 else local
		done[bone] = 1
	return globals[bone]


static func _find(node: Node, type: String) -> Node:
	if node.is_class(type):
		return node
	for child in node.get_children():
		var hit := _find(child, type)
		if hit:
			return hit
	return null


static func _relative(node: Node3D, root: Node) -> Transform3D:
	var xf := Transform3D.IDENTITY
	var n: Node = node
	while n != null and n != root:
		if n is Node3D:
			xf = n.transform * xf
		n = n.get_parent()
	return xf


static func _skinned_meshes(root: Node, skeleton: Skeleton3D) -> Array[MeshInstance3D]:
	var out: Array[MeshInstance3D] = []
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		stack.append_array(n.get_children())
		var mi := n as MeshInstance3D
		if mi == null or mi.mesh == null:
			continue
		var target := mi.get_node_or_null(mi.skeleton)
		if target != skeleton and mi.get_parent() != skeleton:
			continue
		if mi.mesh.get_surface_count() > 0 and mi.mesh.surface_get_arrays(0)[Mesh.ARRAY_BONES] != null:
			out.append(mi)
	out.reverse()
	return out


## Maps a mesh's bone indices (skin bind indices) to shared slots.
static func _slots_for(mi: MeshInstance3D, skeleton: Skeleton3D, slot_key: Dictionary,
		slot_bone: PackedInt32Array, slot_bind: Array[Transform3D]) -> PackedInt32Array:
	var skin := mi.skin
	var count := skin.get_bind_count() if skin else skeleton.get_bone_count()
	var remap := PackedInt32Array()
	remap.resize(count)
	for i in count:
		var bone := i
		var bind: Transform3D
		if skin:
			var bind_name := skin.get_bind_name(i)
			bone = skeleton.find_bone(bind_name) if bind_name != &"" else skin.get_bind_bone(i)
			bind = skin.get_bind_pose(i)
		else:
			bind = skeleton.get_bone_global_rest(i).affine_inverse()
		if bone < 0:
			remap[i] = -1
			continue
		var key := "%d|%s" % [bone, str(bind)]
		if not slot_key.has(key):
			slot_key[key] = slot_bone.size()
			slot_bone.append(bone)
			slot_bind.append(bind)
		remap[i] = slot_key[key]
	return remap


## Returns [mesh, reach]: the mesh with slot indices in CUSTOM0 and weights in
## CUSTOM1, and the farthest a vertex sits from its main bone joint.
static func _bake_mesh(mi: MeshInstance3D, remap: PackedInt32Array, skeleton: Skeleton3D,
		slot_bone: PackedInt32Array, slot_bind: Array[Transform3D], materials: Dictionary = {}) -> Array:
	var src := mi.mesh
	var out := ArrayMesh.new()
	out.resource_name = mi.name
	var reach := 0.0
	var custom_flags := (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT) \
			| (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT)
	for s in src.get_surface_count():
		var arrays := src.surface_get_arrays(s)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var bones: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
		var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
		var per := bones.size() / verts.size()
		var c0 := PackedFloat32Array()
		var c1 := PackedFloat32Array()
		c0.resize(verts.size() * 4)
		c1.resize(verts.size() * 4)
		for v in verts.size():
			# Keep the four heaviest influences and renormalise.
			var best: Array = []
			for k in per:
				var w := weights[v * per + k]
				var slot := remap[bones[v * per + k]] if w > 0.0 else -1
				if slot >= 0:
					best.append([w, slot])
			best.sort_custom(func(a, b): return a[0] > b[0])
			best.resize(mini(best.size(), 4))
			var total := 0.0
			for e in best:
				total += e[0]
			for k in 4:
				var has := k < best.size() and total > 0.0
				c0[v * 4 + k] = float(best[k][1]) if has else 0.0
				c1[v * 4 + k] = best[k][0] / total if has else 0.0
			if not best.is_empty():
				# Vertex position in the main bone's joint space, at bind time.
				reach = maxf(reach, (slot_bind[best[0][1]] * verts[v]).length())
		arrays[Mesh.ARRAY_BONES] = null
		arrays[Mesh.ARRAY_WEIGHTS] = null
		arrays[Mesh.ARRAY_CUSTOM0] = c0
		arrays[Mesh.ARRAY_CUSTOM1] = c1
		out.add_surface_from_arrays(src.surface_get_primitive_type(s), arrays, [], {}, custom_flags)
		var mat := mi.get_active_material(s)
		# One crowd material per source material, so merging can tell which
		# surfaces belong together.
		if not materials.has(mat):
			materials[mat] = mat if mat is ShaderMaterial else make_material(mat)
		out.surface_set_material(s, materials[mat])
	return [out, reach]


## [[mesh node, bone, bone_from_mesh]] for every plain mesh that hangs from a
## BoneAttachment3D of the skeleton.
static func _attached_meshes(root: Node, skeleton: Skeleton3D) -> Array:
	var out := []
	var holders: Array[BoneAttachment3D] = []
	var search: Array[Node] = [root]
	while not search.is_empty():
		var n: Node = search.pop_back()
		search.append_array(n.get_children())
		var holder := n as BoneAttachment3D
		if holder == null:
			continue
		var target: Node = holder.get_parent()
		if holder.use_external_skeleton:
			target = holder.get_node_or_null(holder.external_skeleton)
		if target == skeleton:
			holders.append(holder)
	holders.reverse()
	for holder in holders:
		# Outside the scene tree an attachment has not looked its bone up yet.
		var bone := holder.bone_idx
		if bone < 0 or bone >= skeleton.get_bone_count() or (holder.bone_name != "" and skeleton.get_bone_name(bone) != holder.bone_name):
			bone = skeleton.find_bone(holder.bone_name)
		if bone < 0:
			continue
		var stack: Array[Node] = [holder]
		while not stack.is_empty():
			var n: Node = stack.pop_back()
			stack.append_array(n.get_children())
			var mi := n as MeshInstance3D
			if mi == null or mi.mesh == null or mi.skin != null or mi.mesh.get_surface_count() == 0:
				continue
			if (mi.mesh.surface_get_arrays(0) as Array)[Mesh.ARRAY_BONES] != null:
				continue
			# The attachment node sits on the bone, so the path up to it is the
			# mesh's place in the bone's space.
			var xf := Transform3D.IDENTITY
			var at: Node = mi
			while at != holder:
				if at is Node3D:
					xf = (at as Node3D).transform * xf
				at = at.get_parent()
			out.append([mi, bone, xf])
	return out


## False when the node or anything above it, up to but not counting the bake
## root, is hidden. The root itself may be a hidden template.
static func _shown(node: Node, root: Node) -> bool:
	var at := node
	while at != null and at != root:
		if at is Node3D and not (at as Node3D).visible:
			return false
		at = at.get_parent()
	return true


## Returns [mesh, source surfaces, reach] for a rigid mesh on one slot.
static func _bake_attachment(mi: MeshInstance3D, xf: Transform3D, slot: int, materials: Dictionary) -> Array:
	var out := ArrayMesh.new()
	out.resource_name = mi.name
	var sources := []
	var reach := 0.0
	var flags := (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT) \
			| (Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT)
	var turn := xf.basis.inverse().transposed()
	# A mirrored attachment (negative scale) turns its triangles inside out
	# once the mirror is baked into the vertices, so wind them back.
	var mirrored := xf.basis.determinant() < 0.0
	for s in mi.mesh.get_surface_count():
		var src := mi.mesh.surface_get_arrays(s)
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		var verts: PackedVector3Array = src[Mesh.ARRAY_VERTEX]
		var moved := PackedVector3Array()
		moved.resize(verts.size())
		var c0 := PackedFloat32Array()
		var c1 := PackedFloat32Array()
		c0.resize(verts.size() * 4)
		c1.resize(verts.size() * 4)
		var bones := PackedInt32Array()
		bones.resize(verts.size() * 4)
		for v in verts.size():
			moved[v] = xf * verts[v]
			reach = maxf(reach, moved[v].length())
			c0[v * 4] = slot
			c1[v * 4] = 1.0
		arrays[Mesh.ARRAY_VERTEX] = moved
		if src[Mesh.ARRAY_NORMAL] != null:
			var normals: PackedVector3Array = src[Mesh.ARRAY_NORMAL].duplicate()
			for v in normals.size():
				normals[v] = (turn * normals[v]).normalized()
			arrays[Mesh.ARRAY_NORMAL] = normals
		if src[Mesh.ARRAY_TANGENT] != null:
			var tangents: PackedFloat32Array = src[Mesh.ARRAY_TANGENT].duplicate()
			for v in tangents.size() / 4:
				var t := (xf.basis * Vector3(tangents[v * 4], tangents[v * 4 + 1], tangents[v * 4 + 2])).normalized()
				tangents[v * 4] = t.x
				tangents[v * 4 + 1] = t.y
				tangents[v * 4 + 2] = t.z
				if mirrored:
					tangents[v * 4 + 3] = -tangents[v * 4 + 3]
			arrays[Mesh.ARRAY_TANGENT] = tangents
		for a in [Mesh.ARRAY_COLOR, Mesh.ARRAY_TEX_UV, Mesh.ARRAY_TEX_UV2]:
			arrays[a] = src[a]
		var index: PackedInt32Array = src[Mesh.ARRAY_INDEX] if src[Mesh.ARRAY_INDEX] != null else PackedInt32Array(range(verts.size()))
		if mirrored:
			index = index.duplicate()
			for t in index.size() / 3:
				var swap := index[t * 3 + 1]
				index[t * 3 + 1] = index[t * 3 + 2]
				index[t * 3 + 2] = swap
		arrays[Mesh.ARRAY_INDEX] = index
		arrays[Mesh.ARRAY_CUSTOM0] = c0
		arrays[Mesh.ARRAY_CUSTOM1] = c1
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, flags)
		var mat := mi.get_active_material(s)
		if not materials.has(mat):
			materials[mat] = mat if mat is ShaderMaterial else make_material(mat)
		out.surface_set_material(s, materials[mat])
		# What the bake check skins: the same points, wholly on bind 0.
		var weights := PackedFloat32Array()
		weights.resize(verts.size() * 4)
		for v in verts.size():
			weights[v * 4] = 1.0
		var source := []
		source.resize(Mesh.ARRAY_MAX)
		source[Mesh.ARRAY_VERTEX] = moved
		source[Mesh.ARRAY_BONES] = bones
		source[Mesh.ARRAY_WEIGHTS] = weights
		sources.append(source)
	return [out, sources, reach]


## [[track, type, bone]] for every transform track that drives the skeleton.
static func _bone_tracks(anim: Animation, skeleton: Skeleton3D, anim_root: Node) -> Array:
	var out := []
	for tr in anim.get_track_count():
		var type := anim.track_get_type(tr)
		if type != Animation.TYPE_POSITION_3D and type != Animation.TYPE_ROTATION_3D and type != Animation.TYPE_SCALE_3D:
			continue
		var path := anim.track_get_path(tr)
		if path.get_subname_count() == 0:
			continue
		if anim_root != null:
			var target := anim_root.get_node_or_null(NodePath(path.get_concatenated_names()))
			if target != null and target != skeleton:
				continue
		var bone := skeleton.find_bone(path.get_subname(0))
		if bone >= 0:
			out.append([tr, type, bone])
	return out
