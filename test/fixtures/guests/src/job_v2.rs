//! WIT 0.2.0 jobs (`atanor:worker/job-handler@0.2.0`): distinguishes `app` vs `infra` errors.

use crate::bindings::atanor::cell0_1_0::jobs::{self, Error, NewJob, UniquePeriod};
use crate::bindings::atanor::cell0_1_0::sql as sql1;
use crate::bindings::atanor::cell0_2_0::sql::{self, Address, Value};
use crate::bindings::exports::atanor::worker0_2_0::job_handler::{Guest, JobError};
use crate::{Handler, Request, Response};

pub fn handle(request: Request) -> Response {
    let cell = sql1::Address {
        namespace: request.header("x-ns").to_string(),
        key: request.header("x-key").to_string(),
    };
    let at = request.header("x-at").parse().ok();
    let max_attempts = request.header("x-max-attempts").parse().ok();
    let job = NewJob {
        kind: request.header("x-kind").to_string(),
        payload: request.body.clone(),
        scheduled_at_ms: at,
        max_attempts,
        unique_key: None,
        unique_period: Some(UniquePeriod::UntilDone),
        idempotency_key: None,
    };
    let result = match request.header("x-op") {
        "enqueue" => jobs::enqueue(&cell, &job),
        op => return Response::text(400, format!("unknown op {op}")),
    };
    match result {
        Ok(id) => Response::text(200, id),
        Err(Error::NotGranted(what)) => Response::text(403, format!("not granted: {what}")),
        Err(Error::Failed(message)) => Response::text(500, format!("failed: {message}")),
    }
}

impl Guest for Handler {
    fn handle_job(
        namespace: String,
        key: String,
        _id: String,
        _idempotency_key: String,
        _kind: String,
        payload: Vec<u8>,
        attempt: u32,
    ) -> Result<(), JobError> {
        let cell = Address { namespace, key };
        let payload = String::from_utf8_lossy(&payload).into_owned();
        match payload.as_str() {
            "app" => Err(JobError::App("bad payload".into())),
            "infra" => Err(JobError::Infra("transient store error".into())),
            "infra-once" => {
                let count = sql::query_strong(&cell, "SELECT count(*) FROM tries", &[])
                    .ok()
                    .and_then(|r| r.rows.first().and_then(|row| row.first()).cloned());
                if matches!(count, Some(Value::Integer(0))) {
                    let _ = sql::execute(
                        &cell,
                        "INSERT INTO tries (attempt) VALUES (?)",
                        &[Value::Integer(i64::from(attempt))],
                    );
                    Err(JobError::Infra("temporary outage".into()))
                } else {
                    sql::execute(
                        &cell,
                        "INSERT INTO fires (payload) VALUES (?)",
                        &[Value::Text(format!("recovered:attempt={attempt}"))],
                    )
                    .map(|_| ())
                    .map_err(|_| JobError::Infra("write failed".into()))
                }
            }
            _ => sql::execute(
                &cell,
                "INSERT INTO fires (payload) VALUES (?)",
                &[Value::Text(payload)],
            )
            .map(|_| ())
            .map_err(|_| JobError::App("cannot write the cell".into())),
        }
    }
}
