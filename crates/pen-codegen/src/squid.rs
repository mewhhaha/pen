use crate::model::*;
use serde_json::Value;
use std::collections::{BTreeSet, HashMap, HashSet};

pub(crate) fn comment(text: Option<&str>) -> Vec<String> {
    text.map(|text| wrap(text, 78).iter().map(|line| format!("// {line}")).collect()).unwrap_or_default()
}
fn count(record: &Value) -> String {
    floats(record).to_lowercase()
}
fn bound_squid(value: &Value) -> String {
    if value.is_object() {
        return format!("protocol.{}", s(&value["limit"]).to_lowercase());
    }
    value.to_string()
}
pub(crate) fn chunk(lanes: &[String], width: usize) -> Vec<String> {
    let mut result = Vec::new();
    let mut line = String::new();
    for lane in lanes {
        if !line.is_empty() && line.len() + 2 + lane.len() > width {
            result.push(line);
            line = String::new();
        }
        if !line.is_empty() {
            line.push_str(", ");
        }
        line.push_str(lane);
    }
    if !line.is_empty() {
        result.push(line);
    }
    result
}
fn encode(field: &Value, path: &str, local: &str) -> (Vec<String>, Vec<String>) {
    let xyzw = ["x", "y", "z", "w"];
    match kind(field) {
        "f32" => (vec![], vec![path.to_owned()]),
        "vector" => (
            vec![],
            array(&field["type"]["components"]).iter().map(|component| format!("{path}.{}", s(component))).collect(),
        ),
        "matrix" => {
            // A function names each local once, and several items have a `view`.
            let local = path.strip_prefix("packet.").unwrap_or(path).replace('.', "_");
            let columns: Vec<_> = xyzw.iter().map(|column| format!("{local}_{column}")).collect();
            let bindings = xyzw
                .iter()
                .zip(&columns)
                .map(|(column, local)| format!("{column}: {local}"))
                .collect::<Vec<_>>()
                .join(", ");
            (
                vec![format!("let $types.Mat4 {{ {bindings} }} = {path}")],
                columns.iter().flat_map(|column| xyzw.iter().map(move |row| format!("{column}.{row}"))).collect(),
            )
        }
        "lanes" => (vec![], xyzw.iter().map(|component| format!("{path}.{component}")).collect()),
        "count" | "reference" | "choice" | "present" => (vec![], vec![format!("U32.to_f32 ({path})")]),
        "flag" => (vec![], vec![format!("lanes.bit {path}")]),
        "optional" => {
            let mut lanes = vec![format!("{local}_count")];
            lanes.extend(xyzw.iter().map(|component| format!("{local}.{component}")));
            (
                vec![
                    format!("let ({local}_count, {local}) = case {path} of"),
                    "  $Just value => (4.0, value)".to_owned(),
                    "  $Nothing => (0.0, types.zero4)".to_owned(),
                ],
                lanes,
            )
        }
        "children" => (vec![], vec![format!("U32.to_f32 ({path}.length)")]),
        "tail" => (vec![], vec![format!("U32.to_f32 (min {path}.length {})", bound_squid(&field["max"]))]),
        _ => unreachable!(),
    }
}
fn field_path(variable: &str, laid: &Laid) -> String {
    format!("{variable}.{}", laid.name)
}
fn constants(model: &Model) -> Vec<String> {
    let mut out = vec!["// Limits.".to_owned()];
    for limit in array(&model.protocol["limits"]) {
        out.extend(comment(limit["doc"].as_str()));
        out.push(format!("const {} = {}", s(&limit["limit"]).to_lowercase(), limit["value"]));
    }
    for enumeration in array(&model.protocol["enumerations"]) {
        out.push(String::new());
        out.extend(comment(enumeration["doc"].as_str()));
        for (code, value) in array(&enumeration["values"]).iter().enumerate() {
            out.push(format!("const {}_{} = {code}", s(&enumeration["constant"]).to_lowercase(), s(value)));
        }
    }
    out.extend([
        String::new(),
        "// Sizes in lanes.".to_owned(),
        format!("const packet_magic = {}.0", model.magic),
        format!("const packet_header_floats = {}", model.header_lanes),
        "const frame_header_floats = 5".to_owned(),
        format!("const event_floats = {}", model.event_lanes()),
    ]);
    if let Some(extensions) = model.extensions() {
        out.push(format!("const extensions_marker = {}.0", n(&extensions["marker"])));
    }
    let mut seen = HashSet::new();
    for entry in &model.sections {
        let mut values = Vec::new();
        if let Some(layout) = &entry.fixed {
            values.push((count(&layout.record), layout.lanes));
        }
        if kind(&entry.section) == "variable" {
            values.push((count(&entry.section["record"]), entry.head_lanes));
        }
        if let Some(layout) = &entry.item {
            values.push((count(&layout.record), layout.lanes));
        }
        if kind(&entry.section) == "lanes"
            && let Some(constant) = entry.section["constant"].as_str()
        {
            values.push((format!("{}_floats", constant.to_lowercase()), n(&entry.section["max"])));
        }
        for (name, value) in values {
            if seen.insert(name.clone()) {
                out.push(format!("const {name} = {value}"));
            }
        }
    }
    out.extend([String::new(), "// Where each header lane and record field starts.".to_owned()]);
    for entry in &model.header {
        out.push(format!("const header_{}_lane = {}", entry.key.replace('.', "_"), entry.laid.offset));
    }
    for layout in &model.records {
        for field in &layout.fields {
            out.push(format!("const {}_{}_lane = {}", snake(s(&layout.record["name"])), field.name, field.offset));
        }
    }
    for entry in &model.sections {
        if kind(&entry.section) != "variable" {
            continue;
        }
        let name = snake(s(&entry.section["record"]["name"]));
        for field in &entry.head {
            out.push(format!("const {name}_{}_lane = {}", field.name, field.offset));
        }
        let rest = &entry.section["record"]["rest"];
        if kind(rest) == "repeat" {
            out.push(format!("const {name}_{}_lane = {}", s(&rest["name"]), entry.head_lanes - 1));
        }
    }
    out.extend([String::new(), "// Each event's tag.".to_owned()]);
    for event in model.events() {
        out.push(format!("const {}_tag = {}", snake(s(&event["name"])), event["tag"]));
    }
    out.push(String::new());
    out.extend(comment(Some(
        "The codes KeyDown and KeyUp carry for named keys; a key that types a character carries its code point, \
         a letter its capital's.",
    )));
    for (key, code) in object(&model.protocol["input"]["keys"]) {
        out.push(format!("const key_{} = {}", snake(key), code));
    }
    out
}
fn input(model: &Model) -> Vec<String> {
    let input = &model.protocol["input"];
    let input_lanes = array(&input["lanes"]);
    let mut out = comment(Some("The events the host sends, as their lanes hold them."));
    out.push("type Event is data =".to_owned());
    let wire_type = |field: &Value| -> &str {
        if field["wire"] == "f32" {
            return "F32";
        }
        "U32"
    };
    for event in model.core_events() {
        let name = s(&event["name"]);
        let fields = event_fields(event);
        if !event["value"].is_null() {
            out.push(format!("  | ${name} {}", wire_type(&event["value"])));
        } else if !fields.is_empty() {
            out.push(format!(
                "  | ${name} {{ {} }}",
                fields
                    .iter()
                    .map(|(name, field)| format!("{name}: {}", wire_type(field)))
                    .collect::<Vec<_>>()
                    .join(", ")
            ));
        } else {
            out.push(format!("  | ${name}"));
        }
    }
    out.extend([
        String::new(),
        "type Input is data = $Input { elapsed: F32, width: F32, height: F32, events: #[Event], state: &[F32] }"
            .to_owned(),
        String::new(),
    ]);
    out.extend(comment(Some(&format!("An event's lanes from `start`: its tag, then {}. The {} lane holds a whole number; lanes an event does not use are zero.", input_lanes.iter().map(s).collect::<Vec<_>>().join(", "), s(&input_lanes[0])))));
    out.push("func decode_event (values: &[F32]) => func (start: U32) =>".to_owned());
    out.push("  use lanes.require (values.has_slice start event_floats)".to_owned());
    out.push(format!(
        "  let tag = lanes.integer values[start] {}",
        model.core_events().iter().map(|event| n(&event["tag"])).max().unwrap_or(0)
    ));
    for (index, lane) in input_lanes.iter().enumerate() {
        if index == 0 {
            out.push(format!("  let {} = lanes.integer values[start + 1] lanes.max_integer", s(lane)));
        } else {
            out.push(format!("  let {} = values[start + {}]", s(lane), index + 1));
        }
    }
    out.push("  case tag of".to_owned());
    for event in model.core_events() {
        let fields = event_fields(event);
        let name = s(&event["name"]);
        out.push(format!("    {} =>", event["tag"]));
        for (index, lane) in input_lanes.iter().enumerate() {
            if let Some((_, field)) = fields.iter().find(|(_, field)| &field["lane"] == lane) {
                if !field["max"].is_null() && field["wire"] != "f32" {
                    out.push(format!("      use lanes.require ({} <= {})", s(lane), field["max"]));
                }
            } else {
                let mut zero = "0.0";
                if index == 0 {
                    zero = "0";
                }
                out.push(format!("      use lanes.require ({} == {zero})", s(lane)));
            }
        }
        let value = |field: &Value| -> String {
            if field["wire"] != "f32" && field["lane"] != input_lanes[0] {
                return format!("lanes.integer {} lanes.max_integer", s(&field["lane"]));
            }
            s(&field["lane"]).to_owned()
        };
        if !event["value"].is_null() {
            out.push(format!("      return ${name} {}", value(&event["value"])));
        } else if !fields.is_empty() {
            let fields = fields
                .iter()
                .map(|(name, field)| {
                    let lane = value(field);
                    if lane == *name {
                        return lane;
                    }
                    format!("{name}: {lane}")
                })
                .collect::<Vec<_>>()
                .join(", ");
            out.push(format!("      return ${name} {{ {fields} }}"));
        } else {
            out.push(format!("      return ${name}"));
        }
    }
    out.push(format!("    _ => @panic {}", quote(&input["messages"]["tag"])));
    out.push(String::new());
    out.extend(comment(Some("The input packet: the seconds since the last frame, the viewport's width and height, the event and state counts, the events and the state. Anything else traps.")));
    out.extend("func decode_input_into (values: &[F32]) -> (events: own #[Event]) =>\n  use lanes.require (values.length >= frame_header_floats)\n  use lanes.finite values\n  let elapsed = values[0]\n  use lanes.require (elapsed >= 0.0)\n  let width = values[1]\n  let height = values[2]\n  use lanes.require (width > 0.0)\n  use lanes.require (height > 0.0)".lines().map(str::to_owned));
    out.push(format!(
        "  let event_count = lanes.integer values[3] {}",
        s(&input["maxEvents"]["limit"]).to_lowercase()
    ));
    out.push(format!(
        "  let state_count = lanes.integer values[4] {}",
        s(&model.protocol["state"]["max"]["limit"]).to_lowercase()
    ));
    out.extend("  let state_start = frame_header_floats + event_count * event_floats\n  use lanes.require (values.length == state_start + state_count)\n  events := @storage.truncate self 0\n  events := @storage.reserve self event_count\n  for index in 0 .. event_count:\n    events := @storage.push self (decode_event values (frame_header_floats + index * event_floats))\n  return $Input {\n    state: values.view state_start (state_start + state_count),\n    elapsed, width, height,\n    events,\n  }".lines().map(str::to_owned));
    out
}

// Grow once via a fixed-size zero pad, then store four consecutive lanes per SIMD op.
fn store_lanes(out: &mut Vec<String>, values: &[String], indent: &str, padding: &str, base: &str) {
    out.push(format!("{indent}encoded := @storage.extend self {padding}"));
    for (group, lanes) in values.chunks(4).enumerate() {
        let start = group * 4;
        if lanes.len() == 4 {
            out.push(format!("{indent}encoded := @simd.store self ({base} + {start}) ({})", lanes.join(", ")));
        } else {
            for (i, value) in lanes.iter().enumerate() {
                out.push(format!("{indent}encoded[{base} + {}] := {value}", start + i));
            }
        }
    }
}

// Emit schema fields via a single extend + 4-wide SIMD stores.
fn store_fields(out: &mut Vec<String>, fields: &[Laid], row: &str, indent: &str, pad: &str, base: &str) {
    let mut all = Vec::new();
    for field in fields {
        let (locals, values) = encode(&field.field, &field_path(row, field), &field.name);
        out.extend(locals.into_iter().map(|line| format!("{indent}{line}")));
        all.extend(values);
    }
    out.push(format!("{indent}let {base} = encoded.length"));
    store_lanes(out, &all, indent, pad, base);
}

fn render_views(model: &Model) -> Vec<String> {
    let mut pad_sizes: BTreeSet<usize> = BTreeSet::new();
    for section in &model.sections {
        if kind(&section.section) == "trailing" || kind(&section.section) == "lanes" {
            continue;
        }
        if let Some(layout) = &section.fixed {
            if layout.lanes > 0 {
                pad_sizes.insert(layout.lanes);
            }
        } else {
            let name = s(&section.section["name"]);
            if name != "ui" && section.head_lanes > 0 {
                pad_sizes.insert(section.head_lanes);
            }
            if let Some(item) = &section.item {
                if item.lanes > 0 {
                    pad_sizes.insert(item.lanes);
                }
            }
        }
    }
    let mut out = vec![
        String::new(),
        "const header_padding: #[F32] = #run (Array.create protocol.packet_header_floats 0.0)".into(),
        "const ui_padding: #[F32] = #run (Array.create protocol.ui_node_floats 0.0)".into(),
    ];
    for size in &pad_sizes {
        out.push(format!("const pad_{size}: #[F32] = #run (Array.create {size} 0.0)"));
    }
    out.extend([
        "func encode_render_views (packet: types.RenderHeader) -> collections -> project -> context -> (encoded: own #[F32]) =>".into(),
        "  encoded := @storage.truncate self 0".into(),
        "  return append_render_views packet collections project context encoded".into(),
        "func append_render_views (packet: types.RenderHeader) -> collections -> project -> context -> (encoded: own #[F32]) =>".into(),
        "  return append_render_streams packet collections project context %[] %[] %[] (own encoded)".into(),
        "func append_render_streams (packet: types.RenderHeader) -> collections -> project -> context -> (extra_draws: %[d]) -> (extra_sounds: %[s]) -> (extra_voices: %[v]) -> (encoded: own #[F32]) =>".into(),
        "  let start = encoded.length".into(),
    ]);
    let streamed = |name: &str| matches!(name, "draws" | "sounds" | "voices");
    for section in &model.sections {
        if kind(&section.section) != "trailing" && section.owner.is_none() {
            let name = s(&section.section["name"]);
            out.push(format!("  let {name}_count: U32 = collections.{name}.length"));
        }
    }
    let mut header = Vec::new();
    let mut patches = HashMap::new();
    for entry in &model.header {
        let field = &entry.laid.field;
        let (locals, values) = match kind(field) {
            "magic" => (vec![], vec!["protocol.packet_magic".into()]),
            "schema" => (vec![], vec!["U32.to_f32 packet.schema".into()]),
            "size" => {
                let name = s(&field["section"]);
                let dynamic = field["of"] == "lanes" || model.section(name).owner.is_some();
                let value = if dynamic {
                    patches.insert(name, (entry.laid.offset, s(&field["of"])));
                    "0.0".into()
                } else if streamed(name) {
                    format!("U32.to_f32 ({name}_count + extra_{name}.length)")
                } else {
                    format!("U32.to_f32 {name}_count")
                };
                (vec![], vec![value])
            }
            _ => {
                let prefix = entry.group.as_ref().map_or(String::new(), |group| format!("{group}."));
                encode(field, &format!("packet.{prefix}{}", entry.laid.name), &entry.key.replace('.', "_"))
            }
        };
        out.extend(locals.into_iter().map(|line| format!("  {line}")));
        header.extend(values);
    }
    store_lanes(&mut out, &header, "  ", "header_padding", "start");
    for section in &model.sections {
        let name = s(&section.section["name"]);
        if patches.contains_key(name) {
            out.push(format!("  let {name}_start = encoded.length"));
        }
        if kind(&section.section) == "trailing" {
            let (_, owners) = model.tails.iter().find(|(tail, _)| tail == name).unwrap();
            for owner in owners {
                let section = model.section(&owner.section);
                let indent = view_rows(&mut out, section);
                let append = format!("{indent}encoded := project.append_extra context source (own self)");
                out.push(append.clone());
                if streamed(&owner.section) {
                    out.push(format!("  for source in extra_{}:", owner.section));
                    out.push(append);
                }
            }
            continue;
        }
        if kind(&section.section) == "lanes" && section.owner.is_none() {
            out.push(format!("  encoded := self.extend_view collections.{name}"));
            if let Some((offset, unit)) = patches.get(name) {
                let mut size = format!("(encoded.length - {name}_start)");
                if *unit == "count" {
                    size.push_str(&format!(" / {}", section.fixed.as_ref().unwrap().lanes));
                }
                out.push(format!("  encoded[start + {offset}] := U32.to_f32 ({size})"));
            }
            continue;
        }
        let indent = view_rows(&mut out, section);
        let row_start = out.len();
        if kind(&section.section) == "lanes" {
            out.push(format!("{indent}encoded := @storage.push self source"));
        } else if name == "draws" || name == "inset_draws" {
            let fixed = section.fixed.as_ref().unwrap();
            let pad = format!("pad_{}", fixed.lanes);
            out.push(format!("{indent}let (mesh, material) = project.draw_metadata context source"));
            let matrix = (0..16).map(|i| format!("m{i}")).collect::<Vec<_>>();
            out.push(format!("{indent}let ({}) = project.draw_transform context source", matrix.join(", ")));
            out.push(format!("{indent}let (present, p0, p1, p2, p3) = project.draw_parameters context source"));
            let mut lanes = Vec::new();
            for field in &fixed.fields {
                let values = match kind(&field.field) {
                    "reference" => vec![format!("U32.to_f32 {}", field.name)],
                    "matrix" => matrix.clone(),
                    "optional" => ["present", "p0", "p1", "p2", "p3"].map(str::to_owned).to_vec(),
                    "tail" => vec!["U32.to_f32 (project.extra_count context source)".into()],
                    _ => unreachable!(),
                };
                lanes.extend(values);
            }
            out.push(format!("{indent}let at = encoded.length"));
            store_lanes(&mut out, &lanes, indent, &pad, "at");
        } else if name == "sprites" {
            let fixed = section.fixed.as_ref().unwrap();
            let pad = format!("pad_{}", fixed.lanes);
            out.push(format!(
                "{indent}let (x, y, width, height, u0, v0, u1, v1, material) = project.sprite_rect context source"
            ));
            out.push(format!("{indent}let (c0, c1, c2, c3) = project.sprite_color context source"));
            out.push(format!("{indent}let (p0, p1, p2, p3) = project.sprite_parameters context source"));
            let mut lanes = Vec::new();
            for field in &fixed.fields {
                let values = match field.name.as_str() {
                    "x" | "y" | "width" | "height" | "u0" | "v0" | "u1" | "v1" => vec![field.name.clone()],
                    "material" => vec!["U32.to_f32 material".into()],
                    "color" => ["c0", "c1", "c2", "c3"].map(str::to_owned).to_vec(),
                    "parameters" => ["p0", "p1", "p2", "p3"].map(str::to_owned).to_vec(),
                    _ => unreachable!("unexpected sprite field {}", field.name),
                };
                lanes.extend(values);
            }
            out.push(format!("{indent}let at = encoded.length"));
            store_lanes(&mut out, &lanes, indent, &pad, "at");
        } else if name == "instances" {
            let fixed = section.fixed.as_ref().unwrap();
            let pad = format!("pad_{}", fixed.lanes);
            out.push(format!(
                "{indent}let (id_low, id_high, order, mesh, material) = project.instance_metadata context source"
            ));
            let matrix = (0..16).map(|i| format!("m{i}")).collect::<Vec<_>>();
            out.push(format!("{indent}let ({}) = project.instance_transform context source", matrix.join(", ")));
            out.push(format!("{indent}let (present, p0, p1, p2, p3) = project.instance_parameters context source"));
            let mut lanes = Vec::new();
            for field in &fixed.fields {
                let values = match kind(&field.field) {
                    "count" | "reference" => vec![format!("U32.to_f32 {}", field.name)],
                    "matrix" => matrix.clone(),
                    "optional" => ["present", "p0", "p1", "p2", "p3"].map(str::to_owned).to_vec(),
                    _ => unreachable!("unexpected instance field {}", field.name),
                };
                lanes.extend(values);
            }
            out.push(format!("{indent}let at = encoded.length"));
            store_lanes(&mut out, &lanes, indent, &pad, "at");
        } else {
            let row = singular(name);
            let nominal = section
                .fixed
                .as_ref()
                .filter(|layout| layout.fields.iter().all(|f| !matches!(kind(&f.field), "children" | "tail")));
            let annotation = nominal.map_or(String::new(), |l| format!(": types.{}", s(&l.record["name"])));
            out.push(format!("{indent}let {row}{annotation} = project.{row} context source"));
            if let Some(layout) = &section.fixed {
                let pad = format!("pad_{}", layout.lanes);
                store_fields(&mut out, &layout.fields, &row, indent, &pad, "at");
            } else {
                let rest = s(&section.section["record"]["rest"]["name"]);
                if let Some(layout) = &section.item {
                    let item_pad = format!("pad_{}", layout.lanes);
                    out.push(format!("{indent}let count: U32 = {row}.{rest}.length"));
                    let mut head_lanes = Vec::new();
                    for field in &section.head {
                        let (locals, values) = encode(&field.field, &field_path(&row, field), &field.name);
                        out.extend(locals.into_iter().map(|line| format!("{indent}{line}")));
                        head_lanes.extend(values);
                    }
                    head_lanes.push("U32.to_f32 count".into());
                    let pad = format!("pad_{}", section.head_lanes);
                    out.push(format!("{indent}let at = encoded.length"));
                    store_lanes(&mut out, &head_lanes, indent, &pad, "at");
                    out.push(format!("{indent}for item in {row}.{rest}:"));
                    store_fields(&mut out, &layout.fields, "item", &format!("{indent}  "), &item_pad, "item_at");
                } else {
                    if name == "ui" {
                        store_fields(&mut out, &section.head, &row, indent, "ui_padding", "at");
                    } else if section.head_lanes > 0 {
                        let pad = format!("pad_{}", section.head_lanes);
                        store_fields(&mut out, &section.head, &row, indent, &pad, "at");
                    }
                    if name == "ui" {
                        // Text may span several borrowed code point ranges.
                        out.push(format!("{indent}encoded := project.append_ui_text ui.{rest} (own self)"));
                    } else {
                        // Scalar tails are already wire lanes. Let Squid specialize the
                        // borrowed append without staging rows.
                        out.push(format!("{indent}encoded := self.extend_view {row}.{rest}"));
                    }
                }
            }
        }
        // Preserve the schema projection and row order for both storage types.
        if streamed(name) {
            let row = row_start..out.len();
            out.push(format!("  for source in extra_{name}:"));
            out.extend_from_within(row);
        }
        if let Some((offset, unit)) = patches.get(name) {
            let mut size = format!("(encoded.length - {name}_start)");
            if *unit == "count" {
                size.push_str(&format!(" / {}", section.fixed.as_ref().unwrap().lanes));
            }
            out.push(format!("  encoded[start + {offset}] := U32.to_f32 ({size})"));
        }
    }
    out.push("  return encoded".into());
    out.push(String::new());
    out.push("func measure_render_floats collections -> project -> context =>".into());
    out.push("  let total: U32 = protocol.packet_header_floats".into());
    for section in &model.sections {
        if kind(&section.section) != "trailing" && section.owner.is_none() {
            let name = s(&section.section["name"]);
            out.push(format!("  let {name}_count: U32 = collections.{name}.length"));
        }
    }
    for section in &model.sections {
        let name = s(&section.section["name"]);
        if kind(&section.section) == "trailing" {
            let (_, owners) = model.tails.iter().find(|(tail, _)| tail == name).unwrap();
            for owner in owners {
                let owner_section = model.section(&owner.section);
                let indent = view_rows(&mut out, owner_section);
                out.push(format!("{indent}total := self + (project.extra_count context source) * 4"));
            }
            continue;
        }
        if kind(&section.section) == "lanes" {
            out.push(format!("  total := self + {name}_count"));
        } else if let Some(layout) = &section.fixed {
            if let Some((owners, children)) = &section.owner {
                out.push(format!("  for parent in 0 .. {owners}_count:"));
                out.push(format!(
                    "    let children = project.{}_{} context collections.{owners}[parent]",
                    singular(owners),
                    children
                ));
                out.push(format!("    total := self + children.length * {}", layout.lanes));
            } else {
                out.push(format!("  total := self + {name}_count * {}", layout.lanes));
            }
        } else {
            let indent = view_rows(&mut out, section);
            let row = singular(name);
            let rest = s(&section.section["record"]["rest"]["name"]);
            out.push(format!("{indent}let {row} = project.{row} context source"));
            out.push(format!("{indent}let count: U32 = {row}.{rest}.length"));
            if let Some(item) = &section.item {
                out.push(format!("{indent}total := self + {} + count * {}", section.head_lanes, item.lanes));
            } else {
                out.push(format!("{indent}total := self + {} + count", section.head_lanes));
            }
        }
    }
    out.push("  return total".into());
    out
}

fn view_rows(out: &mut Vec<String>, section: &Section) -> &'static str {
    if let Some((owners, children)) = &section.owner {
        out.push(format!("  for parent in 0 .. {owners}_count:"));
        out.push(format!(
            "    let children = project.{}_{} context collections.{owners}[parent]",
            singular(owners),
            children
        ));
        out.push("    for source in children:".into());
        "      "
    } else {
        let name = s(&section.section["name"]);
        if indexed_projection(name) {
            out.push(format!("  for source in 0 .. {name}_count:"));
        } else {
            out.push(format!("  for i in 0 .. {name}_count:"));
            out.push(format!("    let source = collections.{name}[i]"));
        }
        "    "
    }
}

// Small games keep flat mesh and sound pools without owning nested wire records.
// This encoder shares the schema's header and record layouts with the full view path.
fn render_meshes(model: &Model) -> Vec<String> {
    let draws = model.section("draws").fixed.as_ref().unwrap();
    let sounds = model.section("sounds").fixed.as_ref().unwrap();
    let mut out = vec![
        String::new(),
        "// Flat mesh draws (no parameters/extras) and sounds, into the packet it is given and returns.".to_owned(),
        "type MeshDraw = { mesh: U32, material: U32, transform: types.Mat4 }".to_owned(),
        "func encode_mesh_frame (packet: types.RenderHeader) -> (draws: &[MeshDraw]) -> (sounds: &[types.Sound]) -> (encoded: own #[F32]) =>".to_owned(),
        "  encoded := @storage.truncate self 0".to_owned(),
        format!(
            "  encoded := @storage.reserve self (protocol.packet_header_floats + draws.length * {} + sounds.length * {})",
            draws.lanes, sounds.lanes
        ),
        "  let start = encoded.length".to_owned(),
    ];
    let mut header = Vec::new();
    for entry in &model.header {
        let field = &entry.laid;
        let values = match kind(&field.field) {
            "magic" => vec!["protocol.packet_magic".to_owned()],
            "schema" => vec!["U32.to_f32 packet.schema".to_owned()],
            "size" => vec![match (s(&field.field["section"]), s(&field.field["of"])) {
                ("draws", "count") => "U32.to_f32 draws.length".to_owned(),
                ("sounds", "count") => "U32.to_f32 sounds.length".to_owned(),
                _ => "0.0".to_owned(),
            }],
            _ => {
                let prefix = entry.group.as_ref().map_or(String::new(), |group| format!("{group}."));
                let (locals, values) =
                    encode(&field.field, &format!("packet.{prefix}{}", field.name), &entry.key.replace('.', "_"));
                out.extend(locals.iter().map(|line| format!("  {line}")));
                values
            }
        };
        header.extend(values);
    }
    store_lanes(&mut out, &header, "  ", "header_padding", "start");
    let draw_pad = format!("pad_{}", draws.lanes);
    let sound_pad = format!("pad_{}", sounds.lanes);
    out.push("  for draw in draws:".to_owned());
    let mut mesh_lanes = vec!["0.0".to_owned(); draws.lanes];
    for field in draws.fields.iter().filter(|field| !matches!(kind(&field.field), "optional" | "tail")) {
        let (locals, values) = encode(&field.field, &field_path("draw", field), &field.name);
        out.extend(locals.into_iter().map(|line| format!("    {line}")));
        for (i, value) in values.into_iter().enumerate() {
            mesh_lanes[field.offset + i] = value;
        }
    }
    out.push("    let at = encoded.length".to_owned());
    store_lanes(&mut out, &mesh_lanes, "    ", &draw_pad, "at");
    out.push("  for sound in sounds:".to_owned());
    store_fields(&mut out, &sounds.fields, "sound", "    ", &sound_pad, "at");
    out.push("  return encoded".to_owned());
    out
}

fn render(model: &Model) -> Vec<String> {
    let mut out = render_views(model);
    out.extend(render_meshes(model));
    out
}
fn field_type(model: &Model, field: &Value) -> String {
    match kind(field) {
        "f32" => "F32".to_owned(),
        "count" | "reference" | "choice" | "present" | "schema" => "U32".to_owned(),
        "flag" => "Bool".to_owned(),
        "vector" => s(&field["type"]["name"]).to_owned(),
        "matrix" => "Mat4".to_owned(),
        "lanes" => "Vec4".to_owned(),
        "optional" => "Maybe Vec4".to_owned(),
        "tail" => "&[Vec4]".to_owned(),
        "children" => format!("&[{}]", s(&model.section(s(&field["section"])).section["record"]["name"])),
        _ => unreachable!(),
    }
}

fn structure(out: &mut Vec<String>, name: &str, fields: Vec<String>) {
    out.push(String::new());
    out.push(format!("type {name} is data = ${name} {{"));
    out.extend(fields.into_iter().map(|field| format!("  {field},")));
    out.push("}".to_owned());
}

fn member(model: &Model, laid: &Laid) -> String {
    format!("{}: {}", laid.name, field_type(model, &laid.field))
}

fn types(model: &Model) -> Vec<String> {
    let mut out = vec![
        "// Wire records. Mat4 stores four columns; vectors follow schema lane order.".to_owned(),
        "type Vec4 is data = $Vec4 { x: F32, y: F32, z: F32, w: F32 }".to_owned(),
        "type Mat4 is data = $Mat4 { x: Vec4, y: Vec4, z: Vec4, w: Vec4 }".to_owned(),
        "const zero4 = $Vec4 { x: 0.0, y: 0.0, z: 0.0, w: 0.0 }".to_owned(),
    ];
    for vector in array(&model.protocol["vectors"]) {
        structure(
            &mut out,
            s(&vector["name"]),
            array(&vector["components"]).iter().map(|component| format!("{}: F32", s(component))).collect(),
        );
    }
    for layout in &model.records {
        structure(&mut out, s(&layout.record["name"]), layout.fields.iter().map(|laid| member(model, laid)).collect());
    }
    for entry in &model.sections {
        if kind(&entry.section) != "variable" {
            continue;
        }
        let record = &entry.section["record"];
        let rest = &record["rest"];
        let mut fields: Vec<_> = entry.head.iter().map(|laid| member(model, laid)).collect();
        let mut ty = "F32";
        if kind(rest) == "repeat" {
            ty = s(&rest["record"]["name"]);
        }
        fields.push(format!("{}: &[{ty}]", s(&rest["name"])));
        structure(&mut out, s(&record["name"]), fields);
    }
    for (group, value) in object(&model.protocol["render"]["groups"]) {
        structure(
            &mut out,
            s(&value["type"]),
            model
                .header
                .iter()
                .filter(|entry| entry.group.as_ref() == Some(group))
                .map(|entry| member(model, &entry.laid))
                .collect(),
        );
    }
    let mut fields = Vec::new();
    let mut groups = HashSet::new();
    for entry in &model.header {
        if matches!(kind(&entry.laid.field), "magic" | "size") {
            continue;
        }
        if let Some(group) = &entry.group {
            if groups.insert(group) {
                fields.push(format!("{group}: {}", s(&model.protocol["render"]["groups"][group]["type"])));
            }
        } else {
            fields.push(member(model, &entry.laid));
        }
    }
    // Structural, fixed header shared by the borrowed source encoder and
    // adapters. No section collections or owners enter this alias.
    out.push(String::new());
    out.push("type RenderHeader = {".to_owned());
    out.extend(fields.iter().map(|field| format!("  {field},")));
    out.push("}".to_owned());

    out
}

const NUMERIC: &str = r#"import * as array from "std/array"

const max_integer = 16777215

func require (condition: Bool) =>
  if condition:
    return ()
  return @panic "invalid Pen numeric packet"

func finite values => require (array.all is_finite values)

func integer (value: F32) => func (maximum: U32) =>
  let number = F32.to_u32 value
  use require (value == U32.to_f32 number)
  use require (number <= maximum)
  return number

func bit (value: Bool) =>
  if value:
    return 1.0
  return 0.0"#;

pub const TEST_ONLY: [&str; 2] = ["protocol_canonical.sq", "protocol_views_test.sq"];

pub fn emit(model: &Model, header: &str) -> Vec<(&'static str, String)> {
    let top: Vec<_> = header.lines().map(|line| format!("// {line}")).collect();
    let mut protocol = top.clone();
    protocol.extend(
        r#"//
// Packet limits, offsets and input decoding.
import * as array from "std/array"
import * as lanes from "./lanes"
"#
        .split('\n')
        .map(str::to_owned),
    );
    protocol.extend(constants(model));
    protocol.push(String::new());
    protocol.extend(input(model));
    protocol.push(String::new());
    let mut render_source = top.clone();
    render_source.extend(
        r#"//
// Encode Pen wire records without application dependencies.
import * as lanes from "./lanes"
import * as protocol from "./protocol"
import * as types from "./types""#
            .lines()
            .map(str::to_owned),
    );
    render_source.extend(render(model));
    render_source.push(String::new());
    let mut wire_types = top.clone();
    wire_types.extend(types(model));
    wire_types.push(String::new());
    let program = crate::program::program(&top);
    let frame = crate::program::frame(model, &top);
    let check = crate::program::check(&top);
    let testing = crate::program::testing(&top);
    let mut numeric = top;
    numeric.extend(NUMERIC.lines().map(str::to_owned));
    numeric.push(String::new());
    vec![
        ("protocol.sq", protocol.join("\n")),
        ("protocol_render.sq", render_source.join("\n")),
        ("types.sq", wire_types.join("\n")),
        ("lanes.sq", numeric.join("\n")),
        ("program.sq", program),
        ("frame.sq", frame),
        ("check.sq", check),
        ("test.sq", testing),
    ]
}

/// All game bindings plus Pen's internal round-trip test harnesses (`protocol_canonical.sq`
/// and `protocol_views_test.sq`), which stay out of game checkouts.
pub fn emit_with_tests(model: &Model, header: &str) -> Vec<(&'static str, String)> {
    let top: Vec<_> = header.lines().map(|line| format!("// {line}")).collect();
    let mut out = emit(model, header);
    out.push(("protocol_canonical.sq", crate::canonical::squid(model, &top)));
    out.push(("protocol_views_test.sq", crate::bridge::emit(model, &top)));
    out
}
