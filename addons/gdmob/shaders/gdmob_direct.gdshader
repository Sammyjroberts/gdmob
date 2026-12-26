// Standard material for direct mode: the game packs pose rows into
// INSTANCE_CUSTOM itself (see MobBatch). Albedo colour and map, tint.
shader_type spatial;

#define GDMOB_DIRECT
#include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"
#include "res://addons/gdmob/shaders/gdmob_surface.gdshaderinc"

void vertex() {
	gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
}
