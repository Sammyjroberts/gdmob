// Standard gdmob crowd material: albedo colour and map, per-member tint.
// This variant keeps the PBR maps; see gdmob_surface.gdshaderinc.
shader_type spatial;

#define GDMOB_MAPS
#include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"
#include "res://addons/gdmob/shaders/gdmob_surface.gdshaderinc"

void vertex() {
	gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
}
