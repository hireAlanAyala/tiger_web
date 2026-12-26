//! `html!`: a string literal is markup, an `Html` markup, anything else
//! text, escaped; and text only where escaping makes it text (the
//! build's `rust_html_context` rule, held as the macro runs).

use std::panic;

use kissly::{Html, Id, html};

#[test]
fn literals_are_markup_and_the_rest_is_escaped() {
    let title = String::from("<b>Tom & \"Jerry\"</b> it's");
    let page = html!["<p>Added ", title, ".</p>"];
    assert!(
        page.as_str() == "<p>Added &lt;b&gt;Tom &amp; &quot;Jerry&quot;&lt;/b&gt; it&#39;s.</p>"
    );
    let count = 3i64;
    let inner = html!["<li>", "x", "</li>"];
    let page = html![
        "<ul data-n=\"",
        count,
        "\">",
        inner,
        7,
        -2,
        1.5,
        '<',
        true,
        "</ul>"
    ];
    assert!(page.as_str() == "<ul data-n=\"3\"><li>x</li>7-21.5&lt;true</ul>");
    let id = Id::new(0xab).unwrap();
    assert!(
        html!["<a href=\"/todos/", id, "\">"].as_str()
            == "<a href=\"/todos/000000000000000000000000000000ab\">"
    );
    // A str that is not a literal is text.
    let constant: &str = "<i>";
    assert!(html![constant].as_str() == "&lt;i&gt;");
    assert!(html![Html::trusted("<i>")].as_str() == "<i>");
    assert!(html![].as_str().is_empty());
    let trailing = html!["<p>", "</p>",];
    assert!(trailing.as_str() == "<p></p>");
}

/// An `html!` around one interpolation.
type Build = fn(&str) -> Html;

fn refused(build: impl FnOnce() -> Html + panic::UnwindSafe) -> Option<String> {
    let hook = panic::take_hook();
    panic::set_hook(Box::new(|_| {}));
    let result = panic::catch_unwind(build);
    panic::set_hook(hook);
    match result {
        Ok(_) => None,
        Err(payload) => Some(
            payload
                .downcast_ref::<String>()
                .cloned()
                .unwrap_or_default(),
        ),
    }
}

#[test]
fn allowed_places() {
    let text = "x";
    let allowed: [Build; 12] = [
        |t| html!["<p>", t, "</p>"],
        |t| html!["<p title=\"", t, "\">"],
        |t| html!["<P TITLE = \"a ", t, " b\" class=x>"],
        |t| html!["<a href=\"/p/", t, "\">"],
        |t| html!["<a href=\" ?q=", t, "\">"],
        |t| html!["<a href=\"#", t, "\">"],
        |t| html!["<a href=\"mailto:", t, "\">"],
        |t| html!["<a HREF=\"https://e.com/", t, "\">"],
        |t| html!["<img src=\"/i/", t, "\" alt=\"", t, "\">"],
        |t| html!["<!-- a --><p>", t],
        |t| html!["<script>let a = 1;</script><p>", t],
        |t| html!["<style>p{}</STYLE ><p>", t],
    ];
    for (index, build) in allowed.iter().enumerate() {
        assert!(refused(|| build(text)).is_none(), "allowed {index}");
    }
    // An Html's markup moves the reader as a literal does.
    let open = html!["<p title=\""];
    assert!(refused(|| html![open, text, "\">"]).is_none());
}

#[test]
fn refused_places() {
    let refusals: [(Build, &str); 20] = [
        (|t| html!["<p ", t, ">"], "inside a tag"),
        (|t| html!["<", t], "inside a tag"),
        (|t| html!["<p title=", t, ">"], "not double-quoted"),
        (|t| html!["<p title='", t, "'>"], "not double-quoted"),
        (|t| html!["<p title=\"a\" ", t, ">"], "inside a tag"),
        (|t| html!["<p style=\"color: ", t, "\">"], "style"),
        (|t| html!["<p ONCLICK=\"", t, "\">"], "on.."),
        (|t| html!["<iframe srcdoc=\"", t, "\">"], "srcdoc"),
        (
            |t| html!["<meta http-equiv=refresh content=\"0;", t, "\">"],
            "meta",
        ),
        (|t| html!["<a href=\"", t, "\">"], "URL"),
        (|t| html!["<a href=\" \t", t, "\">"], "URL"),
        (|t| html!["<a href=\"javascript:", t, "\">"], "URL"),
        (|t| html!["<a href=\"JavaScript:", t, "\">"], "URL"),
        (|t| html!["<a href=\"java\tscript:", t, "\">"], "URL"),
        (|t| html!["<form action=\"x", t, "\">"], "URL"),
        (|t| html!["<script>let a = \"", t, "\";</script>"], "script"),
        (|t| html!["<style>", t, "</style>"], "style"),
        (|t| html!["<!-- ", t, " -->"], "comment"),
        (|t| html!["<script>a</scrip", t], "script"),
        (|t| html!["<!", t, ">"], "comment"),
    ];
    for (build, said) in refusals {
        let message = refused(|| build("x")).unwrap_or_else(|| panic!("allowed: {said}"));
        assert!(message.contains(said), "{message} / {said}");
        assert!(message.starts_with("html!: text is not escaped right"));
    }
    // The markup of an Html the build cannot see.
    let tag = Html::trusted("<a href=\"");
    assert!(
        refused(|| html![tag, "x".to_owned(), "\">"])
            .unwrap()
            .contains("URL")
    );
    let script = Html::trusted("<script>");
    assert!(refused(|| html![script, 1]).unwrap().contains("script"));
}

#[test]
fn ends_and_starts_again() {
    // Each html! starts in text, whatever another ended in.
    let open = html!["<p title=\""];
    assert!(open.as_str() == "<p title=\"");
    assert!(refused(|| html!["x", 1]).is_none());
    // A quote in text is text; a quote in a tag ends its value.
    assert!(refused(|| html!["\"<p>", 1]).is_none());
    assert!(refused(|| html!["<p a=\"\" b=\"", 1, "\">", 2]).is_none());
    assert!(refused(|| html!["<p a=\"/\" href=\"", 1, "\">"]).is_some());
}
