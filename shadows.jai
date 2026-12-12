make_directional_light_view_matrix :: (direction: Vector3, center: Vector3, distance_from_center: float) -> Matrix4 {
    forward := normalize(direction);
    up_reference := WORLD_UP;
    if abs(dot(forward, up_reference)) > 0.95 up_reference = WORLD_FORWARD;

    right := normalize(cross(forward, up_reference));
    up := cross(right, forward);
    eye := center - forward * distance_from_center;

    result := Matrix4_Identity;
    result.coef[0][0] = right.x;
    result.coef[0][1] = right.y;
    result.coef[0][2] = right.z;
    result.coef[0][3] = -dot(right, eye);

    result.coef[1][0] = up.x;
    result.coef[1][1] = up.y;
    result.coef[1][2] = up.z;
    result.coef[1][3] = -dot(up, eye);

    result.coef[2][0] = -forward.x;
    result.coef[2][1] = -forward.y;
    result.coef[2][2] = -forward.z;
    result.coef[2][3] = dot(forward, eye);

    return result;
}

make_directional_light_clip_matrix :: (direction: Vector3, center: Vector3, half_extent: float, depth_extent: float) -> Matrix4 {
    world_to_light := make_directional_light_view_matrix(direction, center, depth_extent * 0.5);
    light_to_clip := orthographic_projection_matrix(
        left = -half_extent,
        right = half_extent,
        bottom = -half_extent,
        top = half_extent,
        near = -depth_extent,
        far = depth_extent,
        depth_range_01 = false
    );
    return light_to_clip * world_to_light;
}

init :: (using shadow_map: *Directional_Shadow_Map) {
    changes:=gl_start_state_recording();
    defer gl_restore_state_changes(changes);
    /*
    keep this consistent with the primary PBR renderer: shader sources are
    embedded at compile time, so a packaged viewer does not depend on the
    repository's source-shader directory being present at runtime.
    */
    vertex_shader_source := #run read_entire_file(
        tprint("%../opengl/shaders/generated/directional_shadow_depth.vert", #filepath)
    );
    fragment_shader_source := #run read_entire_file(
        tprint("%../opengl/shaders/generated/directional_shadow_depth.frag", #filepath)
    );

    shadow_shader_program, shader_ok := create_shader_program(vertex_shader_source, fragment_shader_source);
    if !shader_ok {
        log_error("Failed to create directional shadow shader; directional shadows are disabled");
        return;
    }
    shader_program_gl_handle = shadow_shader_program;
    world_to_light_clip_uniform_location.value = gl_get_uniform_location_in_shader_program(
        shader_program_gl_handle,
        "world_to_light_clip",
    );

    framebuffer_gl_handle = gl_create_empty_framebuffer();

    depth_texture_gl_handle = gl_create_texture(.TEXTURE_2D);
    gl_bind_texture_to_binding_target_of_active_texture_unit(.TEXTURE_2D, depth_texture_gl_handle);
    gl_define_texture_2d_image_for_active_texture_unit(
        GL_TEXTURE_2D,
        0,
        .DEPTH_COMPONENT,
        SHADOW_MAP_SIZE,
        SHADOW_MAP_SIZE,
        0,
        .DEPTH_COMPONENT,
        .FLOAT,
        null,
    );
    gl_set_integer_parameter_for_texture_bound_to_binding_target_of_active_texture_unit(
        GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    gl_set_integer_parameter_for_texture_bound_to_binding_target_of_active_texture_unit(
        GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    gl_set_integer_parameter_for_texture_bound_to_binding_target_of_active_texture_unit(
        GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_BORDER);
    gl_set_integer_parameter_for_texture_bound_to_binding_target_of_active_texture_unit(
        GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_BORDER);

    border_color := float32.[1.0, 1.0, 1.0, 1.0];
    gl_set_float_vector_parameter_for_texture_bound_to_binding_target_of_active_texture_unit(
        GL_TEXTURE_2D,
        GL_TEXTURE_BORDER_COLOR,
        border_color.data,
    );

    gl_bind_framebuffer_to_binding_target(.FRAMEBUFFER, framebuffer_gl_handle);
    gl_attach_2d_texture_image_to_framebuffer_bound_to_binding_target(
        .FRAMEBUFFER,
        .DEPTH_ATTACHMENT,
        .TEXTURE_2D,
        depth_texture_gl_handle,
        0,
    );

    initialized = gl_is_bound_framebuffer_complete(.FRAMEBUFFER);
    if !initialized {
        log_error("Directional shadow framebuffer is incomplete");
    }


}

deinit :: (using shadow_map: *Directional_Shadow_Map) {
    if shader_program_gl_handle != 0 gl_delete_shader_program(shader_program_gl_handle);
    if depth_texture_gl_handle.value != 0 gl_delete_texture(depth_texture_gl_handle);
    if framebuffer_gl_handle != 0 gl_delete_framebuffer(framebuffer_gl_handle);
    shadow_map.* = .{};
}

render_directional_shadow_map :: (
    using shadow_map: *Directional_Shadow_Map,
    renderer: *Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer,
    renderables: [] Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderable,
    world_to_light_clip_matrix: Matrix4,
    clear_depth: bool = true,
    filter: PBR_Renderable_Filter = null,
    filter_data: *void = null,
) {
    if !initialized return;

    world_to_light_clip = world_to_light_clip_matrix;

    changes:=gl_start_state_recording();
    defer gl_restore_state_changes(changes);


    gl_set_viewport_rectangle(0, 0, SHADOW_MAP_SIZE, SHADOW_MAP_SIZE);
    gl_bind_framebuffer_to_binding_target(.FRAMEBUFFER, framebuffer_gl_handle);
    if clear_depth gl_clear_depth_buffer();

    gl_bind_shader_program(shader_program_gl_handle);
    gl_set_uniform_on_bound_shader_program(world_to_light_clip_uniform_location, world_to_light_clip);

    upload_local_to_world_matrices_to_bound_shader_program(renderer);

    shadow_vertex_array := gl_create_vertex_array();
    gl_bind_vertex_array(shadow_vertex_array);
    bind_directional_shadow_attributes(shader_program_gl_handle, renderer);

    // Retain the already uploaded triangle indices when the caster list is
    // unchanged. Copying every triangle index here used to cost tens of
    // milliseconds per frame for a large, otherwise static scene.
    object_indices: [..] u32;
    defer array_free(object_indices);
    for renderables {
        if filter != null && !filter(it.object_index, filter_data) continue;
        array_add(*object_indices, it.object_index);
    }
    index_count := prepare_index_buffer_for_objects(*renderer.psr, object_indices);
    gl_draw_indexed_vertices_from_bound_vertex_array(
        .TRIANGLES,
        index_count,
        GL_UNSIGNED_INT,
        cast(*void) 0,
    );

    gl_unbind_vertex_array();
    gl_delete_vertex_array(shadow_vertex_array);
    gl_unbind_shader_program();
}

bind_directional_shadow_attributes :: (
    shader: GL_Shader_Program_Handle,
    renderer: *Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer
) {
    local_to_world_location := gl_get_vertex_attribute_location_in_shader_program(
        shader,
        "local_to_world_index",
    );
    if local_to_world_location >= 0 {
        gl_bind_buffer_to_binding_target(GL_ARRAY_BUFFER, renderer.local_to_world_index_buffer_gl_handle);
        gl_enable_vertex_attribute_array(xx local_to_world_location);
        gl_define_integer_vertex_attribute_pointer(
            xx local_to_world_location,
            1,
            GL_UNSIGNED_INT,
            0,
            null,
        );
    }

    position_location := gl_get_vertex_attribute_location_in_shader_program(shader, "position");
    if position_location >= 0 {
        gl_bind_buffer_to_binding_target(GL_ARRAY_BUFFER, renderer.positions_buffer_gl_handle);
        gl_enable_vertex_attribute_array(xx position_location);
        gl_define_vertex_attribute_pointer(
            xx position_location,
            3,
            GL_FLOAT,
            GL_FALSE,
            0,
            null,
        );
    }
}

set_directional_light_uniforms :: (
    renderer:*Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer,
    light:Directional_Light, shadow_map:*Directional_Shadow_Map
) {
    set_uniform(renderer,*renderer.uniform_bindings.directional_light.direction,normalize(light.direction));
    set_uniform(renderer,*renderer.uniform_bindings.directional_light.color,light.color);
    set_uniform(renderer,*renderer.uniform_bindings.directional_light.intensity,light.intensity);
    set_uniform(renderer,*renderer.uniform_bindings.directional_light.enabled,light.enabled);
    set_uniform(renderer,*renderer.uniform_bindings.directional_shadow_map,3);
    set_uniform(renderer,*renderer.uniform_bindings.use_directional_shadow_map,light.enabled && light.casts_shadows && shadow_map.initialized);
    set_uniform(renderer,*renderer.uniform_bindings.world_to_light_clip,shadow_map.world_to_light_clip);
}
