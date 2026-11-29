///|
priv struct RowEvidence {
  estimated : Double?
  actual : Double?
  loops : Double?
}

///|
priv struct JoinInput {
  path : String
  fields : Map[String, Json]
  rows : RowEvidence
}

///|
priv struct Discrepancy {
  path : String
  direction : String
  row_gap : Double
}

///|
fn bounded_rows(value : Json?, integral~ : Bool) -> Double? {
  guard value is Some(Number(n, repr~)) && n >= 0.0 && n <= 281474976710656.0 else {
    return None
  }
  // Validate the literal before relying on the parsed Double. A tiny negative
  // value or fractional loop count can otherwise round to an accepted integer.
  guard repr is Some(raw) else { return None }
  let parts = raw.split(".").collect()
  match parts {
    [whole] if !whole.is_empty() && whole.iter().all(c => c is ('0'..<='9')) =>
      Some(n)
    [whole, fraction] if !integral &&
      !whole.is_empty() &&
      whole.iter().all(c => c is ('0'..<='9')) &&
      fraction.length() == 2 &&
      fraction.iter().all(c => c is ('0'..<='9')) => Some(n)
    _ => None
  }
}

///|
fn row_evidence(fields : Map[String, Json]) -> RowEvidence {
  {
    estimated: bounded_rows(fields.get("Plan Rows"), integral=true),
    actual: bounded_rows(fields.get("Actual Rows"), integral=false),
    loops: bounded_rows(fields.get("Actual Loops"), integral=true),
  }
}

///|
/// Analyze observed row counts per execution and locate the deepest confirmed
/// discrepancies. InputError concerns capture decoding, not missing metrics.
pub fn analyze_cardinality(capture : Capture) -> Json raise InputError {
  let findings : Array[Json] = []
  let nested_loops : Array[Json] = []
  let candidates : Array[Discrepancy] = []
  let mut incomplete = !capture.limitations.is_empty()
  if !incomplete {
    guard strict_json(capture.source) is Array([{ "Plan": plan, .. }]) else {
      raise invalid("MissingPlan", "/0/Plan", "capture requires a plan")
    }
    let (_, partial, _) = analyze_node(
      plan, "/0/Plan", false, findings, nested_loops, candidates,
    )
    incomplete = partial
  }
  candidates.sort_by((a, b) => {
    if a.row_gap > b.row_gap {
      -1
    } else if a.row_gap < b.row_gap {
      1
    } else {
      a.path.compare(b.path)
    }
  })
  let priorities : Array[Json] = []
  for i, item in candidates {
    if i >= 10 {
      break
    }
    priorities.push(
      Json::object({
        "path": Json::string(item.path),
        "direction": Json::string(item.direction),
        "row_gap_at_observed_loops_lower_bound": Json::number(item.row_gap),
      }),
    )
  }
  Json::object({
    "schema": Json::number(1),
    "mode": Json::string("cardinality"),
    "exit_code": Json::number(if incomplete { 3 } else { 0 }),
    "query_id": Json::string(capture.context.query_id),
    "nodes": Json::array(findings),
    "nested_loops": Json::array(nested_loops),
    "priority_discrepancies": Json::array(priorities),
    "limitations": Json::array(
      capture.limitations.map(diag => {
        Json::object({
          "code": Json::string(diag.code),
          "path": Json::string(diag.path),
          "message": Json::string(diag.message),
        })
      }),
    ),
  })
}

///|
fn number_or_null(value : Double?) -> Json {
  value.map(n => Json::number(n)).unwrap_or(Json::null())
}

///|
fn row_bounds_json(bounds : (Double, Double)?) -> Json {
  match bounds {
    Some((lower, upper)) =>
      Json::array([Json::number(lower), Json::number(upper)])
    None => Json::null()
  }
}

///|
fn observed_row_bounds(rows : RowEvidence) -> (Double, Double)? {
  match (rows.actual, rows.loops) {
    (Some(actual), Some(1.0)) if actual.to_int64().to_double() == actual =>
      Some((actual, actual))
    (Some(actual), Some(loops)) if loops > 1.0 => {
      // PostgreSQL 18 prints the average with two fractional digits.
      // Leave extra room for floating-point conversion and arithmetic.
      let tolerance = 0.0051 + actual * 0.000000000000001
      Some(
        (
          if actual > tolerance {
            actual - tolerance
          } else {
            0.0
          },
          actual + tolerance,
        ),
      )
    }
    _ => None
  }
}

///|
fn buffer_counter(fields : Map[String, Json], key : String) -> UInt64? {
  optional_count(fields, key, "") catch {
    _ => None
  }
}

///|
fn scan_filter_evidence(
  kind : String,
  fields : Map[String, Json],
  rows : RowEvidence,
) -> Json {
  if !["Seq Scan", "Index Scan", "Index Only Scan", "Bitmap Heap Scan"].contains(
      kind,
    ) ||
    !fields.contains("Filter") {
    return Json::null()
  }
  guard fields.get("Filter") is Some(String(_)) &&
    rows.loops is Some(loops) &&
    loops > 0.0 &&
    observed_row_bounds(rows) is Some((kept_lower, kept_upper)) &&
    bounded_rows(fields.get("Rows Removed by Filter"), integral=true)
    is Some(removed) else {
    return Json::object({ "status": Json::string("unavailable") })
  }
  // Filter removal is an integer-rounded per-loop average in PostgreSQL.
  // This excludes index rechecks and rows rejected by a join filter.
  let tolerance = if loops == 1.0 {
    0.0
  } else {
    0.5001 + removed * 0.000000000000001
  }
  let removed_lower = if removed > tolerance {
    removed - tolerance
  } else {
    0.0
  }
  let removed_upper = removed + tolerance
  let min_denominator = removed_upper + kept_lower
  let max_denominator = removed_lower + kept_upper
  let fraction = if min_denominator > 0.0 && max_denominator > 0.0 {
    Some((kept_lower / min_denominator, kept_upper / max_denominator))
  } else {
    None
  }
  Json::object({
    "status": Json::string("observed"),
    "rows_removed_per_loop": Json::number(removed),
    "rows_removed_total_bounds": row_bounds_json(
      Some((removed_lower * loops, removed_upper * loops)),
    ),
    "survival_fraction_bounds": row_bounds_json(fraction),
  })
}

///|
fn buffer_remainder(
  fields : Map[String, Json],
  children : Array[Json],
  key : String,
) -> Json {
  guard buffer_counter(fields, key) is Some(total) else {
    return Json::string("missing_or_invalid_counter")
  }
  let mut remaining = total
  for child in children {
    guard child is Object(input) else {
      return Json::string("unsupported_child")
    }
    if input.get("Parent Relationship") is Some(String("SubPlan" | "InitPlan")) {
      return Json::string("auxiliary_plan")
    }
    guard buffer_counter(input, key) is Some(used) else {
      return Json::string("missing_or_invalid_child_counter")
    }
    if used > remaining {
      return Json::string("children_exceed_parent")
    }
    remaining -= used
  }
  Json::object({ "blocks": Json::string(remaining.to_string()) })
}

///|
fn analyze_node(
  plan : Json,
  path : String,
  demand_limited : Bool,
  findings : Array[Json],
  nested_loops : Array[Json],
  candidates : Array[Discrepancy],
) -> (Bool, Bool, RowEvidence) raise InputError {
  let fields = object(plan, path)
  let kind = text(fields, "Node Type", path)
  let rows = row_evidence(fields)
  let children = match fields.get("Plans") {
    Some(Array(items)) => items
    _ => []
  }
  let may_stop_inner = fields.get("Join Type") is Some(String("Semi" | "Anti")) ||
    fields.get("Inner Unique") is Some(True)
  let mut descendant_error = false
  let mut incomplete = false
  let outer : Array[JoinInput] = []
  let inner : Array[JoinInput] = []
  if fields.get("Plans") is Some(Array(children)) {
    for i, child in children {
      let child_path = path + "/Plans/" + i.to_string()
      let child_fields = object(child, child_path)
      let role = child_fields.get("Parent Relationship")
      // Semi/anti and inner-unique joins may stop consuming their inner
      // input after a match. Outer rows can still be compared independently.
      let child_limit = demand_limited ||
        kind == "Limit" ||
        (may_stop_inner && !(role is Some(String("Outer"))))
      let (error, partial, child_rows) = analyze_node(
        child, child_path, child_limit, findings, nested_loops, candidates,
      )
      if kind == "Nested Loop" {
        let input = JoinInput::{
          path: child_path,
          fields: child_fields,
          rows: child_rows,
        }
        match role {
          Some(String("Outer")) => outer.push(input)
          Some(String("Inner")) => inner.push(input)
          _ => ()
        }
      }
      descendant_error = descendant_error || error
      incomplete = incomplete || partial
    }
  }
  if kind == "Nested Loop" && rows.loops != Some(0.0) {
    let (loop_report, partial) = analyze_nested_loop(path, rows, outer, inner)
    nested_loops.push(loop_report)
    incomplete = incomplete || partial
  }
  let bounds = observed_row_bounds(rows)
  let (status, factor) = match (rows.estimated, bounds, rows.loops) {
    (_, _, Some(0.0)) => ("not_executed", None)
    _ if demand_limited => ("demand_limited", None)
    _ if kind == "Bitmap Index Scan" => ("bitmap_counters", None)
    (Some(est), Some((lower, upper)), _) =>
      if est < lower {
        ("underestimated", if est > 0.0 { Some(lower / est) } else { None })
      } else if est > upper {
        ("overestimated", if upper > 0.0 { Some(est / upper) } else { None })
      } else {
        ("consistent", None)
      }
    _ => ("missing_or_invalid_metrics", None)
  }
  let error = status == "underestimated" || status == "overestimated"
  if error &&
    !descendant_error &&
    (rows.estimated, bounds, rows.loops)
    is (Some(est), Some((lower, upper)), Some(loops)) {
    let per_loop_gap = if est < lower { lower - est } else { est - upper }
    candidates.push({ path, direction: status, row_gap: per_loop_gap * loops, })
  }
  let buffers : Map[String, Json] = Map([])
  for
    (name, key) in [
      ("shared_hits", "Shared Hit Blocks"),
      ("shared_reads", "Shared Read Blocks"),
      ("shared_writes", "Shared Written Blocks"),
      ("local_hits", "Local Hit Blocks"),
      ("local_reads", "Local Read Blocks"),
      ("temp_reads", "Temp Read Blocks"),
      ("temp_writes", "Temp Written Blocks"),
    ] {
    buffers[name] = buffer_remainder(fields, children, key)
  }
  findings.push(
    Json::object({
      "path": Json::string(path),
      "kind": Json::string(kind),
      "status": Json::string(status),
      "estimated_rows_per_loop": number_or_null(rows.estimated),
      "actual_rows_per_loop": number_or_null(rows.actual),
      "actual_rows_per_loop_bounds": row_bounds_json(bounds),
      "loops": number_or_null(rows.loops),
      "factor_lower_bound": number_or_null(factor),
      "deepest_confirmed": Json::boolean(error && !descendant_error),
      "buffer_remainders": Json::object(buffers),
      "scan_filter": scan_filter_evidence(kind, fields, rows),
    }),
  )
  (
    error || descendant_error,
    incomplete || status == "missing_or_invalid_metrics",
    rows,
  )
}

///|
fn analyze_nested_loop(
  path : String,
  join : RowEvidence,
  outer : Array[JoinInput],
  inner : Array[JoinInput],
) -> (Json, Bool) {
  guard outer is [outer_input] && inner is [inner_input] else {
    return (
      Json::object({
        "path": Json::string(path),
        "status": Json::string("ambiguous_join_roles"),
      }),
      true,
    )
  }
  let outer_rows = outer_input.rows
  let inner_rows = inner_input.rows
  let correspondence = match
    (observed_row_bounds(outer_rows), outer_rows.loops, inner_rows.loops) {
    (Some((lower, upper)), Some(outer_count), Some(inner_count)) =>
      if inner_count < lower * outer_count {
        "fewer_than_outer_rows"
      } else if inner_count > upper * outer_count {
        "more_than_outer_rows"
      } else {
        "compatible_with_one_per_outer_row"
      }
    _ => "unavailable"
  }
  let invocations = match (inner_rows.loops, join.loops) {
    (Some(child), Some(parent)) if parent > 0.0 => Some(child / parent)
    _ => None
  }
  let relative_to_estimate = match (invocations, outer_rows.estimated) {
    (Some(observed), Some(estimated)) if estimated > 0.0 =>
      Some(observed / estimated)
    _ => None
  }
  let inner_output = match (inner_rows.actual, inner_rows.loops) {
    (_, Some(0.0)) => Some(0.0)
    (Some(avg), Some(loops)) if observed_row_bounds(inner_rows) is Some(_) =>
      Some(avg * loops)
    _ => None
  }
  let output_bounds = match
    (observed_row_bounds(inner_rows), inner_rows.loops) {
    (_, Some(0.0)) => Json::array([Json::number(0), Json::number(0)])
    (Some((lower, upper)), Some(loops)) =>
      Json::array([Json::number(lower * loops), Json::number(upper * loops)])
    _ => Json::null()
  }
  let complete = invocations is Some(_) &&
    outer_rows.estimated is Some(_) &&
    outer_rows.actual is Some(_) &&
    outer_rows.loops is Some(_) &&
    inner_output is Some(_)
  (
    Json::object({
      "path": Json::string(path),
      "status": Json::string(
        if complete {
          "observed"
        } else {
          "missing_or_invalid_metrics"
        },
      ),
      "outer_path": Json::string(outer_input.path),
      "inner_path": Json::string(inner_input.path),
      "outer_estimated_rows_per_loop": number_or_null(outer_rows.estimated),
      "outer_actual_rows_per_loop": number_or_null(outer_rows.actual),
      "outer_loops": number_or_null(outer_rows.loops),
      "join_loops": number_or_null(join.loops),
      "inner_loops": number_or_null(inner_rows.loops),
      "inner_vs_observed_outer_rows": Json::string(correspondence),
      "inner_invocations_per_join_loop": number_or_null(invocations),
      "invocations_vs_outer_row_estimate": number_or_null(relative_to_estimate),
      "approx_inner_output_rows": number_or_null(inner_output),
      "inner_output_row_bounds": output_bounds,
      "inner_index_searches": number_or_null(
        bounded_rows(inner_input.fields.get("Index Searches"), integral=true),
      ),
    }),
    !complete,
  )
}
