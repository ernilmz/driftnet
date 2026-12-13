use crate::Store;
use drift_core::Target;
use std::{
    ffi::{CStr, CString, c_char, c_int},
    time::{Duration, Instant},
};
use tauri::{AppHandle, Manager};

const RETRY_AFTER: Duration = Duration::from_secs(35);
const POLL_INTERVAL: Duration = Duration::from_secs(3);

unsafe extern "C" {
    fn drift_voice_permission() -> bool;
    fn drift_voice_request_permission();
    fn drift_voice_observe(path: *mut c_char, size: usize) -> c_int;
    fn drift_voice_retry(path: *const c_char) -> bool;
}

pub(crate) fn permission() -> bool {
    // SAFETY: The native function just checks this process's OS permission.
    unsafe { drift_voice_permission() }
}

pub(crate) fn request_permission() {
    // SAFETY: The native function shows the standard macOS permission prompt.
    unsafe { drift_voice_request_permission() }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Status {
    NoRoute,
    Connecting,
    Connected,
}

#[derive(Default)]
struct Recovery {
    channel: Option<CString>,
    failed_since: Option<Instant>,
    attempted: bool,
}

impl Recovery {
    fn observe(&mut self, voice: Option<(&CStr, Status)>, now: Instant) -> bool {
        let Some((channel, status)) = voice else {
            // Preserve the one-attempt limit through a briefly unavailable UI.
            self.failed_since = None;
            return false;
        };
        if self.channel.as_deref() != Some(channel) {
            *self = Self {
                channel: Some(channel.to_owned()),
                ..Self::default()
            };
        }
        if status == Status::Connected {
            self.failed_since = None;
            self.attempted = false;
            return false;
        }
        if status != Status::NoRoute || self.attempted {
            return false;
        }
        let since = self.failed_since.get_or_insert(now);
        now.saturating_duration_since(*since) >= RETRY_AFTER
    }
}

fn eligible(store: &Store) -> bool {
    let config = store.config.lock().unwrap();
    config.discord_voice_recovery
        && config
            .rules
            .iter()
            .any(|r| r.enabled && r.target == Target::Discord)
        && store.runtime.active()
        && permission()
}

pub(crate) fn start(app: AppHandle) {
    std::thread::spawn(move || {
        let mut recovery = Recovery::default();
        loop {
            std::thread::sleep(POLL_INTERVAL);
            let store = app.state::<Store>();
            if !eligible(&store) {
                recovery = Recovery::default();
                continue;
            }
            let mut path = [0 as c_char; 64];
            // SAFETY: The bridge receives a writable buffer and its exact capacity.
            let status = unsafe { drift_voice_observe(path.as_mut_ptr(), path.len()) };
            let status = match status {
                1 => Some(Status::NoRoute),
                2 => Some(Status::Connecting),
                3 => Some(Status::Connected),
                _ => None,
            };
            // SAFETY: The buffer starts zeroed and the bridge copies a bounded
            // NUL-terminated path before returning any known status.
            let channel = unsafe { CStr::from_ptr(path.as_ptr()) };
            if recovery.observe(status.map(|status| (channel, status)), Instant::now())
                && let Ok(_operation) = store.operations.try_lock()
                && eligible(&store)
            {
                recovery.attempted = true;
                // SAFETY: The observed path is live for this bounded synchronous
                // call, which revalidates Discord's identity, channel and status.
                unsafe { drift_voice_retry(channel.as_ptr()) };
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retries_once_after_no_route_and_lets_discord_finish_connecting() {
        let mut state = Recovery::default();
        let since = Instant::now();
        let failed = Some((c"/channels/1/2", Status::NoRoute));
        let connecting = Some((c"/channels/1/2", Status::Connecting));
        assert!(!state.observe(failed, since));
        assert!(!state.observe(connecting, since + RETRY_AFTER));
        assert!(state.observe(failed, since + RETRY_AFTER));
        state.attempted = true;
        assert!(!state.observe(None, since + RETRY_AFTER));
        assert!(!state.observe(failed, since + RETRY_AFTER * 2));
        assert!(!state.observe(
            Some((c"/channels/1/2", Status::Connected)),
            since + RETRY_AFTER * 2
        ));
        assert!(!state.observe(failed, since + RETRY_AFTER * 2));
        assert!(state.observe(failed, since + RETRY_AFTER * 3));
    }

    #[test]
    fn changing_channels_or_losing_the_ui_clears_the_pending_attempt() {
        let mut state = Recovery::default();
        let since = Instant::now();
        let first = Some((c"/channels/1/2", Status::NoRoute));
        let second = Some((c"/channels/1/3", Status::NoRoute));
        assert!(!state.observe(first, since));
        assert!(!state.observe(second, since + RETRY_AFTER));
        assert!(!state.observe(None, since + RETRY_AFTER * 2));
        assert!(!state.observe(second, since + RETRY_AFTER * 3));
        assert!(state.observe(second, since + RETRY_AFTER * 4));
    }
}
