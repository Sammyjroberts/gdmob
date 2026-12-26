// The surface of the standard gdmob materials, shared by every variant.
// Without GDMOB_MAPS it is albedo colour and map only, the cheapest thing
// that looks right. With it, the usual PBR maps of a StandardMaterial3D are
// kept: normal, roughness, metallic, ambient occlusion and emission.
// GDMOB_MAPS_FAR drops the normal map and occlusion, which nobody can see on
// a far body, and keeps the rest so a far body does not change colour or
// lose its glow as it crosses the tier line.

uniform vec4 albedo : source_color = vec4(1.0);
uniform sampler2D albedo_texture : source_color, hint_default_white;
uniform float roughness : hint_range(0.0, 1.0) = 0.8;
uniform float metallic : hint_range(0.0, 1.0) = 0.0;

#ifdef GDMOB_MAPS
// Each mask picks the channel a map is read from, so one packed ORM texture
// can feed all three.
uniform sampler2D roughness_texture : hint_default_white;
uniform vec4 roughness_channel = vec4(1.0, 0.0, 0.0, 0.0);
uniform sampler2D metallic_texture : hint_default_white;
uniform vec4 metallic_channel = vec4(1.0, 0.0, 0.0, 0.0);
uniform vec4 emission : source_color = vec4(0.0, 0.0, 0.0, 1.0);
uniform sampler2D emission_texture : source_color, hint_default_black;
uniform float emission_energy = 1.0;
// 0 adds the map to the emission colour, 1 multiplies them.
uniform float emission_multiply : hint_range(0.0, 1.0) = 0.0;
#ifndef GDMOB_MAPS_FAR
uniform sampler2D normal_texture : hint_normal;
uniform float normal_scale = 1.0;
uniform sampler2D ao_texture : hint_default_white;
uniform vec4 ao_channel = vec4(1.0, 0.0, 0.0, 0.0);
uniform float ao_light_affect : hint_range(0.0, 1.0) = 0.0;
#endif
#endif

void fragment() {
	vec4 tex = texture(albedo_texture, UV);
	ALBEDO = albedo.rgb * tex.rgb * COLOR.rgb;
#ifdef GDMOB_MAPS
	ROUGHNESS = roughness * dot(texture(roughness_texture, UV), roughness_channel);
	METALLIC = metallic * dot(texture(metallic_texture, UV), metallic_channel);
	vec3 glow = texture(emission_texture, UV).rgb;
	EMISSION = mix(emission.rgb + glow, emission.rgb * glow, emission_multiply) * emission_energy;
#ifndef GDMOB_MAPS_FAR
	NORMAL_MAP = texture(normal_texture, UV).rgb;
	NORMAL_MAP_DEPTH = normal_scale;
	AO = dot(texture(ao_texture, UV), ao_channel);
	AO_LIGHT_AFFECT = ao_light_affect;
#endif
#else
	ROUGHNESS = roughness;
	METALLIC = metallic;
#endif
}
