use dioxus::prelude::*;

use crate::gui::controls::{ColorPicker, Range, Select, SelectOption};

pub(crate) fn render(settings: Signal<super::super::SettingsSnapshot>) -> Element {
    let snapshot = settings();
    let accent_options = vec![
        SelectOption::new("SystemColor", crate::gui::SYSTEM_COLOR_LABEL).icon("icon-widget"),
        SelectOption::new("Custom", "Custom color").icon("icon-palette"),
    ];

    rsx! {
        section { class: "general-panel", id: "general-settings",
            div { class: "general-header",
                h1 { "General" }
            }

            div { class: "settings-card-grid",
                MicrophoneLevelCard {}

                section { class: "sound-card startup-card",
                    div { class: "sound-card-title startup-row",
                        div { class: "startup-copy",
                            h2 { "Start with Windows" }
                            p { "Launch MuteGuard silently when you sign in." }
                        }
                        Toggle {
                            checked: snapshot.config.startup.launch_on_startup,
                            onchange: move |checked| {
                                super::super::update_settings(settings, |config| {
                                    config.startup.launch_on_startup = checked;
                                });
                            }
                        }
                    }
                }

                section { class: "sound-card startup-card",
                    div { class: "sound-card-title startup-row",
                        div { class: "startup-copy",
                            h2 { "Mute microphone on startup" }
                            p { "Mute the default microphone when MuteGuard starts." }
                        }
                        Toggle {
                            checked: snapshot.config.startup.mute_on_startup,
                            onchange: move |checked| {
                                super::super::update_settings(settings, |config| {
                                    config.startup.mute_on_startup = checked;
                                });
                            }
                        }
                    }
                }

                DeviceNotificationCard {
                    settings,
                    enabled: snapshot.config.device_notifications.notify_changes,
                }

                UpdateCard {
                    settings,
                    enabled: snapshot.config.updates.check_automatically,
                }

                section { class: "sound-card appearance-card",
                    div { class: "sound-card-title",
                        div { class: "startup-copy",
                            h2 { "Application accent" }
                            p { "Use the Windows accent or a custom color." }
                        }
                    }
                    div { class: "overlay-field",
                        label { "Accent source" }
                        Select {
                            aria_label: "Application accent source".to_string(),
                            value: snapshot.config.appearance.accent_style.clone(),
                            options: accent_options,
                            onchange: move |value| {
                                super::super::update_settings(settings, move |config| {
                                    config.appearance.accent_style = value;
                                });
                            }
                        }
                    }
                    if snapshot.config.appearance.accent_style == "Custom" {
                        ColorPicker {
                            label: "Accent color".to_string(),
                            value: snapshot.config.appearance.accent_color,
                            aria_label: "Application accent color".to_string(),
                            onchange: move |color| {
                                super::super::update_settings(settings, move |config| {
                                    config.appearance.accent_color = color;
                                });
                            }
                        }
                    }
                }
            }
        }
    }
}

#[component]
fn MicrophoneLevelCard() -> Element {
    let mut device = use_signal(|| None::<(String, String)>);
    let mut level = use_signal(|| None::<u8>);
    let mut error = use_signal(String::new);
    let mut reset = use_signal(|| 0_u64);
    use_future(move || async move {
        let (sender, mut receiver) = tokio::sync::mpsc::unbounded_channel();
        let mut registration =
            match crate::AudioNotificationRegistration::with_notifications(move |message| {
                let _ = sender.send(message);
            }) {
                Ok(registration) => registration,
                Err(error_message) => {
                    error.set(format!(
                        "Could not monitor the microphone: {error_message:#}"
                    ));
                    return;
                }
            };
        loop {
            let current_device = registration.device_id.as_ref();
            if device.peek().as_ref().map(|(id, _)| id) != current_device {
                let next_device = current_device.map(|id| {
                    let name = crate::capture_device_name(id)
                        .unwrap_or_else(|| "Default communications microphone".to_string());
                    (id.clone(), name)
                });
                device.set(next_device);
                error.set(String::new());
            }
            let next_level = registration.volume.as_ref().and_then(|volume| {
                unsafe { volume.GetMasterVolumeLevelScalar() }
                    .ok()
                    .map(crate::microphone_level_percent)
            });
            level.set(next_level);

            let Some(message) = receiver.recv().await else {
                break;
            };
            if message != crate::WM_AUDIO_MUTE_STATE_CHANGED {
                registration.unregister_volume_callback();
                let _ = registration.rebind_default_capture_volume();
            }
        }
    });

    rsx! {
        section { class: "sound-card",
            if let (Some((id, name)), Some(percent)) = (device(), level()) {
                Range {
                    key: "{id}-{reset()}",
                    label: "Microphone input level".to_string(),
                    value: percent.to_string(),
                    min: "0".to_string(),
                    max: "100".to_string(),
                    step: "1".to_string(),
                    value_suffix: "%".to_string(),
                    onchange: move |value: String| {
                        if let Ok(requested) = value.parse::<u8>() {
                            match crate::set_default_microphone_level(&id, requested) {
                                Ok(actual) => {
                                    if Some(actual) == level() && actual != requested {
                                        reset += 1;
                                    }
                                    level.set(Some(actual));
                                    error.set(String::new());
                                }
                                Err(error_message) => {
                                    reset += 1;
                                    error.set(format!("Could not set the input level: {error_message:#}"));
                                }
                            }
                        }
                    }
                }
                p { "{name}" }
            } else {
                h2 { "Microphone input level" }
                if error().is_empty() {
                    p { "Default microphone input level unavailable." }
                }
            }
            if !error().is_empty() {
                p { role: "status", "{error}" }
            }
        }
    }
}

#[component]
fn UpdateCard(settings: Signal<super::super::SettingsSnapshot>, enabled: bool) -> Element {
    let mut refresh_sequence = use_signal(|| 0_u64);
    let _ = refresh_sequence();
    let status = crate::update_status_snapshot();
    let available_version = status.available_version.clone();

    rsx! {
        section { class: "sound-card update-card",
            div { class: "sound-card-title startup-row",
                div { class: "startup-copy",
                    h2 { "Check for updates" }
                    p { "Check GitHub once a day." }
                }
                Toggle {
                    checked: enabled,
                    onchange: move |checked| {
                        super::super::update_settings(settings, |config| {
                            config.updates.check_automatically = checked;
                        });
                    }
                }
            }

            dl { class: "update-status-grid",
                div { class: "update-status-row",
                    dt { "Latest release" }
                    dd { "{status.latest_release}" }
                }
                div { class: "update-status-row",
                    dt { "Last successful check" }
                    dd { "{status.last_successful_check}" }
                }
                if status.last_error != "None" {
                    div { class: "update-status-row update-error-row",
                        dt { "Last error" }
                        dd { "{status.last_error}" }
                    }
                }
            }

            div { class: "update-actions",
                button {
                    r#type: "button",
                    class: "secondary",
                    disabled: status.checking,
                    onclick: move |_| {
                        if crate::start_manual_update_check() {
                            refresh_sequence += 1;
                            spawn(async move {
                                while crate::update_check_in_progress() {
                                    tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                                    refresh_sequence += 1;
                                }
                                refresh_sequence += 1;
                            });
                        } else {
                            super::super::set_settings_notice(
                                settings,
                                "An update check is already running.".to_string(),
                            );
                        }
                    },
                    span { class: "solar-icon button-icon icon-diagnostics" }
                    if status.checking { "Checking..." } else { "Check now" }
                }
                if available_version.is_some() {
                    button {
                        r#type: "button",
                        class: "secondary update-download",
                        onclick: move |_| {
                            if let Err(error) = crate::open_available_update() {
                                super::super::set_settings_error(
                                    settings,
                                    format!("Could not open the update: {error:#}"),
                                );
                            }
                        },
                        "Download update"
                    }
                }
            }
            p { class: "update-privacy-note",
                "Updates install only when you choose."
            }
        }
    }
}

#[component]
fn DeviceNotificationCard(
    settings: Signal<super::super::SettingsSnapshot>,
    enabled: bool,
) -> Element {
    rsx! {
        section { class: "sound-card startup-card",
            div { class: "sound-card-title startup-row",
                div { class: "startup-copy",
                    h2 { "Microphone change notifications" }
                    p { "Notify when the default microphone changes or disconnects." }
                }
                Toggle {
                    checked: enabled,
                    onchange: move |checked| {
                        super::super::update_settings(settings, |config| {
                            config.device_notifications.notify_changes = checked;
                        });
                    }
                }
            }
        }
    }
}

#[component]
pub(crate) fn Toggle(
    checked: bool,
    onchange: EventHandler<bool>,
    #[props(default)] aria_label: Option<String>,
) -> Element {
    rsx! {
        label { class: "switch",
            input {
                r#type: "checkbox",
                checked,
                aria_label,
                onchange: move |event| onchange.call(event.checked()),
            }
            span { class: "slider" }
        }
    }
}
