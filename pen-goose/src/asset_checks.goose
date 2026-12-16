// Asset diagnostics share the checkout's glob rules with its pipeline.
// Group findings in protocol order regardless of directory enumeration.
import std;
import json;
import os;
import protocol;
import globs;
import text_util;

const LINT_FORMAT: i64 = 0;
const LINT_MISSING: i64 = 1;
const LINT_UNUSED: i64 = 2;
const LINT_OVERSIZED: i64 = 3;
const LINT_MIPS: i64 = 4;
const LINT_LOCALE: i64 = 5;
const LINT_NAMES: const u8[:][6] = ["format","missing","unused","oversized","mips","locale"];

struct AssetMessage {
    lint: i64,
    text: StrSpan,
}

root struct AssetChecks {
    native_checks: bool = false,
    shader_errors: u8[>..] = [],
    max_texture: i64 = 4096,
    max_file: i64 = 16000000,
    deny: bool[6] = [false; 6],
    allow: AssetMessage[>..] = [],
    findings: AssetMessage[>..] = [],
    pool: u8[>..] = [],
    errors: i64 = 0,
    counts: i64[6] = [0; 6],
}

fn lint_id(name: const u8[:]) -> i64 {
    for value,i in LINT_NAMES { if value == name { return i; } }
    write_stderr(str("assets.lints has no lint ",name," (format, missing, unused, oversized, mips, locale)\n"));
    return -1;
}

fn read_lint_settings(c: AssetChecks&, settings: json::Node?) -> bool {
    if !settings { return true; }
    if !json_is_obj(settings) { return false; }
    var field .= settings.first;
    while field {
        if field.key == "maxTextureSize" || field.key == "maxFileSize" {
            let value,number = json::as_i64(field);
            if !number || value < 0 { return false; }
            if field.key == "maxFileSize" { c.max_file = value; }
            else if value <= 0xffffffff { c.max_texture = value; }
            else { return false; }
        } else if field.key == "deny" {
            if !json_is_arr(field) { return false; }
            var item .= field.first;
            while item {
                let name,ok = json::as_string(item);
                if !ok { return false; }
                let index = lint_id(name);
                if index < 0 { return false; }
                c.deny[index] = true;
                item .= item.next;
            }
        } else if field.key == "allow" {
            if !json_is_obj(field) { return false; }
            var entry .= field.first;
            while entry {
                let index = lint_id(entry.key);
                if index < 0 || !json_is_arr(entry) { return false; }
                var item .= entry.first;
                while item {
                    let pattern,ok = json::as_string(item);
                    if !ok { return false; }
                    c.allow.push(AssetMessage {index,StrSpan {c.pool.len,pattern.len}});
                    c.pool.append(pattern);
                    item .= item.next;
                }
                entry .= entry.next;
            }
        } else {
            write_stderr(str("unknown assets.lints setting ",field.key,"\n"));
            return false;
        }
        field .= field.next;
    }
    return true;
}

fn asset_finding(c: AssetChecks&, lint: i64, key: const u8[:], message: const u8[:], fatal: bool) {
    for rule in c.allow {
        let span = rule.text;
        if rule.lint == lint && glob_matches(c.pool[span.start..span.start+span.len],key) { return; }
    }
    let at = c.pool.len;
    if fatal || c.deny[lint] {
        c.errors += 1;
        c.pool.append("assets: error: ");
    } else { c.pool.append("assets: warning: "); }
    c.pool.append(LINT_NAMES[lint]);
    c.pool.append(": ");
    c.pool.append(key);
    c.pool.append(": ");
    c.pool.append(message);
    c.pool.push('\n');
    c.findings.push(AssetMessage {lint,StrSpan {at,c.pool.len-at}});
    c.counts[lint] += 1;
}

fn report_findings(c: const AssetChecks&, count: i64, elapsed: i64) {
    for i in LINT_NAMES.len {
        for item in c.findings {
            if item.lint != i { continue; }
            let span = item.text;
            write_stderr(c.pool[span.start..span.start+span.len]);
        }
    }
    write_stderr(str("assets: ",count," files linted in ",(elapsed+500000)/1000000," ms"));
    if c.findings.len == 0 { write_stderr(", nothing to say\n"); return; }
    let order: i64[6] = [LINT_FORMAT,LINT_LOCALE,LINT_MIPS,LINT_MISSING,LINT_OVERSIZED,LINT_UNUSED];
    var first = true;
    for i in order {
        if c.counts[i] == 0 { continue; }
        write_stderr(str(if first { ": " } else { ", " },c.counts[i]," ",LINT_NAMES[i]));
        first = false;
    }
    write_stderr(str(" (",c.errors," errors); pen.json's assets.lints allows or denies them\n"));
}
