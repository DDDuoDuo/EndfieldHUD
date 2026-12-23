//! Platform-neutral core logic shared by EndfieldHUD clients.
//!
//! No OS services live here: files, clocks, time zones and network responses
//! are supplied by callers.

pub mod binary;
pub mod deflate;
pub mod oem;
pub mod operation;
pub mod operation_codes;
pub mod terra_camera;
mod terra_edge;
pub mod terra_emblems;
pub mod terra_fog;
pub mod terra_map;
mod terra_markers;
mod terra_metrics;
mod terra_projection;
pub mod terra_surface;

#[cfg(test)]
mod terra_camera_tests;

#[cfg(test)]
mod oracle_tests;

/// Semantic version of the `hud-core` crate.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Status codes returned across the core boundary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum Status {
    Ok = 0,
    InvalidArgument = 1,
    InvalidData = 2,
    Unsupported = 3,
    OutOfMemory = 4,
    InternalError = 5,
}

impl Status {
    /// Returns the C ABI integer value of this status.
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    /// Returns `true` when the status indicates success.
    pub const fn is_ok(self) -> bool {
        matches!(self, Self::Ok)
    }
}

/// Returns the version string of `hud-core`.
pub const fn version() -> &'static str {
    VERSION
}

#[cfg(test)]
mod tests {
    use super::{version, Status};

    #[test]
    fn version_is_non_empty_semver() {
        let ver = version();
        assert!(!ver.is_empty());
        let parts: Vec<&str> = ver.split('.').collect();
        assert_eq!(parts.len(), 3, "expected MAJOR.MINOR.PATCH, got {ver}");
        for part in parts {
            assert!(
                !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()),
                "non-numeric version component in {ver}"
            );
        }
    }

    #[test]
    fn status_codes_have_stable_c_values() {
        assert_eq!(Status::Ok.as_i32(), 0);
        assert!(Status::Ok.is_ok());

        let errors = [
            (Status::InvalidArgument, 1),
            (Status::InvalidData, 2),
            (Status::Unsupported, 3),
            (Status::OutOfMemory, 4),
            (Status::InternalError, 5),
        ];
        for (status, expected) in errors {
            assert_eq!(status.as_i32(), expected);
            assert!(!status.is_ok());
        }
    }
}
