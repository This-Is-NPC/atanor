//! WIT `0.2.0` host imports (`atanor:cell/sql@0.2.0` and `atanor:cell/feed@0.2.0`).
//! Kept in its own module so `@0.1.0` and `@0.2.0` bindgen outputs never collide.

use wasmtime::component::{HasSelf, Linker};

use crate::guest::State;
use crate::host::{string, HostOp, Reply};
use crate::wire::Wire;

wasmtime::component::bindgen!({
    path: [
        "../../wit/v0.2/cell",
        "../../wit/v0.2/worker",
        "wit-v2",
    ],
    world: "atanor:host-v2/host",
    imports: { default: async | trappable },
});

use atanor::cell::feed;
use atanor::cell::sql;

fn param(v: &sql::Value) -> Wire {
    match v {
        sql::Value::Null => Wire::Nil,
        sql::Value::Integer(i) => Wire::Int(*i),
        sql::Value::Real(f) => Wire::Float(*f),
        sql::Value::Text(s) => Wire::text(s),
        sql::Value::Blob(b) => Wire::Tuple(vec![Wire::atom("blob"), Wire::Bin(b.clone())]),
    }
}

fn value(w: Wire) -> sql::Value {
    match w {
        Wire::Int(i) => sql::Value::Integer(i),
        Wire::Float(f) => sql::Value::Real(f),
        Wire::Bin(b) => match String::from_utf8(b) {
            Ok(s) => sql::Value::Text(s),
            Err(e) => sql::Value::Blob(e.into_bytes()),
        },
        Wire::Tuple(items) => match items.as_slice() {
            [Wire::Atom(tag), Wire::Bin(b)] if tag == "blob" => sql::Value::Blob(b.clone()),
            _ => sql::Value::Null,
        },
        _ => sql::Value::Null,
    }
}

fn rows(w: Wire) -> sql::Rows {
    let Wire::Tuple(mut t) = w else {
        return sql::Rows {
            columns: vec![],
            rows: vec![],
        };
    };
    let (Some(Wire::List(rows)), Some(Wire::List(columns))) = (t.pop(), t.pop()) else {
        return sql::Rows {
            columns: vec![],
            rows: vec![],
        };
    };
    sql::Rows {
        columns: columns.into_iter().map(string).collect(),
        rows: rows
            .into_iter()
            .map(|r| match r {
                Wire::List(cells) => cells.into_iter().map(value).collect(),
                _ => vec![],
            })
            .collect(),
    }
}

fn address(a: &sql::Address) -> [Wire; 2] {
    [Wire::text(&a.namespace), Wire::text(&a.key)]
}

fn sql_error(kind: String, message: String) -> sql::Error {
    if kind == "not_granted" {
        sql::Error::NotGranted(message)
    } else {
        sql::Error::Failed(message)
    }
}

fn feed_error(kind: String, message: String) -> feed::Error {
    if kind == "not_granted" {
        feed::Error::NotGranted(message)
    } else {
        feed::Error::Failed(message)
    }
}

impl sql::Host for State {
    async fn partition(
        &mut self,
        c: sql::Address,
        partition_key: String,
    ) -> wasmtime::Result<Result<sql::Address, sql::Error>> {
        let [ns, key] = address(&c);
        Ok(
            match self
                .link
                .call(HostOp::Partition, vec![ns, key, Wire::text(partition_key)])
                .await?
            {
                Reply::Ok(Wire::Tuple(items)) => parse_address(items),
                Reply::Ok(_) => Err(sql::Error::Failed("malformed host reply".into())),
                Reply::Err { kind, message } => Err(sql_error(kind, message)),
            },
        )
    }

    async fn query(
        &mut self,
        c: sql::Address,
        sql_text: String,
        params: Vec<sql::Value>,
    ) -> wasmtime::Result<Result<sql::Rows, sql::Error>> {
        self.sql_v2(HostOp::Query, &c, sql_text, params, None).await
    }

    async fn query_strong(
        &mut self,
        c: sql::Address,
        sql_text: String,
        params: Vec<sql::Value>,
    ) -> wasmtime::Result<Result<sql::Rows, sql::Error>> {
        self.sql_v2(HostOp::QueryStrong, &c, sql_text, params, None)
            .await
    }

    async fn query_bounded(
        &mut self,
        c: sql::Address,
        sql_text: String,
        params: Vec<sql::Value>,
        max_lag_ms: u32,
    ) -> wasmtime::Result<Result<sql::Rows, sql::Error>> {
        self.sql_v2(HostOp::QueryBounded, &c, sql_text, params, Some(max_lag_ms))
            .await
    }

    async fn execute(
        &mut self,
        c: sql::Address,
        sql_text: String,
        params: Vec<sql::Value>,
    ) -> wasmtime::Result<Result<sql::Rows, sql::Error>> {
        self.sql_v2(HostOp::Execute, &c, sql_text, params, None)
            .await
    }

    async fn batch(
        &mut self,
        c: sql::Address,
        statements: Vec<sql::Statement>,
    ) -> wasmtime::Result<Result<Vec<sql::Rows>, sql::Error>> {
        let [ns, key] = address(&c);
        let statements = Wire::List(
            statements
                .iter()
                .map(|s| {
                    Wire::Tuple(vec![
                        Wire::text(&s.sql),
                        Wire::List(s.params.iter().map(param).collect()),
                    ])
                })
                .collect(),
        );
        Ok(
            match self
                .link
                .call(HostOp::Batch, vec![ns, key, statements])
                .await?
            {
                Reply::Ok(Wire::List(results)) => Ok(results.into_iter().map(rows).collect()),
                Reply::Ok(_) => Err(sql::Error::Failed("malformed host reply".into())),
                Reply::Err { kind, message } => Err(sql_error(kind, message)),
            },
        )
    }
}

fn parse_address(items: Vec<Wire>) -> Result<sql::Address, sql::Error> {
    let mut it = items.into_iter();
    match (it.next(), it.next(), it.next()) {
        (Some(ns), Some(key), None) => Ok(sql::Address {
            namespace: string(ns),
            key: string(key),
        }),
        _ => Err(sql::Error::Failed("malformed host reply".into())),
    }
}

impl State {
    async fn sql_v2(
        &mut self,
        op: HostOp,
        c: &sql::Address,
        sql_text: String,
        params: Vec<sql::Value>,
        max_lag_ms: Option<u32>,
    ) -> wasmtime::Result<Result<sql::Rows, sql::Error>> {
        let [ns, key] = address(c);
        let mut args = vec![
            ns,
            key,
            Wire::text(sql_text),
            Wire::List(params.iter().map(param).collect()),
        ];
        args.extend(max_lag_ms.map(|ms| Wire::Int(ms.into())));
        Ok(match self.link.call(op, args).await? {
            Reply::Ok(wire) => Ok(rows(wire)),
            Reply::Err { kind, message } => Err(sql_error(kind, message)),
        })
    }
}

impl feed::Host for State {
    async fn changes(
        &mut self,
        namespace: String,
        position: Option<String>,
        limit: u32,
    ) -> wasmtime::Result<Result<feed::Page, feed::Error>> {
        let pos = position.map_or(Wire::Nil, Wire::text);
        let args = vec![Wire::text(namespace), pos, Wire::Int(i64::from(limit))];
        Ok(match self.link.call(HostOp::FeedChanges, args).await? {
            Reply::Ok(wire) => parse_feed_page(wire)
                .ok_or_else(|| feed::Error::Failed("malformed host reply".into())),
            Reply::Err { kind, message } => Err(feed_error(kind, message)),
        })
    }

    async fn feed_position(&mut self) -> wasmtime::Result<Result<String, feed::Error>> {
        Ok(match self.link.call(HostOp::FeedPosition, vec![]).await? {
            Reply::Ok(Wire::Bin(b)) => Ok(String::from_utf8_lossy(&b).into_owned()),
            Reply::Ok(_) => Err(feed::Error::Failed("malformed host reply".into())),
            Reply::Err { kind, message } => Err(feed_error(kind, message)),
        })
    }
}

fn parse_feed_page(wire: Wire) -> Option<feed::Page> {
    let Wire::Tuple(items) = wire else {
        return None;
    };
    let mut it = items.into_iter();
    let (Some(Wire::List(entries)), Some(next), None) = (it.next(), it.next(), it.next()) else {
        return None;
    };
    let entries = entries
        .into_iter()
        .map(parse_feed_entry)
        .collect::<Option<Vec<_>>>()?;
    let next_position = match next {
        Wire::Nil => None,
        Wire::Bin(b) => Some(String::from_utf8_lossy(&b).into_owned()),
        _ => return None,
    };
    Some(feed::Page {
        entries,
        next_position,
    })
}

fn parse_feed_entry(wire: Wire) -> Option<feed::Entry> {
    let Wire::Tuple(items) = wire else {
        return None;
    };
    let mut it = items.into_iter();
    let Some(Wire::Atom(tag)) = it.next() else {
        return None;
    };
    match tag.as_str() {
        "change" => parse_row_change(&mut it).map(feed::Entry::Change),
        "rewind" => parse_rewind(&mut it).map(feed::Entry::Rewind),
        _ => None,
    }
}

fn parse_row_change(it: &mut std::vec::IntoIter<Wire>) -> Option<feed::RowChange> {
    let namespace = wire_string(it.next()?)?;
    let cell = wire_string(it.next()?)?;
    let table = wire_string(it.next()?)?;
    let op = parse_op(it.next()?)?;
    let key = parse_columns(it.next()?)?;
    let row = match it.next()? {
        Wire::Nil => None,
        other => Some(parse_columns(other)?),
    };
    let txid = wire_u64(it.next()?)?;
    let at_ms = wire_u64(it.next()?)?;
    let id = wire_string(it.next()?)?;
    if it.next().is_some() {
        return None;
    }
    Some(feed::RowChange {
        namespace,
        cell,
        table,
        op,
        key,
        row,
        txid,
        at_ms,
        id,
    })
}

fn parse_rewind(it: &mut std::vec::IntoIter<Wire>) -> Option<feed::Rewind> {
    let namespace = wire_string(it.next()?)?;
    let cell = wire_string(it.next()?)?;
    let from_txid = wire_u64(it.next()?)?;
    let to_txid = wire_u64(it.next()?)?;
    let txid = wire_u64(it.next()?)?;
    let target = parse_rewind_target(it.next()?)?;
    let kept = parse_string_list(it.next()?)?;
    let at_ms = wire_u64(it.next()?)?;
    let id = wire_string(it.next()?)?;
    if it.next().is_some() {
        return None;
    }
    Some(feed::Rewind {
        namespace,
        cell,
        from_txid,
        to_txid,
        txid,
        target,
        kept,
        at_ms,
        id,
    })
}

fn parse_op(wire: Wire) -> Option<feed::Op> {
    match wire {
        Wire::Atom(a) if a == "insert" => Some(feed::Op::Insert),
        Wire::Atom(a) if a == "update" => Some(feed::Op::Update),
        Wire::Atom(a) if a == "delete" => Some(feed::Op::Delete),
        _ => None,
    }
}

fn parse_rewind_target(wire: Wire) -> Option<feed::RewindTarget> {
    let Wire::Tuple(items) = wire else {
        return None;
    };
    let mut it = items.into_iter();
    match (it.next(), it.next(), it.next()) {
        (Some(Wire::Atom(tag)), Some(Wire::Int(n)), None) if tag == "txid" => {
            u64::try_from(n).ok().map(feed::RewindTarget::Txid)
        }
        (Some(Wire::Atom(tag)), Some(Wire::Int(n)), None) if tag == "timestamp" => {
            Some(feed::RewindTarget::Timestamp(n))
        }
        _ => None,
    }
}

fn parse_columns(wire: Wire) -> Option<Vec<(String, sql::Value)>> {
    let Wire::List(items) = wire else {
        return None;
    };
    items
        .into_iter()
        .map(|item| {
            let Wire::Tuple(pair) = item else {
                return None;
            };
            let mut it = pair.into_iter();
            match (it.next(), it.next(), it.next()) {
                (Some(col), Some(val), None) => Some((wire_string(col)?, value(val))),
                _ => None,
            }
        })
        .collect()
}

fn parse_string_list(wire: Wire) -> Option<Vec<String>> {
    let Wire::List(items) = wire else {
        return None;
    };
    items.into_iter().map(wire_string).collect()
}

fn wire_string(wire: Wire) -> Option<String> {
    match wire {
        Wire::Bin(b) => Some(String::from_utf8_lossy(&b).into_owned()),
        _ => None,
    }
}

fn wire_u64(wire: Wire) -> Option<u64> {
    match wire {
        Wire::Int(n) => u64::try_from(n).ok(),
        _ => None,
    }
}

pub fn link_cell_v2(l: &mut Linker<State>) -> wasmtime::Result<()> {
    sql::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

pub fn link_feed_v2(l: &mut Linker<State>) -> wasmtime::Result<()> {
    feed::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_feed_page_with_change() {
        let change = Wire::Tuple(vec![
            Wire::atom("change"),
            Wire::text("notes"),
            Wire::text("c1"),
            Wire::text("notes"),
            Wire::atom("insert"),
            Wire::List(vec![Wire::Tuple(vec![Wire::text("id"), Wire::Int(1)])]),
            Wire::List(vec![
                Wire::Tuple(vec![Wire::text("body"), Wire::text("hi")]),
                Wire::Tuple(vec![
                    Wire::text("raw"),
                    Wire::Tuple(vec![Wire::atom("blob"), Wire::Bin(vec![1, 2, 3])]),
                ]),
            ]),
            Wire::Int(42),
            Wire::Int(1_700_000_000_000),
            Wire::text("chg-1"),
        ]);
        let page = parse_feed_page(Wire::Tuple(vec![
            Wire::List(vec![change]),
            Wire::text("pos-2"),
        ]))
        .unwrap();

        assert_eq!(page.next_position.as_deref(), Some("pos-2"));
        let feed::Entry::Change(c) = &page.entries[0] else {
            panic!("expected change");
        };
        assert_eq!(
            (c.namespace.as_str(), c.cell.as_str(), c.txid),
            ("notes", "c1", 42)
        );
        assert_eq!((c.op, c.id.as_str()), (feed::Op::Insert, "chg-1"));
        let row = c.row.as_ref().unwrap();
        assert!(matches!(&row[1].1, sql::Value::Blob(b) if b == &[1, 2, 3]));
    }

    #[test]
    fn parses_feed_page_with_rewind_and_delete() {
        let delete = Wire::Tuple(vec![
            Wire::atom("change"),
            Wire::text("notes"),
            Wire::text("c1"),
            Wire::text("notes"),
            Wire::atom("delete"),
            Wire::List(vec![Wire::Tuple(vec![Wire::text("id"), Wire::Int(1)])]),
            Wire::Nil,
            Wire::Int(43),
            Wire::Int(1_700_000_000_500),
            Wire::text("chg-2"),
        ]);
        let rewind = Wire::Tuple(vec![
            Wire::atom("rewind"),
            Wire::text("notes"),
            Wire::text("c1"),
            Wire::Int(50),
            Wire::Int(40),
            Wire::Int(51),
            Wire::Tuple(vec![Wire::atom("txid"), Wire::Int(40)]),
            Wire::List(vec![Wire::text("_atanor_jobs")]),
            Wire::Int(1_700_000_001_000),
            Wire::text("rew-1"),
        ]);
        let page = parse_feed_page(Wire::Tuple(vec![
            Wire::List(vec![delete, rewind]),
            Wire::Nil,
        ]))
        .unwrap();

        assert_eq!(page.next_position, None);
        assert!(
            matches!(&page.entries[0], feed::Entry::Change(c) if c.op == feed::Op::Delete && c.row.is_none())
        );
        let feed::Entry::Rewind(r) = &page.entries[1] else {
            panic!("expected rewind");
        };
        assert_eq!((r.from_txid, r.to_txid, r.txid), (50, 40, 51));
        assert!(matches!(r.target, feed::RewindTarget::Txid(40)));
        assert_eq!(r.kept, vec!["_atanor_jobs"]);
    }

    #[test]
    fn converts_sql_values_and_rows() {
        assert_eq!(param(&sql::Value::Null), Wire::Nil);
        assert_eq!(param(&sql::Value::Integer(5)), Wire::Int(5));
        assert_eq!(param(&sql::Value::Real(1.5)), Wire::Float(1.5));
        assert_eq!(param(&sql::Value::Text("a".into())), Wire::text("a"));
        assert_eq!(
            param(&sql::Value::Blob(vec![9])),
            Wire::Tuple(vec![Wire::atom("blob"), Wire::Bin(vec![9])])
        );
        assert!(matches!(value(Wire::Float(2.5)), sql::Value::Real(_)));
        assert!(matches!(
            value(Wire::Bin(vec![0xff, 0xfe])),
            sql::Value::Blob(_)
        ));
        assert!(matches!(value(Wire::Nil), sql::Value::Null));

        let parsed = rows(Wire::Tuple(vec![
            Wire::List(vec![Wire::text("x")]),
            Wire::List(vec![Wire::List(vec![Wire::Int(1)])]),
        ]));
        assert_eq!(parsed.columns, vec!["x"]);
        assert_eq!(parsed.rows.len(), 1);
        assert!(rows(Wire::Nil).columns.is_empty());
    }

    #[test]
    fn rejects_malformed_feed_pages() {
        assert!(parse_feed_page(Wire::Nil).is_none());
        assert!(parse_feed_page(Wire::Tuple(vec![Wire::List(vec![]), Wire::Int(1)])).is_none());
        assert!(parse_feed_page(Wire::Tuple(vec![
            Wire::List(vec![Wire::Tuple(vec![Wire::atom("unknown")])]),
            Wire::Nil
        ]))
        .is_none());
        assert!(parse_op(Wire::atom("other")).is_none());
        assert!(
            parse_rewind_target(Wire::Tuple(vec![Wire::atom("txid"), Wire::Int(-1)])).is_none()
        );
        assert!(matches!(
            parse_rewind_target(Wire::Tuple(vec![Wire::atom("timestamp"), Wire::Int(1234)])),
            Some(feed::RewindTarget::Timestamp(1234))
        ));
    }

    #[test]
    fn maps_sql_and_feed_errors() {
        assert!(matches!(
            sql_error("not_granted".into(), "ns".into()),
            sql::Error::NotGranted(_)
        ));
        assert!(matches!(
            sql_error("failed".into(), "boom".into()),
            sql::Error::Failed(_)
        ));
        assert!(matches!(
            feed_error("not_granted".into(), "feed".into()),
            feed::Error::NotGranted(_)
        ));
        assert!(matches!(
            feed_error("failed".into(), "boom".into()),
            feed::Error::Failed(_)
        ));
    }
}
