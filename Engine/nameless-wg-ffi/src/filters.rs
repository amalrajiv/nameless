//! Ad and tracker lists (EasyList syntax) to WebKit content rules (CS-01, D-034), with adblock-rust.
//!
//! The text comes from the internet and is not trusted. The result can only block requests, hide
//! elements, or take back an earlier rule of the same list: nothing in a list can redirect, rewrite,
//! or touch Nameless's own rules, which are separate lists. A panic while converting is caught and
//! reported as a failure; the lists in use stay.

use std::collections::HashSet;
use std::panic::{AssertUnwindSafe, catch_unwind};

use adblock::content_blocking::{CbAction, CbRule, CbRuleEquivalent, CbTrigger, CbType, ignore_previous_fp_documents};
use adblock::lists::{ParseOptions, ParsedLine, parse_filter};
use serde::Serialize;

const MAX_TEXT: usize = 24 * 1024 * 1024;
const MAX_LINE: usize = 4096;
/// `^` in a pattern: anything that cannot be part of a name or a word. WebKit has no "or the end".
const SEPARATOR: &str = "[^a-z0-9_.%-]";

#[derive(Serialize, Default, Debug)]
pub struct Converted {
    /// Each one a complete WebKit rule list, as JSON text.
    pub lists: Vec<String>,
    /// Filter lines that are in use.
    pub used: usize,
    /// Filter lines WebKit cannot express, or that could not be read.
    pub skipped: usize,
}

/// `max_rules`: WebKit takes 150,000 per list. Longer lists are split, and every part gets all the
/// exceptions, because an exception only reaches rules in its own list.
pub fn convert(text: &str, max_rules: usize) -> Option<Converted> {
    let mut out = Converted::default();
    let (mut blocks, mut hides, mut exceptions) = (Vec::new(), Vec::new(), Vec::new());
    let mut unhide: HashSet<(String, String)> = HashSet::new();
    let mut bad: HashSet<String> = HashSet::new();

    let lines = || text.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('!') && !l.starts_with('['));
    // Lines that cancel others can stand anywhere, so they are collected first.
    for line in lines() {
        if let Some((sites, selector)) = line.split_once("#@#") {
            for site in sites.split(',') { unhide.insert((site.trim().to_lowercase(), selector.trim().to_string())); }
        } else if line.ends_with("badfilter") {
            if let Some(i) = line.rfind(['$', ',']) { bad.insert(line[..i].to_string()); }
        }
    }

    for line in lines() {
        if line.contains("#@#") || line.ends_with("badfilter") { continue; }
        if line.len() > MAX_LINE || bad.contains(line) { out.skipped += 1; continue; }
        match rules(line, &unhide) {
            Some(rules) if !rules.is_empty() => {
                out.used += 1;
                for rule in rules {
                    match rule.action.typ {
                        CbType::Block => blocks.push(rule),
                        CbType::IgnorePreviousRules => exceptions.push(rule),
                        CbType::CssDisplayNone => hides.push(rule),
                        // Not something a list may do.
                        CbType::BlockCookies | CbType::MakeHttps => {}
                    }
                }
            }
            _ => out.skipped += 1,
        }
    }
    if blocks.is_empty() { return None; }
    // A page the user opens is never blocked itself, only what it loads.
    exceptions.push(ignore_previous_fp_documents());

    let room = max_rules.checked_sub(exceptions.len()).filter(|room| *room > 0)?;
    for part in blocks.chunks(room) {
        out.lists.push(serde_json::to_string(&part.iter().chain(&exceptions).collect::<Vec<_>>()).ok()?);
    }
    // Apart from the blocks: an exception for a request must not bring hidden elements back.
    for part in hides.chunks(max_rules) { out.lists.push(serde_json::to_string(part).ok()?); }
    Some(out)
}

fn rules(line: &str, unhide: &HashSet<(String, String)>) -> Option<Vec<CbRule>> {
    if let Some((sites, selector)) = line.split_once("##") {
        return hide(sites, selector, line, unhide).map(|rule| vec![rule]);
    }
    let parsed = parse_filter(line, true, ParseOptions::default()).ok()?;
    let ParsedLine::Network(_) = parsed else { return None };
    let pattern = line.trim_start_matches("@@").split('$').next().unwrap_or("");
    let is_host = pattern.strip_prefix("||").and_then(|p| p.strip_suffix('^'))
        .is_some_and(|host| !host.is_empty() && host.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-'));
    let mut rules: Vec<CbRule> = CbRuleEquivalent::try_from(parsed).ok()?.into_iter().collect();
    for rule in &mut rules {
        // adblock-rust drops a final `^`, so `||ads.co^` would also block ads.com, and leaves others
        // as a literal `^`, which no address contains.
        if is_host { rule.trigger.url_filter.push_str("[/:]"); }
        rule.trigger.url_filter = rule.trigger.url_filter.replace("\\^", SEPARATOR);
    }
    Some(rules)
}

/// Hiding what is left of an ad, on the sites a line names. Lines for every site are left out: tens
/// of thousands of selectors on every page, and the exceptions they need do not exist in WebKit.
fn hide(sites: &str, selector: &str, line: &str, unhide: &HashSet<(String, String)>) -> Option<CbRule> {
    let selector = selector.trim();
    if sites.is_empty() || selector.is_empty() || !line.is_ascii() || selector.starts_with(['+', '^']) { return None; }
    // `#?#`, `#$#` and functions that are not CSS.
    if [":style(", ":has-text(", ":matches-", ":xpath(", ":upward(", ":remove(", ":-abp-", ":contains(", ":min-text", ":watch-", ":others("]
        .iter().any(|word| selector.contains(word)) { return None; }
    let mut on = Vec::new();
    for site in sites.split(',').map(|s| s.trim().to_lowercase()) {
        // `~site` needs both "on" and "not on", and `site.*` a pattern: WebKit has neither.
        if site.is_empty() || site.starts_with('~') || site.contains(['*', '/', ' ']) { return None; }
        if !unhide.contains(&(site.clone(), selector.to_string())) { on.push(format!("*{site}")); }
    }
    if on.is_empty() { return None; }
    Some(CbRule {
        action: CbAction { typ: CbType::CssDisplayNone, selector: Some(selector.to_string()) },
        trigger: CbTrigger { url_filter: ".*".into(), if_domain: Some(on), ..Default::default() },
    })
}

/// Converts `len` bytes of UTF-8. Returns JSON (`Converted`) of `*out_len` bytes, to be given back to
/// `nwg_filters_free`, or NULL when there is nothing usable in it.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_filters_convert(text: *const u8, len: usize, max_rules: usize, out_len: *mut usize) -> *mut u8 {
    if text.is_null() || out_len.is_null() || len == 0 || len > MAX_TEXT { return std::ptr::null_mut(); }
    // SAFETY: the caller guarantees `text` points at `len` readable bytes.
    let bytes = unsafe { std::slice::from_raw_parts(text, len) };
    let json = catch_unwind(AssertUnwindSafe(|| {
        let converted = convert(std::str::from_utf8(bytes).ok()?, max_rules)?;
        serde_json::to_vec(&converted).ok()
    }));
    let Ok(Some(json)) = json else { return std::ptr::null_mut() };
    let json = json.into_boxed_slice();
    // SAFETY: checked above.
    unsafe { *out_len = json.len() };
    Box::into_raw(json) as *mut u8
}

/// Frees what `nwg_filters_convert` returned, with the same length.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_filters_free(json: *mut u8, len: usize) {
    if json.is_null() { return; }
    // SAFETY: `json` came from `Box::into_raw` on a slice of `len` bytes.
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(json, len)) });
}

#[cfg(test)]
#[path = "filters_tests.rs"]
mod tests;
