#[cfg(target_os = "linux")]
fn power_supply_root() -> String {
    std::env::var("ROOSYNC_POWER_ROOT").unwrap_or_else(|_| "/sys/class/power_supply".into())
}

#[cfg(target_os = "linux")]
fn detect_battery() -> bool {
    let entries = match std::fs::read_dir(power_supply_root()) {
        Ok(e) => e,
        Err(_) => return false,
    };
    entries.flatten().any(|e| e.file_name().to_string_lossy().starts_with("BAT"))
}

#[cfg(target_os = "linux")]
pub fn has_battery() -> bool {
    static CACHED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *CACHED.get_or_init(detect_battery)
}

#[cfg(target_os = "linux")]
pub fn on_battery() -> bool {
    let entries = match std::fs::read_dir(power_supply_root()) {
        Ok(e) => e,
        Err(_) => return false,
    };
    let mut has_bat = false;
    let mut mains_online = false;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with("BAT") {
            has_bat = true;
            continue;
        }
        let type_data = match std::fs::read_to_string(entry.path().join("type")) {
            Ok(d) => d,
            Err(_) => continue,
        };
        let supply_type = type_data.trim();
        if supply_type != "Mains" && supply_type != "USB" {
            continue;
        }
        if let Ok(online) = std::fs::read_to_string(entry.path().join("online")) {
            if online.trim() == "1" {
                mains_online = true;
            }
        }
    }
    has_bat && !mains_online
}

#[cfg(target_os = "macos")]
pub fn has_battery() -> bool {
    static CACHED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *CACHED.get_or_init(|| {
        let output = std::process::Command::new("pmset").args(["-g", "batt"]).output();
        match output {
            Ok(o) => String::from_utf8_lossy(&o.stdout).contains("InternalBattery"),
            Err(_) => false,
        }
    })
}

#[cfg(target_os = "macos")]
fn detect_on_battery() -> bool {
    use std::ffi::c_void;
    const UTF8_ENCODING: u32 = 0x0800_0100;
    #[link(name = "IOKit", kind = "framework")]
    unsafe extern "C" {
        fn IOPSCopyPowerSourcesInfo() -> *const c_void;
        fn IOPSGetProvidingPowerSourceType(snapshot: *const c_void) -> *const c_void;
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFRelease(cf: *const c_void);
        fn CFStringGetCString(the_string: *const c_void, buffer: *mut i8, buffer_size: isize, encoding: u32) -> u8;
    }
    unsafe {
        let blob = IOPSCopyPowerSourcesInfo();
        if blob.is_null() {
            return false;
        }
        let kind = IOPSGetProvidingPowerSourceType(blob);
        let mut buf = [0i8; 64];
        let ok = !kind.is_null() && CFStringGetCString(kind, buf.as_mut_ptr(), buf.len() as isize, UTF8_ENCODING) != 0;
        CFRelease(blob);
        if !ok {
            return false;
        }
        let text = std::ffi::CStr::from_ptr(buf.as_ptr()).to_string_lossy();
        text == "Battery Power"
    }
}

#[cfg(target_os = "macos")]
pub fn on_battery() -> bool {
    static CACHE: std::sync::Mutex<Option<(std::time::Instant, bool)>> = std::sync::Mutex::new(None);
    {
        let guard = CACHE.lock().unwrap();
        if let Some((when, value)) = &*guard {
            if when.elapsed() < std::time::Duration::from_secs(15) {
                return *value;
            }
        }
    }
    let value = detect_on_battery();
    let mut guard = CACHE.lock().unwrap();
    *guard = Some((std::time::Instant::now(), value));
    value
}

#[cfg(windows)]
pub fn power_status() -> (bool, bool) {
    #[repr(C)]
    struct SystemPowerStatus {
        acline: u8,
        battery_flag: u8,
        battery_life_percent: u8,
        reserved: u8,
        battery_life_time: u32,
        battery_full_life_time: u32,
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetSystemPowerStatus(status: *mut SystemPowerStatus) -> i32;
    }
    let mut status = SystemPowerStatus {
        acline: 255,
        battery_flag: 255,
        battery_life_percent: 0,
        reserved: 0,
        battery_life_time: 0,
        battery_full_life_time: 0,
    };
    let ok = unsafe { GetSystemPowerStatus(&mut status) };
    if ok == 0 {
        return (false, false);
    }
    let has_bat = status.battery_flag != 128 && status.battery_flag != 255;
    let on_bat = has_bat && status.acline == 0;
    (has_bat, on_bat)
}

#[cfg(windows)]
pub fn has_battery() -> bool {
    static CACHED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *CACHED.get_or_init(|| power_status().0)
}

#[cfg(windows)]
pub fn on_battery() -> bool {
    power_status().1
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
pub fn has_battery() -> bool {
    static CACHED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *CACHED.get_or_init(|| false)
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
pub fn on_battery() -> bool {
    false
}
