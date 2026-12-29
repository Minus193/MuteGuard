const CAPTURE_REGISTRY_PATH: &str =
    r"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture";
// Observed on Windows 11 when switching between Device Default Effects and Voice Clarity.
const SELECTED_EFFECT_PROFILE: &str = "{c876062a-a276-4ed6-b15b-3962e69007f8},2";
const DEVICE_DEFAULT_EFFECTS: &str = "{00D5B26C-4D0F-4A83-BB69-C2F12DC5FB10}";
const DISABLE_SYSFX: &str = "{1da5d803-d492-4edd-8c23-e0c0ffee7f0e},5";

#[derive(Clone, Copy, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
pub(crate) enum MicrophoneEffectIssue {
    EnhancementsOff,
    AlternateProfile,
    Disconnected,
}

impl MicrophoneEffectIssue {
    pub(crate) fn message(self) -> &'static str {
        match self {
            Self::EnhancementsOff => "Windows audio enhancements are off for this microphone.",
            Self::AlternateProfile => "Windows selected a different audio enhancement profile.",
            Self::Disconnected => "The MuteGuard effect is disconnected from this microphone.",
        }
    }
}

fn classify_effect_issue(
    disabled: bool,
    profile: Option<&str>,
    linked: bool,
) -> Option<MicrophoneEffectIssue> {
    use MicrophoneEffectIssue::*;
    if disabled {
        Some(EnhancementsOff)
    } else if profile.is_some_and(|id| !id.eq_ignore_ascii_case(DEVICE_DEFAULT_EFFECTS)) {
        Some(AlternateProfile)
    } else if !linked {
        Some(Disconnected)
    } else {
        None
    }
}

pub(crate) fn microphone_effect_issue(device_id: &str) -> Option<MicrophoneEffectIssue> {
    microphone_effect_conflict(device_id).map(|(issue, _)| issue)
}

fn microphone_effect_conflict(device_id: &str) -> Option<(MicrophoneEffectIssue, Option<String>)> {
    use windows::Win32::System::Registry::RRF_RT_REG_DWORD;

    let guid = capture_endpoint_guid(device_id)?;
    if !apo_follow_enabled()
        || !managed_apo_directory()
            .is_ok_and(|dir| dir.join(format!("endpoint-{guid}.json")).is_file())
    {
        return None;
    }
    let properties = wide(&format!(r"{CAPTURE_REGISTRY_PATH}\{guid}\Properties"));
    let profile = registry_effect_string(&properties, SELECTED_EFFECT_PROFILE)
        .filter(|value| valid_braced_guid(value));
    let disabled = ["FxProperties", "Properties"].iter().any(|branch| {
        let key = wide(&format!(r"{CAPTURE_REGISTRY_PATH}\{guid}\{branch}"));
        let name = wide(DISABLE_SYSFX);
        let mut value = 0_u32;
        let mut size = size_of::<u32>() as u32;
        let status = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                PCWSTR(key.as_ptr()),
                PCWSTR(name.as_ptr()),
                RRF_RT_REG_DWORD,
                None,
                Some((&mut value as *mut u32).cast()),
                Some(&mut size),
            )
        };
        status == ERROR_SUCCESS && value == 1
    });
    let status = capture_effect_status(device_id);
    let issue = classify_effect_issue(
        disabled,
        profile.as_deref(),
        status == "MuteGuard APO active",
    )?;
    let detail = match issue {
        MicrophoneEffectIssue::AlternateProfile => profile,
        MicrophoneEffectIssue::Disconnected => Some(status),
        MicrophoneEffectIssue::EnhancementsOff => None,
    };
    Some((issue, detail))
}

#[derive(serde::Deserialize, serde::Serialize)]
pub(crate) struct MicrophoneEffectNotice {
    device_id: String,
    pub(crate) issue: MicrophoneEffectIssue,
    pub(crate) time: String,
    active: bool,
    detail: Option<String>,
}

fn microphone_effect_notice_path() -> Result<PathBuf> {
    Ok(app_config_dir()?.join("microphone-effect-notice.json"))
}

pub(crate) fn microphone_effect_notice(device_id: &str) -> Option<MicrophoneEffectNotice> {
    let bytes = std::fs::read(microphone_effect_notice_path().ok()?).ok()?;
    let notice: MicrophoneEffectNotice = serde_json::from_slice(&bytes).ok()?;
    (notice.device_id == device_id).then_some(notice)
}

fn microphone_properties_uri(device_id: &str) -> String {
    let Some(guid) = device_id
        .strip_prefix("{0.0.1.00000000}.")
        .filter(|guid| valid_braced_guid(guid))
    else {
        return "ms-settings:sound-defaultinputproperties".to_string();
    };
    format!(
        "ms-settings:sound-properties?endpointId=%7B0.0.1.00000000%7D.%7B{}%7D",
        &guid[1..37]
    )
}

pub(crate) fn open_windows_microphone_properties(device_id: &str) -> Result<()> {
    open_windows_settings_uri(&microphone_properties_uri(device_id))
}

fn open_windows_settings_uri(uri: &str) -> Result<()> {
    let uri = wide(uri);
    let result = unsafe {
        ShellExecuteW(
            None,
            w!("open"),
            PCWSTR(uri.as_ptr()),
            None,
            None,
            SW_SHOWNORMAL,
        )
    };
    anyhow::ensure!(
        result.0 as isize > 32,
        "Windows could not open Sound settings"
    );
    Ok(())
}

thread_local! {
    static EFFECTS_MONITOR: RefCell<Option<(String, EffectsRegistryWatch)>> = const { RefCell::new(None) };
}

fn monitor_default_microphone_effects(device_id: Option<&str>) {
    EFFECTS_MONITOR.with_borrow_mut(|current| {
        if current.as_ref().map(|(id, _)| id.as_str()) == device_id {
            return;
        }
        *current = None;
        if let Some(id) = device_id {
            let hwnd = STATE.lock().unwrap().hwnd.0 as isize;
            match EffectsRegistryWatch::new(id, move || {
                post_audio_window_message(HWND(hwnd as *mut c_void), WM_MICROPHONE_EFFECTS_CHANGED);
            }) {
                Ok(watch) => *current = Some((id.to_string(), watch)),
                Err(error) => eprintln!("could not monitor microphone effects: {error:#}"),
            }
        }
    });
    check_default_microphone_effects();
}

fn check_default_microphone_effects() {
    let Some(id) = registered_capture_device_id() else {
        return;
    };
    if default_microphone_id().as_deref() != Some(&id)
        || !apo_follow_enabled()
        || managed_apo_directory().is_ok_and(|dir| dir.join("refresh.pending").is_file())
    {
        return;
    }
    let previous = microphone_effect_notice(&id);
    let conflict = microphone_effect_conflict(&id);
    if previous
        .as_ref()
        .filter(|notice| notice.active)
        .map(|notice| (notice.issue, notice.detail.as_deref()))
        == conflict
            .as_ref()
            .map(|(issue, detail)| (*issue, detail.as_deref()))
    {
        return;
    }
    let notice = if let Some((issue, detail)) = conflict {
        let time = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
        let name = capture_device_name(&id).unwrap_or_else(|| "Default microphone".to_string());
        show_microphone_effect_notification(
            "Microphone effects changed",
            &format!("{name}. {}", issue.message()),
            &microphone_properties_uri(&id),
        );
        MicrophoneEffectNotice {
            device_id: id,
            issue,
            time: format!(
                "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
                time.wYear, time.wMonth, time.wDay, time.wHour, time.wMinute, time.wSecond
            ),
            active: true,
            detail,
        }
    } else if let Some(mut notice) = previous {
        notice.active = false;
        notice
    } else {
        return;
    };
    let written = (|| {
        let path = microphone_effect_notice_path()?;
        write_file_atomically(
            &path,
            &serde_json::to_vec(&notice)?,
            "microphone effect notice",
        )
    })();
    if let Err(error) = written {
        eprintln!("could not save microphone effect notice: {error:#}");
    }
}

pub(crate) struct EffectsRegistryWatch {
    stop: std::os::windows::io::OwnedHandle,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl EffectsRegistryWatch {
    pub(crate) fn new(device_id: &str, changed: impl Fn() + Send + 'static) -> Result<Self> {
        use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
        use windows::Win32::{
            Foundation::{HANDLE, WAIT_OBJECT_0},
            System::{
                Registry::{
                    HKEY, KEY_NOTIFY, REG_NOTIFY_CHANGE_LAST_SET, REG_NOTIFY_CHANGE_NAME,
                    RegCloseKey, RegNotifyChangeKeyValue, RegOpenKeyExW,
                },
                Threading::{CreateEventW, INFINITE, WaitForMultipleObjects},
            },
        };

        let guid =
            capture_endpoint_guid(device_id).context("microphone endpoint ID is unavailable")?;
        let path = wide(&format!(r"{CAPTURE_REGISTRY_PATH}\{guid}"));
        let stop =
            unsafe { OwnedHandle::from_raw_handle(CreateEventW(None, true, false, None)?.0) };
        let worker_stop = stop.try_clone()?;
        let signal =
            unsafe { OwnedHandle::from_raw_handle(CreateEventW(None, false, false, None)?.0) };
        let worker = std::thread::Builder::new()
            .name("microphone-effects".into())
            .spawn(move || {
                let mut key = HKEY::default();
                unsafe {
                    if RegOpenKeyExW(
                        HKEY_LOCAL_MACHINE,
                        PCWSTR(path.as_ptr()),
                        0,
                        KEY_NOTIFY,
                        &mut key,
                    ) != ERROR_SUCCESS
                    {
                        return;
                    }
                    let handles = [
                        HANDLE(worker_stop.as_raw_handle()),
                        HANDLE(signal.as_raw_handle()),
                    ];
                    loop {
                        if RegNotifyChangeKeyValue(
                            key,
                            true,
                            REG_NOTIFY_CHANGE_NAME | REG_NOTIFY_CHANGE_LAST_SET,
                            handles[1],
                            true,
                        ) != ERROR_SUCCESS
                        {
                            break;
                        }
                        changed();
                        if WaitForMultipleObjects(&handles, false, INFINITE).0
                            != WAIT_OBJECT_0.0 + 1
                        {
                            break;
                        }
                    }
                    let _ = RegCloseKey(key);
                }
            })?;
        Ok(Self {
            stop,
            worker: Some(worker),
        })
    }
}

impl Drop for EffectsRegistryWatch {
    fn drop(&mut self) {
        use std::os::windows::io::AsRawHandle;
        use windows::Win32::{Foundation::HANDLE, System::Threading::SetEvent};

        let _ = unsafe { SetEvent(HANDLE(self.stop.as_raw_handle())) };
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

#[cfg(test)]
mod effects_monitor_tests {
    use super::*;

    #[test]
    fn microphone_properties_uri_targets_the_capture_endpoint() {
        assert_eq!(
            microphone_properties_uri("{0.0.1.00000000}.{12345678-9abc-4def-8012-3456789abcde}"),
            "ms-settings:sound-properties?endpointId=%7B0.0.1.00000000%7D.%7B12345678-9abc-4def-8012-3456789abcde%7D"
        );
        assert_eq!(
            microphone_properties_uri("unavailable"),
            "ms-settings:sound-defaultinputproperties"
        );
    }

    #[test]
    fn profile_change_can_bypass_a_still_registered_apo() {
        assert!(valid_braced_guid(DEVICE_DEFAULT_EFFECTS));
        assert!(classify_effect_issue(false, Some(DEVICE_DEFAULT_EFFECTS), true).is_none());
        assert!(matches!(
            classify_effect_issue(false, Some("{B4E34020-4B06-421D-9506-5ABA43ADD062}"), true),
            Some(MicrophoneEffectIssue::AlternateProfile)
        ));
        assert!(matches!(
            classify_effect_issue(true, None, true),
            Some(MicrophoneEffectIssue::EnhancementsOff)
        ));
        assert!(matches!(
            classify_effect_issue(false, None, false),
            Some(MicrophoneEffectIssue::Disconnected)
        ));
        assert!(classify_effect_issue(false, None, true).is_none());
    }
}
