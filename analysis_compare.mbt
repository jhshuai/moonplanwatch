///|
fn relation_evidence(
  capture : Capture,
  report : Json,
) -> Map[String, Array[Json]] {
  let by_path : Map[String, Json] = Map([])
  if report is { "nodes": Array(nodes), .. } {
    for node in nodes {
      if node is { "path": String(path), .. } {
        by_path[path] = node
      }
    }
  }
  let groups : Map[String, Array[Json]] = Map([])
  for node in capture.nodes {
    if node.info.relation is Some(relation) &&
      by_path.get(node.info.path) is Some(evidence) {
      let id = relation_key(relation)
      match groups.get(id) {
        Some(entries) => entries.push(evidence)
        None => groups[id] = [evidence]
      }
    }
  }
  groups
}

///|
fn interval_change(before : Json, after : Json) -> String {
  guard before
    is {
      "status": String("consistent" | "underestimated" | "overestimated"),
      "actual_rows_per_loop_bounds": [Number(b_min, ..), Number(b_max, ..)],
      ..
    } &&
    after
    is {
      "status": String("consistent" | "underestimated" | "overestimated"),
      "actual_rows_per_loop_bounds": [Number(a_min, ..), Number(a_max, ..)],
      ..
    } else {
    return "unavailable"
  }
  if a_min > b_max {
    "increased"
  } else if a_max < b_min {
    "decreased"
  } else {
    "overlaps"
  }
}

///|
/// Align relation evidence by exact schema, relation name and alias. Only a
/// unique occurrence in each compatible capture can support a comparison.
pub fn compare_cardinality(
  baseline : Capture,
  current : Capture,
) -> Json raise InputError {
  let before = analyze_cardinality(baseline)
  let after = analyze_cardinality(current)
  let compatible = baseline.context == current.context
  let mut incomplete = !compatible ||
    before is { "exit_code": Number(3, ..), .. } ||
    after is { "exit_code": Number(3, ..), .. }
  let matches : Array[Json] = []
  if compatible {
    let left = relation_evidence(baseline, before)
    let right = relation_evidence(current, after)
    let keys = left.keys().collect()
    for key in right.keys() {
      if !left.contains(key) {
        keys.push(key)
      }
    }
    keys.sort()
    for key in keys {
      let old = left.get(key).unwrap_or([])
      let new = right.get(key).unwrap_or([])
      let (alignment, change) = match (old, new) {
        ([a], [b]) => ("matched", interval_change(a, b))
        _ if old.length() > 1 || new.length() > 1 =>
          ("ambiguous", "unavailable")
        _ => ("unmatched", "unavailable")
      }
      incomplete = incomplete || change == "unavailable"
      matches.push(
        Json::object({
          "selector": strict_json(key),
          "alignment": Json::string(alignment),
          "observed_rows_per_loop_change": Json::string(change),
          "baseline_nodes": Json::array(old),
          "current_nodes": Json::array(new),
        }),
      )
    }
  }
  Json::object({
    "schema": Json::number(1),
    "mode": Json::string("cardinality_comparison"),
    "exit_code": Json::number(if incomplete { 3 } else { 0 }),
    "compatible_context": Json::boolean(compatible),
    "relations": Json::array(matches),
    "baseline": before,
    "current": after,
  })
}
