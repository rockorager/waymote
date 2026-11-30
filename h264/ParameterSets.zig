//! Writes the Constrained Baseline SPS and PPS that every Waymote encoder
//! backend puts in front of its IDR pictures. Backends code their slice
//! headers against these values: 16-bit frame_num, pic_order_cnt_type 2,
//! one reference frame, CAVLC, and deblocking control in the slice header.

const std = @import("std");
const BitWriter = @import("BitWriter.zig");

/// Bits of frame_num in slice headers.
pub const log2_max_frame_num = 16;

pub const Options = struct {
    /// Picture size; the coded size is rounded up to whole macroblocks and
    /// cropped back to this.
    width: u32,
    height: u32,
    level_idc: u8,
    /// The slice QP that slice_qp_delta is relative to.
    pic_init_qp: u8,
};

/// Appends the SPS and PPS NAL units to `output`, using `w` as scratch.
pub fn write(w: *BitWriter, output: *std.ArrayList(u8), allocator: std.mem.Allocator, options: Options) !void {
    const mb_width = (options.width + 15) / 16;
    const mb_height = (options.height + 15) / 16;
    // Sequence parameter set (7.3.2.1.1): Constrained Baseline.
    try w.bits(66, 8);
    try w.bits(0b1100_0000, 8);
    try w.bits(options.level_idc, 8);
    try w.ue(0); // seq_parameter_set_id
    try w.ue(log2_max_frame_num - 4);
    try w.ue(2); // pic_order_cnt_type
    try w.ue(1); // max_num_ref_frames
    try w.flag(false); // gaps_in_frame_num_value_allowed_flag
    try w.ue(mb_width - 1);
    try w.ue(mb_height - 1);
    try w.flag(true); // frame_mbs_only_flag
    try w.flag(true); // direct_8x8_inference_flag
    const crop_right = (mb_width * 16 - options.width) / 2;
    const crop_bottom = (mb_height * 16 - options.height) / 2;
    const cropping = crop_right != 0 or crop_bottom != 0;
    try w.flag(cropping);
    if (cropping) {
        try w.ue(0);
        try w.ue(crop_right);
        try w.ue(0);
        try w.ue(crop_bottom);
    }
    // VUI with bitstream_restriction so decoders output each frame at once.
    try w.flag(true);
    try w.flag(false); // aspect_ratio_info_present_flag
    try w.flag(false); // overscan_info_present_flag
    try w.flag(false); // video_signal_type_present_flag
    try w.flag(false); // chroma_loc_info_present_flag
    try w.flag(false); // timing_info_present_flag
    try w.flag(false); // nal_hrd_parameters_present_flag
    try w.flag(false); // vcl_hrd_parameters_present_flag
    try w.flag(false); // pic_struct_present_flag
    try w.flag(true); // bitstream_restriction_flag
    try w.flag(true); // motion_vectors_over_pic_boundaries_flag
    try w.ue(0); // max_bytes_per_pic_denom
    try w.ue(0); // max_bits_per_mb_denom
    try w.ue(16); // log2_max_mv_length_horizontal
    try w.ue(16); // log2_max_mv_length_vertical
    try w.ue(0); // max_num_reorder_frames
    try w.ue(1); // max_dec_frame_buffering
    try w.trailing();
    try w.finishNal(output, allocator, 3, 7);

    // Picture parameter set (7.3.2.2).
    try w.ue(0); // pic_parameter_set_id
    try w.ue(0); // seq_parameter_set_id
    try w.flag(false); // entropy_coding_mode_flag: CAVLC
    try w.flag(false); // bottom_field_pic_order_in_frame_present_flag
    try w.ue(0); // num_slice_groups_minus1
    try w.ue(0); // num_ref_idx_l0_default_active_minus1
    try w.ue(0); // num_ref_idx_l1_default_active_minus1
    try w.flag(false); // weighted_pred_flag
    try w.bits(0, 2); // weighted_bipred_idc
    try w.se(@as(i32, options.pic_init_qp) - 26); // pic_init_qp_minus26
    try w.se(0); // pic_init_qs_minus26
    try w.se(0); // chroma_qp_index_offset
    try w.flag(true); // deblocking_filter_control_present_flag
    try w.flag(false); // constrained_intra_pred_flag
    try w.flag(false); // redundant_pic_cnt_present_flag
    try w.trailing();
    try w.finishNal(output, allocator, 3, 8);
}
