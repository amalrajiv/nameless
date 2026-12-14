use super::*;
use serde_json::Value;

fn all(text: &str) -> Vec<Value> {
    convert(text, 150_000).expect("something usable").lists.iter()
        .flat_map(|list| serde_json::from_str::<Vec<Value>>(list).unwrap()).collect()
}
fn filters(text: &str) -> Vec<String> {
    all(text).iter().filter(|r| r["action"]["type"] == "block").map(|r| r["trigger"]["url-filter"].as_str().unwrap().to_string()).collect()
}

#[test]
fn a_host_rule_ends_at_the_host() {
    assert_eq!(filters("||ads.co^"), ["^[^:]+:(//)?([^/]+\\.)?ads\\.co[/:]"]);
    assert_eq!(filters("||ads.co^$third-party"), ["^[^:]+:(//)?([^/]+\\.)?ads\\.co[/:]"]);
}

#[test]
fn separators_inside_a_pattern_are_not_literal() {
    assert_eq!(filters("||example.com^*/ads/"), ["^[^:]+:(//)?([^/]+\\.)?example\\.com[^a-z0-9_.%-].*/ads/"]);
}

#[test]
fn exceptions_come_after_blocks_in_every_part() {
    let text = "@@||good.example^$script\n||a.example^\n||b.example^\n||c.example^";
    let converted = convert(text, 4).unwrap(); // two exceptions (one is ours), so two blocks fit
    assert_eq!(converted.lists.len(), 2);
    for list in &converted.lists {
        let kinds: Vec<String> = serde_json::from_str::<Vec<Value>>(list).unwrap().iter().map(|r| r["action"]["type"].as_str().unwrap().into()).collect();
        assert!(kinds.len() <= 4);
        let first = kinds.iter().position(|k| k == "ignore-previous-rules").unwrap();
        assert!(first > 0 && kinds[first..].iter().all(|k| k == "ignore-previous-rules"));
    }
    assert!(convert(text, 2).is_none(), "no room for a single block");
}

#[test]
fn hiding_is_limited_to_named_sites() {
    let rules = all("||x.example^\n##.ad\nnews.example,shop.example##.ad-box\nshop.example#@#.ad-box\n~a.example##.b\nb.*##.c\nc.example##.d:has-text(Ad)\nd.example##+js(x)");
    let hides: Vec<&Value> = rules.iter().filter(|r| r["action"]["type"] == "css-display-none").collect();
    assert_eq!(hides.len(), 1);
    assert_eq!(hides[0]["trigger"]["if-domain"], serde_json::json!(["*news.example"]));
}

#[test]
fn a_list_can_only_block_hide_or_take_back() {
    let rules = all("||a.example^\n||b.example^$redirect=noop.js\n||c.example^$removeparam=x\n||d.example^$csp=script-src 'none'\na.example##.x\n@@||e.example^\n||f.example^$badfilter\n||f.example^");
    for rule in &rules {
        assert!(["block", "css-display-none", "ignore-previous-rules"].contains(&rule["action"]["type"].as_str().unwrap()));
    }
    assert!(!rules.iter().any(|r| r["trigger"]["url-filter"].as_str().unwrap().contains("f\\.example")), "cancelled by badfilter");
}

#[test]
fn rubbish_is_refused_or_skipped_but_never_fatal() {
    for text in ["", "!\n[Adblock]", "<!doctype html><html><body>404</body></html>", "\u{0}\u{1}"] { assert!(convert(text, 150_000).is_none_or(|c| c.used < 2), "{text}"); }
    let mut state = 0x2545_F491_4F6C_DD1Du64;
    let alphabet: Vec<char> = "||@@##$^*~,=/.[](){}\\?+abcdomain=script-third:has(é\u{202e} \t'\"".chars().collect();
    for _ in 0..3_000 {
        let line: String = (0..40).map(|_| { state ^= state << 13; state ^= state >> 7; state ^= state << 17; alphabet[(state % alphabet.len() as u64) as usize] }).collect();
        let text = format!("||ok.example^\n{line}");
        let mut len = 0;
        let json = nwg_filters_convert(text.as_ptr(), text.len(), 150_000, &mut len);
        if !json.is_null() { nwg_filters_free(json, len); }
    }
    let mut len = 0;
    assert!(nwg_filters_convert(std::ptr::null(), 5, 10, &mut len).is_null());
    assert!(nwg_filters_convert([0xff, 0xfe].as_ptr(), 2, 10, &mut len).is_null(), "not UTF-8");
}
