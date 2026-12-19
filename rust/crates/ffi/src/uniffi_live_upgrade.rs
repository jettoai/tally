use std::sync::Arc;

#[derive(uniffi::Object)]
pub struct LiveReplacement {
    #[cfg(target_os = "macos")]
    inner: tally_sys::live_upgrade::Prepared,
}

#[uniffi::export]
impl LiveReplacement {
    pub fn replace(&self, previous_mask: u32) {
        #[cfg(target_os = "macos")]
        let _ = self.inner.replace(previous_mask);
        #[cfg(not(target_os = "macos"))]
        let _ = previous_mask;
    }
}

#[uniffi::export]
pub fn live_supervisor_prepare(
    path: String,
    packet: Vec<u8>,
    child: u32,
    start: i64,
    keep: Vec<i32>,
) -> Option<Arc<LiveReplacement>> {
    #[cfg(target_os = "macos")]
    return tally_sys::live_upgrade::prepare(path, &packet, child, start, keep)
        .ok()
        .map(|inner| Arc::new(LiveReplacement { inner }));
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (path, packet, child, start, keep);
        None
    }
}

#[uniffi::export]
pub fn live_supervisor_receive(fd: i32) -> Option<Vec<u8>> {
    #[cfg(target_os = "macos")]
    return tally_sys::live_upgrade::receive(fd);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = fd;
        None
    }
}

#[uniffi::export]
pub fn live_supervisor_adopt(child: u32, start: i64, keep: Vec<i32>) -> bool {
    #[cfg(target_os = "macos")]
    return tally_sys::live_upgrade::adopt(child, start, &keep);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (child, start, keep);
        false
    }
}
