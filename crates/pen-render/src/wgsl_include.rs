//! Structured `#include "..."` preprocessing for WGSL shaders.
//!
//! Supports both built-in engine modules (`#include "pen/..."`) and local game
//! asset shaders (`#include "common/lighting.wgsl"`), with path normalization,
//! cycle detection, and automatic include-once deduplication.

use std::collections::HashSet;
use std::future::Future;

use anyhow::{Result, bail, ensure};

const PEN_LIGHTING_WGSL: &str = "\
#include \"pen/shadows.wgsl\"
#include \"pen/lights.wgsl\"
#include \"pen/environment.wgsl\"
#include \"pen/surface_lobes.wgsl\"
#include \"pen/surface.wgsl\"
";

/// Built-in engine WGSL fragments addressable via `#include "pen/..."`.
pub fn builtin_wgsl(path: &str) -> Option<&'static str> {
    match path {
        "pen/shadows.wgsl" => Some(crate::wgsl!("shadows.wgsl")),
        "pen/lights.wgsl" => Some(crate::wgsl!("lights.wgsl")),
        "pen/area_lights.wgsl" => Some(crate::wgsl!("area_lights.wgsl")),
        "pen/environment.wgsl" => Some(crate::wgsl!("environment.wgsl")),
        "pen/surface_lobes.wgsl" => Some(crate::wgsl!("surface_lobes.wgsl")),
        "pen/surface.wgsl" => Some(crate::wgsl!("surface.wgsl")),
        "pen/surface_transmission.wgsl" => Some(crate::wgsl!("surface_transmission.wgsl")),
        "pen/translucency.wgsl" => Some(crate::wgsl!("translucency.wgsl")),
        "pen/transfer.wgsl" => Some(crate::wgsl!("transfer.wgsl")),
        "pen/toned.wgsl" => Some(crate::wgsl!("toned.wgsl")),
        "pen/lighting.wgsl" => Some(PEN_LIGHTING_WGSL),
        "pen/standard_pbr.wgsl" => Some(crate::wgsl!("standard_pbr.wgsl")),
        _ => None,
    }
}

/// Parses a `#include "path"` or WGSL-comment-compatible `//#include "path"` line.
/// A space after `//` (`// #include "..."`) stays a disabled comment.
fn parse_include_line(line: &str) -> Option<&str> {
    let trimmed = line.trim_start();
    let rest = trimmed.strip_prefix("#include").or_else(|| trimmed.strip_prefix("//#include"))?;
    // Require whitespace or quote right after `#include`.
    let rest = rest.trim_start();
    let after_open = rest.strip_prefix('"')?;
    let end = after_open.find('"')?;
    let target = &after_open[..end];
    let trailing = after_open[end + 1..].trim();
    if trailing.is_empty() || trailing.starts_with("//") {
        Some(target)
    } else {
        None
    }
}

/// Resolves `target` relative to `base_key` (using forward slashes), rejecting root escapes.
pub(crate) fn resolve_include_key(base_key: &str, target: &str) -> Result<String> {
    ensure!(!target.is_empty(), "{base_key}: empty WGSL #include path");
    if target.starts_with("pen/") {
        ensure!(builtin_wgsl(target).is_some(), "{base_key}: unknown built-in WGSL module `{target}`");
        return Ok(target.to_owned());
    }
    ensure!(!target.starts_with('/') && !target.contains('\\'), "{base_key}: invalid WGSL #include path `{target}`");
    let mut parts: Vec<&str> = Vec::new();
    if let Some((dir, _)) = base_key.rsplit_once('/') {
        for seg in dir.split('/') {
            if !seg.is_empty() && seg != "." {
                parts.push(seg);
            }
        }
    }
    for seg in target.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                ensure!(parts.pop().is_some(), "{base_key}: WGSL #include `{target}` escapes asset root");
            }
            _ => parts.push(seg),
        }
    }
    ensure!(!parts.is_empty(), "{base_key}: WGSL #include `{target}` resolves to empty path");
    Ok(parts.join("/"))
}

/// Returns the direct local asset keys referenced by `#include "..."` lines in `source`
/// (excluding virtual `pen/...` built-in modules).
pub fn wgsl_local_includes(base_key: &str, source: &str) -> Vec<String> {
    if !source.contains("#include") {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut in_block_comment = false;
    for line in source.lines() {
        let active = strip_block_comment_state(line, &mut in_block_comment);
        if let Some(target) = parse_include_line(active)
            && !target.starts_with("pen/")
            && let Ok(resolved) = resolve_include_key(base_key, target)
            && !out.contains(&resolved)
        {
            out.push(resolved);
        }
    }
    out
}

/// Tracks `/* ... */` multi-line comment state so `#include` inside block comments is ignored.
fn strip_block_comment_state<'a>(line: &'a str, in_block_comment: &mut bool) -> &'a str {
    let bytes = line.as_bytes();
    let mut i = 0;
    if *in_block_comment {
        while i + 1 < bytes.len() {
            if bytes[i] == b'*' && bytes[i + 1] == b'/' {
                *in_block_comment = false;
                i += 2;
                break;
            }
            i += 1;
        }
        if *in_block_comment {
            return "";
        }
    }
    let rest = &line[i..];
    let trimmed = rest.trim_start();
    if trimmed.starts_with('#') || trimmed.starts_with("//#include") {
        return trimmed;
    }
    // Update block comment state for lines that do not start an #include directive.
    let rb = rest.as_bytes();
    let mut j = 0;
    while j + 1 < rb.len() {
        if !*in_block_comment && rb[j] == b'/' && rb[j + 1] == b'/' {
            break;
        }
        if !*in_block_comment && rb[j] == b'/' && rb[j + 1] == b'*' {
            *in_block_comment = true;
            j += 2;
            continue;
        }
        if *in_block_comment && rb[j] == b'*' && rb[j + 1] == b'/' {
            *in_block_comment = false;
            j += 2;
            continue;
        }
        j += 1;
    }
    ""
}

struct Frame {
    key: String,
    lines: Vec<String>,
    cursor: usize,
    in_block_comment: bool,
}

/// Synchronously expands all `#include "..."` directives in `source`.
pub fn preprocess_wgsl(
    root_key: &str,
    source: &str,
    read_local: &mut impl FnMut(&str) -> Result<String>,
) -> Result<String> {
    if !source.contains("#include") {
        return Ok(source.to_owned());
    }
    let mut out = String::with_capacity(source.len());
    let mut included: HashSet<String> = HashSet::from([root_key.to_owned()]);
    let mut stack: Vec<Frame> = vec![Frame {
        key: root_key.to_owned(),
        lines: source.lines().map(str::to_owned).collect(),
        cursor: 0,
        in_block_comment: false,
    }];
    while let Some(frame) = stack.last_mut() {
        if frame.cursor >= frame.lines.len() {
            stack.pop();
            continue;
        }
        let line = frame.lines[frame.cursor].clone();
        frame.cursor += 1;
        let active = strip_block_comment_state(&line, &mut frame.in_block_comment);
        if let Some(target) = parse_include_line(active) {
            let resolved = resolve_include_key(&frame.key, target)?;
            if stack.iter().any(|f| f.key == resolved) {
                let mut chain: Vec<&str> = stack.iter().map(|f| f.key.as_str()).collect();
                chain.push(&resolved);
                bail!("WGSL #include cycle: {}", chain.join(" -> "));
            }
            if !included.insert(resolved.clone()) {
                continue;
            }
            let child_src = if let Some(builtin) = builtin_wgsl(&resolved) {
                builtin.to_owned()
            } else {
                read_local(&resolved)?
            };
            stack.push(Frame {
                key: resolved,
                lines: child_src.lines().map(str::to_owned).collect(),
                cursor: 0,
                in_block_comment: false,
            });
        } else {
            out.push_str(&line);
            out.push('\n');
        }
    }
    Ok(out)
}

/// Asynchronously expands all `#include "..."` directives in `source` (native + wasm32 loader).
pub(crate) async fn preprocess_wgsl_async<F, Fut>(root_key: &str, source: &str, mut read_local: F) -> Result<String>
where
    F: FnMut(String) -> Fut,
    Fut: Future<Output = Result<String>>,
{
    if !source.contains("#include") {
        return Ok(source.to_owned());
    }
    let mut out = String::with_capacity(source.len());
    let mut included: HashSet<String> = HashSet::from([root_key.to_owned()]);
    let mut stack: Vec<Frame> = vec![Frame {
        key: root_key.to_owned(),
        lines: source.lines().map(str::to_owned).collect(),
        cursor: 0,
        in_block_comment: false,
    }];
    while let Some(frame) = stack.last_mut() {
        if frame.cursor >= frame.lines.len() {
            stack.pop();
            continue;
        }
        let line = frame.lines[frame.cursor].clone();
        frame.cursor += 1;
        let active = strip_block_comment_state(&line, &mut frame.in_block_comment);
        if let Some(target) = parse_include_line(active) {
            let resolved = resolve_include_key(&frame.key, target)?;
            if stack.iter().any(|f| f.key == resolved) {
                let mut chain: Vec<&str> = stack.iter().map(|f| f.key.as_str()).collect();
                chain.push(&resolved);
                bail!("WGSL #include cycle: {}", chain.join(" -> "));
            }
            if !included.insert(resolved.clone()) {
                continue;
            }
            let child_src = if let Some(builtin) = builtin_wgsl(&resolved) {
                builtin.to_owned()
            } else {
                read_local(resolved.clone()).await?
            };
            stack.push(Frame {
                key: resolved,
                lines: child_src.lines().map(str::to_owned).collect(),
                cursor: 0,
                in_block_comment: false,
            });
        } else {
            out.push_str(&line);
            out.push('\n');
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn resolves_builtin_and_nested_local_includes_with_dedup() {
        let files: HashMap<&str, &str> = HashMap::from([
            ("common/a.wgsl", "#include \"b.wgsl\"\nconst A: f32 = 1.0;\n"),
            ("common/b.wgsl", "#include \"pen/toned.wgsl\"\nconst B: f32 = 2.0;\n"),
        ]);
        let root = "#include \"common/a.wgsl\"\n#include \"common/b.wgsl\"\n// #include \"missing.wgsl\"\nfn f() -> f32 { return A + B; }\n";
        let expanded = preprocess_wgsl("mat.wgsl", root, &mut |k| {
            files.get(k).map(|s| (*s).to_owned()).ok_or_else(|| anyhow::anyhow!("missing {k}"))
        })
        .unwrap();
        assert_eq!(expanded.matches("fn toned(").count(), 1);
        assert_eq!(expanded.matches("const B: f32").count(), 1);
        assert!(expanded.contains("const A: f32 = 1.0;"));
        assert!(expanded.contains("// #include \"missing.wgsl\""));
        assert_eq!(wgsl_local_includes("mat.wgsl", root), vec!["common/a.wgsl", "common/b.wgsl"]);
    }

    #[test]
    fn rejects_cycles_and_root_escape() {
        let files: HashMap<&str, &str> = HashMap::from([
            ("a.wgsl", "#include \"b.wgsl\"\n"),
            ("b.wgsl", "#include \"a.wgsl\"\n"),
        ]);
        let err = preprocess_wgsl("a.wgsl", files["a.wgsl"], &mut |k| {
            files.get(k).map(|s| (*s).to_owned()).ok_or_else(|| anyhow::anyhow!("missing {k}"))
        })
        .unwrap_err();
        assert!(err.to_string().contains("cycle"), "{err}");

        let esc = resolve_include_key("sub/a.wgsl", "../../etc/passwd").unwrap_err();
        assert!(esc.to_string().contains("escapes"), "{esc}");
    }

    #[test]
    fn supports_wgsl_comment_compatible_pragma_include() {
        let files: HashMap<&str, &str> = HashMap::from([
            ("common/a.wgsl", "//#include \"pen/toned.wgsl\"\nconst A: f32 = 1.0;\n"),
        ]);
        let root = "//#include \"common/a.wgsl\"\n// #include \"disabled.wgsl\"\nfn f() -> f32 { return A; }\n";
        let expanded = preprocess_wgsl("mat.wgsl", root, &mut |k| {
            files.get(k).map(|s| (*s).to_owned()).ok_or_else(|| anyhow::anyhow!("missing {k}"))
        })
        .unwrap();
        assert_eq!(expanded.matches("fn toned(").count(), 1);
        assert!(expanded.contains("const A: f32 = 1.0;"));
        assert!(expanded.contains("// #include \"disabled.wgsl\""));
        assert_eq!(wgsl_local_includes("mat.wgsl", root), vec!["common/a.wgsl"]);
    }

    #[test]
    fn ignores_includes_inside_block_comments() {
        let src = "/*\n#include \"nope.wgsl\"\n*/\nfn ok() -> f32 { return 1.0; }\n";
        let expanded = preprocess_wgsl("test.wgsl", src, &mut |_| bail!("should not read")).unwrap();
        assert!(expanded.contains("fn ok()"));
        assert!(wgsl_local_includes("test.wgsl", src).is_empty());
    }
}
