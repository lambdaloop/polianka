//! Build and runtime version metadata for jcode.
//!
//! The build script (`build.rs`) computes git- and version-derived values and
//! emits them via `cargo:rustc-env`. Most binaries use those compile-time values.
//! A fast local release may wrap an already-built selfdev binary and set
//! `JCODE_RUNTIME_RELEASE_SEMVER`; the accessor functions below then present the
//! tagged release identity without recompiling the dependency graph solely to
//! change version strings.
//!
//! Deploy builds go one step further: they compile with the fixed
//! [`SIDECAR_HASH`] placeholder so the build script (and everything above it in
//! the crate graph) never reruns when only the commit changes, then install the
//! real identity next to the binary as `jcode.identity` (and `jcode.changelog`).
//! Binaries built with any other hash ignore those files entirely.

use std::sync::OnceLock;

#[path = "../build_inputs.rs"]
mod build_inputs;

/// Compile-time human-readable version string, e.g. `v0.14.6-dev (abc1234)`.
pub const VERSION: &str = env!("JCODE_VERSION");
/// Short git hash of the build commit, e.g. `abc1234` (or `unknown`).
pub const GIT_HASH: &str = env!("JCODE_GIT_HASH");
/// Commit date/time of the build commit (or `unknown`).
pub const GIT_DATE: &str = env!("JCODE_GIT_DATE");
/// `git describe --tags --always` output (may be empty).
pub const GIT_TAG: &str = env!("JCODE_GIT_TAG");
/// Compile-time auto-incrementing build semver (dev) or explicit release semver.
pub const SEMVER: &str = env!("JCODE_SEMVER");
/// Compile-time base semver taken from the root `Cargo.toml` package version.
pub const BASE_SEMVER: &str = env!("JCODE_BASE_SEMVER");
/// Compile-time semver used for update comparisons.
pub const UPDATE_SEMVER: &str = env!("JCODE_UPDATE_SEMVER");
/// Encoded changelog (record/unit separated). See build.rs for the format.
pub const CHANGELOG: &str = env!("JCODE_CHANGELOG");
/// Compile-time root crate package version.
pub const PKG_VERSION: &str = env!("JCODE_PKG_VERSION");

/// Placeholder `JCODE_BUILD_GIT_HASH` marking a binary whose real identity is
/// installed next to it in `jcode.identity` / `jcode.changelog`.
pub const SIDECAR_HASH: &str = "sidecar";

#[derive(Default)]
struct Sidecar {
    version: Option<String>,
    semver: Option<String>,
    git_hash: Option<String>,
    git_date: Option<String>,
    git_tag: Option<String>,
}

fn sidecar_path(name: &str) -> Option<std::path::PathBuf> {
    if GIT_HASH != SIDECAR_HASH {
        return None;
    }
    Some(std::env::current_exe().ok()?.with_file_name(name))
}

fn parse_sidecar(text: &str) -> Sidecar {
    let mut out = Sidecar::default();
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let value = value.trim();
        if value.is_empty() {
            continue;
        }
        let slot = match key.trim() {
            "version" => &mut out.version,
            "semver" => &mut out.semver,
            "git_hash" => &mut out.git_hash,
            "git_date" => &mut out.git_date,
            "git_tag" => &mut out.git_tag,
            _ => continue,
        };
        *slot = Some(value.to_string());
    }
    out
}

fn sidecar() -> Option<&'static Sidecar> {
    static SIDECAR: OnceLock<Option<Sidecar>> = OnceLock::new();
    SIDECAR
        .get_or_init(|| {
            let text = std::fs::read_to_string(sidecar_path("jcode.identity")?).ok()?;
            Some(parse_sidecar(&text))
        })
        .as_ref()
}

/// Encoded changelog (see build.rs for the format): the installed sidecar's
/// `jcode.changelog` for deploy builds, else the compile-time value.
pub fn changelog() -> &'static str {
    static CHANGELOG_TEXT: OnceLock<Option<String>> = OnceLock::new();
    CHANGELOG_TEXT
        .get_or_init(|| {
            let raw = std::fs::read_to_string(sidecar_path("jcode.changelog")?).ok()?;
            Some(build_inputs::normalize_changelog(&raw))
        })
        .as_deref()
        .unwrap_or(CHANGELOG)
}

static RUNTIME_RELEASE_SEMVER: OnceLock<Option<String>> = OnceLock::new();
static RUNTIME_VERSION: OnceLock<Option<String>> = OnceLock::new();
static RUNTIME_GIT_HASH: OnceLock<Option<String>> = OnceLock::new();
static RUNTIME_GIT_DATE: OnceLock<Option<String>> = OnceLock::new();
static RUNTIME_GIT_TAG: OnceLock<Option<String>> = OnceLock::new();

fn parse_release_semver(value: &str) -> Option<String> {
    build_inputs::release_semver(value)
}

/// Optional release semver supplied by the fast-release wrapper at process start.
pub fn runtime_release_semver() -> Option<&'static str> {
    RUNTIME_RELEASE_SEMVER
        .get_or_init(|| {
            std::env::var("JCODE_RUNTIME_RELEASE_SEMVER")
                .ok()
                .and_then(|value| parse_release_semver(&value))
        })
        .as_deref()
}

/// Human-readable runtime version, honoring a fast-release wrapper override.
pub fn version() -> &'static str {
    RUNTIME_VERSION
        .get_or_init(|| {
            runtime_release_semver()
                .map(|semver| format!("v{semver} ({})", git_hash()))
                .or_else(|| sidecar().and_then(|s| s.version.clone()))
        })
        .as_deref()
        .unwrap_or(VERSION)
}

fn runtime_identity_value(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// Runtime git hash, honoring the fast-release wrapper identity.
pub fn git_hash() -> &'static str {
    RUNTIME_GIT_HASH
        .get_or_init(|| {
            runtime_identity_value("JCODE_RUNTIME_RELEASE_GIT_HASH")
                .or_else(|| sidecar().and_then(|s| s.git_hash.clone()))
        })
        .as_deref()
        .unwrap_or(GIT_HASH)
}

/// Runtime git date, honoring the fast-release wrapper identity.
pub fn git_date() -> &'static str {
    RUNTIME_GIT_DATE
        .get_or_init(|| {
            runtime_identity_value("JCODE_RUNTIME_RELEASE_GIT_DATE")
                .or_else(|| sidecar().and_then(|s| s.git_date.clone()))
        })
        .as_deref()
        .unwrap_or(GIT_DATE)
}

/// Runtime git tag, honoring the fast-release wrapper identity.
pub fn git_tag() -> &'static str {
    RUNTIME_GIT_TAG
        .get_or_init(|| {
            runtime_identity_value("JCODE_RUNTIME_RELEASE_GIT_TAG")
                .or_else(|| sidecar().and_then(|s| s.git_tag.clone()))
        })
        .as_deref()
        .unwrap_or(GIT_TAG)
}

/// Runtime build semver, honoring a fast-release wrapper override.
pub fn semver() -> &'static str {
    runtime_release_semver()
        .or_else(|| sidecar().and_then(|s| s.semver.as_deref()))
        .unwrap_or(SEMVER)
}

/// Runtime base semver, honoring a fast-release wrapper override.
pub fn base_semver() -> &'static str {
    runtime_release_semver().unwrap_or(BASE_SEMVER)
}

/// Runtime update-comparison semver, honoring a fast-release wrapper override.
pub fn update_semver() -> &'static str {
    runtime_release_semver().unwrap_or(UPDATE_SEMVER)
}

/// Runtime package version, honoring a fast-release wrapper override.
pub fn pkg_version() -> &'static str {
    runtime_release_semver().unwrap_or(PKG_VERSION)
}

/// Whether this process should behave as a release build.
pub fn is_release_build() -> bool {
    option_env!("JCODE_RELEASE_BUILD").is_some() || runtime_release_semver().is_some()
}

#[cfg(test)]
mod tests {
    use super::{parse_release_semver, parse_sidecar};

    #[test]
    fn sidecar_identity_parses_known_keys_and_skips_blanks() {
        let parsed = parse_sidecar(
            "version=v1.0.9-dev (abc123456)\nsemver=1.0.9\ngit_hash=abc123456\ngit_tag=\nbogus\nfoo=bar\n",
        );
        assert_eq!(parsed.version.as_deref(), Some("v1.0.9-dev (abc123456)"));
        assert_eq!(parsed.semver.as_deref(), Some("1.0.9"));
        assert_eq!(parsed.git_hash.as_deref(), Some("abc123456"));
        assert_eq!(parsed.git_tag, None);
        assert_eq!(parsed.git_date, None);
    }

    #[test]
    fn sidecar_is_ignored_unless_built_with_the_placeholder_hash() {
        if super::GIT_HASH != super::SIDECAR_HASH {
            assert!(super::sidecar_path("jcode.identity").is_none());
            assert_eq!(super::changelog(), super::CHANGELOG);
        }
    }

    #[test]
    fn forwarded_tag_distance_matches_compiled_dev_version() {
        if option_env!("JCODE_BUILD_SEMVER").is_some() {
            return;
        }
        let base = super::build_inputs::semver_core(super::BASE_SEMVER).unwrap();
        if let Some(offset) = super::build_inputs::base_tag_offset(super::GIT_TAG, base) {
            assert_eq!(
                super::SEMVER,
                format!("{}.{}.{}", base.0, base.1, base.2.saturating_add(offset))
            );
            assert_eq!(super::UPDATE_SEMVER, super::BASE_SEMVER);
        }
    }

    #[test]
    fn release_build_display_preserves_comparison_identity() {
        if option_env!("JCODE_RELEASE_BUILD").is_some() {
            assert!(super::VERSION.starts_with(&format!("v{} (", super::SEMVER)));
            assert_eq!(super::UPDATE_SEMVER, super::SEMVER);
        }
        assert_eq!(
            parse_release_semver("v1.0.0-preview.42").as_deref(),
            Some("1.0.0-preview.42")
        );
    }

    #[test]
    fn explicit_build_override_preserves_release_identity() {
        if let Some(expected) = option_env!("JCODE_BUILD_SEMVER").and_then(parse_release_semver) {
            assert_eq!(super::SEMVER, expected);
            assert_eq!(super::UPDATE_SEMVER, expected);
        }
    }

    #[test]
    fn runtime_release_semver_accepts_only_three_numeric_components() {
        assert_eq!(parse_release_semver("v1.2.3").as_deref(), Some("1.2.3"));
        assert_eq!(parse_release_semver(" 1.2.3 ").as_deref(), Some("1.2.3"));
        assert_eq!(
            parse_release_semver("v1.2.3-rc.1").as_deref(),
            Some("1.2.3-rc.1")
        );
        assert_eq!(parse_release_semver("1.2"), None);
        assert_eq!(parse_release_semver("1.2.3.4"), None);
        assert_eq!(parse_release_semver("1.2.beta"), None);
    }
}
