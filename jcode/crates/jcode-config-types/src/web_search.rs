//! Search-engine configuration and native provider search defaults.

use super::*;

/// Search engine used by the websearch tool.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash, Default)]
#[serde(rename_all = "lowercase")]
pub enum WebSearchEngine {
    /// Exa search. Keyless through Exa's public MCP endpoint (rate limited);
    /// uses the Exa API when `EXA_API_KEY` (see `exa_api_key_env`) is set.
    /// Supports recency and domain filters and returns page highlights.
    #[default]
    Exa,
    /// DeepSeek's Search API. Uses the DeepSeek provider key
    /// (`DEEPSEEK_API_KEY` or `~/.config/jcode/deepseek.env`). Opt-in.
    Deepseek,
    /// DuckDuckGo HTML search, no API key required. Opt-in: it is often
    /// blocked by anti-bot checks.
    Duckduckgo,
    /// Bing search. Uses the Bing API when configured, otherwise Bing HTML search.
    Bing,
    /// Kagi Search API v1. Requires the configured API key environment variable.
    Kagi,
    /// SearXNG metasearch instance (JSON API). Requires `searxng_url` (or the
    /// `JCODE_SEARXNG_URL` env var) to point at a SearXNG instance. Useful on
    /// hosts where DuckDuckGo/Bing block the request via TLS fingerprinting.
    Searxng,
    /// User-configured HTTP JSON endpoint.
    Custom,
    /// Provider-native server-side search (Anthropic `web_search`, OpenAI
    /// Responses `web_search`). Search runs on the model provider's side, so it
    /// works on hosts where scraping is blocked and needs no extra API key.
    /// When the active provider/model does not support it, the local
    /// `websearch` tool is used with `fallback_engines` instead.
    Native,
    /// OpenAI's hosted `web_search`, called from the local tool with the
    /// ChatGPT/Codex login (subscription, no extra charge) or an OpenAI API
    /// key. Opt-in as a primary or fallback engine. With a ChatGPT login it
    /// is also appended after Exa automatically (see `native_search`).
    Openai,
    /// Anthropic's server-side `web_search`, called from the local tool with
    /// the Claude login or an Anthropic API key. Opt-in: API keys are billed
    /// per search (see `native_max_uses`).
    Anthropic,
}

impl WebSearchEngine {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Exa => "exa",
            Self::Deepseek => "deepseek",
            Self::Duckduckgo => "duckduckgo",
            Self::Bing => "bing",
            Self::Kagi => "kagi",
            Self::Searxng => "searxng",
            Self::Custom => "custom",
            Self::Native => "native",
            Self::Openai => "openai",
            Self::Anthropic => "anthropic",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "exa" => Some(Self::Exa),
            "deepseek" => Some(Self::Deepseek),
            "duckduckgo" | "ddg" => Some(Self::Duckduckgo),
            "bing" => Some(Self::Bing),
            "kagi" => Some(Self::Kagi),
            "searxng" | "searx" => Some(Self::Searxng),
            "custom" => Some(Self::Custom),
            "native" | "provider" => Some(Self::Native),
            "openai" | "chatgpt" | "codex" => Some(Self::Openai),
            "anthropic" | "claude" => Some(Self::Anthropic),
            _ => None,
        }
    }

    /// True for engines the local `websearch` tool can run itself.
    pub fn is_local(self) -> bool {
        !matches!(self, Self::Native)
    }
}

/// How provider-native (hosted) search is chosen for the model's own requests.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash, Default)]
#[serde(rename_all = "lowercase")]
pub enum NativeSearchMode {
    /// pi-web-access style: OpenAI hosted search only when the active model is
    /// on a ChatGPT/Codex subscription login (search is included, no extra
    /// bill). Every other session, Anthropic included, uses `engine` (Exa).
    #[default]
    Auto,
    /// Hosted search wherever the provider supports it (same as
    /// `prefer_native = true` or `engine = "native"`).
    Always,
    /// Never use hosted search for the model's requests, even with
    /// `prefer_native = true`. The local tool and `engine` serve every session.
    Never,
}

impl NativeSearchMode {
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "auto" => Some(Self::Auto),
            "always" | "on" | "true" => Some(Self::Always),
            "never" | "off" | "false" => Some(Self::Never),
            _ => None,
        }
    }
}

/// HTTP method for a custom JSON search endpoint.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
pub enum CustomWebSearchMethod {
    #[default]
    #[serde(rename = "GET", alias = "get")]
    Get,
    #[serde(rename = "POST", alias = "post")]
    Post,
}

/// Configurable HTTP JSON search. Pointers use RFC 6901 syntax.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct CustomWebSearchConfig {
    pub endpoint: String,
    pub method: CustomWebSearchMethod,
    pub query_param: String,
    pub count_param: Option<String>,
    /// Static URL query parameters for either method.
    pub params: std::collections::BTreeMap<String, String>,
    /// Static JSON object for POST requests.
    pub body: serde_json::Value,
    pub headers: std::collections::BTreeMap<String, String>,
    /// Header name to environment variable containing its complete value.
    pub header_env: std::collections::BTreeMap<String, String>,
    pub results_pointer: String,
    pub title_pointer: String,
    pub url_pointer: String,
    pub snippet_pointer: String,
}

impl Default for CustomWebSearchConfig {
    fn default() -> Self {
        Self {
            endpoint: String::new(),
            method: CustomWebSearchMethod::Get,
            query_param: "q".into(),
            count_param: None,
            params: Default::default(),
            body: serde_json::json!({}),
            headers: Default::default(),
            header_env: Default::default(),
            results_pointer: "/results".into(),
            title_pointer: "/title".into(),
            url_pointer: "/url".into(),
            snippet_pointer: "/snippet".into(),
        }
    }
}

/// Configuration for the websearch tool.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct WebSearchConfig {
    /// HTTP JSON provider configuration for engine = "custom".
    pub custom: Option<CustomWebSearchConfig>,
    /// Preferred engine when the tool input does not specify one.
    pub engine: WebSearchEngine,
    /// Local engines to try after Exa (or the chosen engine) fails or returns
    /// nothing. Default: none, so a failure is reported instead of silently
    /// switching to a scraper. Add e.g. "deepseek" or "duckduckgo" to opt in.
    pub fallback_engines: Vec<WebSearchEngine>,
    /// Optional Bing API key for primary Bing searches. Fallback Bing uses keyless HTML search.
    pub bing_api_key: Option<String>,
    /// Environment variable containing the Bing API key.
    pub bing_api_key_env: String,
    /// Bing market, e.g. "en-US" or "zh-CN".
    pub bing_market: String,
    /// Environment variable containing the Kagi API key. No inline key is stored.
    pub kagi_api_key_env: String,
    /// Environment variable containing the DeepSeek API key (also read from
    /// `~/.config/jcode/deepseek.env`). Used by the `deepseek` engine.
    pub deepseek_api_key_env: String,
    /// Retry pages that block direct fetches or render empty without
    /// JavaScript through the Jina Reader (r.jina.ai), which sees the URL.
    /// Used by the `webfetch` tool. Default true.
    pub fetch_reader_fallback: bool,
    /// Environment variable containing the Exa API key. Without it the Exa
    /// engine uses Exa's keyless (rate limited) MCP endpoint.
    pub exa_api_key_env: String,
    /// Base URL of a SearXNG instance (e.g. "https://searx.example.org"), used
    /// by the `searxng` engine. When empty, the `searxng_url_env` variable is
    /// consulted instead.
    pub searxng_url: Option<String>,
    /// Environment variable containing the SearXNG base URL.
    pub searxng_url_env: String,
    /// Prefer the model provider's own server-side search whenever the active
    /// provider/model supports it (Anthropic first-party API, OpenAI
    /// Responses). The local `websearch` tool is then replaced by the hosted
    /// one. Providers without native search keep the local tool and `engine`.
    /// Default false: Exa serves every session unless this is turned on.
    /// `engine = "native"` also turns this on.
    pub prefer_native: bool,
    /// Routing of provider-native search for the model's own requests:
    /// "auto" (default), "always" or "never". See [`NativeSearchMode`].
    pub native_search: NativeSearchMode,
    /// Model for the `openai` engine. Default: the sidecar's small model.
    pub openai_search_model: Option<String>,
    /// Model for the `anthropic` engine. Default: a small Claude model.
    pub anthropic_search_model: Option<String>,
    /// Maximum provider-native searches per request.
    /// Anthropic bills roughly $10 per 1,000 searches on API keys, so this caps
    /// spend. Anthropic only; OpenAI has no per-request cap.
    pub native_max_uses: Option<u32>,
    /// Restrict provider-native search to these domains. Mutually exclusive
    /// with `native_blocked_domains` (Anthropic rejects both).
    pub native_allowed_domains: Vec<String>,
    /// Never return results from these domains (Anthropic only).
    pub native_blocked_domains: Vec<String>,
    /// Anthropic server tool version, e.g. "web_search_20250305" (default) or
    /// "web_search_20260209". Newer versions are sent with
    /// `allowed_callers = ["direct"]` so models without programmatic tool
    /// calling are not rejected.
    pub native_anthropic_tool_version: String,
}

impl Default for WebSearchConfig {
    fn default() -> Self {
        Self {
            custom: None,
            engine: WebSearchEngine::Exa,
            fallback_engines: Vec::new(),
            bing_api_key: None,
            bing_api_key_env: "JCODE_BING_API_KEY".to_string(),
            bing_market: "en-US".to_string(),
            kagi_api_key_env: "KAGI_API_KEY".to_string(),
            deepseek_api_key_env: "DEEPSEEK_API_KEY".to_string(),
            fetch_reader_fallback: true,
            exa_api_key_env: "EXA_API_KEY".to_string(),
            searxng_url: None,
            searxng_url_env: "JCODE_SEARXNG_URL".to_string(),
            prefer_native: false,
            native_search: NativeSearchMode::Auto,
            openai_search_model: None,
            anthropic_search_model: None,
            native_max_uses: Some(DEFAULT_NATIVE_WEB_SEARCH_MAX_USES),
            native_allowed_domains: Vec::new(),
            native_blocked_domains: Vec::new(),
            native_anthropic_tool_version: DEFAULT_ANTHROPIC_WEB_SEARCH_TOOL.to_string(),
        }
    }
}

/// Default cap on provider-native searches per request.
pub const DEFAULT_NATIVE_WEB_SEARCH_MAX_USES: u32 = 5;
/// Default Anthropic web search server tool version.
pub const DEFAULT_ANTHROPIC_WEB_SEARCH_TOOL: &str = "web_search_20250305";

impl WebSearchConfig {
    /// True when provider-native search should be used where available.
    pub fn native_enabled(&self) -> bool {
        self.native_mode() == NativeSearchMode::Always
    }

    /// Effective routing: `never` wins over `prefer_native`/`engine = native`.
    pub fn native_mode(&self) -> NativeSearchMode {
        match self.native_search {
            NativeSearchMode::Never => NativeSearchMode::Never,
            NativeSearchMode::Always => NativeSearchMode::Always,
            NativeSearchMode::Auto
                if self.prefer_native || self.engine == WebSearchEngine::Native =>
            {
                NativeSearchMode::Always
            }
            NativeSearchMode::Auto => NativeSearchMode::Auto,
        }
    }

    /// Whether OpenAI's hosted search should replace the local tool. `auto`
    /// picks it for ChatGPT/Codex subscription logins only.
    pub fn native_for_openai(&self, is_chatgpt_mode: bool) -> bool {
        match self.native_mode() {
            NativeSearchMode::Always => true,
            NativeSearchMode::Auto => is_chatgpt_mode,
            NativeSearchMode::Never => false,
        }
    }

    /// Whether Anthropic's server search should replace the local tool.
    /// Never automatic: API keys are billed per search.
    pub fn native_for_anthropic(&self) -> bool {
        self.native_enabled()
    }

    /// Replace the websearch defaults that jcode versions before Exa wrote
    /// into new `config.toml` files (DuckDuckGo, then Bing, with provider
    /// search preferred). They were never a choice, but kept DuckDuckGo
    /// primary after Exa became the default. Only the exact old tuple is
    /// reset, so any other engine setting is respected.
    pub fn upgrade_legacy_defaults(&mut self) -> bool {
        let legacy = self.engine == WebSearchEngine::Duckduckgo
            && self.fallback_engines == [WebSearchEngine::Bing]
            && self.prefer_native;
        if legacy {
            let defaults = Self::default();
            self.engine = defaults.engine;
            self.fallback_engines = defaults.fallback_engines;
            self.prefer_native = defaults.prefer_native;
        }
        legacy
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kagi_config_is_opt_in_and_round_trips() {
        let defaults: WebSearchConfig = serde_json::from_str("{}").unwrap();
        assert_eq!(defaults.engine, WebSearchEngine::Exa);
        assert!(defaults.fallback_engines.is_empty());
        assert_eq!(defaults.exa_api_key_env, "EXA_API_KEY");
        assert_eq!(defaults.deepseek_api_key_env, "DEEPSEEK_API_KEY");
        assert!(!defaults.native_enabled());
        assert_eq!(defaults.kagi_api_key_env, "KAGI_API_KEY");
        let config: WebSearchConfig = serde_json::from_value(serde_json::json!({
            "engine": "kagi", "prefer_native": false, "fallback_engines": [],
            "kagi_api_key_env": "MY_KAGI_KEY"
        }))
        .unwrap();
        assert_eq!(config.engine, WebSearchEngine::Kagi);
        assert!(!config.native_enabled());
        assert!(config.fallback_engines.is_empty());
        assert_eq!(config.kagi_api_key_env, "MY_KAGI_KEY");
        assert_eq!(serde_json::to_value(config).unwrap()["engine"], "kagi");
        assert_eq!(
            WebSearchEngine::parse(" KAGI "),
            Some(WebSearchEngine::Kagi)
        );
        assert_eq!(WebSearchEngine::Kagi.as_str(), "kagi");
        assert!(WebSearchEngine::Kagi.is_local());
    }

    #[test]
    fn native_routing_auto_follows_chatgpt_login_only() {
        let defaults = WebSearchConfig::default();
        assert_eq!(defaults.native_mode(), NativeSearchMode::Auto);
        assert!(defaults.native_for_openai(true));
        assert!(!defaults.native_for_openai(false));
        assert!(!defaults.native_for_anthropic());

        let always: WebSearchConfig =
            serde_json::from_value(serde_json::json!({"prefer_native": true})).unwrap();
        assert!(always.native_for_openai(false));
        assert!(always.native_for_anthropic());

        let engine_native: WebSearchConfig =
            serde_json::from_value(serde_json::json!({"engine": "native"})).unwrap();
        assert!(engine_native.native_for_anthropic());

        let never: WebSearchConfig = serde_json::from_value(
            serde_json::json!({"prefer_native": true, "native_search": "never"}),
        )
        .unwrap();
        assert!(!never.native_for_openai(true));
        assert!(!never.native_for_anthropic());
        assert!(!never.native_enabled());
    }

    #[test]
    fn openai_and_anthropic_engines_parse_and_are_local() {
        assert_eq!(
            WebSearchEngine::parse("openai"),
            Some(WebSearchEngine::Openai)
        );
        assert_eq!(
            WebSearchEngine::parse("ChatGPT"),
            Some(WebSearchEngine::Openai)
        );
        assert_eq!(
            WebSearchEngine::parse("claude"),
            Some(WebSearchEngine::Anthropic)
        );
        assert_eq!(WebSearchEngine::Anthropic.as_str(), "anthropic");
        assert!(WebSearchEngine::Openai.is_local());
        assert_eq!(
            NativeSearchMode::parse("OFF"),
            Some(NativeSearchMode::Never)
        );
        assert_eq!(NativeSearchMode::parse("x"), None);
    }

    #[test]
    fn stale_pre_exa_defaults_are_upgraded_but_real_choices_are_kept() {
        let mut stale: WebSearchConfig = serde_json::from_value(serde_json::json!({
            "engine": "duckduckgo", "fallback_engines": ["bing"], "prefer_native": true
        }))
        .unwrap();
        assert!(stale.upgrade_legacy_defaults());
        assert_eq!(stale.engine, WebSearchEngine::Exa);
        assert!(stale.fallback_engines.is_empty());
        assert!(!stale.native_enabled());
        for choice in [
            serde_json::json!({"engine": "duckduckgo", "fallback_engines": []}),
            serde_json::json!({"engine": "duckduckgo", "fallback_engines": ["bing", "exa"], "prefer_native": true}),
            serde_json::json!({"engine": "duckduckgo", "fallback_engines": ["bing"], "prefer_native": false}),
            serde_json::json!({"engine": "searxng", "fallback_engines": ["bing"], "prefer_native": true}),
        ] {
            let mut config: WebSearchConfig = serde_json::from_value(choice).unwrap();
            let before = (
                config.engine,
                config.fallback_engines.clone(),
                config.prefer_native,
            );
            assert!(!config.upgrade_legacy_defaults());
            assert_eq!(
                before,
                (config.engine, config.fallback_engines, config.prefer_native)
            );
        }
    }

    #[test]
    fn deepseek_engine_is_opt_in_and_parses() {
        assert_eq!(
            WebSearchEngine::parse("DeepSeek"),
            Some(WebSearchEngine::Deepseek)
        );
        assert_eq!(WebSearchEngine::Deepseek.as_str(), "deepseek");
        assert!(WebSearchEngine::Deepseek.is_local());
    }
}
