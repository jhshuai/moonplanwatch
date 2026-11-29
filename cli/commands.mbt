///|
fn refusal(code : String, path : String, message : String) -> @watch.InputError {
  @watch.InputError::Invalid({ code, path, message, })
}

///|
// Bounded regular-file reads with strict UTF-8. Algorithm adapted from
// MoonTestLedger cli/files.mbt; attribution and source pin: THIRD_PARTY.md.
async fn read_text(path : String) -> String {
  let file = @fs.open(path, mode=ReadOnly) catch {
    _ =>
      raise refusal(
        "FileRead", path, "cannot open input file; check that it exists and is readable",
      )
  }
  defer file.close()
  if file.kind() != @fs.Regular {
    raise refusal("FileKind", path, "expected a regular UTF-8 file")
  }
  let buffer = @buffer.Buffer()
  for ;; {
    let chunk = file.read() catch {
      _ => raise refusal("FileRead", path, "cannot read input file")
    }
    match chunk {
      None => break
      Some(chunk) => {
        if chunk.length() > 16777216 - buffer.length() {
          raise refusal("FileLimit", path, "file exceeds 16 MiB")
        }
        buffer.write_bytes(chunk)
      }
    }
  }
  @utf8.decode(buffer.to_bytes()) catch {
    _ => raise refusal("InvalidUtf8", path, "input is not valid UTF-8")
  }
}

///|
async fn write_new(path : String, source : String) -> Unit {
  let file = @fs.open(path, mode=WriteOnly, create_mode=CreateNew) catch {
    _ =>
      raise refusal(
        "FileCreate", path, "cannot create output file; choose a new path in a writable directory",
      )
  }
  errdefer @fs.remove(path)
  defer file.close()
  try {
    file.text.write(source)
    file.sync()
  } catch {
    _ =>
      raise refusal(
        "FileWrite", path, "cannot finish writing output file; check available space and permissions",
      )
  }
}

///|
fn counter_json(counter : UInt64?) -> Json {
  counter.map(value => Json::string(value.to_string())).unwrap_or(Json::null())
}

///|
async fn inspect_capture(path : String) -> Int32 {
  let capture = @watch.decode_capture(read_text(path))
  let limitations = capture.limitations()
  let code = if limitations.is_empty() { 0 } else { 3 }
  let buffers = capture.root_buffers()
  let summary = Json::object({
    "schema": Json::number(1),
    "mode": Json::string("inspect"),
    "query_id": Json::string(capture.context().query_id()),
    "context": capture.context().to_json(),
    "exit_code": Json::number(code.to_double()),
    "root_buffers": Json::object({
      "shared_reads": counter_json(buffers.shared_reads),
      "shared_writes": counter_json(buffers.shared_writes),
      "temp_writes": counter_json(buffers.temp_writes),
    }),
    "nodes": Json::array(
      capture
      .nodes()
      .map(node => {
        Json::object({
          "path": Json::string(node.path),
          "kind": Json::string(node.kind),
          "relation": node.relation
          .map(r => {
            Json::object({
              "schema": Json::string(r.schema),
              "name": Json::string(r.name),
              "alias": Json::string(r.table_alias),
            })
          })
          .unwrap_or(Json::null()),
          "index_name": node.index_name
          .map(name => Json::string(name))
          .unwrap_or(Json::null()),
        })
      }),
    ),
    "limitations": Json::array(
      limitations.map(diag => {
        Json::object({
          "code": Json::string(diag.code),
          "path": Json::string(diag.path),
          "message": Json::string(diag.message),
        })
      }),
    ),
  })
  @stdio.stdout.text.write(summary.stringify() + "\n")
  code
}

///|
const VERSION = "0.3.0"

///|
pub async fn run(args : Array[String]) -> Int32 {
  try {
    match args {
      ["--version"] => {
        @stdio.stdout.text.write("moonplanwatch " + VERSION + "\n")
        0
      }
      ["--help"] => {
        @stdio.stdout.text.write(
          "moonplanwatch " +
          VERSION +
          "\n  capture PLAN.json CONTEXT.json --output NEW.json\n  extract CAPTURE.json --output NEW_PLAN.json\n  inspect CAPTURE.json\n  analyze CAPTURE.json\n  compare-analysis BASE.json CURRENT.json\n  check CAPTURE.json POLICY.json [--markdown]\n  compare BASE.json CURRENT.json POLICY.json [--markdown] [--require-same-structure]\nExit: 0 success, 1 policy violation, 2 invalid input/I/O, 3 incomplete.\n",
        )
        0
      }
      ["capture", plan, context, "--output", output] => {
        let capture = @watch.read_plan(
          read_text(plan),
          @watch.decode_context(read_text(context)),
        )
        write_new(output, capture.encode() + "\n")
        0
      }
      ["extract", capture, "--output", output] => {
        let evidence = @watch.decode_capture(read_text(capture))
        write_new(output, evidence.source())
        0
      }
      ["inspect", capture] => inspect_capture(capture)
      ["compare-analysis", baseline, current] => {
        let report = @watch.compare_cardinality(
          @watch.decode_capture(read_text(baseline)),
          @watch.decode_capture(read_text(current)),
        )
        @stdio.stdout.text.write(report.stringify() + "\n")
        if report is { "exit_code": Number(3, ..), .. } {
          3
        } else {
          0
        }
      }
      ["analyze", path] => {
        let report = @watch.analyze_cardinality(
          @watch.decode_capture(read_text(path)),
        )
        @stdio.stdout.text.write(report.stringify() + "\n")
        if report is { "exit_code": Number(3, ..), .. } {
          3
        } else {
          0
        }
      }
      ["check", capture, policy, .. tail] if tail.is_empty() ||
        tail == ["--markdown"] => {
        let report = @watch.evaluate(
          @watch.decode_capture(read_text(capture)),
          @watch.decode_policy(read_text(policy)),
        )
        @stdio.stdout.text.write(
          (if tail.is_empty() {
            report.to_json()
          } else {
            report.to_markdown()
          }) +
          "\n",
        )
        report.exit_code()
      }
      ["compare", base, current, policy, .. tail] if tail
        is ([]
        | ["--markdown"]
        | ["--require-same-structure"]
        | ["--markdown", "--require-same-structure"]
        | ["--require-same-structure", "--markdown"]) => {
        let report = @watch.compare(
          @watch.decode_capture(read_text(base)),
          @watch.decode_capture(read_text(current)),
          @watch.decode_policy(read_text(policy)),
          require_same_structure=tail.contains("--require-same-structure"),
        )
        @stdio.stdout.text.write(
          (if tail.contains("--markdown") {
            report.to_markdown()
          } else {
            report.to_json()
          }) +
          "\n",
        )
        report.exit_code()
      }
      _ => raise refusal("Usage", "", "run --help for command syntax")
    }
  } catch {
    @watch.InputError::Invalid(diag) => {
      @stdio.stderr.text.write(
        Json::object({
          "code": Json::string(diag.code),
          "path": Json::string(diag.path),
          "message": Json::string(diag.message),
        }).stringify() +
        "\n",
      )
      2
    }
    _ => {
      @stdio.stderr.text.write(
        "{\"code\":\"IO\",\"message\":\"file or stream operation failed; check paths, permissions and existing output\"}\n",
      )
      2
    }
  }
}
