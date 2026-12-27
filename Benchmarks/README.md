# ClipNest loopback benchmark

Run from the repository root on macOS with Apple Swift 6.4 or later and the Go toolchain specified by ClipNestCoreGo. Both release builds use the benchmark source from the current checkout. The comparison uses the ClipNestCore sources and bundled libraries from `6a4d2cb` as the baseline.

```sh
set -eu
bench_dir=$(mktemp -d "${TMPDIR:-/tmp}/clipnest-benchmark.XXXXXX")
trap 'rm -rf "$bench_dir"' EXIT
mkdir "$bench_dir/baseline"
git archive 6a4d2cb Packages/ClipNestCore Packages/ClipNestCoreGo | tar -x -C "$bench_dir/baseline"

build_benchmark() {
  package_path=$1
  build_dir=$2
  executable=$3
  swift build -c release --package-path "$package_path" \
    --scratch-path "$build_dir" --target ClipNestCore
  xcrun swiftc -parse-as-library -O -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
    -I Packages/ClipNestCore/Sources/ClipNestSQLite \
    -I "$build_dir/release" -I "$build_dir/release/include" -L "$build_dir/release" \
    Benchmarks/ClipNestBenchmark.swift \
    "$build_dir/release/ClipNestCore.o" "$build_dir/release/libclipnest_ffi.a" -lsqlite3 -o "$executable"
}

build_benchmark "$bench_dir/baseline/Packages/ClipNestCore" "$bench_dir/baseline-build" "$bench_dir/baseline-bin"
build_benchmark Packages/ClipNestCore "$bench_dir/current-build" "$bench_dir/current-bin"

capture_source="$PWD/Benchmarks/ClipNestCapture.go"
build_capture() (
  cd "$1"
  go build -o "$2" "$capture_source"
)
build_capture "$bench_dir/baseline/Packages/ClipNestCoreGo" "$bench_dir/baseline-capture"
build_capture Packages/ClipNestCoreGo "$bench_dir/current-capture"

for run in 1 2 3 4 5 6 7; do
  printf '\nRun %s baseline\n' "$run"
  "$bench_dir/baseline-bin"
  "$bench_dir/baseline-capture"
  printf 'Run %s current\n' "$run"
  "$bench_dir/current-bin"
  "$bench_dir/current-capture"
done
```

- The local encrypted LAN tests exercise capture, send, receive, two persistent writes and both history reads. They use 200 seeded entries, local TLS-PSK connections and independent JSON and SQLite stores. Connection setup finishes before timing. The benchmark opens independent connections to verify both stores after the transfer. Each SQLite fixture includes the database and any WAL sidecar. The printed setup time begins before creating the transports and coordinators. The combined time ends after both history reads.
- The Big Bang test measures URL and line-mode detection, smart tokenization and reassembly of the entire selection for a 4,133-byte data URI. Compare the token count and digest across builds. The program checks the source ranges and selected text on each run.
- The warm search test checks all 50 expected matches on each of 100 searches of the same history. The initial query runs before timing. The history read tests cover 100 calls to one store or 100 separate instances.
- The Go capture test repeats the latest text 100 times with 200 history entries, three pinned items and 100 thumbnails of 16 KiB each. It checks the returned ID and verifies the file contents after the loop.
- For the fixed five-operation workload, sum the first ms value on the lines beginning with `big_bang`, `thumb=16384`, `search_warm store=sqlite`, `sync_short store=sqlite` and `sync_data_uri store=sqlite` in each run. Divide the median baseline total by the median current total. Compare the token count and digest before accepting the results.
- Compare medians and ranges across the seven pairs for each operation. Rendering, clipboard polling, Wi-Fi, the public relay and iCloud run outside this benchmark.

## Historical comparison on December 16, 2026

The same 12-core arm64 Mac ran both Release builds on macOS 27.3 with Apple Swift 6.4.4. All seven alternating pairs passed the delivery, persistence and history checks. Times are medians in milliseconds with the observed minimum and maximum in parentheses. Speedup is the ratio of the two medians.

| Workload | `643a6d3` (ms) | Updated (ms) | Speedup |
| --- | ---: | ---: | ---: |
| One sync, 16 KiB Base64 data URI plus prefix | 4883.256 (4874.425–4950.551) | 7.753 (7.629–7.788) | 629.85× |
| 100 reads on one warm store | 187.380 (184.245–190.984) | 0.351 (0.346–0.359) | 533.85× |
| One sync, 45-byte plain text | 12.992 (12.791–15.944) | 8.170 (7.984–8.399) | 1.59× |
| 100 first reads on separate stores | 186.540 (184.076–188.304) | 136.477 (134.241–137.545) | 1.37× |

The original classifier repeatedly scanned long runs of potential email characters. The new check only needs the character immediately before `@` to decide whether an email substring exists. Warm reads reuse a validated snapshot and its most recent prefix. First reads still decode the JSON file, and every new clip still requires two persistent writes in this benchmark. The OS file cache may be warm for both builds.

These timings exclude clipboard polling, connection setup, UI rendering, real Wi-Fi, the public relay and CloudKit. They describe the four workloads independently. They do not establish an app-wide multiplier.
