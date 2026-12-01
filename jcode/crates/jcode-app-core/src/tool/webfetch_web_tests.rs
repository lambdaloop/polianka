use super::*;
use crate::tool::test_http::serve;

const BLOG: &str = include_str!("testdata/web/rust_blog_post.html");
const HOME: &str = include_str!("testdata/web/rust_lang_home.html");
const JINA: &str = include_str!("testdata/web/jina_example.txt");

fn client() -> reqwest::Client {
    reqwest::Client::new()
}

const T: Duration = Duration::from_secs(10);

#[test]
fn readability_keeps_the_article_and_drops_page_chrome() {
    let doc = html_to_readable(BLOG, "https://blog.rust-lang.org/2024/05/02/Rust-1.78.0/");
    assert!(
        doc.title.starts_with("Announcing Rust 1.78.0"),
        "{}",
        doc.title
    );
    assert!(doc.content.contains("Rust 1.78.0"));
    assert!(doc.content.contains("diagnostic"), "article body missing");
    assert!(doc.content.chars().count() > 2000);
    assert!(!doc.content.contains("<script"), "script leaked");
    assert!(!doc.content.contains("\n\n\n"), "blank runs not collapsed");
}

#[test]
fn page_without_an_article_is_converted_whole() {
    let doc = html_to_readable(HOME, "https://www.rust-lang.org/");
    assert!(doc.content.contains("Rust"));
    assert!(doc.content.chars().count() > THIN_PAGE_CHARS);
}

#[test]
fn link_targets_over_the_limit_are_dropped() {
    let long = "x".repeat(MAX_URL_CHARS + 1);
    let line = shorten_links(&format!(
        "see [docs](https://a.test/{long}) and [home](https://a.test/ \"t\")"
    ));
    assert_eq!(line, "see docs and [home](https://a.test/)");
}

#[test]
fn reader_reply_is_parsed_into_a_page() {
    let page = parse_reader_body("https://example.com/", JINA).unwrap();
    assert_eq!(page.title, "Example Domain");
    assert_eq!(page.via, "r.jina.ai");
    assert!(page.meta.starts_with("Published: "));
    assert!(page.content.contains("documentation examples"));
    assert!(parse_reader_body("u", "Title: x\n\nMarkdown Content:\n  \n").is_none());
}

#[test]
fn private_hosts_never_go_to_the_hosted_reader() {
    for url in [
        "http://localhost:3000/",
        "http://127.0.0.1/",
        "http://10.1.2.3/x",
        "http://192.168.0.5/",
        "http://169.254.169.254/latest",
        "http://[::1]/",
        "http://intranet/",
        "http://wiki.internal/",
        "http://printer.local/",
        "http://[fd00::1]/",
    ] {
        assert!(is_private_host(url), "{url}");
    }
    for url in [
        "https://example.com/",
        "https://docs.rs/tokio",
        "http://8.8.8.8/",
    ] {
        assert!(!is_private_host(url), "{url}");
    }
}

#[test]
fn github_blob_urls_become_raw_urls() {
    assert_eq!(
        canonical_url("https://github.com/o/r/blob/main/src/a.rs#L3"),
        "https://raw.githubusercontent.com/o/r/main/src/a.rs"
    );
    assert_eq!(
        canonical_url("https://github.com/o/r"),
        "https://github.com/o/r"
    );
    assert_eq!(
        canonical_url("https://example.com/blob/x"),
        "https://example.com/blob/x"
    );
}

#[test]
fn render_pages_with_offset_and_says_how_to_continue() {
    let content: String = (0..400).map(|i| format!("line {i}\n")).collect();
    let page = Page {
        url: "https://a.test/".into(),
        title: "T".into(),
        meta: String::new(),
        content,
        via: "http",
    };
    let first = render(&page, 0, 1000, false);
    assert!(first.starts_with("# T\nSource: https://a.test/ ("));
    let next = first.split("offset=").nth(1).expect("continuation hint");
    let next: usize = next.split('.').next().unwrap().parse().unwrap();
    assert!(
        (900..=1000).contains(&next),
        "cut near budget at a line end: {next}"
    );
    let second = render(&page, next, 1000, false);
    assert!(second.contains(&format!("Showing chars {next}-")));
    // The pages join without gaps or overlap.
    let body = |r: &str| r.split("\n\n").skip(1).collect::<Vec<_>>().join("\n\n");
    let joined = format!("{}{}", body(&first).trim_end(), body(&second));
    assert!(joined.contains("line 0\n") && joined.contains(&format!("line {}\n", next / 8)));
    let last = render(&page, usize::MAX, 1000, false);
    assert!(!last.contains("Continue with"));
}

#[test]
fn slicing_respects_multibyte_characters() {
    let text = "héllo wörld ünïcode ".repeat(50);
    let (slice, end) = slice_chars(&text, 3, 40);
    assert_eq!(slice.chars().count(), end - 3);
    assert!(slice.starts_with('l'));
}

#[tokio::test]
async fn fetch_converts_html_and_caches_the_page() {
    let (base, server) = serve(vec![(200, "text/html; charset=utf-8", BLOG.to_string())]).await;
    let url = format!("{base}/post/");
    let page = fetch(&client(), &url, "markdown", T, None).await.unwrap();
    assert!(page.title.starts_with("Announcing Rust 1.78.0"));
    let requests = server.await.unwrap();
    assert!(
        requests[0]
            .to_ascii_lowercase()
            .contains("accept: text/markdown")
    );
    // The server is gone: the second read must come from the cache.
    let again = fetch(&client(), &url, "markdown", T, None).await.unwrap();
    assert_eq!(again.content, page.content);
}

#[tokio::test]
async fn fetch_passes_markdown_and_json_through() {
    let (base, _s) = serve(vec![(200, "text/markdown", "# Hi\n\nbody".into())]).await;
    let page = fetch(&client(), &format!("{base}/a.md"), "markdown", T, None)
        .await
        .unwrap();
    assert_eq!(page.content, "# Hi\n\nbody");
    let (base, _s) = serve(vec![(200, "application/json", "{\"a\":1}".into())]).await;
    let page = fetch(&client(), &format!("{base}/a.json"), "markdown", T, None)
        .await
        .unwrap();
    assert_eq!(page.content, "{\"a\":1}");
}

#[tokio::test]
async fn binary_content_is_refused_with_a_hint() {
    let (base, _s) = serve(vec![(200, "application/pdf", "%PDF-1.7".into())]).await;
    let err = fetch(&client(), &format!("{base}/a.pdf"), "markdown", T, None)
        .await
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("application/pdf") && err.contains("curl"),
        "{err}"
    );
}

#[tokio::test]
async fn not_found_is_final_and_does_not_use_the_reader() {
    let (base, _s) = serve(vec![(404, "text/html", "gone".into())]).await;
    let (reader, _r) = serve(vec![]).await;
    let err = fetch(
        &client(),
        &format!("{base}/x"),
        "markdown",
        T,
        Some(&format!("{reader}/")),
    )
    .await
    .unwrap_err()
    .to_string();
    assert_eq!(err, "HTTP error: 404 Not Found");
}

#[tokio::test]
async fn blocked_page_is_retried_through_the_reader() {
    let (base, _s) = serve(vec![(403, "text/html", "denied".into())]).await;
    let (reader, reader_server) = serve(vec![(200, "text/plain", JINA.to_string())]).await;
    let page = fetch(
        &client(),
        &format!("{base}/x"),
        "markdown",
        T,
        Some(&format!("{reader}/")),
    )
    .await
    .unwrap();
    assert_eq!(page.via, "r.jina.ai");
    assert_eq!(page.title, "Example Domain");
    let seen = reader_server.await.unwrap();
    assert!(
        seen[0].starts_with(&format!("GET /{base}/x")),
        "{}",
        seen[0]
    );
}

#[tokio::test]
async fn empty_javascript_shell_is_retried_and_failure_names_both() {
    let shell = "<html><body><div id=\"root\"></div><script>render()</script></body></html>";
    let (base, _s) = serve(vec![(200, "text/html", shell.to_string())]).await;
    let (reader, _r) = serve(vec![(502, "text/plain", "bad gateway".into())]).await;
    let err = fetch(
        &client(),
        &format!("{base}/x"),
        "markdown",
        T,
        Some(&format!("{reader}/")),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(
        err.contains("no readable text") && err.contains("reader fallback also failed"),
        "{err}"
    );
}

#[tokio::test]
async fn redirect_stub_page_is_returned_as_the_short_page_it_is() {
    let (base, _s) = serve(vec![(
        200,
        "text/html",
        include_str!("testdata/web/js_redirect_shell.html").into(),
    )])
    .await;
    let page = fetch(&client(), &format!("{base}/x"), "markdown", T, None)
        .await
        .unwrap();
    assert!(page.content.contains("to be redirected"));
}

#[tokio::test]
async fn short_page_is_still_returned_when_the_reader_cannot_help() {
    let html =
        "<html><head><title>Tiny</title></head><body><p>Just one short line.</p></body></html>";
    let (base, _s) = serve(vec![(200, "text/html", html.into())]).await;
    let page = fetch(&client(), &format!("{base}/x"), "markdown", T, None)
        .await
        .unwrap();
    assert!(page.content.contains("Just one short line."), "{page:?}");
}

#[tokio::test]
async fn reader_fallback_can_be_off() {
    let (base, _s) = serve(vec![(429, "text/html", "slow".into())]).await;
    let err = fetch(&client(), &format!("{base}/x"), "markdown", T, None)
        .await
        .unwrap_err()
        .to_string();
    assert_eq!(err, "HTTP error: 429 Too Many Requests");
}

#[test]
fn schema_lists_the_paging_and_batch_controls() {
    let schema = WebFetchTool::new().parameters_schema();
    let mut keys: Vec<_> = schema["properties"]
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        vec![
            "format",
            "intent",
            "max_chars",
            "offset",
            "timeout",
            "url",
            "urls"
        ]
    );
}
