# Local shelf search

The shelf still uses `localizedStandardContains` on title, artist and album.
The catalog stores two 64-bit masks per row to skip impossible matches.
Renaming a copy replaces its mask. Removing it shifts the remaining rows
and masks together. Restoring a session rebuilds the masks in memory.
The masks hold fingerprints of contiguous runs of three and four lowercased
ASCII bytes. A substring must contain every run from the query. Matching
bits alone never admit a row. The original predicate checks every candidate,
in catalog order, so collisions can add work but cannot manufacture hits.

The shortcut applies to English locales and plain ASCII letters, digits
and spaces. A row with other text always reaches Foundation. Queries with
punctuation, accents, other scripts or fewer than three bytes and searches
in other languages use the full predicate. Empty input returns every row.
Broad matches can still require a full scan. The local import limit remains
500 files.

## Reproduce

```sh
sh scripts/apple-filter.sh
target/apple/filter --parity-only -AppleLocale tr_TR
target/apple/filter --parity-only -AppleLocale sv_SE
target/apple/filter --parity-only -AppleLocale ja_JP
```

Each parity run compares complete ordered results from rebuilt and
incrementally appended catalogs to a direct scan. The 180 queries include
generated mixed-case runs, punctuation, empty input, numeric text, duplicates,
composed and decomposed accents, dotted and dotless I, ligatures, full-width
text, non-Latin scripts and emoji. English, Turkish, Swedish and Japanese
runs passed.

## Host measurements

Apple silicon, macOS 27.0.1, Swift 6.4 with `-O`, English locale. Each
synthetic album has one track. The original workload puts the only
`needle` match at the end. The table gives milliseconds for one index
build and the first filter on that index, followed by 20 warm trials
per size using nearest-rank percentiles. All result checks passed.
The baseline p95 values are from the earlier C1 run at `3b4968f`.
Timing excludes dataset generation, result verification, UI rendering,
I/O and playback.

| Albums | Build | First | p50 | p95 | Worst | Baseline p95 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 500 | 0.047 | 0.021 | 0.004 | 0.004 | 0.005 | 1.855 |
| 1,000 | 0.096 | 0.010 | 0.005 | 0.005 | 0.005 | 3.565 |
| 100,000 | 10.708 | 0.129 | 0.093 | 0.097 | 0.144 | 674.294 |
| 150,000 | 16.841 | 0.449 | 0.404 | 0.474 | 0.555 | 542.215 |
| 250,000 | 30.235 | 0.737 | 0.668 | 0.682 | 0.694 | 862.223 |
| 500,000 | 56.893 | 1.177 | 1.019 | 1.107 | 1.652 | 1,856.548 |
| 1,000,000 | 115.551 | 2.009 | 1.467 | 1.511 | 1.582 | 3,817.442 |

Additional queries used the same prepared catalogs and 20 warm trials.
Each kept the complete order observed by a separate direct scan.

| Albums | Query | Hits | First ms | p50 ms | p95 ms | Worst ms |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1,000 | NÉEDLE | 1 | 4.025 | 4.010 | 4.268 | 4.690 |
| 1,000 | So | 1,000 | 1.177 | 1.139 | 1.231 | 1.307 |
| 1,000 | song | 1,000 | 1.175 | 1.161 | 1.272 | 1.367 |
| 1,000,000 | absent | 0 | 0.634 | 0.592 | 0.628 | 0.630 |
| 1,000,000 | SONG 902184 | 1 | 0.836 | 0.600 | 0.643 | 0.646 |
| 1,000,000 | Artist 172 | 5,780 | 16.980 | 16.822 | 17.040 | 17.072 |

A first experiment used only one 64-bit mask. At one million rows it
gave a 3.119 ms p95 for `needle` but 572.213 ms for `Artist 172`. The
second mask and revised bucket mixing reduce false candidates at a cost
of 16 bytes per row before allocator rounding. Actual array capacity
occupied 8,160 bytes at 500 rows and 22,003,680 at one million. The full
benchmark process peaked at 195,362,816 bytes RSS, including synthetic
tracks, the index and verification. Preparation alone exceeded 100 ms at
one million. Visible search latency during playback, larger multilingual
libraries and physical phone resource use remain unmeasured.
