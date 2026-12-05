//! Scoreboard: one cell per room (`rooms/ROOM`).
//!
//! POST /rooms/ROOM/scores?id=ID&player=NAME&points=N[&once=1]  record a score (201)
//! GET  /rooms/ROOM/writes?after=SEQ&limit=N                     what is stored, in order
//! GET  /rooms/ROOM                                              count and rankings
//! WebSocket /rooms/ROOM/live: send `join`, receive `score` and `rankings` events.
//!
//! A write and its `rank` job go in one transaction. The job recomputes the rankings.

use atanor_sdk::sockets;
use atanor_sdk::{
    export_http, export_job, export_socket, Cell, HttpHandler, Incoming, Job, JobError, JobHandler,
    NewJob, Reply, Request, Response, Rows, SocketHandler, SqlError, Statement, Value,
};

const NAMESPACE: &str = "rooms";
const PAGE_MAX: i64 = 1000;
/// Sent as `x-scoreboard-version` on every response: set `SCOREBOARD_VERSION` when building to tell
/// two deployments apart in the answers.
const VERSION: &str = match option_env!("SCOREBOARD_VERSION") {
    Some(version) => version,
    None => "1",
};

struct Handler;

export_http!(Handler);
export_job!(Handler);
export_socket!(Handler);

fn json(status: u16, body: String) -> Response {
    Response::json_raw(status, body).header("x-scoreboard-version", VERSION)
}

fn error(status: u16, message: &str) -> Response {
    json(status, format!("{{\"error\":{}}}", quote(message)))
}

fn quote(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn valid_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 100
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || "._:-".contains(c))
}

fn text(v: Option<&Value>) -> String {
    match v {
        Some(Value::Text(s)) => s.clone(),
        Some(Value::Integer(i)) => i.to_string(),
        _ => String::new(),
    }
}

fn int(v: Option<&Value>) -> i64 {
    v.and_then(Value::as_i64).unwrap_or(0)
}

fn failure(err: SqlError) -> Response {
    error(err.http_status(), &err.to_string())
}

fn record(room: &str, request: &Request) -> Response {
    let id = request.query_param("id").unwrap_or_default();
    let player = request.query_param("player").unwrap_or_default();
    let points = request
        .query_param("points")
        .and_then(|p| p.parse::<i64>().ok());
    let (true, true, Some(points)) = (valid_name(&id), valid_name(&player), points) else {
        return error(
            400,
            "id and player (1-100 of A-Za-z0-9._:-) and integer points are required",
        );
    };
    // `once=1` makes a retry of the same id a no-op; without it every request appends a row, so a
    // duplicate is visible to a checker.
    let once = request.query_param("once").as_deref() == Some("1");
    let sql = if once {
        "INSERT INTO writes (id, player, points) SELECT ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM writes WHERE id = ?)"
    } else {
        "INSERT INTO writes (id, player, points) VALUES (?, ?, ?)"
    };
    let mut params = vec![
        Value::from(id.clone()),
        Value::from(player.clone()),
        Value::from(points),
    ];
    if once {
        params.push(Value::from(id.clone()));
    }
    let job = NewJob::new("rank", Vec::new());
    // The row and the job commit together or not at all.
    match Cell::new(NAMESPACE, room).enqueue_batch(&[Statement::new(sql, params)], &job) {
        Ok(_) => {
            let event = format!(
                "{{\"type\":\"score\",\"id\":{},\"player\":{},\"points\":{points}}}",
                quote(&id),
                quote(&player)
            );
            let _ = sockets::send_to_cell(NAMESPACE, room, event.as_bytes());
            json(
                201,
                format!("{{\"id\":{},\"room\":{}}}", quote(&id), quote(room)),
            )
        }
        Err(err) => error(err.http_status(), &err.to_string()),
    }
}

fn writes(room: &str, request: &Request) -> Response {
    let after = request
        .query_param("after")
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    let limit = request
        .query_param("limit")
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(PAGE_MAX)
        .clamp(1, PAGE_MAX);
    match Cell::new(NAMESPACE, room).query(
        "SELECT seq, id, player, points FROM writes WHERE seq > ? ORDER BY seq LIMIT ?",
        &[Value::from(after), Value::from(limit)],
    ) {
        Ok(rows) => {
            let items: Vec<String> = rows
                .iter()
                .map(|r| {
                    format!(
                        "{{\"seq\":{},\"id\":{},\"player\":{},\"points\":{}}}",
                        int(r.get(0)),
                        quote(&text(r.get(1))),
                        quote(&text(r.get(2))),
                        int(r.get(3))
                    )
                })
                .collect();
            json(
                200,
                format!(
                    "{{\"room\":{},\"writes\":[{}]}}",
                    quote(room),
                    items.join(",")
                ),
            )
        }
        Err(err) => failure(err),
    }
}

fn summary(room: &str) -> Response {
    let statements = [
        Statement::sql("SELECT COUNT(*), COALESCE(MAX(seq), 0) FROM writes"),
        Statement::sql("SELECT COALESCE((SELECT value FROM meta WHERE key = 'ranked_through'), 0)"),
        Statement::sql("SELECT rank, player, total FROM rankings ORDER BY rank, player LIMIT 100"),
    ];
    match Cell::new(NAMESPACE, room).batch(&statements) {
        Ok(sets) => {
            let (count, last) = sets
                .first()
                .and_then(Rows::first)
                .map_or((0, 0), |r| (int(r.get(0)), int(r.get(1))));
            let ranked = sets
                .get(1)
                .and_then(Rows::first)
                .map_or(0, |r| int(r.get(0)));
            let rankings = sets.get(2).map_or_else(|| "[]".to_string(), rankings_json);
            json(
                200,
                format!(
                    "{{\"room\":{},\"writes\":{count},\"last_seq\":{last},\"ranked_through\":{ranked},\"rankings\":{rankings}}}",
                    quote(room)
                ),
            )
        }
        Err(err) => failure(err),
    }
}

fn rankings_json(rows: &Rows) -> String {
    let items: Vec<String> = rows
        .iter()
        .map(|r| {
            format!(
                "{{\"rank\":{},\"player\":{},\"total\":{}}}",
                int(r.get(0)),
                quote(&text(r.get(1))),
                int(r.get(2))
            )
        })
        .collect();
    format!("[{}]", items.join(","))
}

impl HttpHandler for Handler {
    fn handle(request: Request) -> Response {
        let segments = request.path_segments();
        match (request.method(), segments.as_slice()) {
            ("POST", ["rooms", room, "scores"]) if valid_name(room) => record(room, &request),
            ("GET", ["rooms", room, "writes"]) if valid_name(room) => writes(room, &request),
            ("GET", ["rooms", room]) if valid_name(room) => summary(room),
            _ => error(404, "not_found"),
        }
    }
}

impl JobHandler for Handler {
    fn handle_job(job: Job) -> Result<(), JobError> {
        let statements = [
            "DELETE FROM rankings",
            "INSERT INTO rankings (player, total, rank) SELECT player, total, RANK() OVER (ORDER BY total DESC) FROM (SELECT player, SUM(points) AS total FROM writes GROUP BY player)",
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('ranked_through', (SELECT COALESCE(MAX(seq), 0) FROM writes))",
            "SELECT value FROM meta WHERE key = 'ranked_through'",
            "SELECT rank, player, total FROM rankings ORDER BY rank, player LIMIT 10",
        ]
        .map(Statement::sql);
        let sets = job.cell().batch(&statements).map_err(JobError::from_sql)?;
        let ranked_through = sets
            .get(3)
            .and_then(Rows::first)
            .map_or(0, |r| int(r.get(0)));
        let top = sets.get(4).map_or_else(|| "[]".to_string(), rankings_json);
        let event =
            format!("{{\"type\":\"rankings\",\"ranked_through\":{ranked_through},\"top\":{top}}}");
        let _ = sockets::send_to_cell(NAMESPACE, &job.key, event.as_bytes());
        Ok(())
    }
}

impl SocketHandler for Handler {
    fn on_message(_socket: String, message: Incoming) -> Result<Reply, String> {
        match message {
            // `join ROOM`: attach, then the room's events arrive as cell messages.
            Incoming::Text(t) => match t.split_once(' ') {
                Some(("join", room)) if valid_name(room) => {
                    match sockets::attach(NAMESPACE, room) {
                        Ok(()) => Ok(Reply::text(format!(
                            "{{\"type\":\"joined\",\"room\":{}}}",
                            quote(room)
                        ))),
                        Err(_) => Err("cannot attach".into()),
                    }
                }
                _ => Ok(Reply::text("{\"error\":\"send: join ROOM\"}")),
            },
            Incoming::Cell(bytes) => Ok(Reply::text(String::from_utf8_lossy(&bytes).into_owned())),
            Incoming::Binary(_) => Ok(Reply::text("{\"error\":\"text frames only\"}")),
        }
    }
}
