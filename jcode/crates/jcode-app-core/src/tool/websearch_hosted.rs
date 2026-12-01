//! Provider-hosted web search (OpenAI `web_search`, Anthropic `web_search`)
//! run as local engines with jcode's own logins. See
//! `crate::sidecar::hosted_search` for the requests.
use super::{Filters, Recency, SearchResult};
use crate::sidecar::{
    HostedSearchAnswer, HostedSearchRequest, anthropic_hosted_search, openai_hosted_search,
};
use anyhow::Result;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Provider {
    Openai,
    Anthropic,
}

impl Provider {
    fn answer_title(self) -> &'static str {
        match self {
            Self::Openai => "OpenAI web search answer",
            Self::Anthropic => "Claude web search answer",
        }
    }
}

pub(super) async fn search(
    client: &reqwest::Client,
    provider: Provider,
    query: &str,
    num_results: usize,
    filters: &Filters,
) -> Result<Vec<SearchResult>> {
    let config = &crate::config::config().websearch;
    let (include, exclude) = filters.split_domains();
    let mut allowed: Vec<String> = include.iter().map(|d| d.to_string()).collect();
    let mut blocked: Vec<String> = exclude.iter().map(|d| d.to_string()).collect();
    if allowed.is_empty() && blocked.is_empty() {
        allowed = config.native_allowed_domains.clone();
        blocked = config.native_blocked_domains.clone();
    }
    let query = with_recency_hint(query, filters.recency);
    let request = HostedSearchRequest {
        query: &query,
        model: match provider {
            Provider::Openai => config.openai_search_model.as_deref(),
            Provider::Anthropic => config.anthropic_search_model.as_deref(),
        },
        allowed_domains: allowed,
        blocked_domains: blocked,
        max_uses: config.native_max_uses,
        anthropic_tool_version: Some(config.native_anthropic_tool_version.as_str()),
    };
    let answer = match provider {
        Provider::Openai => openai_hosted_search(client, &request).await?,
        Provider::Anthropic => anthropic_hosted_search(client, &request).await?,
    };
    Ok(into_results(provider, answer, num_results))
}

/// The hosted tools take no date filter, so ask for it in the query.
fn with_recency_hint(query: &str, recency: Option<Recency>) -> String {
    match recency {
        Some(recency) => format!(
            "{query}\n\n(Only use sources published within the last {} days.)",
            recency.days()
        ),
        None => query.to_string(),
    }
}

/// The model's answer comes first (no URL), then the sources it used.
fn into_results(
    provider: Provider,
    answer: HostedSearchAnswer,
    num_results: usize,
) -> Vec<SearchResult> {
    let mut results = Vec::new();
    if !answer.text.trim().is_empty() {
        results.push(SearchResult {
            title: provider.answer_title().to_string(),
            url: String::new(),
            snippet: answer.text.trim().to_string(),
        });
    }
    results.extend(
        answer
            .sources
            .into_iter()
            .take(num_results)
            .map(|s| SearchResult {
                title: if s.title.trim().is_empty() {
                    s.url.clone()
                } else {
                    s.title
                },
                url: s.url,
                snippet: s.snippet,
            }),
    );
    results
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sidecar::HostedSource;

    fn answer() -> HostedSearchAnswer {
        HostedSearchAnswer {
            text: " The answer. ".into(),
            sources: vec![
                HostedSource {
                    title: "A".into(),
                    url: "https://a.example".into(),
                    snippet: "sa".into(),
                },
                HostedSource {
                    title: String::new(),
                    url: "https://b.example".into(),
                    snippet: String::new(),
                },
                HostedSource {
                    title: "C".into(),
                    url: "https://c.example".into(),
                    snippet: String::new(),
                },
            ],
            queries: vec!["q".into()],
        }
    }

    #[test]
    fn answer_leads_then_sources_capped() {
        let results = into_results(Provider::Openai, answer(), 2);
        assert_eq!(results.len(), 3);
        assert_eq!(results[0].title, "OpenAI web search answer");
        assert!(results[0].url.is_empty());
        assert_eq!(results[0].snippet, "The answer.");
        assert_eq!(results[1].url, "https://a.example");
        assert_eq!(results[2].title, "https://b.example");
    }

    #[test]
    fn empty_answer_text_leaves_only_sources() {
        let mut a = answer();
        a.text = "  ".into();
        let results = into_results(Provider::Anthropic, a, 8);
        assert_eq!(results.len(), 3);
        assert_eq!(results[0].url, "https://a.example");
    }

    #[test]
    fn recency_becomes_a_query_hint() {
        assert_eq!(with_recency_hint("q", None), "q");
        assert!(with_recency_hint("q", Some(Recency::Week)).contains("last 7 days"));
    }
}
