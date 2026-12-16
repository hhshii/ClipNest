# ClipNest loopback benchmark

Run from the repository root on macOS with Apple Swift 6.4 or later. Both release builds use the benchmark source from the current checkout. The original library comes from `643a6d3`.

```sh
set -eu
bench_dir=$(mktemp -d "${TMPDIR:-/tmp}/clipnest-benchmark.XXXXXX")
trap 'rm -rf "$bench_dir"' EXIT
mkdir "$bench_dir/baseline"
git archive 643a6d3 Packages/ClipNestCore | tar -x -C "$bench_dir/baseline"

build_benchmark() {
  package_path=$1
  build_dir=$2
  executable=$3
  shift 3
  swift build -c release --build-system swiftbuild --package-path "$package_path" \
    --scratch-path "$build_dir" --target ClipNestCore
  xcrun swiftc -parse-as-library -O -swift-version 6 -target "$(uname -m)-apple-macosx15.0" "$@" \
    -I "$build_dir/release" Benchmarks/ClipNestBenchmark.swift \
    "$build_dir/release/ClipNestCore.o" -o "$executable"
}

build_benchmark "$bench_dir/baseline/Packages/ClipNestCore" "$bench_dir/baseline-build" "$bench_dir/baseline-bin" -D BASELINE
build_benchmark Packages/ClipNestCore "$bench_dir/current-build" "$bench_dir/current-bin"

for run in 1 2 3 4 5 6 7; do
  printf '\nRun %s baseline\n' "$run"
  "$bench_dir/baseline-bin"
  printf 'Run %s current\n' "$run"
  "$bench_dir/current-bin"
done
```

- Use the median `sync_data_uri` time for the 100× comparison. It includes capture, end-to-end encryption, native TCP send and receive, decryption, both file-backed upserts, and both `recentItems` calls. The input has a 16 KiB Base64 payload plus the data URI prefix. `sync_short` measures the same path for a short text clip.
- Both versions connect explicitly to `127.0.0.1` with Bonjour disabled. The current version uses a loopback-only listener and production TLS-PSK credentials. The original TCP listener keeps its default interface binding and uses end-to-end envelope encryption. Connection establishment and the TLS handshake finish before timing.
- Each process creates a fresh in-memory master key and seeds 200 synthetic items in temporary files. After timing, it verifies the captured, delivered, and listed items and checks that both reopened stores contain the new item and the newest 199 seed items, matching the default retention limit. `recent_warm` and `recent_first_read` each cover 100 history reads with a limit of 120. A failed assertion or a 60-second process deadline exits with an error.

## Local results on December 16, 2026

The same 12-core arm64 Mac ran both Release builds on macOS 27.3 with Apple Swift 6.4.4. All seven alternating pairs passed the delivery, persistence and history checks. Times are medians in milliseconds with the observed minimum and maximum in parentheses. Speedup is the ratio of the two medians.

| Workload | `643a6d3` (ms) | Updated (ms) | Speedup |
| --- | ---: | ---: | ---: |
| One sync, 16 KiB Base64 data URI plus prefix | 4883.256 (4874.425–4950.551) | 7.753 (7.629–7.788) | 629.85× |
| 100 reads on one warm store | 187.380 (184.245–190.984) | 0.351 (0.346–0.359) | 533.85× |
| One sync, 45-byte plain text | 12.992 (12.791–15.944) | 8.170 (7.984–8.399) | 1.59× |
| 100 first reads on separate stores | 186.540 (184.076–188.304) | 136.477 (134.241–137.545) | 1.37× |

The original classifier repeatedly scanned long runs of potential email characters. The new check only needs the character immediately before `@` to decide whether an email substring exists. Warm reads reuse a validated snapshot and its most recent prefix. First reads still decode the JSON file, and every new clip still requires two persistent writes in this benchmark. The OS file cache may be warm for both builds.

These timings exclude clipboard polling, connection setup, UI rendering, real Wi-Fi, the public relay and CloudKit. They describe the four workloads independently. They do not establish an app-wide multiplier.
