// Far tier for direct mode: two influences, no frame interpolation,
// no crossfade. About a sixth of the texture reads of the near shader.
// This variant keeps the PBR maps; see gdmob_surface.gdshaderinc.
shader_type spatial;

#define GDMOB_DIRECT
#define GDMOB_INFLUENCES 2
#define GDMOB_NO_INTERPOLATION
#define GDMOB_NO_CROSSFADE
#define GDMOB_NO_OVERLAY
#define GDMOB_MAPS
#define GDMOB_MAPS_FAR
#include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"
#include "res://addons/gdmob/shaders/gdmob_surface.gdshaderinc"

void vertex() {
	gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
}
