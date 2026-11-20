use dolby_vision::rpu::dovi_rpu::DoviRpu;
use serde_json::{Value, json};
use std::{collections::HashMap, ffi::{CString, c_char}, ptr};

#[derive(Default)]
pub struct Context { maps: HashMap<u64, Value>, colors: HashMap<u64, Value>, header: Option<Value> }
#[unsafe(no_mangle)]
pub extern "C" fn ff_dovi_create() -> *mut Context { Box::into_raw(Box::new(Context::default())) }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_destroy(ctx: *mut Context) { if !ctx.is_null() { unsafe { drop(Box::from_raw(ctx)); } } }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_free(text: *mut c_char) { if !text.is_null() { unsafe { drop(CString::from_raw(text)); } } }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ff_dovi_parse(ctx: *mut Context, data: *const u8, count: usize) -> *mut c_char {
    if ctx.is_null() || data.is_null() || count > 1024 * 1024 { return ptr::null_mut(); }
    let ctx = unsafe { &mut *ctx };
    let bytes = unsafe { std::slice::from_raw_parts(data, count) };
    let value = (|| -> Result<Value, String> {
        let rpu = DoviRpu::parse_unspec62_nalu(bytes).map_err(|e| e.to_string())?;
        let mut value = serde_json::to_value(&rpu).map_err(|e| e.to_string())?;
        if !rpu.header.vdr_seq_info_present_flag {
            let mut h = ctx.header.clone().ok_or("missing RPU sequence header")?;
            h["use_prev_vdr_rpu_flag"] = json!(rpu.header.use_prev_vdr_rpu_flag);
            h["prev_vdr_rpu_id"] = json!(rpu.header.prev_vdr_rpu_id);
            value["header"] = h;
        } else { ctx.header = Some(value["header"].clone()); }
        if rpu.header.use_prev_vdr_rpu_flag {
            value["rpu_data_mapping"] = ctx.maps.get(&rpu.header.prev_vdr_rpu_id).cloned().ok_or("missing previous RPU mapping")?;
        } else if let Some(map) = &rpu.rpu_data_mapping { ctx.maps.insert(map.vdr_rpu_id, value["rpu_data_mapping"].clone()); }
        if let Some(dm) = &rpu.vdr_dm_data {
            if dm.compressed {
                let mut full = ctx.colors.get(&dm.current_dm_metadata_id).cloned().ok_or("missing compressed DM reference")?;
                for field in ["cmv29_metadata", "cmv40_metadata", "scene_refresh_flag", "affected_dm_metadata_id", "current_dm_metadata_id"] {
                    if let Some(v) = value["vdr_dm_data"].get(field) { full[field] = v.clone(); }
                }
                value["vdr_dm_data"] = full;
            }
            ctx.colors.insert(dm.affected_dm_metadata_id, value["vdr_dm_data"].clone());
        } else { return Err("missing DV color metadata".into()); }
        Ok(value)
    })().unwrap_or_else(|e| json!({"error": e}));
    CString::new(value.to_string()).map(CString::into_raw).unwrap_or(ptr::null_mut())
}
