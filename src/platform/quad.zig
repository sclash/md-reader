//! The quad pipeline (DESIGN §7): one instanced draw of `render.draw_list.Instance`s per frame,
//! sampling the two glyph atlas pages. Owns the pipeline, the atlas textures and every buffer,
//! all created once (`create`); a frame only maps, copies and draws.
//!
//! Per frame (`record`), in one command buffer: a copy pass uploads the instances and each
//! page's dirty rectangles, then one render pass clears and draws. Uploads go through transfer
//! buffers mapped with `cycle = true`, so writing frame N+1's data never races frame N's copy.
//! Atlas textures are written with `cycle = false` (cycling would make the whole texture
//! undefined). That is safe because the atlas only rewrites free or evicted shelves: no instance
//! of the frame being recorded samples them (DESIGN §5), and an earlier frame still in flight
//! is ordered before the copy by the barrier SDL's Vulkan backend puts on the texture (one queue).
//!
//! Colours stay sRGB-encoded end to end and targets are UNORM, so the hardware blends encoded
//! values as Chrome's compositor does (ADR-021: linear-light blending drew text 17–20 % lighter
//! than GitHub on white).
//! Memory, reserved at `create`: instance buffer 12 MiB on the GPU plus its 12 MiB transfer
//! buffer, one transfer buffer per atlas page as large as the page (4 + 16 MiB), so a frame can
//! always upload a full page: 44 MiB. Written with `cycle = true` (all but the atlas textures),
//! SDL gives a resource still used by a frame in flight a new internal copy (SDL_gpu.h, "cycle"):
//! with SDL's default of 2 frames in flight, at most 3 copies, 132 MiB of address space in a
//! window (one frame at a time offscreen). Host-visible memory is touched only as far as a frame
//! writes it. Measured peak RSS at the first frame (offscreen, Intel, driver included): 38 MiB
//! for an empty document, 43.6 MiB for the 57 KB README.
//! Fault model: creation failures are logged and fatal (no pipeline, no reader); a failed map
//! or pass begin during a frame is `error.GpuFrame`.
const std = @import("std");
const c = @import("c_sdl");
const limits = @import("limits");
const render = @import("render");
const sdl = @import("sdl.zig");

const Instance = render.draw_list.Instance;
const assert = std.debug.assert;

/// SPIR-V words must be 4-byte aligned for vkCreateShaderModule; `@embedFile` guarantees only 1.
const vertex_spirv align(4) = @embedFile("quad.vert.spv").*;
const fragment_spirv align(4) = @embedFile("quad.frag.spv").*;

pub const Rect = struct { x: u16, y: u16, width: u16, height: u16 };

/// One atlas page's CPU copy and what changed in it since the last frame.
pub const Page = struct {
    pixels: []const u8,
    side_px: u16,
    bytes_per_pixel: u8,
    dirty: []const Rect,
};

pub const Frame = struct {
    instances: []const Instance,
    /// Consecutive runs of `instances` and their clips (`DrawList.finish`): one draw each.
    segments: []const render.draw_list.Segment,
    /// Mask (R8), then colour (RGBA8): the order of the fragment shader's samplers.
    pages: [2]Page,
    /// sRGB-encoded, straight alpha.
    clear_srgba: [4]u8,
};

/// What the rest of the program sees of SDL's GPU objects (gpu.zig casts its own SDL pointers to
/// these): opaque handles and our own enum, so no SDL type is visible outside `platform`.
pub const Device = opaque {};
pub const CommandBuffer = opaque {};
/// An `SDL_GPUTextureFormat` value, opaque to callers.
pub const TextureFormat = enum(c.SDL_GPUTextureFormat) { _ };
pub const Pipeline = opaque {};
pub const Buffer = opaque {};
pub const Sampler = opaque {};
pub const Texture = opaque {};
pub const TransferBuffer = opaque {};

/// The page formats, in `Frame.pages` order.
const page_formats = [2]c.SDL_GPUTextureFormat{ c.SDL_GPU_TEXTUREFORMAT_R8_UNORM, c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM };
const page_bytes_per_pixel = [2]u8{ 1, 4 };

const Uniforms = extern struct {
    viewport_px: [2]f32,
    padding: [2]u32 = .{ 0, 0 },
};

pub const QuadRenderer = struct {
    device: *Device,
    pipeline: *Pipeline,
    sampler: *Sampler,
    instance_buffer: *Buffer,
    instance_upload: *TransferBuffer,
    pages: [2]*Texture,
    page_uploads: [2]*TransferBuffer,

    pub const instance_bytes_max: u32 = limits.draw_instances_max * @sizeOf(Instance);

    /// `target_format` must be a UNORM format (ADR-021: blending happens on encoded values).
    pub fn create(handle: *Device, target: TextureFormat) error{GpuPipeline}!QuadRenderer {
        const device: *c.SDL_GPUDevice = @ptrCast(handle);
        const target_format = @intFromEnum(target);
        assert(target_format != c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB and target_format != c.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM_SRGB);
        var renderer: QuadRenderer = undefined;
        renderer.device = handle;
        renderer.pipeline = @ptrCast(try createPipeline(device, target_format));
        errdefer c.SDL_ReleaseGPUGraphicsPipeline(device, renderer.sdlPipeline());
        var sampler_info = std.mem.zeroes(c.SDL_GPUSamplerCreateInfo);
        sampler_info.min_filter = c.SDL_GPU_FILTER_NEAREST;
        sampler_info.mag_filter = c.SDL_GPU_FILTER_NEAREST;
        sampler_info.mipmap_mode = c.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST;
        sampler_info.address_mode_u = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        sampler_info.address_mode_v = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        sampler_info.address_mode_w = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        renderer.sampler = @ptrCast(c.SDL_CreateGPUSampler(device, &sampler_info) orelse return failed("SDL_CreateGPUSampler"));
        errdefer c.SDL_ReleaseGPUSampler(device, @ptrCast(renderer.sampler));
        renderer.instance_buffer = @ptrCast(try createBuffer(device, instance_bytes_max));
        errdefer c.SDL_ReleaseGPUBuffer(device, @ptrCast(renderer.instance_buffer));
        renderer.instance_upload = @ptrCast(try createUpload(device, instance_bytes_max));
        errdefer c.SDL_ReleaseGPUTransferBuffer(device, @ptrCast(renderer.instance_upload));
        var created: usize = 0;
        errdefer for (0..created) |index| {
            c.SDL_ReleaseGPUTexture(device, @ptrCast(renderer.pages[index]));
            c.SDL_ReleaseGPUTransferBuffer(device, @ptrCast(renderer.page_uploads[index]));
        };
        for (page_formats, page_bytes_per_pixel, &renderer.pages, &renderer.page_uploads) |format, bytes_per_pixel, *page, *upload| {
            page.* = @ptrCast(try createPageTexture(device, format));
            upload.* = @ptrCast(createUpload(device, pageUploadBytes(bytes_per_pixel)) catch |err| {
                c.SDL_ReleaseGPUTexture(device, @ptrCast(page.*));
                return err;
            });
            created += 1;
        }
        return renderer;
    }

    pub fn destroy(renderer: *QuadRenderer) void {
        const device = renderer.sdlDevice();
        for (renderer.pages, renderer.page_uploads) |page, upload| {
            c.SDL_ReleaseGPUTexture(device, @ptrCast(page));
            c.SDL_ReleaseGPUTransferBuffer(device, @ptrCast(upload));
        }
        c.SDL_ReleaseGPUTransferBuffer(device, @ptrCast(renderer.instance_upload));
        c.SDL_ReleaseGPUBuffer(device, @ptrCast(renderer.instance_buffer));
        c.SDL_ReleaseGPUSampler(device, @ptrCast(renderer.sampler));
        c.SDL_ReleaseGPUGraphicsPipeline(device, renderer.sdlPipeline());
        renderer.* = undefined;
    }

    /// Records the frame's uploads and its render pass into `command_buffer`, drawing into
    /// `target` (`size` px). On error the caller cancels or submits the buffer as SDL allows.
    pub fn record(
        renderer: *QuadRenderer,
        commands: *CommandBuffer,
        target: *Texture,
        size: sdl.SizePx,
        frame: Frame,
    ) error{GpuFrame}!void {
        const command_buffer: *c.SDL_GPUCommandBuffer = @ptrCast(commands);
        assert(frame.instances.len <= limits.draw_instances_max);
        assert(!size.isEmpty());
        try renderer.uploadFrame(commands, frame);

        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color_target.texture = @ptrCast(target);
        color_target.clear_color = clearColor(frame.clear_srgba);
        color_target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color_target.store_op = c.SDL_GPU_STOREOP_STORE;
        const pass = c.SDL_BeginGPURenderPass(command_buffer, &color_target, 1, null) orelse {
            sdl.logError("SDL_BeginGPURenderPass");
            return error.GpuFrame;
        };
        defer c.SDL_EndGPURenderPass(pass);
        if (frame.instances.len == 0) return;
        const uniforms: Uniforms = .{ .viewport_px = .{ @floatFromInt(size.width_px), @floatFromInt(size.height_px) } };
        c.SDL_PushGPUVertexUniformData(command_buffer, 0, &uniforms, @sizeOf(Uniforms));
        c.SDL_BindGPUGraphicsPipeline(pass, renderer.sdlPipeline());
        const vertex_binding = [_]c.SDL_GPUBufferBinding{.{ .buffer = @ptrCast(renderer.instance_buffer), .offset = 0 }};
        c.SDL_BindGPUVertexBuffers(pass, 0, &vertex_binding, vertex_binding.len);
        var samplers: [2]c.SDL_GPUTextureSamplerBinding = undefined;
        for (&samplers, renderer.pages) |*binding, page| binding.* = .{ .texture = @ptrCast(page), .sampler = @ptrCast(renderer.sampler) };
        c.SDL_BindGPUFragmentSamplers(pass, 0, &samplers, samplers.len);
        assert(frame.segments.len > 0 and frame.segments[frame.segments.len - 1].end == frame.instances.len);
        var first: u32 = 0;
        for (frame.segments) |segment| {
            assert(segment.end > first);
            defer first = segment.end;
            const scissor = scissorRect(segment.clip, size) orelse continue;
            c.SDL_SetGPUScissor(pass, &scissor);
            // A 4-vertex triangle strip per instance (shaders/quad.vert builds the corners).
            c.SDL_DrawGPUPrimitives(pass, 4, segment.end - first, 0, first);
        }
    }

    /// A segment's scissor: its clip within the target (the whole target without one), or null
    /// when nothing of it is on the target.
    fn scissorRect(clip: ?render.draw_list.ClipRect, size: sdl.SizePx) ?c.SDL_Rect {
        const width: i64 = size.width_px;
        const height: i64 = size.height_px;
        const box = clip orelse return .{ .x = 0, .y = 0, .w = @intCast(width), .h = @intCast(height) };
        const x0 = std.math.clamp(@as(i64, box.x_px), 0, width);
        const y0 = std.math.clamp(@as(i64, box.y_px), 0, height);
        const x1 = std.math.clamp(@as(i64, box.x_px) + box.width_px, 0, width);
        const y1 = std.math.clamp(@as(i64, box.y_px) + box.height_px, 0, height);
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
    }

    /// The copy pass: instances, then each page's dirty rectangles packed row by row. `record`
    /// calls it; call it alone for a frame that can't be drawn (no swapchain image).
    pub fn uploadFrame(renderer: *QuadRenderer, commands: *CommandBuffer, frame: Frame) error{GpuFrame}!void {
        const command_buffer: *c.SDL_GPUCommandBuffer = @ptrCast(commands);
        const has_pages = frame.pages[0].dirty.len > 0 or frame.pages[1].dirty.len > 0;
        if (frame.instances.len == 0 and !has_pages) return;
        const copy_pass = c.SDL_BeginGPUCopyPass(command_buffer) orelse {
            sdl.logError("SDL_BeginGPUCopyPass");
            return error.GpuFrame;
        };
        defer c.SDL_EndGPUCopyPass(copy_pass);
        if (frame.instances.len > 0) {
            const bytes = std.mem.sliceAsBytes(frame.instances);
            const mapped = try renderer.map(renderer.instance_upload, bytes.len);
            @memcpy(mapped, bytes);
            c.SDL_UnmapGPUTransferBuffer(renderer.sdlDevice(), @ptrCast(renderer.instance_upload));
            const source: c.SDL_GPUTransferBufferLocation = .{ .transfer_buffer = @ptrCast(renderer.instance_upload), .offset = 0 };
            const destination: c.SDL_GPUBufferRegion = .{ .buffer = @ptrCast(renderer.instance_buffer), .offset = 0, .size = @intCast(bytes.len) };
            // Cycle: the previous frame may still be reading the instance buffer.
            c.SDL_UploadToGPUBuffer(copy_pass, &source, &destination, true);
        }
        for (frame.pages, renderer.pages, renderer.page_uploads, page_bytes_per_pixel) |page, texture, transfer, bytes_per_pixel| {
            if (page.dirty.len == 0) continue;
            assert(page.bytes_per_pixel == bytes_per_pixel);
            const mapped = try renderer.map(transfer, pageUploadBytes(bytes_per_pixel));
            var offset: u32 = 0;
            for (page.dirty) |rect| {
                assert(@as(u32, rect.x) + rect.width <= page.side_px and @as(u32, rect.y) + rect.height <= page.side_px);
                const start = offset;
                const row_bytes = @as(u32, rect.width) * bytes_per_pixel;
                for (0..rect.height) |row| {
                    const from = ((@as(usize, rect.y) + row) * page.side_px + rect.x) * bytes_per_pixel;
                    @memcpy(mapped[offset..][0..row_bytes], page.pixels[from..][0..row_bytes]);
                    offset += row_bytes;
                }
                // Vulkan wants buffer offsets of image copies to be multiples of 4.
                offset = std.mem.alignForward(u32, offset, 4);
                var source = std.mem.zeroes(c.SDL_GPUTextureTransferInfo);
                source.transfer_buffer = @ptrCast(transfer);
                source.offset = start;
                source.pixels_per_row = rect.width;
                source.rows_per_layer = rect.height;
                var destination = std.mem.zeroes(c.SDL_GPUTextureRegion);
                destination.texture = @ptrCast(texture);
                destination.x = rect.x;
                destination.y = rect.y;
                destination.w = rect.width;
                destination.h = rect.height;
                destination.d = 1;
                c.SDL_UploadToGPUTexture(copy_pass, &source, &destination, false);
            }
            assert(offset <= pageUploadBytes(bytes_per_pixel));
            c.SDL_UnmapGPUTransferBuffer(renderer.sdlDevice(), @ptrCast(transfer));
        }
    }

    fn map(renderer: *QuadRenderer, transfer: *TransferBuffer, len: usize) error{GpuFrame}![]u8 {
        const mapped: [*]u8 = @ptrCast(c.SDL_MapGPUTransferBuffer(renderer.sdlDevice(), @ptrCast(transfer), true) orelse {
            sdl.logError("SDL_MapGPUTransferBuffer");
            return error.GpuFrame;
        });
        return mapped[0..len];
    }

    fn sdlDevice(renderer: *const QuadRenderer) *c.SDL_GPUDevice {
        return @ptrCast(renderer.device);
    }

    fn sdlPipeline(renderer: *const QuadRenderer) *c.SDL_GPUGraphicsPipeline {
        return @ptrCast(renderer.pipeline);
    }
};

/// A full page, plus 3 bytes of alignment padding per rectangle (at most one per 4 px shelf).
fn pageUploadBytes(bytes_per_pixel: u8) u32 {
    const side: u32 = limits.glyph_atlas_px;
    return side * side * bytes_per_pixel + side;
}

fn createPipeline(device: *c.SDL_GPUDevice, target_format: c.SDL_GPUTextureFormat) error{GpuPipeline}!*c.SDL_GPUGraphicsPipeline {
    const vertex = try createShader(device, &vertex_spirv, c.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1);
    defer c.SDL_ReleaseGPUShader(device, vertex);
    const fragment = try createShader(device, &fragment_spirv, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 0);
    defer c.SDL_ReleaseGPUShader(device, fragment);

    const buffers = [_]c.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Instance),
        .input_rate = c.SDL_GPU_VERTEXINPUTRATE_INSTANCE,
        .instance_step_rate = 0,
    }};
    const attributes = [_]c.SDL_GPUVertexAttribute{
        attribute(0, c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, @offsetOf(Instance, "x_px")),
        attribute(1, c.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4, @offsetOf(Instance, "texel_x")),
        attribute(2, c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, @offsetOf(Instance, "color")),
        attribute(3, c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, @offsetOf(Instance, "border_color")),
        attribute(4, c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, @offsetOf(Instance, "radius_px")),
        attribute(5, c.SDL_GPU_VERTEXELEMENTFORMAT_UINT, @offsetOf(Instance, "kind")),
        attribute(6, c.SDL_GPU_VERTEXELEMENTFORMAT_UINT, @offsetOf(Instance, "corners")),
    };
    var color_target = std.mem.zeroes(c.SDL_GPUColorTargetDescription);
    color_target.format = target_format;
    // Premultiplied "over".
    color_target.blend_state.enable_blend = true;
    color_target.blend_state.src_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE;
    color_target.blend_state.dst_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    color_target.blend_state.color_blend_op = c.SDL_GPU_BLENDOP_ADD;
    color_target.blend_state.src_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE;
    color_target.blend_state.dst_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    color_target.blend_state.alpha_blend_op = c.SDL_GPU_BLENDOP_ADD;

    var info = std.mem.zeroes(c.SDL_GPUGraphicsPipelineCreateInfo);
    info.vertex_shader = vertex;
    info.fragment_shader = fragment;
    info.vertex_input_state.vertex_buffer_descriptions = &buffers;
    info.vertex_input_state.num_vertex_buffers = buffers.len;
    info.vertex_input_state.vertex_attributes = &attributes;
    info.vertex_input_state.num_vertex_attributes = attributes.len;
    info.primitive_type = c.SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP;
    info.rasterizer_state.fill_mode = c.SDL_GPU_FILLMODE_FILL;
    info.rasterizer_state.cull_mode = c.SDL_GPU_CULLMODE_NONE;
    info.multisample_state.sample_count = c.SDL_GPU_SAMPLECOUNT_1;
    info.target_info.color_target_descriptions = &color_target;
    info.target_info.num_color_targets = 1;
    return c.SDL_CreateGPUGraphicsPipeline(device, &info) orelse failed("SDL_CreateGPUGraphicsPipeline");
}

fn attribute(location: u32, format: c.SDL_GPUVertexElementFormat, offset: usize) c.SDL_GPUVertexAttribute {
    return .{ .location = location, .buffer_slot = 0, .format = format, .offset = @intCast(offset) };
}

fn createShader(device: *c.SDL_GPUDevice, spirv: []align(4) const u8, stage: c.SDL_GPUShaderStage, samplers: u32, uniform_buffers: u32) error{GpuPipeline}!*c.SDL_GPUShader {
    assert(spirv.len % 4 == 0 and spirv.len > 20); // SPIR-V header: 5 words.
    var info = std.mem.zeroes(c.SDL_GPUShaderCreateInfo);
    info.code_size = spirv.len;
    info.code = spirv.ptr;
    info.entrypoint = "main";
    info.format = c.SDL_GPU_SHADERFORMAT_SPIRV;
    info.stage = stage;
    info.num_samplers = samplers;
    info.num_uniform_buffers = uniform_buffers;
    return c.SDL_CreateGPUShader(device, &info) orelse failed("SDL_CreateGPUShader");
}

fn createBuffer(device: *c.SDL_GPUDevice, size_bytes: u32) error{GpuPipeline}!*c.SDL_GPUBuffer {
    var info = std.mem.zeroes(c.SDL_GPUBufferCreateInfo);
    info.usage = c.SDL_GPU_BUFFERUSAGE_VERTEX;
    info.size = size_bytes;
    return c.SDL_CreateGPUBuffer(device, &info) orelse failed("SDL_CreateGPUBuffer");
}

fn createUpload(device: *c.SDL_GPUDevice, size_bytes: u32) error{GpuPipeline}!*c.SDL_GPUTransferBuffer {
    var info = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
    info.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD;
    info.size = size_bytes;
    return c.SDL_CreateGPUTransferBuffer(device, &info) orelse failed("SDL_CreateGPUTransferBuffer");
}

fn createPageTexture(device: *c.SDL_GPUDevice, format: c.SDL_GPUTextureFormat) error{GpuPipeline}!*c.SDL_GPUTexture {
    var info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);
    info.type = c.SDL_GPU_TEXTURETYPE_2D;
    info.format = format;
    info.usage = c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    info.width = limits.glyph_atlas_px;
    info.height = limits.glyph_atlas_px;
    info.layer_count_or_depth = 1;
    info.num_levels = 1;
    info.sample_count = c.SDL_GPU_SAMPLECOUNT_1;
    return c.SDL_CreateGPUTexture(device, &info) orelse failed("SDL_CreateGPUTexture");
}

fn failed(comptime what: []const u8) error{GpuPipeline} {
    sdl.logError(what);
    return error.GpuPipeline;
}

/// The float clear value for a UNORM target, which stores the sRGB-encoded bytes unchanged.
fn clearColor(srgba: [4]u8) c.SDL_FColor {
    return .{ .r = unormToFloat(srgba[0]), .g = unormToFloat(srgba[1]), .b = unormToFloat(srgba[2]), .a = unormToFloat(srgba[3]) };
}

fn unormToFloat(value: u8) f32 {
    return @as(f32, @floatFromInt(value)) / 255.0;
}

test clearColor {
    const color = clearColor(.{ 0x0d, 0x11, 0x17, 0x80 });
    try std.testing.expectApproxEqAbs(@as(f32, 13.0 / 255.0), color.r, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), color.a, 1e-6);
}

test "the embedded SPIR-V starts with the magic number" {
    try std.testing.expectEqual(@as(u32, 0x07230203), std.mem.readInt(u32, vertex_spirv[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x07230203), std.mem.readInt(u32, fragment_spirv[0..4], .little));
}
