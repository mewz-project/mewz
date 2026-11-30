# sqlite_server

An HTTP server that runs SQL against an in-memory [SQLite](https://sqlite.org) database
(rusqlite with the bundled SQLite). The database starts with a table `llm_models`.

- `POST /query`: runs one SQL statement from the request body and returns the rows, or the
  number of changed rows, as JSON
- `POST /exec`: runs several SQL statements from the request body as a batch

## How to run on Mewz

Building SQLite into Wasm needs a C compiler for WASI. Install
[wasi-sdk](https://github.com/WebAssembly/wasi-sdk) (here in `/opt/wasi-sdk`), then build the
program into Wasm:

```sh
cd examples/sqlite_server
WASI_SDK=/opt/wasi-sdk
CC_wasm32_wasip1=$WASI_SDK/bin/clang AR_wasm32_wasip1=$WASI_SDK/bin/llvm-ar \
CFLAGS_wasm32_wasip1=--sysroot=$WASI_SDK/share/wasi-sysroot \
LIBSQLITE3_FLAGS=-DSQLITE_TEMP_STORE=3 \
  cargo build --release --target wasm32-wasip1
```

`SQLITE_TEMP_STORE=3` keeps SQLite's temporary files in memory as well.

Then, convert it into a native object file with Wasker.

```sh
wasker target/wasm32-wasip1/release/sqlite_server.wasm
```

Now you can run it on Mewz.

```sh
cd ../..
zig build -Dapp-obj=examples/sqlite_server/wasm.o run
```

You can access the server at `localhost:1234`.

```sh
curl -d 'SELECT * FROM llm_models' localhost:1234/query
curl -d "INSERT INTO llm_models VALUES ('Qwen2', 'Alibaba', 2024)" localhost:1234/query
curl -d 'SELECT developer, count(*) FROM llm_models GROUP BY developer' localhost:1234/query
curl -d 'CREATE TABLE t(x); INSERT INTO t VALUES (1), (2);' localhost:1234/exec
```
