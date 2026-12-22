use std::path::{Path, PathBuf};
use std::sync::{LazyLock, RwLock};

use jcode_provider_metadata::{is_safe_env_file_name, is_safe_env_key_name};

/// Fallback resolvers consulted by [`load_api_key_from_env_or_config`] after the
/// environment and config-file lookups fail. Higher-level crates register
/// resolvers at startup so this leaf crate does not need to depend on auth.
type ApiKeyFallbackResolver = fn(&str) -> Option<String>;

static API_KEY_FALLBACK_RESOLVERS: LazyLock<RwLock<Vec<ApiKeyFallbackResolver>>> =
    LazyLock::new(|| RwLock::new(Vec::new()));

/// Register a fallback API-key resolver consulted when env/config lookups miss.
pub fn register_api_key_fallback_resolver(resolver: ApiKeyFallbackResolver) {
    API_KEY_FALLBACK_RESOLVERS
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .push(resolver);
}

fn resolve_api_key_fallback(env_key: &str) -> Option<String> {
    let resolvers = API_KEY_FALLBACK_RESOLVERS
        .read()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    for resolver in resolvers.iter() {
        if let Some(key) = resolver(env_key) {
            return Some(key);
        }
    }
    None
}

/// Characters that editors, terminals, and `cat` render invisibly but that
/// corrupt a credential when embedded in it. Rust's [`str::trim`] only removes
/// ASCII whitespace, so these survive a plain trim and silently break auth
/// (see GitHub issue #376). [`char::is_whitespace`] covers Unicode White_Space
/// (NBSP U+00A0, the en/em spaces U+2002-U+200A, line/paragraph separators,
/// etc.); the explicit cases below are zero-width characters and the BOM, which
/// are not classified as whitespace.
fn is_invisible_boundary_char(c: char) -> bool {
    c.is_whitespace()
        || matches!(
            c,
            '\u{200B}' // zero-width space
                | '\u{200C}' // zero-width non-joiner
                | '\u{200D}' // zero-width joiner
                | '\u{2060}' // word joiner
                | '\u{FEFF}' // BOM / zero-width no-break space
        )
}

/// Strip leading/trailing invisible (Unicode whitespace and zero-width)
/// characters and one optional layer of surrounding quotes from a loaded
/// secret or config value.
///
/// Exposed so other credential loaders (e.g. the Cursor key reader) can apply
/// the same sanitizing as [`load_api_key_from_env_or_config`].
pub fn sanitize_secret_value(raw: &str) -> &str {
    raw.trim_matches(is_invisible_boundary_char)
        .trim_matches('"')
        .trim_matches('\'')
        .trim_matches(is_invisible_boundary_char)
}

/// Sanitize a loaded value and surface a warning when Unicode invisible
/// characters were present, so the failure mode in issue #376 is no longer
/// silent. Returns `None` for values that are empty after sanitizing.
fn clean_loaded_value(raw: &str, env_key: &str) -> Option<String> {
    let cleaned = sanitize_secret_value(raw);
    if cleaned.is_empty() {
        return None;
    }
    // A plain ASCII trim is what we previously did; if it leaves a different
    // result than the Unicode-aware sanitize, hidden characters were stripped.
    let ascii_only = raw.trim().trim_matches('"').trim_matches('\'').trim();
    if ascii_only != cleaned {
        jcode_logging::warn(&format!(
            "Stripped Unicode invisible or non-ASCII whitespace characters from '{}' while loading credentials; verify the value contains no hidden characters",
            env_key
        ));
    }
    Some(cleaned.to_string())
}

pub fn load_api_key_from_env_or_config(env_key: &str, file_name: &str) -> Option<String> {
    if !is_safe_env_key_name(env_key) {
        jcode_logging::warn(&format!(
            "Ignoring invalid API key variable name '{}' while loading credentials",
            env_key
        ));
        return None;
    }
    if !is_safe_env_file_name(file_name) {
        jcode_logging::warn(&format!(
            "Ignoring invalid env file name '{}' while loading credentials",
            file_name
        ));
        return None;
    }

    if let Ok(key) = std::env::var(env_key)
        && let Some(key) = clean_loaded_value(&key, env_key)
    {
        return Some(key);
    }

    let session_dir = jcode_storage::app_config_dir().ok();
    let shared_dir = shared_config_dir_for_lookup();
    if let Some(key) = key_from_config_dirs(
        env_key,
        file_name,
        session_dir.as_deref(),
        shared_dir.as_deref(),
    ) {
        return Some(key);
    }

    if let Some(key) = resolve_api_key_fallback(env_key) {
        return Some(key);
    }

    None
}

pub fn load_env_value_from_env_or_config(env_key: &str, file_name: &str) -> Option<String> {
    if !is_safe_env_key_name(env_key) {
        jcode_logging::warn(&format!(
            "Ignoring invalid variable name '{}' while loading config value",
            env_key
        ));
        return None;
    }
    if !is_safe_env_file_name(file_name) {
        jcode_logging::warn(&format!(
            "Ignoring invalid env file name '{}' while loading config value",
            file_name
        ));
        return None;
    }

    if let Ok(value) = std::env::var(env_key)
        && let Some(value) = clean_loaded_value(&value, env_key)
    {
        return Some(value);
    }

    load_env_value_from_config_file(env_key, file_name)
}

/// Load a value only from the saved env file under the jcode config dir,
/// ignoring the process environment.
///
/// [`load_env_value_from_env_or_config`] prefers the process env var, which is
/// correct for ambient configuration but wrong right after an explicit
/// `/login`: a stale env var inherited by a long-lived server process would
/// silently win over the credential the user just saved (issue #453). This
/// reader lets the auth-change path resolve what the file actually contains.
pub fn load_env_value_from_config_file(env_key: &str, file_name: &str) -> Option<String> {
    if !is_safe_env_key_name(env_key) {
        jcode_logging::warn(&format!(
            "Ignoring invalid variable name '{}' while loading config value",
            env_key
        ));
        return None;
    }
    if !is_safe_env_file_name(file_name) {
        jcode_logging::warn(&format!(
            "Ignoring invalid env file name '{}' while loading config value",
            file_name
        ));
        return None;
    }

    let session_dir = jcode_storage::app_config_dir().ok();
    let shared_dir = shared_config_dir_for_lookup();
    config_value(
        env_key,
        file_name,
        session_dir.as_deref(),
        shared_dir.as_deref(),
    )
}

/// The user's shared config dir, when a sandboxed live process may fall back to it.
fn shared_config_dir_for_lookup() -> Option<PathBuf> {
    if !jcode_storage::app_config_fallback_enabled() {
        return None;
    }
    jcode_storage::shared_app_config_dir().ok()
}

/// Contents of `file_name` in the session config dir, then in the shared user
/// config dir. The session file is hardened in place; the shared file is only read.
fn credential_file_contents(
    file_name: &str,
    session_dir: Option<&Path>,
    shared_dir: Option<&Path>,
) -> Vec<String> {
    let mut contents = Vec::new();
    if let Some(dir) = session_dir {
        let path = dir.join(file_name);
        jcode_storage::harden_secret_file_permissions(&path);
        if let Ok(content) = std::fs::read_to_string(&path) {
            contents.push(content);
        }
    }
    if let Some(dir) = shared_dir
        && Some(dir) != session_dir
        && let Ok(content) = std::fs::read_to_string(dir.join(file_name))
    {
        contents.push(content);
    }
    contents
}

fn value_in_contents(contents: &[String], env_key: &str) -> Option<String> {
    let prefix = format!("{}=", env_key);
    contents
        .iter()
        .flat_map(|content| content.lines())
        .find_map(|line| {
            line.strip_prefix(&prefix)
                .and_then(|value| clean_loaded_value(value, env_key))
        })
}

/// The value of `env_key` from the config files, session dir first.
fn config_value(
    env_key: &str,
    file_name: &str,
    session_dir: Option<&Path>,
    shared_dir: Option<&Path>,
) -> Option<String> {
    value_in_contents(
        &credential_file_contents(file_name, session_dir, shared_dir),
        env_key,
    )
}

/// Key lookup in the config files, after the process environment: the key's own
/// name first; for ZHIPU, the ZAI name from the environment, then the files.
fn key_from_config_dirs(
    env_key: &str,
    file_name: &str,
    session_dir: Option<&Path>,
    shared_dir: Option<&Path>,
) -> Option<String> {
    if let Some(key) = config_value(env_key, file_name, session_dir, shared_dir) {
        return Some(key);
    }
    if env_key == "ZHIPU_API_KEY" {
        if let Ok(key) = std::env::var("ZAI_API_KEY")
            && let Some(key) = clean_loaded_value(&key, "ZAI_API_KEY")
        {
            return Some(key);
        }
        return config_value("ZAI_API_KEY", file_name, session_dir, shared_dir);
    }
    None
}

pub fn save_env_value_to_env_file(
    env_key: &str,
    file_name: &str,
    value: Option<&str>,
) -> anyhow::Result<()> {
    if !is_safe_env_key_name(env_key) {
        anyhow::bail!("Invalid variable name: {}", env_key);
    }
    if !is_safe_env_file_name(file_name) {
        anyhow::bail!("Invalid env file name: {}", file_name);
    }

    let config_dir = jcode_storage::app_config_dir()?;
    let file_path = config_dir.join(file_name);
    jcode_storage::upsert_env_file_value(&file_path, env_key, value)?;

    if let Some(value) = value {
        jcode_core::env::set_var(env_key, value);
    } else {
        jcode_core::env::remove_var(env_key);
    }

    Ok(())
}

/// Logout also removes `env_key` from the user's shared config file. A sandboxed
/// live process re-reads that file on every load (see `shared_config_dir_for_lookup`),
/// so clearing only the session copy lets the key come back. Elsewhere the session
/// dir is the user dir, so this does nothing. Returns whether a line was removed.
pub fn remove_env_value_from_shared_config(env_key: &str, file_name: &str) -> anyhow::Result<bool> {
    if !is_safe_env_key_name(env_key) {
        anyhow::bail!("Invalid variable name: {}", env_key);
    }
    if !is_safe_env_file_name(file_name) {
        anyhow::bail!("Invalid env file name: {}", file_name);
    }
    let Some(shared_dir) = shared_config_dir_for_lookup() else {
        return Ok(false);
    };
    let session_dir = jcode_storage::app_config_dir()?;
    remove_value_from_config_dir(&shared_dir, Some(&session_dir), file_name, env_key)
}

fn remove_value_from_config_dir(
    dir: &Path,
    other_than: Option<&Path>,
    file_name: &str,
    env_key: &str,
) -> anyhow::Result<bool> {
    if other_than == Some(dir) {
        return Ok(false);
    }
    let path = dir.join(file_name);
    if !path.is_file() {
        return Ok(false);
    }
    let prefix = format!("{env_key}=");
    let contents = std::fs::read_to_string(&path)
        .map_err(|error| anyhow::anyhow!("failed to read {}: {error}", path.display()))?;
    if !contents
        .lines()
        .any(|line| line.trim_start().starts_with(&prefix))
    {
        return Ok(false);
    }
    jcode_storage::upsert_env_file_value(&path, env_key, None)?;
    Ok(true)
}

/// Persist a named API key to its provider env file, file-only.
///
/// Deliberately unlike [`save_env_value_to_env_file`]: no process env write.
/// Env wins over file in [`load_api_key_from_env_or_config`], so a `set_var`
/// here would shadow later file edits until restart (issue #1386).
pub fn save_named_api_key(env_file: &str, key_name: &str, key: &str) -> anyhow::Result<()> {
    if !is_safe_env_key_name(key_name) {
        anyhow::bail!("Invalid API key variable name: {}", key_name);
    }
    if !is_safe_env_file_name(env_file) {
        anyhow::bail!("Invalid env file name: {}", env_file);
    }

    let file_path = jcode_storage::app_config_dir()?.join(env_file);
    jcode_storage::upsert_env_file_value(&file_path, key_name, Some(key))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsString;
    use std::sync::{Mutex, MutexGuard};

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    struct EnvGuard {
        _lock: MutexGuard<'static, ()>,
        saved: Vec<(&'static str, Option<OsString>)>,
    }

    impl EnvGuard {
        fn new(keys: &[&'static str]) -> Self {
            let lock = ENV_LOCK
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let saved = keys
                .iter()
                .map(|key| (*key, std::env::var_os(key)))
                .collect::<Vec<_>>();
            for key in keys {
                jcode_core::env::remove_var(key);
            }
            Self { _lock: lock, saved }
        }
    }

    impl Drop for EnvGuard {
        fn drop(&mut self) {
            for (key, value) in self.saved.drain(..) {
                match value {
                    Some(value) => jcode_core::env::set_var(key, value),
                    None => jcode_core::env::remove_var(key),
                }
            }
        }
    }

    #[test]
    fn loads_api_key_from_env_before_config_file() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "JCODE_PROVIDER_ENV_TEST_KEY"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());

        save_env_value_to_env_file(
            "JCODE_PROVIDER_ENV_TEST_KEY",
            "provider-env-test.env",
            Some("file-key"),
        )
        .expect("save file key");
        jcode_core::env::set_var("JCODE_PROVIDER_ENV_TEST_KEY", "env-key");

        assert_eq!(
            load_api_key_from_env_or_config("JCODE_PROVIDER_ENV_TEST_KEY", "provider-env-test.env")
                .as_deref(),
            Some("env-key")
        );
    }

    #[test]
    fn loads_and_removes_values_from_sandboxed_config_file() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "JCODE_PROVIDER_ENV_TEST_VALUE"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());

        save_env_value_to_env_file(
            "JCODE_PROVIDER_ENV_TEST_VALUE",
            "provider-env-test.env",
            Some("file-value"),
        )
        .expect("save file value");

        jcode_core::env::remove_var("JCODE_PROVIDER_ENV_TEST_VALUE");
        assert_eq!(
            load_env_value_from_env_or_config(
                "JCODE_PROVIDER_ENV_TEST_VALUE",
                "provider-env-test.env"
            )
            .as_deref(),
            Some("file-value")
        );

        save_env_value_to_env_file(
            "JCODE_PROVIDER_ENV_TEST_VALUE",
            "provider-env-test.env",
            None,
        )
        .expect("remove file value");
        assert_eq!(
            load_env_value_from_env_or_config(
                "JCODE_PROVIDER_ENV_TEST_VALUE",
                "provider-env-test.env"
            ),
            None
        );
    }

    #[test]
    fn accepts_legacy_zai_key_for_zhipu() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "ZHIPU_API_KEY", "ZAI_API_KEY"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());

        save_env_value_to_env_file("ZAI_API_KEY", "zai.env", Some("legacy-zai-key"))
            .expect("save legacy key");
        jcode_core::env::remove_var("ZAI_API_KEY");

        assert_eq!(
            load_api_key_from_env_or_config("ZHIPU_API_KEY", "zai.env").as_deref(),
            Some("legacy-zai-key")
        );
    }

    #[test]
    fn save_named_api_key_writes_file_without_poisoning_process_env() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "TEST_NAMED_API_KEY"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());

        save_named_api_key("test-named.env", "TEST_NAMED_API_KEY", "sk-live").expect("save key");

        assert_eq!(
            load_api_key_from_env_or_config("TEST_NAMED_API_KEY", "test-named.env").as_deref(),
            Some("sk-live"),
            "the env file must be the source of truth"
        );
        assert!(
            std::env::var_os("TEST_NAMED_API_KEY").is_none(),
            "saving must not poison the process env"
        );
    }

    /// The #1386 scenario end to end: a key pasted in `/login`, then corrected
    /// by editing the env file, must take effect on the next lookup without a
    /// restart.
    #[test]
    fn corrected_env_file_wins_after_a_saved_key() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "TEST_CORRECTED_API_KEY"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());

        save_named_api_key("test-corrected.env", "TEST_CORRECTED_API_KEY", "sk-wrong")
            .expect("save pasted key");
        let file_path = jcode_storage::app_config_dir()
            .expect("config dir")
            .join("test-corrected.env");
        jcode_storage::upsert_env_file_value(
            &file_path,
            "TEST_CORRECTED_API_KEY",
            Some("sk-corrected"),
        )
        .expect("edit env file");

        assert_eq!(
            load_api_key_from_env_or_config("TEST_CORRECTED_API_KEY", "test-corrected.env")
                .as_deref(),
            Some("sk-corrected"),
            "an edited env file must not be shadowed by the earlier save"
        );
    }

    #[test]
    fn sanitize_strips_unicode_invisible_characters() {
        // Zero-width space, BOM, NBSP, en space around the value.
        assert_eq!(
            sanitize_secret_value("\u{200B}sk-key123\u{FEFF}"),
            "sk-key123"
        );
        assert_eq!(sanitize_secret_value("\u{00A0}sk-key\u{2002}"), "sk-key");
        // Quotes plus invisible padding both stripped.
        assert_eq!(
            sanitize_secret_value("\u{FEFF}\"sk-quoted\"\u{200B}"),
            "sk-quoted"
        );
        // Interior characters are preserved.
        assert_eq!(
            sanitize_secret_value("sk-mid\u{200B}dle"),
            "sk-mid\u{200B}dle"
        );
        // Empty after sanitize.
        assert_eq!(sanitize_secret_value("\u{200B}\u{FEFF}"), "");
    }

    #[test]
    fn loads_api_key_with_zero_width_space_from_config_file() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "JCODE_PROVIDER_FOO_API_KEY"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());

        // Write an env file with a U+200B zero-width space prefixed onto the key,
        // mirroring issue #376's reproduction.
        let config_dir = jcode_storage::app_config_dir().expect("config dir");
        std::fs::create_dir_all(&config_dir).expect("create config dir");
        std::fs::write(
            config_dir.join("provider-foo.env"),
            "JCODE_PROVIDER_FOO_API_KEY=\u{200B}sk-mykey123\n",
        )
        .expect("write env file");

        assert_eq!(
            load_api_key_from_env_or_config("JCODE_PROVIDER_FOO_API_KEY", "provider-foo.env")
                .as_deref(),
            Some("sk-mykey123")
        );
    }

    #[test]
    fn loads_api_key_with_invisible_chars_from_env_var() {
        let temp = tempfile::tempdir().expect("tempdir");
        let _guard = EnvGuard::new(&["JCODE_HOME", "JCODE_PROVIDER_BAR_API_KEY"]);
        jcode_core::env::set_var("JCODE_HOME", temp.path());
        // NBSP + BOM padding around the env-provided key.
        jcode_core::env::set_var("JCODE_PROVIDER_BAR_API_KEY", "\u{00A0}sk-env-key\u{FEFF}");

        assert_eq!(
            load_api_key_from_env_or_config("JCODE_PROVIDER_BAR_API_KEY", "provider-bar.env")
                .as_deref(),
            Some("sk-env-key")
        );
    }
}

#[cfg(test)]
mod shared_config_fallback_tests {
    use super::*;

    fn write_env(dir: &Path, file_name: &str, body: &str) {
        std::fs::create_dir_all(dir).expect("create config dir");
        std::fs::write(dir.join(file_name), body).expect("write env file");
    }

    #[test]
    fn user_config_key_is_used_when_session_config_has_none() {
        let session = tempfile::tempdir().expect("session dir");
        let shared = tempfile::tempdir().expect("shared dir");
        write_env(
            shared.path(),
            "fallback-a.env",
            "FALLBACK_TEST_KEY_A=sk-user\n",
        );

        assert_eq!(
            config_value(
                "FALLBACK_TEST_KEY_A",
                "fallback-a.env",
                Some(session.path()),
                Some(shared.path()),
            )
            .as_deref(),
            Some("sk-user")
        );
    }

    #[test]
    fn session_key_wins_over_user_config_key() {
        let session = tempfile::tempdir().expect("session dir");
        let shared = tempfile::tempdir().expect("shared dir");
        write_env(
            session.path(),
            "fallback-b.env",
            "FALLBACK_TEST_KEY_B=sk-session\n",
        );
        write_env(
            shared.path(),
            "fallback-b.env",
            "FALLBACK_TEST_KEY_B=sk-user\n",
        );

        assert_eq!(
            config_value(
                "FALLBACK_TEST_KEY_B",
                "fallback-b.env",
                Some(session.path()),
                Some(shared.path()),
            )
            .as_deref(),
            Some("sk-session")
        );
    }

    #[test]
    fn no_shared_dir_means_no_fallback() {
        let session = tempfile::tempdir().expect("session dir");
        let shared = tempfile::tempdir().expect("shared dir");
        write_env(
            shared.path(),
            "fallback-c.env",
            "FALLBACK_TEST_KEY_C=sk-user\n",
        );

        assert_eq!(
            config_value(
                "FALLBACK_TEST_KEY_C",
                "fallback-c.env",
                Some(session.path()),
                None
            ),
            None
        );
    }

    #[test]
    fn logout_removes_the_key_from_the_user_config_so_reload_finds_none() {
        let session = tempfile::tempdir().expect("session dir");
        let shared = tempfile::tempdir().expect("shared dir");
        write_env(
            shared.path(),
            "fallback-d.env",
            "FALLBACK_TEST_KEY_D=sk-user\nKEEP_ME=1\n",
        );

        assert!(
            remove_value_from_config_dir(
                shared.path(),
                Some(session.path()),
                "fallback-d.env",
                "FALLBACK_TEST_KEY_D",
            )
            .expect("remove from user config"),
            "the user's copy of the key must be removed on logout"
        );

        assert_eq!(
            config_value(
                "FALLBACK_TEST_KEY_D",
                "fallback-d.env",
                Some(session.path()),
                Some(shared.path()),
            ),
            None,
            "a fresh load must not find the logged-out key"
        );
        let remaining = std::fs::read_to_string(shared.path().join("fallback-d.env"))
            .expect("user file still exists");
        assert!(remaining.contains("KEEP_ME=1"), "other lines are kept");
    }

    #[test]
    fn removal_skips_the_session_dir_and_missing_files() {
        let session = tempfile::tempdir().expect("session dir");
        write_env(
            session.path(),
            "fallback-e.env",
            "FALLBACK_TEST_KEY_E=sk-session\n",
        );
        assert!(
            !remove_value_from_config_dir(
                session.path(),
                Some(session.path()),
                "fallback-e.env",
                "FALLBACK_TEST_KEY_E",
            )
            .expect("session dir is skipped"),
        );
        assert!(session.path().join("fallback-e.env").exists());

        let other = tempfile::tempdir().expect("other dir");
        assert!(
            !remove_value_from_config_dir(other.path(), None, "missing.env", "FALLBACK_TEST_KEY_E")
                .expect("missing file is not an error"),
        );
        assert!(!other.path().join("missing.env").exists());
    }
}
