extends SceneTree
## Checks, with the engine's motion vector debug view, that motion vectors
## follow the baked animation. Needs the Forward+ renderer:
##   godot --path . --rendering-driver vulkan --fixed-fps 30 -s tests/motion_vector_check.gd
## A character runs on the spot, so any motion drawn on it comes from its pose.

var _failed := 0


func _initialize() -> void:
	root.size = Vector2i(480, 360)
	root.debug_draw = Viewport.DEBUG_DRAW_MOTION_VECTORS
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.look_at_from_position(Vector3(0, 1.2, 3.2), Vector3(0, 1.0, 0))
	var body := MobMannequin.build()
	var rig := MobBaker.bake(body)
	body.free()
	for mode in [[0, false], [0, true], [1, false], [1, true]]:
		var crowd := MobCrowd.new()
		crowd.rig = rig
		crowd.culling = mode[0]
		crowd.far_distance = 0.0
		crowd.animated_motion_vectors = mode[1]
		root.add_child(crowd)
		crowd.add_member(Transform3D.IDENTITY, &"run")
		var arrows := await _arrows(Callable())
		_report("crowd, %s, animated motion vectors %s" % ["per member" if mode[0] == 1 else "cells", "on" if mode[1] else "off"], arrows, mode[1])
		crowd.free()
		await process_frame
	# Direct mode: the game writes rows every frame, and that is enough.
	var batch := MobBatch.new()
	batch.rig = rig
	batch.capacity = 4
	batch.bounds = AABB(Vector3(-4, -1, -4), Vector3(8, 4, 8))
	root.add_child(batch)
	var buffer := PackedFloat32Array()
	buffer.resize(4 * 20)
	var clip := rig.find_clip(&"run")
	var phase := [0.0]
	var arrows := await _arrows(func() -> void:
		phase[0] += 1.0
		MobBatch.write(buffer, 0, Transform3D.IDENTITY, Color.WHITE, rig.get_row(clip, phase[0]))
		batch.set_buffer(buffer, 1))
	_report("direct mode, rows written every frame", arrows, true)
	print("motion vector check: %d failed" % _failed)
	quit(1 if _failed > 0 else 0)


## Runs a few frames and counts the pixels of the debug view's motion arrows.
func _arrows(each_frame: Callable) -> int:
	for i in 12:
		if each_frame.is_valid():
			each_frame.call()
		await process_frame
	# Once more inside the frame that is about to be drawn and read back.
	if each_frame.is_valid():
		each_frame.call()
	await RenderingServer.frame_post_draw
	var img := root.get_texture().get_image()
	var count := 0
	for y in img.get_height():
		for x in img.get_width():
			var c := img.get_pixel(x, y)
			if c.r > 0.75 and c.g > 0.55 and c.b < 0.45:
				count += 1
	return count


func _report(label: String, arrows: int, want_motion: bool) -> void:
	var ok := arrows > 20 if want_motion else arrows == 0
	print("%s %s: %d motion arrow pixels" % ["ok  " if ok else "FAIL", label, arrows])
	if not ok:
		_failed += 1
