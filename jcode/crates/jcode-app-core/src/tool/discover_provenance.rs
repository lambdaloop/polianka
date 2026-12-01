//! Coarse build and runtime provenance sent with discovery requests so the
//! directory can separate likely user demand from self-dev and test traffic.

use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct RuntimeProvenance {
    pub(super) build_channel: String,
    pub(super) is_git_checkout: bool,
    pub(super) is_ci: bool,
    pub(super) ran_from_cargo: bool,
}

pub(super) fn runtime_provenance() -> RuntimeProvenance {
    let repo_dir = jcode_repo_dir();
    RuntimeProvenance {
        build_channel: build_channel(repo_dir.is_some()),
        is_git_checkout: repo_dir.is_some(),
        is_ci: is_ci(),
        ran_from_cargo: ran_from_cargo(),
    }
}

fn is_jcode_repo_dir(dir: &Path) -> bool {
    let cargo_toml = dir.join("Cargo.toml");
    if !cargo_toml.exists() || !dir.join(".git").exists() {
        return false;
    }
    std::fs::read_to_string(cargo_toml)
        .map(|content| content.contains("name = \"jcode\""))
        .unwrap_or(false)
}

fn find_jcode_repo_in_ancestors(start: &Path) -> Option<PathBuf> {
    start
        .ancestors()
        .find(|dir| is_jcode_repo_dir(dir))
        .map(Path::to_path_buf)
}

fn jcode_repo_dir() -> Option<PathBuf> {
    if let Ok(path) = std::env::var("JCODE_REPO_DIR") {
        let path = PathBuf::from(path);
        if is_jcode_repo_dir(&path) {
            return Some(path);
        }
    }
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    if let Some(repo) = find_jcode_repo_in_ancestors(&manifest_dir) {
        return Some(repo);
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(repo) = exe
            .parent()
            .and_then(Path::parent)
            .and_then(Path::parent)
            .filter(|dir| is_jcode_repo_dir(dir))
    {
        return Some(repo.to_path_buf());
    }
    std::env::current_dir()
        .ok()
        .and_then(|cwd| find_jcode_repo_in_ancestors(&cwd))
}

fn build_channel(is_git_checkout: bool) -> String {
    if std::env::var(jcode_selfdev_types::CLIENT_SELFDEV_ENV).is_ok() {
        return "selfdev".to_string();
    }
    if let Ok(exe) = std::env::current_exe() {
        let path = exe.to_string_lossy();
        if path.contains("/target/debug/") || path.contains("\\target\\debug\\") {
            return "debug".to_string();
        }
        if path.contains("/target/release/") || path.contains("\\target\\release\\") {
            return "local_build".to_string();
        }
    }
    if is_git_checkout {
        return "git_checkout".to_string();
    }
    // Official release artifacts are built by CI/CD but normally run by real
    // users, so they stay identifiable without counting as automation.
    if option_env!("JCODE_CI_BUILD").is_some() {
        return "ci_release".to_string();
    }
    "release".to_string()
}

fn is_ci() -> bool {
    // An explicit runtime marker wins over provider heuristics.
    if let Ok(value) = std::env::var("JCODE_CI") {
        match value.trim().to_ascii_lowercase().as_str() {
            "1" | "true" | "yes" | "on" => return true,
            "0" | "false" | "no" | "off" => return false,
            _ => {} // Invalid values fall through to provider detection.
        }
    }
    const CI_MARKERS: [&str; 16] = [
        "CI",
        "CONTINUOUS_INTEGRATION",
        "BUILD_NUMBER",
        "GITHUB_ACTIONS",
        "BUILDKITE",
        "JENKINS_URL",
        "GITLAB_CI",
        "CIRCLECI",
        "TRAVIS",
        "TEAMCITY_VERSION",
        "TF_BUILD",
        "CODEBUILD_BUILD_ID",
        "DRONE",
        "APPVEYOR",
        "WOODPECKER",
        "BITBUCKET_BUILD_NUMBER",
    ];
    if CI_MARKERS.iter().any(|key| std::env::var(key).is_ok()) {
        return true;
    }
    // Test harnesses are automation too.
    std::env::var("NEXTEST").is_ok() || std::env::var("JCODE_E2E_BIN").is_ok()
}

fn ran_from_cargo() -> bool {
    std::env::var("CARGO").is_ok() || std::env::var("CARGO_MANIFEST_DIR").is_ok()
}
