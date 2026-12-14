// The glyph renderer consumes visual-order code points. Keep the logical
// string as a second, NUL-separated run for speech when the two differ.
import std;
import protocol;
import unicode_data;

fn bidi_class(cp: i64) -> i64 {
    var lo: i64 = 0;
    var hi = BIDI_RANGES.len;
    while lo+1 < hi {
        let mid = (lo+hi)/2;
        if (BIDI_RANGES[mid] >> 5) <= cp { lo = mid; }
        else { hi = mid; }
    }
    return BIDI_RANGES[lo] & 31;
}

fn bidi_hidden(cp: i64, kind: i64) -> bool {
    return cp == 0x200e || cp == 0x200f || cp == 0x61c || kind == BC_BN || kind >= BC_LRE;
}

fn mirror(cp: i64) -> i64 {
    if cp == '(' || cp == 0x2039 { return cp+1; }
    if cp == ')' || cp == 0x203a { return cp-1; }
    if cp == '[' || cp == '{' || cp == '<' { return cp+2; }
    if cp == ']' || cp == '}' || cp == '>' { return cp-2; }
    if cp == 0xab { return 0xbb; }
    if cp == 0xbb { return 0xab; }
    return cp;
}

// Bit 0 joins the preceding letter, bit 1 the following letter. Marks
// between letters are transparent. Isolates and ZWNJ block joins.
fn joins(cp: i64) -> i64 {
    if cp == 0x200c || (cp >= 0x2066 && cp <= 0x2069) { return 0; }
    if cp == 0x200d || cp == 0x640 || cp == 0x620 || cp == 0x626 || cp == 0x628 ||
       (cp >= 0x62a && cp <= 0x62e) || (cp >= 0x633 && cp <= 0x647) ||
       cp == 0x649 || cp == 0x64a || cp == 0x66e || cp == 0x66f ||
       (cp >= 0x678 && cp <= 0x687) || (cp >= 0x69a && cp <= 0x6bf) ||
       cp == 0x6c1 || cp == 0x6c2 || cp == 0x6cc || cp == 0x6ce || cp == 0x6d0 || cp == 0x6d1 ||
       (cp >= 0x6fa && cp <= 0x6fc) || cp == 0x6ff || (cp >= 0x750 && cp <= 0x758) ||
       (cp >= 0x75c && cp <= 0x76a) || (cp >= 0x76d && cp <= 0x770) || cp == 0x772 ||
       (cp >= 0x775 && cp <= 0x777) || (cp >= 0x77a && cp <= 0x77f) { return 3; }
    if (cp >= 0x622 && cp <= 0x625) || cp == 0x627 || cp == 0x629 ||
       (cp >= 0x62f && cp <= 0x632) || cp == 0x648 || (cp >= 0x671 && cp <= 0x673) ||
       (cp >= 0x675 && cp <= 0x677) || (cp >= 0x688 && cp <= 0x699) || cp == 0x6c0 ||
       (cp >= 0x6c3 && cp <= 0x6cb) || cp == 0x6cd || cp == 0x6cf || cp == 0x6d2 ||
       cp == 0x6d3 || cp == 0x6d5 || cp == 0x6ee || cp == 0x6ef ||
       (cp >= 0x759 && cp <= 0x75b) || cp == 0x76b || cp == 0x76c || cp == 0x771 ||
       cp == 0x773 || cp == 0x774 || cp == 0x778 || cp == 0x779 { return 1; }
    let kind = bidi_class(cp);
    return if kind == BC_NSM || bidi_hidden(cp,kind) { -1 } else { 0 };
}

fn presentation(cp: i64, position: i64) -> i64 {
    if cp < 0x600 || cp >= 0x700 { return cp; }
    var low: i64 = 0;
    var high = ARABIC_FORMS.len/5;
    while low < high {
        let m = (low+high)/2;
        let base = ARABIC_FORMS[m*5];
        if cp == base {
            let code = ARABIC_FORMS[m*5+1+position];
            return if code == 0 { cp } else { code };
        }
        if cp < base { high = m; } else { low = m+1; }
    }
    return cp;
}

fn shape(line: const f32[:], out: i64[>..]&) {
    var before: i64 = 0;
    var i: i64 = 0;
    while i < line.len {
        let cp = line[i] as i64;
        let join = joins(cp);
        if join < 0 { out.push(cp); i += 1; continue; }
        var pos: i64 = if (before & 2) != 0 { join & 1 } else { 0 };
        var next = i+1;
        if join == 3 {
            while next < line.len && joins(line[next] as i64) < 0 { next += 1; }
            if next < line.len {
                let after = line[next] as i64;
                if cp == 0x644 && (after == 0x622 || after == 0x623 || after == 0x625 || after == 0x627) {
                    let lig = if after == 0x622 { 0xfef5 } else if after == 0x623 { 0xfef7 }
                              else if after == 0x625 { 0xfef9 } else { 0xfefb };
                    out.push(lig+pos);
                    for mark in line[i+1..next] { out.push(mark as i64); }
                    i = next+1;
                    before = 1;
                    continue;
                }
                if joins(after) > 0 { pos += 2; }
            }
        }
        out.push(presentation(cp,pos));
        before = join;
        i += 1;
    }
}

struct Glyph {
    cp: i64,
    kind: i64,
    level: i64,
    original: i64,
}

fn strong(kind: i64) -> i64 {
    if kind == BC_EN || kind == BC_AN || kind == BC_AL { return BC_R; }
    if kind == BC_L || kind == BC_R { return kind; }
    return BC_ON;
}

// A positive identifier opens a bracket, its negative closes one.
// Pairing (BD16) is independent of the glyph drawer's mirror set.
fn bracket_id(cp: i64) -> i64 {
    if cp < 40 || cp > 0xff63 { return 0; }
    var lo: i64 = 0;
    var hi = BIDI_BRACKETS.len/2;
    while lo < hi {
        let mid = (lo+hi)/2;
        let key = BIDI_BRACKETS[2*mid];
        if cp < key { hi = mid; }
        else if cp > key { lo = mid+1; }
        else { return BIDI_BRACKETS[2*mid+1]; }
    }
    return 0;
}

// Pen's unicode-bidi 0.3.18 scans backwards in the current level run,
// then visits earlier runs from their first character in reverse run order.
fn bracket_context(chars: const Glyph[:], offsets: const i64[:], start: i64, sos: i64) -> i64 {
    var pos = start;
    while pos > 0 && offsets[pos-1]+1 == offsets[pos] {
        pos -= 1;
        let k = strong(chars[pos].kind);
        if k != BC_ON { return k; }
    }
    while pos > 0 {
        let end = pos;
        pos -= 1;
        while pos > 0 && offsets[pos-1]+1 == offsets[pos] { pos -= 1; }
        for g in chars[pos..end] {
            let k = strong(g.kind);
            if k != BC_ON { return k; }
        }
    }
    return sos;
}

fn set_bracket(chars: Glyph[:], at: i64, kind: i64) {
    chars[at].kind = kind;
    var i = at+1;
    while i < chars.len && chars[i].original == BC_NSM {
        chars[i].kind = kind;
        i += 1;
    }
}

fn resolve_brackets(chars: Glyph[:], offsets: const i64[:], dir: i64, sos: i64) {
    // Identify all pairs before applying N0 in opening order. A resolved
    // outer bracket may supply the strong context of a nested pair.
    var openings: i64[>..] = [];
    var closing: i64[>..] = [];
    for j in chars.len {
        if chars[j].kind != BC_ON { continue; }
        let id = bracket_id(chars[j].cp);
        if id > 0 {
            if openings.len == 63 { break; }
            openings.push(j);
        } else if id < 0 {
            var index = openings.len;
            while index > 0 {
                index -= 1;
                let start = openings[index];
                if bracket_id(chars[start].cp) != -id { continue; }
                openings.resize(index,0);
                if closing.len == 0 { closing.resize(chars.len,-1); }
                closing[start] = j;
                break;
            }
        }
    }
    for end,start in closing {
        if end < 0 { continue; }
        var inside = BC_ON;
        for g in chars[start+1..end] {
            let k = strong(g.kind);
            if k != BC_ON { inside = k; }
            if inside == dir { break; }
        }
        if inside == BC_ON { continue; }
        if inside != dir { inside = bracket_context(chars,offsets,start,sos); }
        set_bracket(chars,start,inside);
        set_bracket(chars,end,inside);
    }
}

// Resolve a sequence at one embedding level. L and R have values 0 and 1.
fn resolve_run(chars: Glyph[:], offsets: const i64[:], sos: i64, eos: i64) {
    let dir = chars[0].level%2;
    var prev = sos;
    var last = sos;
    // W1-W3. Marks inherit their base and Arabic context turns EN into AN.
    for i in chars.len {
        var k = chars[i].kind;
        if k == BC_NSM { k = prev; }
        if k == BC_EN && last == BC_AL { k = BC_AN; }
        if k == BC_L || k == BC_R || k == BC_AL { last = k; }
        prev = k;
        chars[i].kind = if k == BC_AL { BC_R } else { k };
    }
    // W4 uses the original neighbours, before W5 promotes currency
    // symbols next to a European number to digits.
    prev = sos;
    for j in chars.len {
        let k = chars[j].kind;
        if k == BC_ES || k == BC_CS {
            let numeric = prev == BC_EN || (prev == BC_AN && k == BC_CS);
            let same = j+1 < chars.len && chars[j+1].kind == prev;
            chars[j].kind = if numeric && same { prev } else { BC_ON };
        }
        prev = k;
    }
    // W5-W7. Currency, remaining weak types and European numbers.
    var i: i64 = 0;
    while i < chars.len {
        let k = chars[i].kind;
        let left = if i == 0 { sos } else { chars[i-1].kind };
        if k == BC_ET {
            var end = i+1;
            while end < chars.len && chars[end].kind == BC_ET { end += 1; }
            let numeric = left == BC_EN || (end < chars.len && chars[end].kind == BC_EN);
            while i < end { chars[i].kind = if numeric { BC_EN } else { BC_ON }; i += 1; }
            continue;
        }
        i += 1;
    }
    last = sos;
    for j in chars.len {
        let k = chars[j].kind;
        if k == BC_L || k == BC_R { last = k; }
        if k == BC_EN && last == BC_L { chars[j].kind = BC_L; }
    }
    resolve_brackets(chars,offsets,dir,sos);
    // N1-N2 and I1-I2. Resolve neutral spans before raising implicit levels.
    i = 0;
    last = sos;
    while i < chars.len {
        let k = strong(chars[i].kind);
        if k != BC_ON { last = k; i += 1; continue; }
        var end = i+1;
        while end < chars.len && strong(chars[end].kind) == BC_ON { end += 1; }
        let next = if end == chars.len { eos } else { strong(chars[end].kind) };
        while i < end { chars[i].kind = if last == next { last } else { dir }; i += 1; }
    }
    for j in chars.len {
        let k = chars[j].kind;
        if dir == BC_R {
            if k != BC_R { chars[j].level += 1; }
        } else if k != BC_L {
            chars[j].level += if k == BC_R { 1 } else { 2 };
        }
    }
}

// P2-P3 and X5c. Keep the scope of each first strong character on a
// stack so nested or unterminated isolates still take one scan.
fn paragraph_direction(line: const i64[:], directions: i64[>..]&) -> i64 {
    var scope: i64[>..] = [];
    var base = BC_ON;
    for cp,i in line {
        let k = bidi_class(cp);
        if k == BC_LRI || k == BC_RLI || k == BC_FSI {
            if k == BC_FSI && directions.len == 0 { directions.resize(line.len,BC_ON); }
            scope.push(if k == BC_FSI { i } else { -1 });
        } else if k == BC_PDI {
            if scope.len > 0 { scope.pop(); }
        } else if k == BC_L || k == BC_R || k == BC_AL {
            let dir = if k == BC_L { BC_L } else { BC_R };
            if scope.len == 0 {
                if base == BC_ON { base = dir; }
            } else {
                let at = scope[scope.len-1];
                if at >= 0 && directions[at] == BC_ON { directions[at] = dir; }
            }
        }
    }
    return if base == BC_R { BC_R } else { BC_L };
}

struct Embedding { level: i64, force: i64, opening: i64 }

// A directional isolate acts as a neutral object in its outer sequence.
// Continue at the matching PDI so the isolated text cannot influence the
// direction of digits and punctuation that follow it.
fn resolve_sequences(chars: Glyph[:], base: i64, matching: const i64[:]) {
    var implicit: i64[>..] = [];
    implicit.resize(chars.len,-1);
    var sequence: Glyph[>..] = [];
    var offsets: i64[>..] = [];
    for start in chars.len {
        if implicit[start] >= 0 { continue; }
        sequence.clear();
        offsets.clear();
        let level = chars[start].level;
        let prev = if start == 0 { base } else { chars[start-1].level };
        var end = start;
        while end < chars.len && chars[end].level == level {
            offsets.push(end);
            sequence.push(chars[end]);
            if matching[end] >= 0 { end = matching[end]; }
            else { end += 1; }
        }
        // X10. An unmatched isolate ends its outer sequence even when
        // text at a different embedding level follows the initiator.
        let tail = sequence[sequence.len-1].original;
        let open = tail == BC_LRI || tail == BC_RLI || tail == BC_FSI;
        let next = if !open && end < chars.len { chars[end].level } else { base };
        resolve_run(sequence,offsets,max(level,prev)%2,max(level,next)%2);
        for at,i in offsets { implicit[at] = sequence[i].level; }
    }
    for result,i in implicit { chars[i].level = result; }
}

fn visual_paragraph(shaped: const i64[:], out: f32[>..]&) -> bool {
    var directions: i64[>..] = [];
    let base = paragraph_direction(shaped,directions);
    var levels: Embedding[>..] = [];
    levels.push(Embedding { base,BC_ON,-1 });
    var chars: Glyph[>..] = [];
    var matching: i64[>..] = [];
    matching.resize(shaped.len,-1);
    var isolate_overflow: i64 = 0;
    var embedding_overflow: i64 = 0;
    var valid_isolates: i64 = 0;
    for cp,i in shaped {
        let k = bidi_class(cp);
        let top = levels[levels.len-1];
        if k == BC_BN { continue; }
        if k == BC_PDF {
            if isolate_overflow > 0 { continue; }
            if embedding_overflow > 0 { embedding_overflow -= 1; }
            else if top.opening < 0 && levels.len > 1 { levels.pop(); }
            continue;
        }
        if k == BC_PDI {
            if isolate_overflow > 0 { isolate_overflow -= 1; }
            else if valid_isolates > 0 {
                embedding_overflow = 0;
                valid_isolates -= 1;
                while levels[levels.len-1].opening < 0 { levels.pop(); }
                matching[levels[levels.len-1].opening] = chars.len;
                levels.pop();
            }
            let outer = levels[levels.len-1];
            chars.push(Glyph { cp,outer.force,outer.level,k });
            continue;
        }
        if k >= BC_LRE {
            let rtl = k == BC_RLE || k == BC_RLO || k == BC_RLI ||
                      (k == BC_FSI && directions[i] == BC_R);
            let level = top.level+1+(if (top.level%2 == 1) == rtl { 1 } else { 0 });
            let force = if k == BC_LRO { BC_L } else if k == BC_RLO { BC_R } else { BC_ON };
            let opening = if k >= BC_LRI { chars.len } else { -1 };
            if opening >= 0 { chars.push(Glyph { cp,top.force,top.level,k }); }
            // X2-X8. Only a matching exit can end an overflow. Never
            // pop a valid embedding for a control ignored at level 125.
            if level <= 125 && isolate_overflow == 0 && embedding_overflow == 0 {
                levels.push(Embedding { level,force,opening });
                if opening >= 0 { valid_isolates += 1; }
            } else if opening >= 0 { isolate_overflow += 1; }
            else if isolate_overflow == 0 { embedding_overflow += 1; }
            continue;
        }
        if k == BC_B { chars.push(Glyph { cp,k,base,k }); }
        else { chars.push(Glyph { cp,if top.force == BC_ON { k } else { top.force },top.level,k }); }
    }
    resolve_sequences(chars,base,matching);
    // Retain X9 controls as invisible cluster boundaries for L3. They
    // take the previous level before L1 resets trailing formatting.
    if chars.len != shaped.len {
        var count = chars.len;
        chars.resize(shaped.len,Glyph { 0,BC_BN,base,BC_BN });
        for offset in shaped.len {
            let j = shaped.len-1-offset;
            let k = bidi_class(shaped[j]);
            if k == BC_BN || (k >= BC_LRE && k <= BC_PDF) {
                let level = if count == 0 { base } else { chars[count-1].level };
                chars[j] = Glyph { shaped[j],BC_BN,level,BC_BN };
            } else {
                count -= 1;
                chars[j] = chars[count];
            }
        }
    }
    // L1. Reset separators and their preceding whitespace, including
    // isolate formatting, to the paragraph level before reversing runs.
    var reset = true;
    for offset in chars.len {
        let j = chars.len-1-offset;
        let k = chars[j].original;
        if k == BC_B || k == BC_S { reset = true; }
        else if k != BC_WS && k != BC_BN && k < BC_LRI { reset = false; }
        if reset { chars[j].level = base; }
    }
    var highest = base;
    for g in chars { highest = max(highest,g.level); }
    while highest > 0 {
        var i: i64 = 0;
        while i < chars.len {
            if chars[i].level < highest { i += 1; continue; }
            let at = i;
            while i < chars.len && chars[i].level >= highest { i += 1; }
            reverse(chars[at..i]);
        }
        highest -= 1;
    }
    // Restore combining marks after their base in reversed runs.
    var i: i64 = 0;
    while i < chars.len {
        if chars[i].level%2 == 0 {
            if !bidi_hidden(chars[i].cp,chars[i].original) { out.push(chars[i].cp as f32); }
            i += 1;
            continue;
        }
        let at = i;
        let level = chars[at].level;
        while i < chars.len && chars[i].level == level && chars[i].original == BC_NSM { i += 1; }
        var mark = i;
        if i < chars.len && chars[i].level == level {
            if !bidi_hidden(chars[i].cp,chars[i].original) { out.push(mirror(chars[i].cp) as f32); }
            i += 1;
        }
        while mark > at { mark -= 1; out.push(chars[mark].cp as f32); }
    }
    return base == BC_R;
}

fn visual_line(line: const f32[:], out: f32[>..]&) -> bool {
    var shaped: i64[>..] = [];
    shape(line,shaped);
    var start: i64 = 0;
    var rtl = false;
    for cp,i in shaped {
        if i+1 < shaped.len && bidi_class(cp) != BC_B { continue; }
        let right = visual_paragraph(shaped[start..i+1],out);
        if start == 0 { rtl = right; }
        start = i+1;
    }
    return rtl;
}

fn locale_display(text: const u8[:], out: f32[>..]&) -> bool {
    var spoken: f32[>..] = [];
    utf8_to_codepoints(text,spoken);
    var mixed = false;
    for cp in spoken {
        let k = bidi_class(cp as i64);
        if k == BC_R || k == BC_AL || k == BC_AN || k == BC_RLE || k == BC_RLO || k == BC_RLI {
            mixed = true;
            break;
        }
    }
    if !mixed { out.append(spoken); return false; }
    var first_rtl = false;
    var start: i64 = 0;
    for i in spoken.len+1 {
        if i < spoken.len && spoken[i] != 10.0 { continue; }
        if start > 0 { out.push(10.0); }
        let rtl = visual_line(spoken[start..i],out);
        if start == 0 { first_rtl = rtl; }
        start = i+1;
    }
    if out[..] != spoken[..] { out.push(0.0); out.append(spoken); }
    return first_rtl;
}
