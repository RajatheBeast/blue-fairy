//! BlueFairy Rust core library & C FFI exports for the macOS menu bar bridge.

pub mod devices;
pub mod format;

use std::ffi::CStr;
use std::os::raw::c_char;
use std::slice;

use crate::devices::{
    merge_devices, write_cstr, RawBtDevice, RawPowerAccessory, UiDevice, MAX_DEVICES,
};
use crate::format::{battery_level, format_battery_label, format_detail_label};

extern "C" {
    pub fn bluefairy_run_app() -> i32;
}

/// Process raw Bluetooth + IOKit power accessory arrays into sorted, merged UI rows.
/// Returns the number of devices written to `out_devices`, and writes the quick-switch
/// index (or -1 if none) to `out_quick_index`.
#[no_mangle]
pub unsafe extern "C" fn bluefairy_process_devices(
    bt_ptr: *const RawBtDevice,
    bt_len: usize,
    acc_ptr: *const RawPowerAccessory,
    acc_len: usize,
    preferred_addr: *const c_char,
    out_devices: *mut UiDevice,
    out_capacity: usize,
    out_quick_index: *mut i32,
) -> usize {
    let bt_slice = if bt_ptr.is_null() || bt_len == 0 {
        &[]
    } else {
        slice::from_raw_parts(bt_ptr, bt_len)
    };
    let acc_slice = if acc_ptr.is_null() || acc_len == 0 {
        &[]
    } else {
        slice::from_raw_parts(acc_ptr, acc_len)
    };
    let pref = if preferred_addr.is_null() {
        ""
    } else {
        CStr::from_ptr(preferred_addr).to_str().unwrap_or("")
    };

    let (merged, quick_idx) = merge_devices(bt_slice, acc_slice, pref);

    if !out_quick_index.is_null() {
        *out_quick_index = quick_idx.map(|i| i as i32).unwrap_or(-1);
    }

    if out_devices.is_null() || out_capacity == 0 {
        return 0;
    }

    let count = merged.len().min(out_capacity).min(MAX_DEVICES);
    let out_slice = slice::from_raw_parts_mut(out_devices, count);

    for (i, dev) in merged.iter().take(count).enumerate() {
        let mut ui = UiDevice::default();
        write_cstr(&mut ui.name, &dev.name);
        write_cstr(&mut ui.address, &dev.address);
        write_cstr(&mut ui.detail_label, &format_detail_label(dev));
        write_cstr(&mut ui.battery_label, &format_battery_label(dev));

        let pct = dev.primary_battery();
        ui.kind = dev.kind as u32;
        ui.battery_level = battery_level(pct, dev.charging) as u32;
        ui.battery_percent = pct;
        ui.battery_left = dev.battery_left;
        ui.battery_right = dev.battery_right;
        ui.battery_case = dev.battery_case;
        ui.connected = u32::from(dev.connected);
        ui.charging = u32::from(dev.charging);
        ui.is_audio = u32::from(dev.is_audio);
        ui.is_active_output = u32::from(dev.is_active_output);
        ui.is_quick_target = u32::from(quick_idx == Some(i));
        out_slice[i] = ui;
    }

    count
}
