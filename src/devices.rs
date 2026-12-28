//! Core Bluetooth device merging, deduplication, classification, and quick-switch selection.

pub const MAX_NAME_LEN: usize = 128;
pub const MAX_ADDR_LEN: usize = 64;
pub const MAX_GROUP_LEN: usize = 64;
pub const MAX_CAT_LEN: usize = 48;
pub const MAX_PART_LEN: usize = 32;
pub const MAX_DEVICES: usize = 32;

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeviceKind {
    AirPods = 0,
    Headphones = 1,
    Mouse = 2,
    Keyboard = 3,
    Trackpad = 4,
    Controller = 5,
    Speaker = 6,
    Other = 7,
}

impl DeviceKind {
    pub fn is_audio(self) -> bool {
        matches!(self, Self::AirPods | Self::Headphones | Self::Speaker)
    }

    pub fn sort_rank(self) -> u8 {
        match self {
            Self::AirPods => 0,
            Self::Headphones => 1,
            Self::Speaker => 2,
            Self::Mouse => 3,
            Self::Keyboard => 4,
            Self::Trackpad => 5,
            Self::Controller => 6,
            Self::Other => 7,
        }
    }
}

#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BatteryLevel {
    Unknown = 0,
    Normal = 1,
    Low = 2,
    Critical = 3,
    Charging = 4,
}

/// Raw Bluetooth device record read from IOBluetooth.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct RawBtDevice {
    pub name: [u8; MAX_NAME_LEN],
    pub address: [u8; MAX_ADDR_LEN],
    pub major_class: u32,
    pub minor_class: u32,
    pub connected: u32,
    pub is_audio: u32,
    pub is_active_output: u32,
    pub battery_single: i32,
    pub battery_left: i32,
    pub battery_right: i32,
    pub battery_case: i32,
    pub rssi: i32,
}

/// Raw accessory power source record read from IOKit (IOPSCopyPowerSourcesByType).
#[repr(C)]
#[derive(Clone, Copy)]
pub struct RawPowerAccessory {
    pub name: [u8; MAX_NAME_LEN],
    pub group_id: [u8; MAX_GROUP_LEN],
    pub category: [u8; MAX_CAT_LEN],
    pub part: [u8; MAX_PART_LEN],
    pub address: [u8; MAX_ADDR_LEN],
    pub percent: i32,
    pub charging: u32,
    pub present: u32,
}

/// Processed device ready for the native macOS popover and menu bar UI.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct UiDevice {
    pub name: [u8; MAX_NAME_LEN],
    pub address: [u8; MAX_ADDR_LEN],
    pub detail_label: [u8; MAX_NAME_LEN],
    pub battery_label: [u8; 32],
    pub kind: u32,
    pub battery_level: u32,
    pub battery_percent: i32,
    pub battery_left: i32,
    pub battery_right: i32,
    pub battery_case: i32,
    pub connected: u32,
    pub charging: u32,
    pub is_audio: u32,
    pub is_active_output: u32,
    pub is_quick_target: u32,
}

impl Default for UiDevice {
    fn default() -> Self {
        Self {
            name: [0; MAX_NAME_LEN],
            address: [0; MAX_ADDR_LEN],
            detail_label: [0; MAX_NAME_LEN],
            battery_label: [0; 32],
            kind: DeviceKind::Other as u32,
            battery_level: BatteryLevel::Unknown as u32,
            battery_percent: -1,
            battery_left: -1,
            battery_right: -1,
            battery_case: -1,
            connected: 0,
            charging: 0,
            is_audio: 0,
            is_active_output: 0,
            is_quick_target: 0,
        }
    }
}

#[derive(Debug, Clone)]
pub struct MergedDevice {
    pub name: String,
    pub address: String,
    pub group_id: String,
    pub kind: DeviceKind,
    pub connected: bool,
    pub charging: bool,
    pub is_audio: bool,
    pub is_active_output: bool,
    pub battery_single: i32,
    pub battery_left: i32,
    pub battery_right: i32,
    pub battery_case: i32,
}

impl MergedDevice {
    pub fn primary_battery(&self) -> i32 {
        if self.battery_left >= 0 && self.battery_right >= 0 {
            return self.battery_left.min(self.battery_right);
        }
        if self.battery_left >= 0 {
            return self.battery_left;
        }
        if self.battery_right >= 0 {
            return self.battery_right;
        }
        if self.battery_single >= 0 {
            return self.battery_single;
        }
        self.battery_case
    }

    pub fn has_any_battery(&self) -> bool {
        self.battery_single >= 0
            || self.battery_left >= 0
            || self.battery_right >= 0
            || self.battery_case >= 0
    }
}

pub fn cstr_to_string(buf: &[u8]) -> String {
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    String::from_utf8_lossy(&buf[..end]).trim().to_string()
}

pub fn write_cstr(dst: &mut [u8], s: &str) {
    dst.fill(0);
    if dst.is_empty() {
        return;
    }
    let max = dst.len() - 1;
    let bytes = s.as_bytes();
    let len = bytes.len().min(max);
    let mut safe_len = len;
    while safe_len > 0 && !s.is_char_boundary(safe_len) {
        safe_len -= 1;
    }
    dst[..safe_len].copy_from_slice(&bytes[..safe_len]);
    dst[safe_len] = 0;
}

/// Normalize a Bluetooth MAC address to lowercase colon-separated form.
pub fn normalize_address(addr: &str) -> String {
    let trimmed = addr.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return String::new();
    }
    trimmed.replace('-', ":")
}

/// Strip trailing " Case" / " Charging Case" and normalize curly apostrophes for matching.
pub fn normalize_device_name(name: &str) -> String {
    let mut s = name
        .trim()
        .replace('\u{2019}', "'")
        .replace('\u{2018}', "'")
        .to_ascii_lowercase();
    for suffix in [" charging case", " magsafe case", " case"] {
        if let Some(stripped) = s.strip_suffix(suffix) {
            s = stripped.trim().to_string();
        }
    }
    s
}

/// Strip leading possessive owner prefix (e.g. "raja's airpods pro" -> "airpods pro")
/// so IOBluetooth ("AirPods Pro") and IOKit ("Raja’s AirPods Pro") merge into one device.
pub fn base_device_name(name: &str) -> String {
    let norm = normalize_device_name(name);
    if let Some(idx) = norm.find("'s ") {
        let rest = norm[idx + 3..].trim();
        if !rest.is_empty() {
            return rest.to_string();
        }
    }
    norm
}

fn names_match(a: &str, b: &str) -> bool {
    let na = normalize_device_name(a);
    let nb = normalize_device_name(b);
    if na.is_empty() || nb.is_empty() {
        return false;
    }
    if na == nb {
        return true;
    }
    let ba = base_device_name(a);
    let bb = base_device_name(b);
    !ba.is_empty() && ba == bb
}

pub fn classify_device(name: &str, category: &str, major_class: u32, minor_class: u32, is_audio: bool) -> DeviceKind {
    let lower_name = name.to_ascii_lowercase();
    let lower_cat = category.to_ascii_lowercase();

    if lower_name.contains("airpods") {
        return DeviceKind::AirPods;
    }
    if lower_cat.contains("mouse")
        || lower_name.contains("mouse")
        || lower_name.contains("orochi")
        || lower_name.contains("mx master")
        || lower_name.contains("mx anywhere")
        || lower_name.contains("viper")
        || lower_name.contains("deathadder")
        || lower_name.contains("basilisk")
    {
        return DeviceKind::Mouse;
    }
    if lower_cat.contains("keyboard")
        || lower_name.contains("keyboard")
        || lower_name.contains("keychron")
        || lower_name.contains("hhkb")
    {
        return DeviceKind::Keyboard;
    }
    if lower_cat.contains("trackpad") || lower_name.contains("trackpad") {
        return DeviceKind::Trackpad;
    }
    if lower_cat.contains("game")
        || lower_name.contains("controller")
        || lower_name.contains("dualsense")
        || lower_name.contains("dualshock")
        || lower_name.contains("xbox")
    {
        return DeviceKind::Controller;
    }
    if lower_cat.contains("headset")
        || lower_cat.contains("headphone")
        || lower_cat.contains("audio battery case")
        || lower_name.contains("beats")
        || lower_name.contains("headphone")
        || lower_name.contains("buds")
        || lower_name.contains("wh-1000")
        || lower_name.contains("qc")
        || lower_name.contains("bose")
        || lower_name.contains("sony")
    {
        return DeviceKind::Headphones;
    }
    if lower_cat.contains("speaker")
        || lower_name.contains("speaker")
        || lower_name.contains("homepod")
        || lower_name.contains("soundlink")
        || lower_name.contains("jbl")
    {
        return DeviceKind::Speaker;
    }

    // Bluetooth Class of Device fallback
    if major_class == 5 {
        let sub = minor_class & 0x30;
        if sub == 0x20 {
            return DeviceKind::Mouse;
        }
        if sub == 0x10 {
            return DeviceKind::Keyboard;
        }
        if (minor_class & 0x0F) == 1 || (minor_class & 0x0F) == 2 {
            return DeviceKind::Controller;
        }
    }
    if major_class == 4 || is_audio {
        if minor_class == 5 || minor_class == 6 {
            return DeviceKind::Speaker;
        }
        return DeviceKind::Headphones;
    }

    DeviceKind::Other
}

fn clamp_pct(v: i32) -> i32 {
    if v < 0 {
        -1
    } else if v > 100 {
        100
    } else {
        v
    }
}

/// Merge IOBluetooth devices and IOKit accessory power sources into a deduplicated, sorted list.
pub fn merge_devices(
    bt_raw: &[RawBtDevice],
    power_raw: &[RawPowerAccessory],
    preferred_addr: &str,
) -> (Vec<MergedDevice>, Option<usize>) {
    let mut devices: Vec<MergedDevice> = Vec::new();

    // 1. Ingest IOBluetooth devices (deduplicating dual-mode BLE + Classic ACL entries).
    for raw in bt_raw {
        let name = cstr_to_string(&raw.name);
        let addr = normalize_address(&cstr_to_string(&raw.address));
        if name.is_empty() && addr.is_empty() {
            continue;
        }
        let connected = raw.connected != 0;
        let is_audio_flag = raw.is_audio != 0;
        let kind = classify_device(&name, "", raw.major_class, raw.minor_class, is_audio_flag);
        let is_audio = is_audio_flag || kind.is_audio();

        let has_bt_bat = raw.battery_single >= 0
            || raw.battery_left >= 0
            || raw.battery_right >= 0
            || raw.battery_case >= 0;
        if !connected && !is_audio && !has_bt_bat {
            continue;
        }

        let existing_idx = devices.iter().position(|d| {
            (!addr.is_empty() && d.address == addr) || names_match(&d.name, &name)
        });

        if let Some(idx) = existing_idx {
            let d = &mut devices[idx];
            if (is_audio && !d.is_audio) || (raw.is_active_output != 0 && !d.is_active_output) {
                if !addr.is_empty() {
                    d.address = addr;
                }
            }
            if name.len() > d.name.len() {
                d.name = name;
            }
            d.connected |= connected;
            d.is_audio |= is_audio;
            d.is_active_output |= raw.is_active_output != 0;
            if d.kind == DeviceKind::Other && kind != DeviceKind::Other {
                d.kind = kind;
            }
            if raw.battery_single >= 0 && d.battery_single < 0 {
                d.battery_single = clamp_pct(raw.battery_single);
            }
            if raw.battery_left >= 0 && d.battery_left < 0 {
                d.battery_left = clamp_pct(raw.battery_left);
            }
            if raw.battery_right >= 0 && d.battery_right < 0 {
                d.battery_right = clamp_pct(raw.battery_right);
            }
            if raw.battery_case >= 0 && d.battery_case < 0 {
                d.battery_case = clamp_pct(raw.battery_case);
            }
        } else {
            devices.push(MergedDevice {
                name: if name.is_empty() { addr.clone() } else { name },
                address: addr,
                group_id: String::new(),
                kind,
                connected,
                charging: false,
                is_audio,
                is_active_output: raw.is_active_output != 0,
                battery_single: clamp_pct(raw.battery_single),
                battery_left: clamp_pct(raw.battery_left),
                battery_right: clamp_pct(raw.battery_right),
                battery_case: clamp_pct(raw.battery_case),
            });
        }
    }

    // 2. Merge IOKit accessory power sources (the same source macOS Batteries widget uses).
    for acc in power_raw {
        let raw_name = cstr_to_string(&acc.name);
        let group_id = cstr_to_string(&acc.group_id);
        let category = cstr_to_string(&acc.category);
        let part = cstr_to_string(&acc.part).to_ascii_lowercase();
        let addr = normalize_address(&cstr_to_string(&acc.address));
        let pct = clamp_pct(acc.percent);
        if raw_name.is_empty() && addr.is_empty() {
            continue;
        }

        let is_case = part == "case"
            || category.to_ascii_lowercase().contains("case")
            || raw_name.to_ascii_lowercase().ends_with(" case");
        let clean_name = if is_case {
            strip_case_suffix(&raw_name)
        } else {
            raw_name.clone()
        };

        let match_idx = devices.iter().position(|d| {
            (!addr.is_empty() && !d.address.is_empty() && d.address == addr)
                || (!group_id.is_empty() && !d.group_id.is_empty() && d.group_id == group_id)
                || names_match(&d.name, &clean_name)
        });

        let idx = if let Some(i) = match_idx {
            i
        } else {
            let kind = classify_device(&clean_name, &category, 0, 0, false);
            devices.push(MergedDevice {
                name: clean_name.clone(),
                address: addr.clone(),
                group_id: group_id.clone(),
                kind,
                connected: true,
                charging: acc.charging != 0,
                is_audio: kind.is_audio(),
                is_active_output: false,
                battery_single: -1,
                battery_left: -1,
                battery_right: -1,
                battery_case: -1,
            });
            devices.len() - 1
        };

        let d = &mut devices[idx];
        // Prefer the fuller friendly name (e.g. "Raja’s AirPods Pro" over "AirPods Pro")
        if !clean_name.is_empty() && clean_name.len() > d.name.len() {
            d.name = clean_name;
        }
        if d.group_id.is_empty() && !group_id.is_empty() {
            d.group_id = group_id;
        }
        if d.address.is_empty() && !addr.is_empty() {
            d.address = addr;
        }
        if acc.present != 0 {
            d.connected = true;
        }
        if acc.charging != 0 && !is_case {
            d.charging = true;
        }
        let cat_kind = classify_device(&d.name, &category, 0, 0, d.is_audio);
        if d.kind == DeviceKind::Other && cat_kind != DeviceKind::Other {
            d.kind = cat_kind;
            d.is_audio |= cat_kind.is_audio();
        }

        if pct >= 0 {
            if is_case {
                d.battery_case = pct;
            } else if part == "left" {
                d.battery_left = pct;
            } else if part == "right" {
                d.battery_right = pct;
            } else {
                d.battery_single = pct;
            }
        }
    }

    // 3. Pick quick-switch target (preferred MAC -> AirPods -> any audio device).
    let norm_pref = normalize_address(preferred_addr);
    let quick_addr: Option<String> = if !norm_pref.is_empty() {
        devices
            .iter()
            .find(|d| d.address == norm_pref)
            .map(|d| d.address.clone())
    } else {
        None
    }
    .or_else(|| {
        devices
            .iter()
            .find(|d| d.kind == DeviceKind::AirPods && !d.address.is_empty())
            .map(|d| d.address.clone())
    })
    .or_else(|| {
        devices
            .iter()
            .find(|d| d.is_audio && !d.address.is_empty())
            .map(|d| d.address.clone())
    });

    // 4. Sort: Quick-switch target first, then connected before disconnected, then category rank, then name.
    devices.sort_by(|a, b| {
        let a_quick = quick_addr.as_deref() == Some(a.address.as_str()) && !a.address.is_empty();
        let b_quick = quick_addr.as_deref() == Some(b.address.as_str()) && !b.address.is_empty();
        b_quick
            .cmp(&a_quick)
            .then_with(|| b.connected.cmp(&a.connected))
            .then_with(|| a.kind.sort_rank().cmp(&b.kind.sort_rank()))
            .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
    });

    devices.truncate(MAX_DEVICES);

    let quick_idx = quick_addr.and_then(|qa| {
        devices
            .iter()
            .position(|d| !d.address.is_empty() && d.address == qa)
    });

    (devices, quick_idx)
}

fn strip_case_suffix(name: &str) -> String {
    let trimmed = name.trim();
    for suffix in [" Charging Case", " MagSafe Case", " Case"] {
        if let Some(stripped) = trimmed.strip_suffix(suffix) {
            return stripped.trim().to_string();
        }
    }
    trimmed.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn empty_bt() -> RawBtDevice {
        RawBtDevice {
            name: [0; MAX_NAME_LEN],
            address: [0; MAX_ADDR_LEN],
            major_class: 0,
            minor_class: 0,
            connected: 0,
            is_audio: 0,
            is_active_output: 0,
            battery_single: -1,
            battery_left: -1,
            battery_right: -1,
            battery_case: -1,
            rssi: 0,
        }
    }

    fn empty_acc() -> RawPowerAccessory {
        RawPowerAccessory {
            name: [0; MAX_NAME_LEN],
            group_id: [0; MAX_GROUP_LEN],
            category: [0; MAX_CAT_LEN],
            part: [0; MAX_PART_LEN],
            address: [0; MAX_ADDR_LEN],
            percent: -1,
            charging: 0,
            present: 1,
        }
    }

    #[test]
    fn merges_airpods_with_owner_prefix_and_mouse_keyboard() {
        let mut ap_bt = empty_bt();
        write_cstr(&mut ap_bt.name, "AirPods Pro");
        write_cstr(&mut ap_bt.address, "BC-80-4E-A1-63-36");
        ap_bt.connected = 1;
        ap_bt.is_audio = 1;
        ap_bt.is_active_output = 1;
        ap_bt.battery_left = 73;
        ap_bt.battery_right = 74;

        let mut mouse_bt = empty_bt();
        write_cstr(&mut mouse_bt.name, "Orochi V2");
        write_cstr(&mut mouse_bt.address, "E9-48-CD-94-2C-08");
        mouse_bt.connected = 1;

        let mut kb_bt = empty_bt();
        write_cstr(&mut kb_bt.name, "Raja’s Magic Keyboard");
        write_cstr(&mut kb_bt.address, "AC-97-38-69-0F-D4");
        kb_bt.connected = 1;
        kb_bt.battery_single = 69;

        let mut acc_ap = empty_acc();
        write_cstr(&mut acc_ap.name, "Raja’s AirPods Pro");
        write_cstr(&mut acc_ap.group_id, "D6F3FB0B");
        write_cstr(&mut acc_ap.category, "Headset");
        write_cstr(&mut acc_ap.part, "Combined");
        acc_ap.percent = 73;

        let mut acc_case = empty_acc();
        write_cstr(&mut acc_case.name, "Raja’s AirPods Pro Case");
        write_cstr(&mut acc_case.group_id, "D6F3FB0B");
        write_cstr(&mut acc_case.category, "Audio Battery Case");
        write_cstr(&mut acc_case.part, "Case");
        acc_case.percent = 79;

        let mut acc_mouse = empty_acc();
        write_cstr(&mut acc_mouse.name, "Orochi V2");
        write_cstr(&mut acc_mouse.category, "Mouse");
        acc_mouse.percent = 100;

        let mut acc_kb = empty_acc();
        write_cstr(&mut acc_kb.name, "Raja’s Magic Keyboard");
        write_cstr(&mut acc_kb.address, "AC:97:38:69:0F:D4");
        write_cstr(&mut acc_kb.category, "Keyboard");
        acc_kb.percent = 69;

        let (merged, quick_idx) = merge_devices(
            &[ap_bt, mouse_bt, kb_bt],
            &[acc_ap, acc_case, acc_mouse, acc_kb],
            "",
        );
        assert_eq!(merged.len(), 3);
        assert_eq!(quick_idx, Some(0));

        assert_eq!(merged[0].name, "Raja’s AirPods Pro");
        assert_eq!(merged[0].kind, DeviceKind::AirPods);
        assert_eq!(merged[0].address, "bc:80:4e:a1:63:36");
        assert_eq!(merged[0].battery_left, 73);
        assert_eq!(merged[0].battery_right, 74);
        assert_eq!(merged[0].battery_case, 79);
        assert!(merged[0].is_active_output);

        assert_eq!(merged[1].name, "Orochi V2");
        assert_eq!(merged[1].kind, DeviceKind::Mouse);
        assert_eq!(merged[1].primary_battery(), 100);

        assert_eq!(merged[2].name, "Raja’s Magic Keyboard");
        assert_eq!(merged[2].kind, DeviceKind::Keyboard);
        assert_eq!(merged[2].primary_battery(), 69);
    }

    #[test]
    fn skips_disconnected_non_audio_phone() {
        let mut iphone = empty_bt();
        write_cstr(&mut iphone.name, "Raja’s iPhone");
        write_cstr(&mut iphone.address, "5C-B8-B7-A8-36-02");
        iphone.connected = 0;

        let (merged, quick_idx) = merge_devices(&[iphone], &[], "");
        assert!(merged.is_empty());
        assert_eq!(quick_idx, None);
    }
}
