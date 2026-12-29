use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use hyper::server::conn::Http;
use hyper::service::service_fn;
use hyper::{Body, Method, Request, Response, StatusCode};
use rusqlite::types::ValueRef;
use rusqlite::Connection;
use serde_json::{json, Value};
use tokio::net::TcpListener;

const USAGE: &str = "\
SQLite on Mewz (in-memory database)

  POST /query   one SQL statement in the body; rows or the number of changed rows as JSON
  POST /exec    several SQL statements in the body, run as a batch

  curl -d 'SELECT * FROM llm_models' localhost:1234/query
";

const SEED: &str = "
CREATE TABLE llm_models (name TEXT PRIMARY KEY, developer TEXT, release_year INTEGER);
INSERT INTO llm_models VALUES
  ('GPT-3', 'OpenAI', 2020),
  ('GPT-4', 'OpenAI', 2023),
  ('Llama 2', 'Meta', 2023),
  ('Llama 3', 'Meta', 2024),
  ('Mistral 7B', 'Mistral AI', 2023),
  ('Gemini 1.0', 'Google', 2023),
  ('Claude 3', 'Anthropic', 2024),
  ('DeepSeek-R1', 'DeepSeek', 2025);
";

type Db = Arc<Mutex<Connection>>;

fn to_json(v: ValueRef) -> Value {
    match v {
        ValueRef::Null => Value::Null,
        ValueRef::Integer(i) => json!(i),
        ValueRef::Real(f) => json!(f),
        ValueRef::Text(t) => json!(String::from_utf8_lossy(t)),
        ValueRef::Blob(b) => json!(b.iter().map(|x| format!("{x:02x}")).collect::<String>()),
    }
}

fn query(conn: &Connection, sql: &str) -> rusqlite::Result<Value> {
    let mut stmt = conn.prepare(sql)?;
    if stmt.column_count() == 0 {
        let before = conn.total_changes();
        stmt.execute([])?;
        let changes = conn.total_changes() - before;
        return Ok(json!({ "changes": changes }));
    }
    let columns: Vec<String> = stmt.column_names().iter().map(|c| c.to_string()).collect();
    let n = columns.len();
    let rows = stmt
        .query_map([], |row| {
            (0..n).map(|i| row.get_ref(i).map(to_json)).collect::<rusqlite::Result<Vec<Value>>>()
        })?
        .collect::<rusqlite::Result<Vec<Vec<Value>>>>()?;
    Ok(json!({ "columns": columns, "rows": rows }))
}

fn json_response(status: StatusCode, body: Value) -> Response<Body> {
    Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .body(Body::from(format!("{body}\n")))
        .unwrap()
}

async fn handle(db: Db, req: Request<Body>) -> Result<Response<Body>, hyper::Error> {
    let route = (req.method().clone(), req.uri().path().to_string());
    if route == (Method::GET, "/".to_string()) {
        return Ok(Response::new(Body::from(USAGE)));
    }
    if route.0 != Method::POST || !(route.1 == "/query" || route.1 == "/exec") {
        let mut not_found = Response::default();
        *not_found.status_mut() = StatusCode::NOT_FOUND;
        return Ok(not_found);
    }
    let body = hyper::body::to_bytes(req.into_body()).await?;
    let sql = String::from_utf8_lossy(&body);
    let conn = db.lock().unwrap();
    let result = if route.1 == "/query" {
        query(&conn, &sql)
    } else {
        conn.execute_batch(&sql).map(|_| json!({ "ok": true }))
    };
    Ok(match result {
        Ok(v) => json_response(StatusCode::OK, v),
        Err(e) => json_response(StatusCode::BAD_REQUEST, json!({ "error": e.to_string() })),
    })
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let conn = Connection::open_in_memory()?;
    conn.execute_batch(SEED)?;
    println!("SQLite {} (in-memory)", rusqlite::version());
    let db: Db = Arc::new(Mutex::new(conn));

    let addr = SocketAddr::from(([0, 0, 0, 0], 1234));
    let listener = TcpListener::bind(addr).await?;
    println!("Listening on http://{}", addr);

    loop {
        let (stream, _) = listener.accept().await?;
        let db = db.clone();
        tokio::task::spawn(async move {
            if let Err(err) = Http::new()
                .serve_connection(stream, service_fn(move |req| handle(db.clone(), req)))
                .await
            {
                println!("Error serving connection: {:?}", err);
            }
        });
    }
}
