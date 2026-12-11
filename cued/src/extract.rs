//! Pull the first valid JSON object of the wanted shape out of noisy text.

use serde::de::DeserializeOwned;

/// Longest text we scan. Longer text is cut, the scan is quadratic in the worst case.
const MAX_SCAN: usize = 256 * 1024;

/// Try each `{` in order. Return the first object that parses as `T`.
/// Log lines such as `{"level":"info"}` do not match `T` and are skipped.
pub fn first_json_object<T: DeserializeOwned>(text: &str) -> Option<T> {
    let mut end = text.len().min(MAX_SCAN);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    let text = &text[..end];
    for (i, _) in text.match_indices('{') {
        let mut stream = serde_json::Deserializer::from_str(&text[i..]).into_iter::<T>();
        if let Some(Ok(v)) = stream.next() {
            return Some(v);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Debug, Deserialize, PartialEq)]
    struct T {
        a: String,
    }

    #[test]
    fn plain() {
        assert_eq!(first_json_object::<T>(r#"{"a":"x"}"#), Some(T { a: "x".into() }));
    }

    #[test]
    fn skips_logs_and_fences_and_trailing_text() {
        let s = "INFO start {not json}\n{\"level\":\"info\"}\n```json\n{\"a\":\"he said {hi}\"}\n```\nbye {";
        assert_eq!(first_json_object::<T>(s), Some(T { a: "he said {hi}".into() }));
    }

    #[test]
    fn none_when_absent() {
        assert_eq!(first_json_object::<T>("no json { here"), None);
    }

    #[test]
    fn unicode_is_safe() {
        assert_eq!(first_json_object::<T>("سلام {\"a\":\"ب\"} ✓"), Some(T { a: "ب".into() }));
    }
}
