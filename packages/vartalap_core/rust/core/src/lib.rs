//! What the app calls, one module a job.

#[cfg(any(target_os = "android", target_os = "linux"))]
pub mod android;
pub mod wake;
