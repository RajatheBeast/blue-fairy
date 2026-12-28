//! Formatting helpers for battery percentages, detail subtitles, and severity levels.

use crate::devices::{BatteryLevel, DeviceKind, MergedDevice};

pub fn battery_level(pct: i32, charging: bool) -> BatteryLevel {
    if charging {
        return BatteryLevel::Charging;
    }
    if pct < 0 {
        BatteryLevel::Unknown
    } else if pct <= 10 {
        BatteryLevel::Critical
    } else if pct <= 20 {
        BatteryLevel::Low
    } else {
        BatteryLevel::Normal
    }
}

pub fn format_battery_label(dev: &MergedDevice) -> String {
    let pct = dev.primary_battery();
    if pct < 0 {
        return if dev.connected {
            "--".to_string()
        } else {
            "Off".to_string()
        };
    }
    if dev.charging {
        format!("{pct}% ⚡")
    } else {
        format!("{pct}%")
    }
}

pub fn format_detail_label(dev: &MergedDevice) -> String {
    if !dev.connected {
        return if dev.is_audio {
            "Disconnected · Click to switch".to_string()
        } else {
            "Disconnected".to_string()
        };
    }

    let mut parts: Vec<String> = Vec::new();
    if dev.battery_left >= 0 && dev.battery_right >= 0 {
        parts.push(format!("L {}% · R {}%", dev.battery_left, dev.battery_right));
    } else if dev.battery_left >= 0 {
        parts.push(format!("L {}%", dev.battery_left));
    } else if dev.battery_right >= 0 {
        parts.push(format!("R {}%", dev.battery_right));
    }
    if dev.battery_case >= 0 {
        parts.push(format!("Case {}%", dev.battery_case));
    }

    if !parts.is_empty() {
        return parts.join(" · ");
    }

    if dev.is_active_output {
        return "Active output".to_string();
    }
    if dev.is_audio {
        return "Connected · Click to route audio".to_string();
    }

    match dev.kind {
        DeviceKind::Mouse => "Mouse".to_string(),
        DeviceKind::Keyboard => "Keyboard".to_string(),
        DeviceKind::Trackpad => "Trackpad".to_string(),
        DeviceKind::Controller => "Controller".to_string(),
        DeviceKind::Speaker => "Speaker".to_string(),
        DeviceKind::Headphones => "Headphones".to_string(),
        DeviceKind::AirPods => "AirPods".to_string(),
        DeviceKind::Other => "Bluetooth".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_airpods_pods_and_case() {
        let dev = MergedDevice {
            name: "AirPods Pro".into(),
            address: "bc:80:4e:a1:63:36".into(),
            group_id: String::new(),
            kind: DeviceKind::AirPods,
            connected: true,
            charging: false,
            is_audio: true,
            is_active_output: true,
            battery_single: 76,
            battery_left: 76,
            battery_right: 78,
            battery_case: 79,
        };
        assert_eq!(format_battery_label(&dev), "76%");
        assert_eq!(format_detail_label(&dev), "L 76% · R 78% · Case 79%");
        assert_eq!(battery_level(76, false), BatteryLevel::Normal);
        assert_eq!(battery_level(18, false), BatteryLevel::Low);
        assert_eq!(battery_level(8, false), BatteryLevel::Critical);
        assert_eq!(battery_level(40, true), BatteryLevel::Charging);
    }
}
