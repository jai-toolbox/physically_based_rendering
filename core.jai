SHADOW_MAP_SIZE :: 2048;

MAX_LIGHTS      :: MAX_POINT_LIGHTS;
Light           :: Point_Light;

/*
lighting mobility note for future light baking:

The important split is light mobility vs receiver mobility.

    static light  -> static receiver  : bake into lightmaps/probes; do not also evaluate that light at runtime for that receiver
    static light  -> dynamic receiver : runtime direct light or sample baked probes/volumes
    dynamic light -> static receiver  : runtime light, because the light changes
    dynamic light -> dynamic receiver : runtime light

Shadows have a similar caster/receiver split:
static caster + static receiver under static light can be baked; any dynamic caster/receiver interaction needs a runtime shadow or approximation.

When we add baked lighting, avoid making the shader decide the whole matrix. The CPU should split renderables/lights into queues and upload only the relevant realtime light lists. Static baked renderables should sample baked diffuse lighting and then add runtime dynamic/mixed contributions, while dynamic renderables use realtime lights and/or probes.
*/

Directional_Shadow_Map :: struct {
    framebuffer_gl_handle: GL_Framebuffer_Handle;
    depth_texture_gl_handle: GL_Texture_Handle(.TEXTURE_2D);
    shader_program_gl_handle: GL_Shader_Program_Handle;
    world_to_light_clip_uniform_location: GL_Uniform_Location(Matrix4);
    world_to_light_clip: Matrix4 = Matrix4_Identity;
    initialized := false;
}

/*
Global diffuse image-based light. The cubemap is borrowed from the application
that owns the sky resources. When it is unavailable, fallback_radiance keeps
the light useful in projects that do not render a skybox.
*/
Skylight :: struct {
    diffuse_irradiance_cubemap: Cubemap;
    has_diffuse_irradiance_cubemap := false;
    fallback_radiance := Vector3.{0.03, 0.03, 0.03};
    color := Vector3.{1.0, 1.0, 1.0};
    intensity: float32 = 1.0;
    enabled := false;
}

// the main thing
PBR_Packed_Texture_Rendering :: struct {
    material_buffer_gl_handle: GL_Buffer_Handle;
    material_texture_gl_handle: GL_Texture_Handle(.TEXTURE_BUFFER);
    material_table: [..] Vector4;
    renderer: Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer;
    opaque_renderables: [..] Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderable;
    transparent_renderables: [..] Transparent_PBR_Renderable;

    using #as base: Packed_Texture_Rendering_Base;

    lights: [MAX_LIGHTS] Light;
    num_active_lights: s32 = 0;
    spot_lights: [MAX_SPOT_LIGHTS] Spot_Light;
    num_active_spot_lights: s32 = 0;
    point_light_gizmos: [..] Camera_Per_Object_Transform_Color_Renderable;
    spot_light_gizmos: [..] Camera_Per_Object_Transform_Color_Renderable;
    loaded_any_scene_light := false;

    reflection_cubemap: Cubemap;
    has_reflection_cubemap := false;
    reflection_mip_count: s32 = 1;
    reflection_brdf_lut_gl_handle: GL_Texture_Handle(.TEXTURE_2D);
    skylight: Skylight;
    ambient_strength: float32 = 0.03;
    world_background_color := Vector3.{0.05, 0.05, 0.08};
    debug_render_normals := false;

    directional_light: Directional_Light = .{
        direction = .{-0.4, -1.0, -0.35}, color = .{1.0, 0.96, 0.88},
        intensity = 2.0, enabled = false,
    };
    shadow_map: Directional_Shadow_Map;
}

// Borrows resources owned by the caller. Release them after all renderers
// using the environment have stopped rendering.
set_environment_reflections :: (pbr: *PBR_Packed_Texture_Rendering, environment: Environment_Reflections) {
    pbr.reflection_cubemap = environment.cubemap;
    pbr.has_reflection_cubemap = environment.cubemap.texture_gl_handle.value != 0;
    pbr.reflection_mip_count = environment.mip_count;
    pbr.reflection_brdf_lut_gl_handle = environment.brdf_lut_gl_handle;
}

PBR_ALPHA_MODE_OPAQUE :: 0.0;
PBR_ALPHA_MODE_MASK   :: 1.0;
PBR_ALPHA_MODE_BLEND  :: 2.0;

Transparent_PBR_Renderable :: struct {
    renderable: Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderable;
    sort_position: Vector3;
}

/*
Complete CPU representation of one PBR primitive. It deliberately contains no
renderer indices, OpenGL handles, or backend state, so glTF jobs can construct
it away from the graphics thread.
*/
PBR_Packed_Texture_Primitive :: struct {
    shading: Surface_Shading;
    source_object_index: s32 = -1;
    source_material_index: s32 = -1;
    source_node_index: s32 = -1;
    source_mesh_primitive_index: s32 = -1;
    indices: [..] u32;
    positions: [..] Vector3;
    normals: [..] Vector3;
    tangents: [..] Vector4;
    texture_coordinates_0: [..] Vector4;
    texture_coordinates_1: [..] Vector4;
    base_color_factors: [..] Vector4;
    material_parameters: [..] Vector4;
    glass_parameters: [..] Vector4;
    volume_parameters: [..] Vector4;
    alpha_parameters: [..] Vector4; // xy alpha, zw specular UV
    specular_parameters: [..] Vector4; // strength, channel, page, bounds
    base_color_texture_bindings: [..] [2] s32;
    normal_texture_bindings: [..] [2] s32;
    metallic_roughness_texture_bindings: [..] [2] s32;
    ambient_occlusion_texture_bindings: [..] [2] s32;

    local_to_model: Matrix4 = Matrix4_Identity;
    local_center: Vector3;
    local_bounds_min: Vector3;
    local_bounds_max: Vector3;
    has_local_bounds: bool;
    is_transparent: bool;
}

PBR_Packed_Texture_Model :: struct {
    primitives: [..] PBR_Packed_Texture_Primitive;
}

deinit :: (primitive: *PBR_Packed_Texture_Primitive) {
    array_free(primitive.indices);
    array_free(primitive.positions);
    array_free(primitive.normals);
    array_free(primitive.tangents);
    array_free(primitive.texture_coordinates_0);
    array_free(primitive.texture_coordinates_1);
    array_free(primitive.base_color_factors);
    array_free(primitive.material_parameters);
    array_free(primitive.glass_parameters);
    array_free(primitive.volume_parameters);
    array_free(primitive.alpha_parameters);
    array_free(primitive.specular_parameters);
    array_free(primitive.base_color_texture_bindings);
    array_free(primitive.normal_texture_bindings);
    array_free(primitive.metallic_roughness_texture_bindings);
    array_free(primitive.ambient_occlusion_texture_bindings);
    primitive.* = .{};
}

deinit :: (model: *PBR_Packed_Texture_Model) {
    for *primitive: model.primitives deinit(primitive);
    array_free(model.primitives);
    model.* = .{};
}

PBR_Model_Renderable :: struct {
    source_object_index: s32 = -1;
    source_material_index: s32 = -1;
    source_node_index: s32 = -1;
    source_mesh_primitive_index: s32 = -1;
    is_transparent: bool;
    index: int;
    local_to_model: Matrix4;
    local_center: Vector3;
    local_bounds_min: Vector3;
    local_bounds_max: Vector3;
    has_local_bounds: bool;
}

PBR_Model_Instance :: struct {
    renderables: [..] PBR_Model_Renderable;
}

init :: (using ptr: *PBR_Packed_Texture_Rendering, cubemap_for_reflection: Cubemap = .{}, has_cubemap_for_reflection: bool = false) {
    init(*renderer);
    init(*base);
    init(*shadow_map);
    ptr.reflection_cubemap = cubemap_for_reflection;
    ptr.has_reflection_cubemap = has_cubemap_for_reflection;

    gl_bind_shader_program(renderer.shader_program_gl_handle);
    set_uniform(*renderer, *renderer.uniform_bindings.packed_textures, 0);
    set_uniform(*renderer, *renderer.uniform_bindings.packed_texture_bounding_boxes, 1);
    set_uniform(*renderer, *renderer.uniform_bindings.reflection_cubemap, 2);
    set_uniform(*renderer, *renderer.uniform_bindings.use_reflection_cubemap, has_cubemap_for_reflection);
    set_uniform(*renderer, *renderer.uniform_bindings.reflection_strength, 0.75);
    gl_unbind_shader_program();
}

set_model_transform :: (using ptr: *PBR_Packed_Texture_Rendering, model: *PBR_Model_Instance, model_to_world: Matrix4) {
    for model.renderables {
        local_to_world := model_to_world * it.local_to_model;

        if it.is_transparent {
            if it.index < 0 || it.index >= transparent_renderables.count continue;
            transparent_renderables[it.index].sort_position = transform_point(local_to_world, it.local_center);
            set_local_to_world_matrix(*renderer, transparent_renderables[it.index].renderable, local_to_world);
        } else {
            if it.index < 0 || it.index >= opaque_renderables.count continue;
            set_local_to_world_matrix(*renderer, opaque_renderables[it.index], local_to_world);
        }
    }
}

add_light :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    position: Vector3,
    color: Vector3,
    range: float = 0.0,
    intensity: float = 1.0
) -> light_index: s32, success: bool {
    if num_active_lights >= MAX_LIGHTS {
        log("Cannot add light: maximum of % lights reached", MAX_LIGHTS);
        return 0, false;
    }
    lights[num_active_lights] = .{
        position = position,
        color = color,
        intensity = intensity,
        range = range,
        enabled = true,
    };
    index := num_active_lights;
    num_active_lights += 1;
    loaded_any_scene_light = true;
    return index, true;
}

add_spot_light :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    position: Vector3,
    direction: Vector3,
    color: Vector3,
    inner_angle_turns: float,
    outer_angle_turns: float,
    range: float,
    intensity: float = 1.0
) -> light_index: s32, success: bool {
    if num_active_spot_lights >= MAX_SPOT_LIGHTS {
        log("Cannot add spot light: maximum of % lights reached", MAX_SPOT_LIGHTS);
        return 0, false;
    }

    spot_lights[num_active_spot_lights] = .{
        position = position,
        direction = normalize(direction),
        color = color,
        intensity = intensity,
        inner_angle_turns = inner_angle_turns,
        outer_angle_turns = outer_angle_turns,
        range = range,
        enabled = true,
    };

    index := num_active_spot_lights;
    num_active_spot_lights += 1;
    loaded_any_scene_light = true;
    return index, true;
}

set_directional_light :: (using ptr: *PBR_Packed_Texture_Rendering, direction: Vector3, color: Vector3, intensity: float, casts_shadows: bool = true) {
    directional_light.direction = normalize(direction);
    directional_light.color = color;
    directional_light.intensity = intensity;
    directional_light.enabled = true;
    directional_light.casts_shadows = casts_shadows;
    loaded_any_scene_light = true;
}

set_skylight :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    color: Vector3,
    intensity: float32,
    enabled: bool = true,
) {
    skylight.color = color;
    skylight.intensity = intensity;
    skylight.enabled = enabled;
    loaded_any_scene_light = true;
}

ensure_fallback_directional_light :: (using ptr: *PBR_Packed_Texture_Rendering) {
    if loaded_any_scene_light return;
    set_directional_light(ptr, .{-0.4, -1.0, -0.35}, .{1.0, 0.96, 0.88}, 2.0, true);
    log("No glTF punctual lights found; using fallback directional light");
}

set_lights_uniform :: (renderer:*Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer, lights:[]Light) {
    assert(lights.count<=renderer.uniform_bindings.lights.count);
    for light,index:lights {
        set_uniform(renderer,*renderer.uniform_bindings.lights[index].position,light.position);
        set_uniform(renderer,*renderer.uniform_bindings.lights[index].color,light.color);
        set_uniform(renderer,*renderer.uniform_bindings.lights[index].intensity,light.intensity);
        set_uniform(renderer,*renderer.uniform_bindings.lights[index].range,light.range);
        set_uniform(renderer,*renderer.uniform_bindings.lights[index].enabled,light.enabled);
    }
}

set_spot_lights_uniform :: (renderer:*Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer, spot_lights:[]Spot_Light) {
    assert(spot_lights.count<=renderer.uniform_bindings.spot_lights.count);
    for light,index:spot_lights {
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].position,light.position);
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].direction,light.direction);
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].color,light.color);
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].intensity,light.intensity);
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].range,light.range);
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].inner_cos,cos_turns(light.inner_angle_turns));
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].outer_cos,cos_turns(light.outer_angle_turns));
        set_uniform(renderer,*renderer.uniform_bindings.spot_lights[index].enabled,light.enabled);
    }
}
