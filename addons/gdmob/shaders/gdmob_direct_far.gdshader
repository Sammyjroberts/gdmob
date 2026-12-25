// Far tier for direct mode: two influences, no frame interpolation,
// no crossfade. About a sixth of the texture reads of the near shader.
shader_type spatial;

#define GDMOB_DIRECT
#define GDMOB_INFLUENCES 2
#define GDMOB_NO_INTERPOLATION
#define GDMOB_NO_CROSSFADE
#include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"

uniform vec4 albedo : source_color = vec4(1.0);
uniform sampler2D albedo_texture : source_color, hint_default_white;
uniform float roughness : hint_range(0.0, 1.0) = 0.8;
uniform float metallic : hint_range(0.0, 1.0) = 0.0;

void vertex() {
	gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
}

void fragment() {
	vec4 tex = texture(albedo_texture, UV);
	ALBEDO = albedo.rgb * tex.rgb * COLOR.rgb;
	ROUGHNESS = roughness;
	METALLIC = metallic;
}
