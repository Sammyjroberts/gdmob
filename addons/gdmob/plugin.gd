@tool
extends EditorPlugin
## Editor entry point. Adds "Bake gdmob Rig" to the Project > Tools menu.

const MENU := "Bake gdmob Rig from Selected Scene..."

var _dialog: EditorFileDialog


func _enter_tree() -> void:
	add_tool_menu_item(MENU, _on_bake_pressed)


func _exit_tree() -> void:
	remove_tool_menu_item(MENU)
	if _dialog:
		_dialog.queue_free()


func _on_bake_pressed() -> void:
	var picked := EditorInterface.get_selection().get_selected_nodes()
	if picked.is_empty():
		push_warning("gdmob: select the root of a character (with a Skeleton3D and an AnimationPlayer) first.")
		return
	if _dialog == null:
		_dialog = EditorFileDialog.new()
		_dialog.file_mode = EditorFileDialog.FILE_MODE_SAVE_FILE
		_dialog.add_filter("*.res", "gdmob rig")
		_dialog.file_selected.connect(_on_path_chosen)
		EditorInterface.get_base_control().add_child(_dialog)
	_dialog.popup_file_dialog()


func _on_path_chosen(path: String) -> void:
	var picked := EditorInterface.get_selection().get_selected_nodes()
	if picked.is_empty():
		return
	var rig := MobBaker.bake(picked[0])
	if rig == null:
		return
	var err := ResourceSaver.save(rig, path)
	if err != OK:
		push_error("gdmob: could not save %s (error %d)" % [path, err])
	else:
		print("gdmob: baked %d clips, %d bones, %d frames to %s" % [rig.clips.size(), rig.slot_count, rig.frame_total, path])
