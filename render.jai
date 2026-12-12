release_surface_material_table :: (pbr: *PBR_Packed_Texture_Rendering) {
    if pbr.material_texture_gl_handle.value != 0 gl_delete_texture(pbr.material_texture_gl_handle);
    if pbr.material_buffer_gl_handle != 0 gl_delete_buffer(pbr.material_buffer_gl_handle);
    pbr.material_texture_gl_handle = .{};
    pbr.material_buffer_gl_handle = 0;
    array_free(pbr.material_table);
}

prepare_surface_material_table :: (pbr: *PBR_Packed_Texture_Rendering) {
    table: [..] Vector4;
    table.allocator = temp;
    count: int = 1;
    for item: pbr.opaque_renderables count = max(count, cast(int) item.local_to_world_index + 1);
    for item: pbr.transparent_renderables count = max(count, cast(int) item.renderable.local_to_world_index + 1);
    array_resize(*table, count * 3);
    for item: pbr.opaque_renderables write_surface_material_table(table, item.local_to_world_index, item.shading);
    for item: pbr.transparent_renderables write_surface_material_table(table, item.renderable.local_to_world_index, item.renderable.shading);
    gl_set_active_texture_unit(6);
    if pbr.material_buffer_gl_handle == 0 {
        pbr.material_buffer_gl_handle = gl_create_buffer();
        pbr.material_texture_gl_handle = gl_create_texture(.TEXTURE_BUFFER);
    }
    gl_bind_texture_to_binding_target_of_active_texture_unit(.TEXTURE_BUFFER, pbr.material_texture_gl_handle);
    if pbr.material_table.count != table.count ||
       memcmp(pbr.material_table.data, table.data, table.count * size_of(Vector4)) != 0 {
        gl_bind_buffer_to_binding_target(GL_TEXTURE_BUFFER, pbr.material_buffer_gl_handle);
        gl_allocate_storage_for_buffer_bound_to_binding_target(GL_TEXTURE_BUFFER,
            table.count * size_of(Vector4), table.data, GL_DYNAMIC_DRAW);
        gl_define_buffer_texture_for_active_texture_unit(GL_TEXTURE_BUFFER, .RGBA32F, pbr.material_buffer_gl_handle);
        gl_bind_buffer_to_binding_target(GL_TEXTURE_BUFFER, 0);
        array_copy(*pbr.material_table, table);
    }
}

write_surface_material_table :: (table: [] Vector4, index: u32, shading: Surface_Shading) {
    table[index * 3] = .{shading.specular_color.x, shading.specular_color.y,
        shading.specular_color.z, cast(float32) shading.model};
    table[index * 3 + 1] = .{shading.ambient_color.x, shading.ambient_color.y,
        shading.ambient_color.z, shading.shininess};
    table[index * 3 + 2] = .{shading.emission.x, shading.emission.y,
        shading.emission.z, cast(float32) shading.gloss_channel};
}

prepare_pbr_render :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    camera_position: Vector3,
    shadow_map_override: *Directional_Shadow_Map = null,
) {
    active_shadow_map := ifx shadow_map_override != null
        then shadow_map_override else *shadow_map;
    bind_packed_textures(base);
    prepare_surface_material_table(ptr);
    if has_reflection_cubemap {
        gl_enable_seamless_cubemap_sampling();
        gl_set_active_texture_unit(2);
        gl_bind_texture_to_binding_target_of_active_texture_unit(
            .TEXTURE_CUBE_MAP,
            reflection_cubemap.texture_gl_handle,
        );
    }
    if reflection_brdf_lut_gl_handle.value != 0 {
        gl_set_active_texture_unit(5);
        gl_bind_texture_to_binding_target_of_active_texture_unit(.TEXTURE_2D, reflection_brdf_lut_gl_handle);
    }
    if skylight.has_diffuse_irradiance_cubemap {
        gl_set_active_texture_unit(4);
        gl_bind_texture_to_binding_target_of_active_texture_unit(
            .TEXTURE_CUBE_MAP,
            skylight.diffuse_irradiance_cubemap.texture_gl_handle,
        );
    }
    if active_shadow_map.initialized {
        gl_set_active_texture_unit(3);
        gl_bind_texture_to_binding_target_of_active_texture_unit(
            .TEXTURE_2D,
            active_shadow_map.depth_texture_gl_handle,
        );
    }

    shader := renderer.shader_program_gl_handle;
    gl_bind_shader_program(shader);
    set_uniform(*renderer, *renderer.uniform_bindings.surface_materials, 6);

    set_uniform(*renderer, *renderer.uniform_bindings.camera_position, camera_position);
    set_uniform(*renderer, *renderer.uniform_bindings.num_active_lights, num_active_lights);
    set_uniform(*renderer, *renderer.uniform_bindings.use_reflection_cubemap, has_reflection_cubemap);
    set_uniform(*renderer, *renderer.uniform_bindings.environment_brdf, 5);
    set_uniform(*renderer, *renderer.uniform_bindings.use_environment_brdf, (reflection_brdf_lut_gl_handle.value != 0));
    set_uniform(*renderer, *renderer.uniform_bindings.reflection_max_mip_level, cast(float32) max(0, reflection_mip_count - 1));
    set_lights_uniform(*renderer, array_view(lights, 0, num_active_lights));
    set_uniform(*renderer, *renderer.uniform_bindings.num_active_spot_lights, num_active_spot_lights);
    set_spot_lights_uniform(*renderer, array_view(spot_lights, 0, num_active_spot_lights));
    set_directional_light_uniforms(*renderer, directional_light, active_shadow_map);
    set_uniform(*renderer, *renderer.uniform_bindings.debug_render_normals, debug_render_normals);
    set_uniform(*renderer, *renderer.uniform_bindings.packed_texture_max_mip_level, cast(float32) packed_texture_max_mip_level);
    set_uniform(*renderer, *renderer.uniform_bindings.ambient_strength, ambient_strength);
    set_uniform(*renderer, *renderer.uniform_bindings.diffuse_irradiance_cubemap, 4);
    set_uniform(*renderer, *renderer.uniform_bindings.use_diffuse_irradiance_cubemap, skylight.has_diffuse_irradiance_cubemap);
    set_uniform(*renderer, *renderer.uniform_bindings.skylight_enabled, skylight.enabled);
    set_uniform(*renderer,*renderer.uniform_bindings.skylight_color,skylight.color);
    set_uniform(*renderer,*renderer.uniform_bindings.skylight_intensity,skylight.intensity);
    set_uniform(*renderer,*renderer.uniform_bindings.skylight_fallback_radiance,skylight.fallback_radiance);
    set_uniform(*renderer, *renderer.uniform_bindings.pbr_transparency_pass, 0);

    gl_unbind_shader_program();
}

PBR_Renderable_Filter :: #type (object_index: u32, user_data: *void) -> bool;

PBR_Transparency_Pass :: enum s32 { ALL; OPAQUE_COVERAGE; FRACTIONAL_COVERAGE; TRANSMISSION; }

set_pbr_transparency_pass :: (renderer:*Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderer, pass:PBR_Transparency_Pass) {
    gl_bind_shader_program(renderer.shader_program_gl_handle);
    set_uniform(renderer, *renderer.uniform_bindings.pbr_transparency_pass, cast(s32)pass);
    gl_unbind_shader_program();
}

pbr_renderable_has_transmission :: (renderable:*Camera_Per_Object_Transform_Pbr_Packed_Texture_Renderable)->bool {
    return renderable.glass_parameters.count>0 && renderable.glass_parameters[0].x>0;
}

render_pbr_opaque :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    camera_position: Vector3,
    shadow_map_override: *Directional_Shadow_Map = null,
    filter: PBR_Renderable_Filter = null,
    filter_data: *void = null,
) {
    prepare_pbr_render(ptr, camera_position, shadow_map_override);
    gl_disable_blending();
    gl_discard_fragments_that_fail_depth_test();
    gl_set_depth_test_pass_condition(.LESS);
    gl_set_depth_writes(GL_TRUE);

    for opaque_renderables {
        if filter != null && !filter(it.object_index, filter_data) continue;
        queue_render(*renderer, it);
    }
    render(*renderer);

    // BLEND materials can contain completely opaque texels. Draw those with
    // depth writes before any fractional coverage, regardless of mesh/triangle
    // order. Transmission surfaces must remain in the transparent pass.
    set_pbr_transparency_pass(*renderer,.OPAQUE_COVERAGE);
    for *item:transparent_renderables {
        if filter!=null && !filter(item.renderable.object_index,filter_data) continue;
        if pbr_renderable_has_transmission(*item.renderable) continue;
        queue_render(*renderer,item.renderable);
    }
    render(*renderer);
    set_pbr_transparency_pass(*renderer,.ALL);
}

render_pbr_transparent :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    camera_position: Vector3,
    shadow_map_override: *Directional_Shadow_Map = null,
    filter: PBR_Renderable_Filter = null,
    filter_data: *void = null,
) {
    if transparent_renderables.count > 0 {
        prepare_pbr_render(ptr, camera_position, shadow_map_override);

        sorted: [..] Transparent_PBR_Renderable;
        defer array_free(sorted);
        for transparent_renderables {
            if filter != null && !filter(it.renderable.object_index, filter_data) continue;
            array_add(*sorted, it);
        }

        for i: 1..sorted.count - 1 {
            item := sorted[i];
            item_distance := pbr_sort_distance_squared(camera_position, item.sort_position);
            j := i;
            while j > 0 {
                previous_distance := pbr_sort_distance_squared(camera_position, sorted[j - 1].sort_position);
                if previous_distance >= item_distance break;
                sorted[j] = sorted[j - 1];
                j -= 1;
            }
            sorted[j] = item;
        }

        gl_enable_blending();
        // The PBR shader outputs one straight-alpha color, not dual-source
        // color/transmittance outputs.
        gl_set_separate_blend_equation_factors(.SRC_ALPHA, .ONE_MINUS_SRC_ALPHA, .ONE, .ONE_MINUS_SRC_ALPHA);
        gl_set_depth_writes(GL_FALSE);
        active_pass:=PBR_Transparency_Pass.FRACTIONAL_COVERAGE;
        set_pbr_transparency_pass(*renderer,active_pass);

        for *item:sorted {
            pass:=ifx pbr_renderable_has_transmission(*item.renderable) then PBR_Transparency_Pass.TRANSMISSION else .FRACTIONAL_COVERAGE;
            if pass!=active_pass {
                render(*renderer);
                set_pbr_transparency_pass(*renderer,pass);
                active_pass=pass;
            }
            queue_render(*renderer, item.renderable);
        }
        render(*renderer);
        set_pbr_transparency_pass(*renderer,.ALL);

        gl_set_depth_writes(GL_TRUE);
        gl_set_blend_equation_factors(.SRC_ALPHA, .ONE_MINUS_SRC_ALPHA);
        gl_disable_blending();
    }
}

render_pbr :: (
    using ptr: *PBR_Packed_Texture_Rendering,
    camera_position: Vector3,
    shadow_map_override: *Directional_Shadow_Map = null,
    filter: PBR_Renderable_Filter = null,
    filter_data: *void = null,
) {
    render_pbr_opaque(ptr, camera_position, shadow_map_override, filter, filter_data);
    render_pbr_transparent(ptr, camera_position, shadow_map_override, filter, filter_data);
}
