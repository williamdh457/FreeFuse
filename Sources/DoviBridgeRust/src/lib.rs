use dolby_vision::rpu::dovi_rpu::DoviRpu;
use dolby_vision::rpu::extension_metadata::blocks::ExtMetadataBlock;
use dolby_vision::rpu::extension_metadata::{DmData, WithExtMetadataBlocks};
use dolby_vision::rpu::rpu_data_header::RpuDataHeader;
use dolby_vision::rpu::rpu_data_mapping::{DoviMappingMethod, DoviNlqMethod, RpuDataMapping};
use dolby_vision::rpu::vdr_dm_data::VdrDmData;
use serde_json::json;
use std::{
    collections::HashMap,
    ffi::{CString, c_char},
    ptr,
};

const FF_DOVI_MAX_CURVES: usize = 3;
const FF_DOVI_MAX_PIVOTS: usize = 9;
const FF_DOVI_MAX_PIECES: usize = 8;
const FF_DOVI_MAX_L2: usize = 32;
const FF_DOVI_MAX_L8: usize = 32;
const FF_DOVI_MAX_L10: usize = 16;

#[repr(C)]
#[derive(Copy, Clone)]
pub struct FF_DoviCurve {
    pub num_pivots: u8,
    pub pivots: [u16; FF_DOVI_MAX_PIVOTS],
    pub mapping_idc: u8,
    pub poly_coef_int: [[i64; 3]; FF_DOVI_MAX_PIECES],
    pub poly_coef: [[u64; 3]; FF_DOVI_MAX_PIECES],
    pub mmr_order_minus1: [u8; FF_DOVI_MAX_PIECES],
    pub mmr_constant_int: [i64; FF_DOVI_MAX_PIECES],
    pub mmr_constant: [u64; FF_DOVI_MAX_PIECES],
    pub mmr_coef_int: [[[i64; 7]; 3]; FF_DOVI_MAX_PIECES],
    pub mmr_coef: [[[u64; 7]; 3]; FF_DOVI_MAX_PIECES],
}

impl Default for FF_DoviCurve {
    fn default() -> Self {
        Self {
            num_pivots: 0,
            pivots: [0; FF_DOVI_MAX_PIVOTS],
            mapping_idc: 0,
            poly_coef_int: [[0; 3]; FF_DOVI_MAX_PIECES],
            poly_coef: [[0; 3]; FF_DOVI_MAX_PIECES],
            mmr_order_minus1: [0; FF_DOVI_MAX_PIECES],
            mmr_constant_int: [0; FF_DOVI_MAX_PIECES],
            mmr_constant: [0; FF_DOVI_MAX_PIECES],
            mmr_coef_int: [[[0; 7]; 3]; FF_DOVI_MAX_PIECES],
            mmr_coef: [[[0; 7]; 3]; FF_DOVI_MAX_PIECES],
        }
    }
}

#[repr(C)]
#[derive(Copy, Clone, Default)]
pub struct FF_DoviLevel2 {
    pub target_max_pq: u16,
    pub trim_slope: u16,
    pub trim_offset: u16,
    pub trim_power: u16,
    pub trim_chroma_weight: u16,
    pub trim_saturation_gain: u16,
    pub ms_weight: i16,
}

#[repr(C)]
#[derive(Copy, Clone, Default)]
pub struct FF_DoviLevel8 {
    pub target_display_index: u8,
    pub trim_slope: u16,
    pub trim_offset: u16,
    pub trim_power: u16,
    pub trim_chroma_weight: u16,
    pub trim_saturation_gain: u16,
    pub ms_weight: u16,
    pub target_mid_contrast: u16,
    pub clip_trim: u16,
}

#[repr(C)]
#[derive(Copy, Clone, Default)]
pub struct FF_DoviLevel10 {
    pub target_display_index: u8,
    pub target_max_pq: u16,
    pub target_min_pq: u16,
    pub target_primary_index: u8,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct FF_DoviParsedRpu {
    pub coefficient_data_type: u8,
    pub coefficient_log2_denom: u64,
    pub bl_bit_depth_minus8: u8,
    pub el_bit_depth_minus8: u8,
    pub disable_residual_flag: bool,

    pub mapping_color_space: u64,
    pub curves: [FF_DoviCurve; FF_DOVI_MAX_CURVES],

    pub has_nlq: bool,
    pub nlq_method_idc: i32,
    pub nlq_offset: [u16; 3],
    pub vdr_in_max_int: [u64; 3],
    pub vdr_in_max: [u64; 3],
    pub linear_deadzone_slope_int: [u64; 3],
    pub linear_deadzone_slope: [u64; 3],
    pub linear_deadzone_threshold_int: [u64; 3],
    pub linear_deadzone_threshold: [u64; 3],

    pub ycc_to_rgb_coef: [i16; 9],
    pub ycc_to_rgb_offset: [u32; 3],
    pub rgb_to_lms_coef: [i16; 9],
    pub source_min_pq: u16,
    pub source_max_pq: u16,

    pub has_l1: bool,
    pub l1_min_pq: u16,
    pub l1_max_pq: u16,
    pub l1_avg_pq: u16,

    pub l2_count: u16,
    pub l2: [FF_DoviLevel2; FF_DOVI_MAX_L2],
    pub l8_count: u16,
    pub l8: [FF_DoviLevel8; FF_DOVI_MAX_L8],
    pub l10_count: u16,
    pub l10: [FF_DoviLevel10; FF_DOVI_MAX_L10],
}

impl Default for FF_DoviParsedRpu {
    fn default() -> Self {
        Self {
            coefficient_data_type: 0,
            coefficient_log2_denom: 0,
            bl_bit_depth_minus8: 0,
            el_bit_depth_minus8: 0,
            disable_residual_flag: false,
            mapping_color_space: 0,
            curves: [FF_DoviCurve::default(); FF_DOVI_MAX_CURVES],
            has_nlq: false,
            nlq_method_idc: -1,
            nlq_offset: [0; 3],
            vdr_in_max_int: [0; 3],
            vdr_in_max: [0; 3],
            linear_deadzone_slope_int: [0; 3],
            linear_deadzone_slope: [0; 3],
            linear_deadzone_threshold_int: [0; 3],
            linear_deadzone_threshold: [0; 3],
            ycc_to_rgb_coef: [0; 9],
            ycc_to_rgb_offset: [0; 3],
            rgb_to_lms_coef: [0; 9],
            source_min_pq: 0,
            source_max_pq: 0,
            has_l1: false,
            l1_min_pq: 0,
            l1_max_pq: 0,
            l1_avg_pq: 0,
            l2_count: 0,
            l2: [FF_DoviLevel2::default(); FF_DOVI_MAX_L2],
            l8_count: 0,
            l8: [FF_DoviLevel8::default(); FF_DOVI_MAX_L8],
            l10_count: 0,
            l10: [FF_DoviLevel10::default(); FF_DOVI_MAX_L10],
        }
    }
}

#[derive(Default)]
pub struct Context {
    header: Option<RpuDataHeader>,
    maps: HashMap<u64, RpuDataMapping>,
    colors: HashMap<u64, VdrDmData>,
}

fn parse_into_state(ctx: &mut Context, bytes: &[u8]) -> Result<DoviRpu, String> {
    let mut rpu = DoviRpu::parse_unspec62_nalu(bytes).map_err(|e| e.to_string())?;
    let header = if !rpu.header.vdr_seq_info_present_flag {
        let mut h = ctx
            .header
            .clone()
            .ok_or_else(|| "missing RPU sequence header".to_string())?;
        h.use_prev_vdr_rpu_flag = rpu.header.use_prev_vdr_rpu_flag;
        h.prev_vdr_rpu_id = rpu.header.prev_vdr_rpu_id;
        h
    } else {
        ctx.header = Some(rpu.header.clone());
        rpu.header.clone()
    };

    let mapping = if header.use_prev_vdr_rpu_flag {
        ctx.maps
            .get(&header.prev_vdr_rpu_id)
            .cloned()
            .ok_or_else(|| "missing previous RPU mapping".to_string())?
    } else if let Some(map) = rpu.rpu_data_mapping.take() {
        ctx.maps.insert(map.vdr_rpu_id, map.clone());
        map
    } else {
        return Err("missing RPU mapping".into());
    };

    let dm = if let Some(mut dm) = rpu.vdr_dm_data.take() {
        if dm.compressed {
            let mut full = ctx
                .colors
                .get(&dm.current_dm_metadata_id)
                .cloned()
                .ok_or_else(|| "missing compressed DM reference".to_string())?;
            full.cmv29_metadata = dm.cmv29_metadata;
            full.cmv40_metadata = dm.cmv40_metadata;
            full.scene_refresh_flag = dm.scene_refresh_flag;
            full.affected_dm_metadata_id = dm.affected_dm_metadata_id;
            full.current_dm_metadata_id = dm.current_dm_metadata_id;
            dm = full;
        }
        ctx.colors.insert(dm.affected_dm_metadata_id, dm.clone());
        dm
    } else {
        return Err("missing DV color metadata".into());
    };

    rpu.header = header;
    rpu.rpu_data_mapping = Some(mapping);
    rpu.vdr_dm_data = Some(dm);
    Ok(rpu)
}

fn fill_ext_blocks(blocks: &[ExtMetadataBlock], out: &mut FF_DoviParsedRpu) {
    for block in blocks {
        match block {
            ExtMetadataBlock::Level1(b) => {
                out.has_l1 = true;
                if b.min_pq > 0 {
                    out.l1_min_pq = b.min_pq;
                }
                if b.max_pq > 0 {
                    out.l1_max_pq = b.max_pq;
                }
                if b.avg_pq > 0 {
                    out.l1_avg_pq = b.avg_pq;
                }
            }
            ExtMetadataBlock::Level2(b) => {
                let idx = out.l2_count as usize;
                if idx < FF_DOVI_MAX_L2 {
                    out.l2[idx] = FF_DoviLevel2 {
                        target_max_pq: b.target_max_pq,
                        trim_slope: b.trim_slope,
                        trim_offset: b.trim_offset,
                        trim_power: b.trim_power,
                        trim_chroma_weight: b.trim_chroma_weight,
                        trim_saturation_gain: b.trim_saturation_gain,
                        ms_weight: b.ms_weight,
                    };
                    out.l2_count += 1;
                }
            }
            ExtMetadataBlock::Level8(b) => {
                let idx = out.l8_count as usize;
                if idx < FF_DOVI_MAX_L8 {
                    out.l8[idx] = FF_DoviLevel8 {
                        target_display_index: b.target_display_index,
                        trim_slope: b.trim_slope,
                        trim_offset: b.trim_offset,
                        trim_power: b.trim_power,
                        trim_chroma_weight: b.trim_chroma_weight,
                        trim_saturation_gain: b.trim_saturation_gain,
                        ms_weight: b.ms_weight,
                        target_mid_contrast: if b.length > 10 { b.target_mid_contrast } else { 2048 },
                        clip_trim: if b.length > 12 { b.clip_trim } else { 2048 },
                    };
                    out.l8_count += 1;
                }
            }
            ExtMetadataBlock::Level10(b) => {
                let idx = out.l10_count as usize;
                if idx < FF_DOVI_MAX_L10 {
                    out.l10[idx] = FF_DoviLevel10 {
                        target_display_index: b.target_display_index,
                        target_max_pq: b.target_max_pq,
                        target_min_pq: b.target_min_pq,
                        target_primary_index: b.target_primary_index,
                    };
                    out.l10_count += 1;
                }
            }
            _ => {}
        }
    }
}

fn fill_parsed_rpu(rpu: &DoviRpu, out: &mut FF_DoviParsedRpu) -> Result<(), String> {
    *out = FF_DoviParsedRpu::default();
    let header = &rpu.header;
    let mapping = rpu
        .rpu_data_mapping
        .as_ref()
        .ok_or_else(|| "incomplete RPU".to_string())?;
    let dm = rpu
        .vdr_dm_data
        .as_ref()
        .ok_or_else(|| "incomplete RPU".to_string())?;

    out.coefficient_data_type = header.coefficient_data_type;
    out.coefficient_log2_denom = header.coefficient_log2_denom;
    out.bl_bit_depth_minus8 = header.bl_bit_depth_minus8.min(255) as u8;
    out.el_bit_depth_minus8 = header.el_bit_depth_minus8.min(255) as u8;
    out.disable_residual_flag = header.disable_residual_flag;

    out.mapping_color_space = mapping.mapping_color_space;
    out.nlq_method_idc = match mapping.nlq_method_idc {
        Some(DoviNlqMethod::LinearDeadzone) => 0,
        None => -1,
    };

    for (cmp, curve) in mapping.curves.iter().enumerate() {
        let num_pivots = curve.pivots.len();
        if !(2..=FF_DOVI_MAX_PIVOTS).contains(&num_pivots) {
            return Err("invalid RPU pivots".into());
        }
        let dst = &mut out.curves[cmp];
        dst.num_pivots = num_pivots as u8;
        for (i, &p) in curve.pivots.iter().enumerate() {
            dst.pivots[i] = p;
        }
        dst.mapping_idc = match curve.mapping_idc {
            DoviMappingMethod::Polynomial => 0,
            DoviMappingMethod::MMR => 1,
            DoviMappingMethod::Invalid => 255,
        };
        let pieces = (num_pivots - 1).min(FF_DOVI_MAX_PIECES);
        if let Some(poly) = &curve.polynomial {
            for i in 0..pieces {
                if let Some(row) = poly.poly_coef_int.get(i) {
                    for (k, &v) in row.iter().take(3).enumerate() {
                        dst.poly_coef_int[i][k] = v;
                    }
                }
                if let Some(row) = poly.poly_coef.get(i) {
                    for (k, &v) in row.iter().take(3).enumerate() {
                        dst.poly_coef[i][k] = v;
                    }
                }
            }
        }
        if let Some(mmr) = &curve.mmr {
            for i in 0..pieces {
                if let Some(&v) = mmr.mmr_order_minus1.get(i) {
                    dst.mmr_order_minus1[i] = v;
                }
                if let Some(&v) = mmr.mmr_constant_int.get(i) {
                    dst.mmr_constant_int[i] = v;
                }
                if let Some(&v) = mmr.mmr_constant.get(i) {
                    dst.mmr_constant[i] = v;
                }
                if let Some(orders) = mmr.mmr_coef_int.get(i) {
                    for (o, coeffs) in orders.iter().take(3).enumerate() {
                        for (k, &v) in coeffs.iter().take(7).enumerate() {
                            dst.mmr_coef_int[i][o][k] = v;
                        }
                    }
                }
                if let Some(orders) = mmr.mmr_coef.get(i) {
                    for (o, coeffs) in orders.iter().take(3).enumerate() {
                        for (k, &v) in coeffs.iter().take(7).enumerate() {
                            dst.mmr_coef[i][o][k] = v;
                        }
                    }
                }
            }
        }
    }

    if let Some(nlq) = &mapping.nlq {
        out.has_nlq = true;
        out.nlq_offset = nlq.nlq_offset;
        out.vdr_in_max_int = nlq.vdr_in_max_int;
        out.vdr_in_max = nlq.vdr_in_max;
        out.linear_deadzone_slope_int = nlq.linear_deadzone_slope_int;
        out.linear_deadzone_slope = nlq.linear_deadzone_slope;
        out.linear_deadzone_threshold_int = nlq.linear_deadzone_threshold_int;
        out.linear_deadzone_threshold = nlq.linear_deadzone_threshold;
    }

    out.ycc_to_rgb_coef = [
        dm.ycc_to_rgb_coef0,
        dm.ycc_to_rgb_coef1,
        dm.ycc_to_rgb_coef2,
        dm.ycc_to_rgb_coef3,
        dm.ycc_to_rgb_coef4,
        dm.ycc_to_rgb_coef5,
        dm.ycc_to_rgb_coef6,
        dm.ycc_to_rgb_coef7,
        dm.ycc_to_rgb_coef8,
    ];
    out.ycc_to_rgb_offset = [
        dm.ycc_to_rgb_offset0,
        dm.ycc_to_rgb_offset1,
        dm.ycc_to_rgb_offset2,
    ];
    out.rgb_to_lms_coef = [
        dm.rgb_to_lms_coef0,
        dm.rgb_to_lms_coef1,
        dm.rgb_to_lms_coef2,
        dm.rgb_to_lms_coef3,
        dm.rgb_to_lms_coef4,
        dm.rgb_to_lms_coef5,
        dm.rgb_to_lms_coef6,
        dm.rgb_to_lms_coef7,
        dm.rgb_to_lms_coef8,
    ];
    out.source_min_pq = dm.source_min_pq;
    out.source_max_pq = dm.source_max_pq;

    if let Some(cmv29) = &dm.cmv29_metadata {
        let blocks = match cmv29 {
            DmData::V29(m) => m.blocks_ref(),
            DmData::V40(m) => m.blocks_ref(),
        };
        fill_ext_blocks(blocks, out);
    }
    if let Some(cmv40) = &dm.cmv40_metadata {
        let blocks = match cmv40 {
            DmData::V29(m) => m.blocks_ref(),
            DmData::V40(m) => m.blocks_ref(),
        };
        fill_ext_blocks(blocks, out);
    }
    Ok(())
}

fn write_err(err_buf: *mut c_char, err_buf_len: usize, msg: &str) {
    if err_buf.is_null() || err_buf_len == 0 {
        return;
    }
    let bytes = msg.as_bytes();
    let copy_len = bytes.len().min(err_buf_len - 1);
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr() as *const c_char, err_buf, copy_len);
        *err_buf.add(copy_len) = 0;
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ff_dovi_create() -> *mut Context {
    Box::into_raw(Box::new(Context::default()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_destroy(ctx: *mut Context) {
    if !ctx.is_null() {
        unsafe { drop(Box::from_raw(ctx)); }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_free(text: *mut c_char) {
    if !text.is_null() {
        unsafe { drop(CString::from_raw(text)); }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_parse_raw(
    ctx: *mut Context,
    data: *const u8,
    count: usize,
    out: *mut FF_DoviParsedRpu,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    if ctx.is_null() || data.is_null() || out.is_null() || count > 1024 * 1024 {
        write_err(err_buf, err_buf_len, "invalid RPU parser arguments");
        return -1;
    }
    let ctx = unsafe { &mut *ctx };
    let bytes = unsafe { std::slice::from_raw_parts(data, count) };
    let out_ref = unsafe { &mut *out };
    match parse_into_state(ctx, bytes).and_then(|rpu| fill_parsed_rpu(&rpu, out_ref)) {
        Ok(()) => 0,
        Err(e) => {
            write_err(err_buf, err_buf_len, &e);
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_parse(
    ctx: *mut Context,
    data: *const u8,
    count: usize,
) -> *mut c_char {
    if ctx.is_null() || data.is_null() || count > 1024 * 1024 {
        return ptr::null_mut();
    }
    let ctx = unsafe { &mut *ctx };
    let bytes = unsafe { std::slice::from_raw_parts(data, count) };
    let value = parse_into_state(ctx, bytes)
        .and_then(|rpu| serde_json::to_value(&rpu).map_err(|e| e.to_string()))
        .unwrap_or_else(|e| json!({"error": e}));
    CString::new(value.to_string())
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}
