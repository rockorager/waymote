//! Encodes Constrained Baseline H.264 on the GPU through VA-API, such as
//! Intel Quick Sync Video with the iHD driver.
//!
//! libva is loaded at run time, so streamd still starts on machines without
//! it; `init` fails there and the caller keeps the software encoder. The
//! changed rows of each captured BGRX frame are uploaded to an RGB surface;
//! video processing (VPP) on the GPU converts it to BT.601 limited-range NV12,
//! scaling it when the encoded size differs, and the result is encoded
//! synchronously with one reference frame and no B frames. The driver
//! writes only slices, so every IDR picture starts with parameter sets written
//! here from the same values the driver gets.

const VaapiEncoder = @This();

const std = @import("std");
const h264 = @import("h264");
const BitWriter = h264.BitWriter;
const ParameterSets = h264.ParameterSets;

const log = std.log.scoped(.vaapi_encoder);

pub const Config = struct {
    /// Captured size.
    raw_width: u32,
    raw_height: u32,
    /// Encoded size.
    width: u32,
    height: u32,
    bitrate_kbps: u32,
    fps: u32,
    /// Most pictures from one IDR picture to the next.
    max_gop_length: u32,
};

/// Takes captured frames; the GPU converts their colour.
pub const input_format = .capture;

/// A captured BGRX frame of `Config.raw_width` by `Config.raw_height`.
pub const Frame = struct {
    data: []const u8,
    stride: usize,
};

/// A half-open range of captured rows that changed.
pub const Rows = struct {
    first: u32,
    end: u32,
};

// ─── libva ABI (va.h, va_enc_h264.h, va_drm.h from libva 2.x) ─────────────

const VADisplay = ?*anyopaque;
const VAStatus = c_int;
const VAGenericID = u32;
const invalid_id: VAGenericID = 0xffff_ffff;
const padding_low = 4;

const profile_none: c_int = -1;
const profile_h264_constrained_baseline: c_int = 13;
const entrypoint_video_proc: c_int = 10;
const entrypoint_enc_slice: c_int = 6;
const entrypoint_enc_slice_lp: c_int = 8;
const config_attrib_rt_format: c_int = 0;
const config_attrib_rate_control: c_int = 5;
const config_attrib_not_supported: u32 = 0x8000_0000;
const rt_format_yuv420: u32 = 0x1;
const rt_format_rgb32: u32 = 0x2_0000;
const fourcc_bgrx: u32 = 0x5852_4742;
const surface_attrib_pixel_format: c_int = 1;
const surface_attrib_settable: u32 = 0x2;
const generic_value_integer: c_int = 1;
const buffer_proc_pipeline: c_int = 41;
const color_standard_none: c_int = 0;
const color_standard_bt601: c_int = 1;
const source_range_reduced: u8 = 1;
const rc_cbr: u32 = 0x2;
const progressive: c_int = 0x1;

const buffer_enc_coded: c_int = 21;
const buffer_enc_sequence: c_int = 22;
const buffer_enc_picture: c_int = 23;
const buffer_enc_slice: c_int = 24;
const buffer_enc_misc: c_int = 27;
const misc_frame_rate: u32 = 0;
const misc_rate_control: u32 = 1;
const misc_hrd: u32 = 5;
const coded_buf_status_bad_bitstream: u32 = 0x8000;

const picture_invalid: u32 = 0x1;
const picture_short_term_reference: u32 = 0x8;
const slice_type_p = 0;
const slice_type_i = 2;
/// frame_num wraps at 2^16, far beyond the gateway's 240-picture GOP.
const log2_max_frame_num_minus4 = ParameterSets.log2_max_frame_num - 4;

const ConfigAttrib = extern struct {
    type: c_int,
    value: u32,
};

const ImageFormat = extern struct {
    fourcc: u32,
    byte_order: u32,
    bits_per_pixel: u32,
    depth: u32,
    red_mask: u32,
    green_mask: u32,
    blue_mask: u32,
    alpha_mask: u32,
    va_reserved: [padding_low]u32 = @splat(0),
};

const Image = extern struct {
    image_id: VAGenericID,
    format: ImageFormat,
    buf: VAGenericID,
    width: u16,
    height: u16,
    data_size: u32,
    num_planes: u32,
    pitches: [3]u32,
    offsets: [3]u32,
    num_palette_entries: i32,
    entry_bytes: i32,
    component_order: [4]i8,
    va_reserved: [padding_low]u32,
};

const SurfaceAttrib = extern struct {
    type: c_int,
    flags: u32,
    value_type: c_int,
    value: extern union { i: i32, p: ?*anyopaque },
};

const Rectangle = extern struct {
    x: i16,
    y: i16,
    width: u16,
    height: u16,
};

const ColorProperties = extern struct {
    chroma_sample_location: u8 = 0,
    color_range: u8 = 0,
    colour_primaries: u8 = 0,
    transfer_characteristics: u8 = 0,
    matrix_coefficients: u8 = 0,
    reserved: [3]u8 = @splat(0),
};

const ProcPipelineParameters = extern struct {
    surface: VAGenericID,
    surface_region: ?*const Rectangle = null,
    surface_color_standard: c_int = color_standard_none,
    output_region: ?*const Rectangle = null,
    output_background_color: u32 = 0xff00_0000,
    output_color_standard: c_int = color_standard_none,
    pipeline_flags: u32 = 0,
    filter_flags: u32 = 0,
    filters: ?*VAGenericID = null,
    num_filters: u32 = 0,
    forward_references: ?*VAGenericID = null,
    num_forward_references: u32 = 0,
    backward_references: ?*VAGenericID = null,
    num_backward_references: u32 = 0,
    rotation_state: u32 = 0,
    blend_state: ?*const anyopaque = null,
    mirror_state: u32 = 0,
    additional_outputs: ?*VAGenericID = null,
    num_additional_outputs: u32 = 0,
    input_surface_flag: u32 = 0,
    output_surface_flag: u32 = 0,
    input_color_properties: ColorProperties = .{},
    output_color_properties: ColorProperties = .{},
    processing_mode: c_int = 0,
    output_hdr_metadata: ?*const anyopaque = null,
    va_reserved: [16]u32 = @splat(0),
};

const PictureH264 = extern struct {
    picture_id: VAGenericID = invalid_id,
    frame_idx: u32 = 0,
    flags: u32 = picture_invalid,
    top_field_order_cnt: i32 = 0,
    bottom_field_order_cnt: i32 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const SequenceParameters = extern struct {
    seq_parameter_set_id: u8 = 0,
    level_idc: u8 = 0,
    intra_period: u32 = 0,
    intra_idr_period: u32 = 0,
    ip_period: u32 = 0,
    bits_per_second: u32 = 0,
    max_num_ref_frames: u32 = 0,
    picture_width_in_mbs: u16 = 0,
    picture_height_in_mbs: u16 = 0,
    seq_fields: u32 = 0,
    bit_depth_luma_minus8: u8 = 0,
    bit_depth_chroma_minus8: u8 = 0,
    num_ref_frames_in_pic_order_cnt_cycle: u8 = 0,
    offset_for_non_ref_pic: i32 = 0,
    offset_for_top_to_bottom_field: i32 = 0,
    offset_for_ref_frame: [256]i32 = @splat(0),
    frame_cropping_flag: u8 = 0,
    frame_crop_left_offset: u32 = 0,
    frame_crop_right_offset: u32 = 0,
    frame_crop_top_offset: u32 = 0,
    frame_crop_bottom_offset: u32 = 0,
    vui_parameters_present_flag: u8 = 0,
    vui_fields: u32 = 0,
    aspect_ratio_idc: u8 = 0,
    sar_width: u32 = 0,
    sar_height: u32 = 0,
    num_units_in_tick: u32 = 0,
    time_scale: u32 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const PictureParameters = extern struct {
    curr_pic: PictureH264 = .{},
    reference_frames: [16]PictureH264 = @splat(.{}),
    coded_buf: VAGenericID = invalid_id,
    pic_parameter_set_id: u8 = 0,
    seq_parameter_set_id: u8 = 0,
    last_picture: u8 = 0,
    frame_num: u16 = 0,
    pic_init_qp: u8 = 0,
    num_ref_idx_l0_active_minus1: u8 = 0,
    num_ref_idx_l1_active_minus1: u8 = 0,
    chroma_qp_index_offset: i8 = 0,
    second_chroma_qp_index_offset: i8 = 0,
    pic_fields: u32 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const SliceParameters = extern struct {
    macroblock_address: u32 = 0,
    num_macroblocks: u32 = 0,
    macroblock_info: VAGenericID = invalid_id,
    slice_type: u8 = 0,
    pic_parameter_set_id: u8 = 0,
    idr_pic_id: u16 = 0,
    pic_order_cnt_lsb: u16 = 0,
    delta_pic_order_cnt_bottom: i32 = 0,
    delta_pic_order_cnt: [2]i32 = @splat(0),
    direct_spatial_mv_pred_flag: u8 = 0,
    num_ref_idx_active_override_flag: u8 = 0,
    num_ref_idx_l0_active_minus1: u8 = 0,
    num_ref_idx_l1_active_minus1: u8 = 0,
    ref_pic_list0: [32]PictureH264 = @splat(.{}),
    ref_pic_list1: [32]PictureH264 = @splat(.{}),
    luma_log2_weight_denom: u8 = 0,
    chroma_log2_weight_denom: u8 = 0,
    luma_weight_l0_flag: u8 = 0,
    luma_weight_l0: [32]i16 = @splat(0),
    luma_offset_l0: [32]i16 = @splat(0),
    chroma_weight_l0_flag: u8 = 0,
    chroma_weight_l0: [32][2]i16 = @splat(@splat(0)),
    chroma_offset_l0: [32][2]i16 = @splat(@splat(0)),
    luma_weight_l1_flag: u8 = 0,
    luma_weight_l1: [32]i16 = @splat(0),
    luma_offset_l1: [32]i16 = @splat(0),
    chroma_weight_l1_flag: u8 = 0,
    chroma_weight_l1: [32][2]i16 = @splat(@splat(0)),
    chroma_offset_l1: [32][2]i16 = @splat(@splat(0)),
    cabac_init_idc: u8 = 0,
    slice_qp_delta: i8 = 0,
    disable_deblocking_filter_idc: u8 = 0,
    slice_alpha_c0_offset_div2: i8 = 0,
    slice_beta_offset_div2: i8 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const RateControl = extern struct {
    type: u32 = misc_rate_control,
    bits_per_second: u32 = 0,
    target_percentage: u32 = 0,
    window_size: u32 = 0,
    initial_qp: u32 = 0,
    min_qp: u32 = 0,
    basic_unit_size: u32 = 0,
    rc_flags: u32 = 0,
    icq_quality_factor: u32 = 0,
    max_qp: u32 = 0,
    quality_factor: u32 = 0,
    target_frame_size: u32 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const FrameRate = extern struct {
    type: u32 = misc_frame_rate,
    framerate: u32 = 0,
    framerate_flags: u32 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const Hrd = extern struct {
    type: u32 = misc_hrd,
    initial_buffer_fullness: u32 = 0,
    buffer_size: u32 = 0,
    va_reserved: [padding_low]u32 = @splat(0),
};

const CodedBufferSegment = extern struct {
    size: u32,
    bit_offset: u32,
    status: u32,
    reserved: u32,
    buf: ?[*]const u8,
    next: ?*const CodedBufferSegment,
    va_reserved: [padding_low]u32,
};

const Va = struct {
    libva: std.DynLib,
    libva_drm: std.DynLib,
    getDisplayDRM: *const fn (fd: c_int) callconv(.c) VADisplay,
    initialize: *const fn (VADisplay, *c_int, *c_int) callconv(.c) VAStatus,
    terminate: *const fn (VADisplay) callconv(.c) VAStatus,
    errorStr: *const fn (VAStatus) callconv(.c) [*:0]const u8,
    queryVendorString: *const fn (VADisplay) callconv(.c) [*:0]const u8,
    getConfigAttributes: *const fn (VADisplay, c_int, c_int, [*]ConfigAttrib, c_int) callconv(.c) VAStatus,
    createConfig: *const fn (VADisplay, c_int, c_int, [*]ConfigAttrib, c_int, *VAGenericID) callconv(.c) VAStatus,
    destroyConfig: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,
    createSurfaces: *const fn (VADisplay, u32, u32, u32, [*]VAGenericID, u32, ?*anyopaque, u32) callconv(.c) VAStatus,
    destroySurfaces: *const fn (VADisplay, [*]VAGenericID, c_int) callconv(.c) VAStatus,
    createContext: *const fn (VADisplay, VAGenericID, c_int, c_int, c_int, [*]VAGenericID, c_int, *VAGenericID) callconv(.c) VAStatus,
    destroyContext: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,
    createBuffer: *const fn (VADisplay, VAGenericID, c_int, c_uint, c_uint, ?*const anyopaque, *VAGenericID) callconv(.c) VAStatus,
    destroyBuffer: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,
    mapBuffer: *const fn (VADisplay, VAGenericID, *?*anyopaque) callconv(.c) VAStatus,
    unmapBuffer: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,
    createImage: *const fn (VADisplay, *ImageFormat, c_int, c_int, *Image) callconv(.c) VAStatus,
    destroyImage: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,
    putImage: *const fn (VADisplay, VAGenericID, VAGenericID, c_int, c_int, c_uint, c_uint, c_int, c_int, c_uint, c_uint) callconv(.c) VAStatus,
    beginPicture: *const fn (VADisplay, VAGenericID, VAGenericID) callconv(.c) VAStatus,
    renderPicture: *const fn (VADisplay, VAGenericID, [*]VAGenericID, c_int) callconv(.c) VAStatus,
    endPicture: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,
    syncSurface: *const fn (VADisplay, VAGenericID) callconv(.c) VAStatus,

    /// Opens libva and libva-drm and resolves every entry point this encoder
    /// calls. Fails with `error.LibvaUnavailable` when a library or symbol is
    /// missing, which makes the caller fall back to the software encoder.
    fn load() !Va {
        var libva = std.DynLib.open("libva.so.2") catch return error.LibvaUnavailable;
        errdefer libva.close();
        var libva_drm = std.DynLib.open("libva-drm.so.2") catch return error.LibvaUnavailable;
        errdefer libva_drm.close();
        var va: Va = undefined;
        va.libva = libva;
        va.libva_drm = libva_drm;
        va.getDisplayDRM = libva_drm.lookup(@TypeOf(va.getDisplayDRM), "vaGetDisplayDRM") orelse
            return error.LibvaUnavailable;
        inline for (.{
            .{ "initialize", "vaInitialize" },
            .{ "terminate", "vaTerminate" },
            .{ "errorStr", "vaErrorStr" },
            .{ "queryVendorString", "vaQueryVendorString" },
            .{ "getConfigAttributes", "vaGetConfigAttributes" },
            .{ "createConfig", "vaCreateConfig" },
            .{ "destroyConfig", "vaDestroyConfig" },
            .{ "createSurfaces", "vaCreateSurfaces" },
            .{ "destroySurfaces", "vaDestroySurfaces" },
            .{ "createContext", "vaCreateContext" },
            .{ "destroyContext", "vaDestroyContext" },
            .{ "createBuffer", "vaCreateBuffer" },
            .{ "destroyBuffer", "vaDestroyBuffer" },
            .{ "mapBuffer", "vaMapBuffer" },
            .{ "unmapBuffer", "vaUnmapBuffer" },
            .{ "createImage", "vaCreateImage" },
            .{ "destroyImage", "vaDestroyImage" },
            .{ "putImage", "vaPutImage" },
            .{ "beginPicture", "vaBeginPicture" },
            .{ "renderPicture", "vaRenderPicture" },
            .{ "endPicture", "vaEndPicture" },
            .{ "syncSurface", "vaSyncSurface" },
        }) |entry| {
            @field(va, entry[0]) = libva.lookup(@TypeOf(@field(va, entry[0])), entry[1]) orelse
                return error.LibvaUnavailable;
        }
        return va;
    }

    /// Unloads both libraries. Call it only after the display is terminated.
    fn close(self: *Va) void {
        self.libva_drm.close();
        self.libva.close();
    }
};

// ─── Device ──────────────────────────────────────────────────────────────

/// The VA display streamd encodes on. It is opened on first use and kept for
/// the life of the process, so a new session after a resize does not reload
/// libva and the driver. Only the video encoder thread uses it.
const Device = struct {
    va: Va,
    drm_fd: std.posix.fd_t,
    display: VADisplay,
    /// The H.264 encode entrypoint sessions use.
    entrypoint: c_int,

    var shared: ?Device = null;

    /// Returns the shared device, opening it on first use.
    fn get() !*Device {
        if (shared == null) shared = try find();
        return &shared.?;
    }

    /// Loads libva and returns the first render node (/dev/dri/renderD128 to
    /// renderD135) whose driver is iHD, encodes Constrained Baseline H.264
    /// with CBR, and has video processing. Trying each node finds the Intel
    /// GPU on machines where another GPU owns renderD128. Opening a node
    /// needs membership of the `render` group or a logind seat ACL.
    fn find() !Device {
        var va = try Va.load();
        errdefer va.close();
        var path_buffer: [32]u8 = undefined;
        var node: u32 = 128;
        while (node < 136) : (node += 1) {
            const path = try std.fmt.bufPrintZ(&path_buffer, "/dev/dri/renderD{d}", .{node});
            const result = std.os.linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
            if (std.os.linux.errno(result) != .SUCCESS) continue;
            const fd: std.posix.fd_t = @intCast(result);
            if (probe(&va, fd)) |device| {
                log.info("encoding on {s}", .{path});
                return device;
            } else |err| {
                log.info("{s} cannot encode: {t}", .{ path, err });
                _ = std.os.linux.close(fd);
            }
        }
        return error.NoVaapiDevice;
    }

    /// Initializes a VA display on `fd` and checks that it can encode. On
    /// failure the display is terminated; the caller closes `fd`.
    fn probe(va: *Va, fd: std.posix.fd_t) !Device {
        const display = va.getDisplayDRM(fd);
        if (display == null) return error.VaDisplayUnavailable;
        var major: c_int = 0;
        var minor: c_int = 0;
        // vaTerminate also frees the display after a failed vaInitialize.
        errdefer _ = va.terminate(display);
        if (va.initialize(display, &major, &minor) != 0) return error.VaInitializeFailed;
        // Only iHD is known to write slices alone, matching the SPS and PPS
        // `writeParameterSets` sends; another driver could add its own.
        const vendor = std.mem.span(va.queryVendorString(display));
        if (!std.mem.startsWith(u8, vendor, "Intel iHD driver")) {
            log.info("VA driver \"{s}\" is not the iHD driver", .{vendor});
            return error.VaDriverUnsupported;
        }
        const entrypoint = try encodeEntrypoint(va, display);
        var vpp = [_]ConfigAttrib{.{ .type = config_attrib_rt_format, .value = 0 }};
        if (va.getConfigAttributes(display, profile_none, entrypoint_video_proc, &vpp, vpp.len) != 0 or
            vpp[0].value == config_attrib_not_supported) return error.VaVideoProcessingUnsupported;
        log.info("VA-API {d}.{d} encodes H.264 on this device", .{ major, minor });
        return .{ .va = va.*, .drm_fd = fd, .display = display, .entrypoint = entrypoint };
    }
};

/// Returns the low-power H.264 Constrained Baseline encode entrypoint if the
/// driver offers it with 4:2:0 input and CBR, else the full one.
fn encodeEntrypoint(va: *Va, display: VADisplay) !c_int {
    for ([_]c_int{ entrypoint_enc_slice_lp, entrypoint_enc_slice }) |candidate| {
        var attributes = [_]ConfigAttrib{
            .{ .type = config_attrib_rt_format, .value = 0 },
            .{ .type = config_attrib_rate_control, .value = 0 },
        };
        if (va.getConfigAttributes(display, profile_h264_constrained_baseline, candidate, &attributes, attributes.len) != 0) continue;
        if (attributes[0].value == config_attrib_not_supported or attributes[0].value & rt_format_yuv420 == 0) continue;
        if (attributes[1].value == config_attrib_not_supported or attributes[1].value & rc_cbr == 0) continue;
        return candidate;
    }
    return error.VaH264EncodeUnsupported;
}

// ─── Encoder ─────────────────────────────────────────────────────────────

allocator: std.mem.Allocator,
config: Config,
va: *Va,
display: VADisplay,
va_config: VAGenericID = invalid_id,
context: VAGenericID = invalid_id,
/// The NV12 input picture, then two reconstructed pictures used in turn.
surfaces: [3]VAGenericID = @splat(invalid_id),
/// The captured frame, which VPP converts into `surfaces[0]`.
rgb_surface: VAGenericID = invalid_id,
vpp_config: VAGenericID = invalid_id,
vpp_context: VAGenericID = invalid_id,
image: ?Image = null,
coded_buffer: VAGenericID = invalid_id,
mb_width: u32,
mb_height: u32,
output: std.ArrayList(u8) = .empty,
writer: BitWriter,
/// Index into `surfaces` of the last reconstructed picture.
reference: usize = 1,
frame_num: u16 = 0,
idr_pic_id: u16 = 0,
gop_length: u32 = 0,
started: bool = false,
/// Re-encodes of the last picture left to send while the screen is idle.
refinements_left: u32 = 0,

/// Creates every encode and VPP resource for `config` on the shared device,
/// opening the device on first use. Any failure destroys what was created
/// and returns an error, so the caller can keep the software encoder.
pub fn init(allocator: std.mem.Allocator, config: Config) !VaapiEncoder {
    if (config.width == 0 or config.height == 0 or config.width % 2 != 0 or config.height % 2 != 0 or
        config.raw_width == 0 or config.raw_height == 0)
    {
        return error.UnsupportedDimensions;
    }
    if (config.fps == 0 or config.max_gop_length == 0) return error.InvalidEncoderConfig;
    const device = try Device.get();
    var self: VaapiEncoder = .{
        .allocator = allocator,
        .config = config,
        .va = &device.va,
        .display = device.display,
        .mb_width = (config.width + 15) / 16,
        .mb_height = (config.height + 15) / 16,
        .writer = .init(allocator),
    };
    errdefer self.deinit();
    try self.open(device.entrypoint);
    log.info("encoding {}x{} on the GPU", .{ config.width, config.height });
    return self;
}

/// Destroys the session's VA objects that exist and frees its CPU buffers.
/// The shared device stays open for the next session.
pub fn deinit(self: *VaapiEncoder) void {
    const va = self.va;
    if (self.coded_buffer != invalid_id) _ = va.destroyBuffer(self.display, self.coded_buffer);
    if (self.image) |image| _ = va.destroyImage(self.display, image.image_id);
    if (self.vpp_context != invalid_id) _ = va.destroyContext(self.display, self.vpp_context);
    if (self.vpp_config != invalid_id) _ = va.destroyConfig(self.display, self.vpp_config);
    if (self.rgb_surface != invalid_id) _ = va.destroySurfaces(self.display, @ptrCast(&self.rgb_surface), 1);
    if (self.context != invalid_id) _ = va.destroyContext(self.display, self.context);
    if (self.surfaces[0] != invalid_id) _ = va.destroySurfaces(self.display, &self.surfaces, self.surfaces.len);
    if (self.va_config != invalid_id) _ = va.destroyConfig(self.display, self.va_config);
    self.output.deinit(self.allocator);
    self.writer.deinit();
    self.* = undefined;
}

/// Creates the GPU resources for one session: an encode config on
/// `entrypoint`, the NV12
/// input and reconstructed surfaces with their encode context, the BGRX
/// surface with a VPP context that converts it into the input surface, the
/// BGRX staging image the CPU writes, and the coded buffer the driver fills.
fn open(self: *VaapiEncoder, entrypoint: c_int) !void {
    const va = self.va;

    var attributes = [_]ConfigAttrib{
        .{ .type = config_attrib_rt_format, .value = rt_format_yuv420 },
        .{ .type = config_attrib_rate_control, .value = rc_cbr },
    };
    try self.check(va.createConfig(self.display, profile_h264_constrained_baseline, entrypoint, &attributes, attributes.len, &self.va_config));
    try self.check(va.createSurfaces(self.display, rt_format_yuv420, self.mb_width * 16, self.mb_height * 16, &self.surfaces, self.surfaces.len, null, 0));
    try self.check(va.createContext(
        self.display,
        self.va_config,
        @intCast(self.mb_width * 16),
        @intCast(self.mb_height * 16),
        progressive,
        &self.surfaces,
        self.surfaces.len,
        &self.context,
    ));

    var pixel_format: SurfaceAttrib = .{
        .type = surface_attrib_pixel_format,
        .flags = surface_attrib_settable,
        .value_type = generic_value_integer,
        .value = .{ .i = @bitCast(fourcc_bgrx) },
    };
    try self.check(va.createSurfaces(self.display, rt_format_rgb32, self.config.raw_width, self.config.raw_height, @ptrCast(&self.rgb_surface), 1, @ptrCast(&pixel_format), 1));
    try self.check(va.createConfig(self.display, profile_none, entrypoint_video_proc, &attributes, 0, &self.vpp_config));
    try self.check(va.createContext(
        self.display,
        self.vpp_config,
        @intCast(self.mb_width * 16),
        @intCast(self.mb_height * 16),
        progressive,
        &self.surfaces,
        1,
        &self.vpp_context,
    ));
    var format: ImageFormat = .{
        .fourcc = fourcc_bgrx,
        .byte_order = 1,
        .bits_per_pixel = 32,
        .depth = 24,
        .red_mask = 0x00ff_0000,
        .green_mask = 0x0000_ff00,
        .blue_mask = 0x0000_00ff,
        .alpha_mask = 0,
    };
    var image: Image = undefined;
    try self.check(va.createImage(self.display, &format, @intCast(self.config.raw_width), @intCast(self.config.raw_height), &image));
    self.image = image;
    // An intra picture at the finest QP the driver picks stays far below the
    // raw picture size.
    const coded_size = self.mb_width * self.mb_height * 16 * 16 * 3 / 2;
    try self.check(va.createBuffer(self.display, self.context, buffer_enc_coded, coded_size, 1, null, &self.coded_buffer));
}

/// Encodes one frame, of which only `rows` changed since the previous call,
/// into an Annex-B access unit that stays valid until the next call. A null
/// frame encodes the previous one again.
pub fn encode(self: *VaapiEncoder, frame: ?Frame, rows: Rows, force_keyframe: bool) ![]const u8 {
    if (frame) |value| {
        const changed: Rows = if (self.started) .{
            .first = @min(rows.first, self.config.raw_height),
            .end = @min(rows.end, self.config.raw_height),
        } else .{ .first = 0, .end = self.config.raw_height };
        if (changed.end > changed.first) {
            try self.upload(value, changed);
            try self.convert();
            self.refinements_left = self.config.fps;
        }
    }
    const keyframe = force_keyframe or !self.started or self.gop_length >= self.config.max_gop_length;
    if (keyframe) {
        self.frame_num = 0;
        self.gop_length = 0;
        if (self.started) self.idr_pic_id +%= 1;
        // A keyframe starts the picture over at the bitrate's coarse quality,
        // including one a viewer requests while the screen is idle. Half a
        // second refines it and stays below the gateway's one-second
        // keyframe interval for older viewers, which would otherwise answer
        // every refined keyframe with another keyframe.
        self.refinements_left = @max(self.refinements_left, self.config.fps / 2);
    } else {
        self.frame_num +%= 1;
    }
    const target = 3 - self.reference;
    try self.encodePicture(keyframe, target);
    self.reference = target;
    self.gop_length += 1;
    self.started = true;
    return self.output.items;
}

/// Copies the changed rows of a captured frame into the mapped staging
/// image, then uploads the whole image to the RGB surface.
fn upload(self: *VaapiEncoder, frame: Frame, rows: Rows) !void {
    const va = self.va;
    const image = self.image.?;
    const row_bytes = self.config.raw_width * 4;
    if (frame.data.len < (rows.end - 1) * frame.stride + row_bytes) return error.ShortVideoFrame;
    var mapped: ?*anyopaque = null;
    try self.check(va.mapBuffer(self.display, image.buf, &mapped));
    {
        defer _ = va.unmapBuffer(self.display, image.buf);
        const data: [*]u8 = @ptrCast(mapped.?);
        var row = rows.first;
        while (row < rows.end) : (row += 1) {
            @memcpy(
                data[image.offsets[0] + row * image.pitches[0] ..][0..row_bytes],
                frame.data[row * frame.stride ..][0..row_bytes],
            );
        }
    }
    // The image keeps every row, so upload it whole. Uploading only the
    // changed rows produced striped pictures with the iHD driver.
    try self.check(va.putImage(self.display, self.rgb_surface, image.image_id, 0, 0, self.config.raw_width, self.config.raw_height, 0, 0, self.config.raw_width, self.config.raw_height));
}

/// Converts and scales the RGB surface into the NV12 input surface on the GPU.
fn convert(self: *VaapiEncoder) !void {
    const va = self.va;
    const output_region: Rectangle = .{
        .x = 0,
        .y = 0,
        .width = @intCast(self.config.width),
        .height = @intCast(self.config.height),
    };
    var pipeline: ProcPipelineParameters = .{
        .surface = self.rgb_surface,
        .output_region = &output_region,
        .output_color_standard = color_standard_bt601,
        .output_color_properties = .{ .color_range = source_range_reduced },
    };
    var buffer: VAGenericID = invalid_id;
    try self.check(va.createBuffer(self.display, self.vpp_context, buffer_proc_pipeline, @sizeOf(ProcPipelineParameters), 1, &pipeline, &buffer));
    defer _ = va.destroyBuffer(self.display, buffer);
    try self.check(va.beginPicture(self.display, self.vpp_context, self.surfaces[0]));
    const rendered = va.renderPicture(self.display, self.vpp_context, @ptrCast(&buffer), 1);
    const ended = va.endPicture(self.display, self.vpp_context);
    try self.check(rendered);
    try self.check(ended);
}

/// Encodes the NV12 input surface as one picture with a single slice. IDR
/// pictures also send the sequence, rate control, frame rate, and HRD
/// parameters. P pictures reference the previous reconstruction. The driver
/// reconstructs into `surfaces[target]`, and `output` receives the parameter
/// sets (for IDR pictures) followed by the coded slice. All parameter buffers
/// are destroyed before returning.
fn encodePicture(self: *VaapiEncoder, keyframe: bool, target: usize) !void {
    const va = self.va;
    var buffers: [6]VAGenericID = @splat(invalid_id);
    var count: usize = 0;
    defer for (buffers[0..count]) |buffer| {
        _ = va.destroyBuffer(self.display, buffer);
    };

    const bits_per_second = self.config.bitrate_kbps * 1000;
    if (keyframe) {
        const crop_right = (self.mb_width * 16 - self.config.width) / 2;
        const crop_bottom = (self.mb_height * 16 - self.config.height) / 2;
        var sequence: SequenceParameters = .{
            .level_idc = 52,
            .intra_period = self.config.max_gop_length,
            .intra_idr_period = self.config.max_gop_length,
            .ip_period = 1,
            .bits_per_second = bits_per_second,
            .max_num_ref_frames = 1,
            .picture_width_in_mbs = @intCast(self.mb_width),
            .picture_height_in_mbs = @intCast(self.mb_height),
            // chroma_format_idc 1, frame_mbs_only_flag, direct_8x8_inference_flag,
            // log2_max_frame_num_minus4, and pic_order_cnt_type 2: output order
            // is decoding order, so slices carry no POC.
            .seq_fields = 1 | (1 << 2) | (1 << 5) | (log2_max_frame_num_minus4 << 6) | (2 << 10),
            .frame_cropping_flag = @intFromBool(crop_right != 0 or crop_bottom != 0),
            .frame_crop_right_offset = crop_right,
            .frame_crop_bottom_offset = crop_bottom,
        };
        try self.addBuffer(&buffers, &count, buffer_enc_sequence, @ptrCast(&sequence), @sizeOf(SequenceParameters));
        var rate_control: RateControl = .{
            .bits_per_second = bits_per_second,
            .target_percentage = 100,
            .window_size = 1000,
            // disable_frame_skip and disable_bit_stuffing: an idle screen must
            // not be padded up to the bitrate.
            .rc_flags = (1 << 1) | (1 << 2),
        };
        try self.addBuffer(&buffers, &count, buffer_enc_misc, @ptrCast(&rate_control), @sizeOf(RateControl));
        var frame_rate: FrameRate = .{ .framerate = self.config.fps };
        try self.addBuffer(&buffers, &count, buffer_enc_misc, @ptrCast(&frame_rate), @sizeOf(FrameRate));
        var hrd: Hrd = .{ .initial_buffer_fullness = bits_per_second / 2, .buffer_size = bits_per_second };
        try self.addBuffer(&buffers, &count, buffer_enc_misc, @ptrCast(&hrd), @sizeOf(Hrd));
    }

    const order: i32 = @as(i32, self.frame_num) * 2;
    const current: PictureH264 = .{
        .picture_id = self.surfaces[target],
        .frame_idx = self.frame_num,
        .flags = 0,
        .top_field_order_cnt = order,
        .bottom_field_order_cnt = order,
    };
    const previous: PictureH264 = .{
        .picture_id = self.surfaces[self.reference],
        .frame_idx = self.frame_num -% 1,
        .flags = picture_short_term_reference,
        .top_field_order_cnt = order - 2,
        .bottom_field_order_cnt = order - 2,
    };
    var picture: PictureParameters = .{
        .curr_pic = current,
        .coded_buf = self.coded_buffer,
        .frame_num = self.frame_num,
        .pic_init_qp = 26,
        // idr_pic_flag, reference_pic_flag, and deblocking_filter_control_present_flag.
        .pic_fields = @as(u32, @intFromBool(keyframe)) | (1 << 1) | (1 << 9),
    };
    if (!keyframe) picture.reference_frames[0] = previous;
    try self.addBuffer(&buffers, &count, buffer_enc_picture, @ptrCast(&picture), @sizeOf(PictureParameters));

    var slice: SliceParameters = .{
        .num_macroblocks = self.mb_width * self.mb_height,
        .slice_type = if (keyframe) slice_type_i else slice_type_p,
        .idr_pic_id = self.idr_pic_id,
    };
    if (!keyframe) slice.ref_pic_list0[0] = previous;
    try self.addBuffer(&buffers, &count, buffer_enc_slice, @ptrCast(&slice), @sizeOf(SliceParameters));

    try self.check(va.beginPicture(self.display, self.context, self.surfaces[0]));
    const rendered = va.renderPicture(self.display, self.context, &buffers, @intCast(count));
    const ended = va.endPicture(self.display, self.context);
    try self.check(rendered);
    try self.check(ended);
    try self.check(va.syncSurface(self.display, self.surfaces[0]));
    self.output.clearRetainingCapacity();
    if (keyframe) try self.writeParameterSets();
    try self.readCoded();
}

/// Creates a VA buffer of `kind` from `data` in the encode context and appends
/// its ID to `buffers`, so `encodePicture` renders and later destroys it.
fn addBuffer(self: *VaapiEncoder, buffers: []VAGenericID, count: *usize, kind: c_int, data: *const anyopaque, size: usize) !void {
    try self.check(self.va.createBuffer(self.display, self.context, kind, @intCast(size), 1, data, &buffers[count.*]));
    count.* += 1;
}

/// Maps the coded buffer after encoding and appends each segment the driver
/// wrote to `output`, without trailing zero padding. An empty result or a
/// segment the driver marks as a bad bitstream is an error, so `encode` does
/// not advance its reference and the caller falls back to the software
/// encoder.
fn readCoded(self: *VaapiEncoder) !void {
    const va = self.va;
    var mapped: ?*anyopaque = null;
    try self.check(va.mapBuffer(self.display, self.coded_buffer, &mapped));
    defer _ = va.unmapBuffer(self.display, self.coded_buffer);
    const start = self.output.items.len;
    var segment: ?*const CodedBufferSegment = @ptrCast(@alignCast(mapped));
    while (segment) |value| : (segment = value.next) {
        if (value.status & coded_buf_status_bad_bitstream != 0) return error.VaBadBitstream;
        if (value.size == 0) continue;
        try self.output.appendSlice(self.allocator, value.buf.?[0..value.size]);
    }
    // iHD pads each CBR picture to its share of the bitrate with zero bytes
    // after the slice, ignoring disable_bit_stuffing, so an idle screen
    // would cost the whole bitrate. Decoders discard them as
    // trailing_zero_8bits; the slice ends at its stop bit, which is nonzero.
    const coded = std.mem.trimEnd(u8, self.output.items[start..], &.{0});
    self.output.shrinkRetainingCapacity(start + coded.len);
    if (self.output.items.len == start) return error.VaEmptyCodedBuffer;
}

/// Writes the SPS and PPS that match the parameters `encodePicture` gives
/// the driver, which codes its slice headers against them.
fn writeParameterSets(self: *VaapiEncoder) !void {
    try ParameterSets.write(&self.writer, &self.output, self.allocator, .{
        .width = self.config.width,
        .height = self.config.height,
        .level_idc = 52,
        .pic_init_qp = 26,
    });
}

/// Whether `refine` would send another picture. After the screen changes,
/// up to one second of P pictures re-encode the last picture while it stays
/// idle, so detail that rate control dropped during motion comes back. They
/// stop before the GOP ends, so refinement never forces an IDR picture.
pub fn refinementPending(self: *const VaapiEncoder) bool {
    return self.refinements_left > 0 and self.gop_length + 1 < self.config.max_gop_length;
}

/// Re-encodes the last picture as a P picture that codes what the previous
/// pictures left out. The result is valid until the next call.
pub fn refine(self: *VaapiEncoder) !?[]const u8 {
    if (!self.refinementPending()) return null;
    self.refinements_left -= 1;
    return try self.encode(null, .{ .first = 0, .end = 0 }, false);
}

/// Turns a VAStatus into an error, logging the driver's description of any
/// failure.
fn check(self: *VaapiEncoder, status: VAStatus) !void {
    if (status == 0) return;
    log.warn("VA-API call failed: {s}", .{self.va.errorStr(status)});
    return error.VaCallFailed;
}

test "the libva structures match the C layout" {
    // Sizes from libva 2.23 on x86-64 and ARM64.
    try std.testing.expectEqual(36, @sizeOf(PictureH264));
    try std.testing.expectEqual(48, @sizeOf(ImageFormat));
    try std.testing.expectEqual(48, @sizeOf(CodedBufferSegment));
    try std.testing.expectEqual(24, @sizeOf(SurfaceAttrib));
    try std.testing.expectEqual(224, @sizeOf(ProcPipelineParameters));
    try std.testing.expectEqual(8, @sizeOf(ConfigAttrib));
    try std.testing.expectEqual(120, @sizeOf(Image));
    try std.testing.expectEqual(8, @sizeOf(Rectangle));
    try std.testing.expectEqual(8, @sizeOf(ColorProperties));
    try std.testing.expectEqual(1132, @sizeOf(SequenceParameters));
    try std.testing.expectEqual(648, @sizeOf(PictureParameters));
    try std.testing.expectEqual(3140, @sizeOf(SliceParameters));
    // Misc parameter buffers: the type word, then the C payload struct.
    try std.testing.expectEqual(4 + 60, @sizeOf(RateControl));
    try std.testing.expectEqual(4 + 24, @sizeOf(FrameRate));
    try std.testing.expectEqual(4 + 24, @sizeOf(Hrd));
}
