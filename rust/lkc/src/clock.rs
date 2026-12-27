//! A clock that a sleep does not stop, where the platform has one.

use std::time::Duration;

/// Time since the machine started, its sleep included. `std`'s `Instant` stops
/// while a phone or a laptop sleeps, all but on Windows. `None` where there is
/// no such clock to read.
pub(crate) fn since_boot() -> Option<Duration> {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let clock = libc::CLOCK_BOOTTIME;
    // Darwin's own goes on in sleep, unlike Linux's of the same name.
    #[cfg(target_vendor = "apple")]
    let clock = libc::CLOCK_MONOTONIC;
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    {
        let mut now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
        // SAFETY: [now] is a timespec to write to, and [clock] one the platform
        // names.
        if unsafe { libc::clock_gettime(clock, &mut now) } != 0 {
            return None;
        }
        Some(Duration::new(u64::try_from(now.tv_sec).ok()?, u32::try_from(now.tv_nsec).ok()?))
    }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    fn it_goes_on() {
        let first = since_boot().unwrap();
        std::thread::sleep(Duration::from_millis(20));
        let passed = since_boot().unwrap() - first;
        assert!((Duration::from_millis(20)..Duration::from_secs(5)).contains(&passed), "{passed:?}");
    }
}
