# Benchmarks

Comparative benchmarks of `zjson` vs `std.json` in `ReleaseFast` (`mode=fast`).

## Environment

- **CPU:** Intel(R) Core(TM) i5-10600KF CPU @ 4.10GHz (12 logical CPUs)
- **Architecture:** `x86_64`
- **OS:** Linux `7.4.0-3-cachyos` (CachyOS)
- **Zig:** `0.17.1`
- **Optimization:** `ReleaseFast` (`-Dbench-optimize=fast`, default for `zig build bench`)

## Methodology

- Test payloads are generated **outside** the timed loops.
- File I/O is excluded from all parse/serialize measurements.
- Each benchmark performs one warmup call followed by **5 independent runs**; the tables report the median and the `Min..Max` spread across runs.
- `std.mem.doNotOptimizeAway` prevents dead-code elimination.
- `Alloc`, `Total Alloc B`, and `Peak Alloc B` are measured in a **separate pass** using `CountingAllocator` so instrumentation does not affect timings. `Peak Alloc B` reports the maximum simultaneously live bytes requested from the passed `Allocator`, **not** total process OS memory (RSS).
- Equivalent allocation semantics are paired side by side:
  - `copy` uses `.copy_strings` (`zjson`) and `.allocate = .alloc_always` (`std.json`).
  - `zero-copy` / `borrow` uses `.borrow_strings` (`zjson`) and `.allocate = .alloc_if_needed` (`std.json`).
- `zjson.extractScalar(early,prefix)*` stops as soon as the target key is parsed near the start of the document. It uses at least `100_000` iterations and reports latency (`ns`) and operations per second (`M op/s`) instead of full-document throughput (`MB/s`).

To reproduce:

```sh
zig build bench
```

## Results

### ~350 B (Small) (2 users, 349 B, 5 runs x 3000 iters)

| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |
| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |
| zjson.parse (copy)                   |      1.39 us |     1.35..1.41     |    251.6 MB/s |     3 |         840 B |         840 B |
| std.json.parseFromSlice (copy)       |      2.00 us |     1.94..2.07     |    174.5 MB/s |     4 |        1601 B |        1601 B |
| zjson.parse (zero-copy)              |      1.25 us |     1.18..1.29     |    280.0 MB/s |     2 |         972 B |         972 B |
| std.json.parseFromSlice (borrow)     |      1.68 us |     1.59..1.78     |    207.4 MB/s |     4 |        1593 B |        1593 B |
| zjson.parseValue (copy)              |      1.77 us |     1.74..1.87     |    197.0 MB/s |     4 |        6572 B |        6572 B |
| std.json.parseFromSlice(Value,copy)  |      2.87 us |     2.86..2.89     |    121.6 MB/s |     5 |        5331 B |        5331 B |
| zjson.parseValue (zero-copy)         |      1.29 us |     1.28..1.30     |    271.5 MB/s |     3 |        5928 B |        5928 B |
| std.json.parseFromSlice(Value,brw)   |      2.89 us |     2.87..2.97     |    120.8 MB/s |     5 |        5331 B |        5331 B |
| zjson.stringify                      |      0.82 us |     0.82..0.84     |    424.2 MB/s |     4 |        1448 B |         984 B |
| std.json.Stringify.valueAlloc        |      0.85 us |     0.84..0.86     |    412.3 MB/s |     4 |        1448 B |         984 B |
| zjson.stringifyPretty                |      1.03 us |     1.03..1.03     |    337.9 MB/s |     3 |        1099 B |         968 B |
| std.json.Stringify (pretty)          |      1.00 us |     0.99..1.01     |    349.4 MB/s |     3 |        1099 B |         968 B |
| zjson.isValid                        |      0.71 us |     0.66..0.74     |    492.6 MB/s |     0 |           0 B |           0 B |
| zjson.validateAs(Dataset)            |      0.82 us |     0.81..0.93     |    423.2 MB/s |     0 |           0 B |           0 B |
| std.json.validate                    |      0.70 us |     0.63..0.72     |    495.2 MB/s |     1 |         129 B |         129 B |
| zjson.extractScalar(full)            |      0.72 us |     0.71..0.72     |    488.1 MB/s |     0 |           0 B |           0 B |
| zjson.extractScalar(early,prefix)*   |     186.2 ns |    185.8..188.5    |   5.37 M op/s |     0 |           0 B |           0 B |
| zjson.minify                         |      0.96 us |     0.93..0.97     |    362.4 MB/s |     4 |        1448 B |         984 B |

### ~1 KB (6 users, 952 B, 5 runs x 1000 iters)

| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |
| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |
| zjson.parse (copy)                   |      3.13 us |     3.09..3.23     |    303.8 MB/s |     4 |        3258 B |        3258 B |
| std.json.parseFromSlice (copy)       |      4.82 us |     4.80..4.84     |    197.5 MB/s |     6 |        6897 B |        6897 B |
| zjson.parse (zero-copy)              |      2.67 us |     2.65..2.67     |    356.8 MB/s |     3 |        2680 B |        2680 B |
| std.json.parseFromSlice (borrow)     |      4.12 us |     4.10..4.29     |    231.3 MB/s |     5 |        4269 B |        4269 B |
| zjson.parseValue (copy)              |      4.26 us |     4.21..4.26     |    223.7 MB/s |     5 |       12806 B |       12806 B |
| std.json.parseFromSlice(Value,copy)  |      7.28 us |     7.24..7.28     |    130.8 MB/s |     6 |       12117 B |       12117 B |
| zjson.parseValue (zero-copy)         |      3.22 us |     3.18..3.56     |    295.8 MB/s |     4 |       12752 B |       12752 B |
| std.json.parseFromSlice(Value,brw)   |      8.41 us |     7.29..12.91    |    113.2 MB/s |     6 |       12117 B |       12117 B |
| zjson.stringify                      |      2.11 us |     2.07..3.68     |    451.1 MB/s |     5 |        3139 B |        2040 B |
| std.json.Stringify.valueAlloc        |      3.34 us |     2.17..4.11     |    284.8 MB/s |     5 |        3139 B |        2040 B |
| zjson.stringifyPretty                |      2.67 us |     2.64..3.09     |    356.5 MB/s |     4 |        2857 B |        1758 B |
| zjson.isValid                        |      1.59 us |     1.58..1.62     |    598.8 MB/s |     0 |           0 B |           0 B |
| zjson.validateAs(Dataset)            |      2.05 us |     2.04..2.13     |    464.8 MB/s |     0 |           0 B |           0 B |
| std.json.validate                    |      1.61 us |     1.60..1.78     |    591.4 MB/s |     1 |         129 B |         129 B |
| zjson.extractScalar(full)            |      1.70 us |     1.69..1.71     |    559.3 MB/s |     0 |           0 B |           0 B |
| zjson.extractScalar(early,prefix)*   |     185.4 ns |    184.8..187.8    |   5.39 M op/s |     0 |           0 B |           0 B |
| zjson.minify                         |      2.48 us |     2.47..2.49     |    384.0 MB/s |     5 |        3139 B |        2040 B |

### ~10 KB (65 users, 10036 B, 5 runs x 200 iters)

| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |
| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |
| zjson.parse (copy)                   |     31.78 us |    31.75..33.17    |    315.8 MB/s |     8 |       54348 B |       54348 B |
| std.json.parseFromSlice (copy)       |     48.15 us |    48.07..48.92    |    208.4 MB/s |     9 |       54525 B |       54525 B |
| zjson.parse (zero-copy)              |     26.64 us |    26.55..27.37    |    376.7 MB/s |     5 |       21256 B |       21256 B |
| std.json.parseFromSlice (borrow)     |     40.48 us |    40.42..41.59    |    247.9 MB/s |     7 |       34581 B |       34581 B |
| zjson.parseValue (copy)              |     51.00 us |    50.79..51.57    |    196.8 MB/s |     8 |      110700 B |      110700 B |
| std.json.parseFromSlice(Value,copy)  |     82.00 us |    81.21..82.06    |    122.4 MB/s |     9 |      108533 B |      108533 B |
| zjson.parseValue (zero-copy)         |     38.26 us |    38.06..38.49    |    262.3 MB/s |     7 |      111584 B |      111584 B |
| std.json.parseFromSlice(Value,brw)   |     83.05 us |    82.43..84.29    |    120.8 MB/s |     9 |      108533 B |      108533 B |
| zjson.stringify                      |     20.92 us |    20.85..21.13    |    479.8 MB/s |     7 |       22367 B |       16703 B |
| std.json.Stringify.valueAlloc        |     21.72 us |    21.66..21.85    |    462.2 MB/s |     7 |       22367 B |       16703 B |
| zjson.stringifyPretty                |     27.05 us |    26.77..27.08    |    371.0 MB/s |     8 |       50161 B |       37953 B |
| std.json.Stringify (pretty)          |     25.87 us |    25.58..26.02    |    388.0 MB/s |     8 |       50161 B |       37953 B |
| zjson.isValid                        |     15.39 us |    15.29..15.42    |    652.3 MB/s |     0 |           0 B |           0 B |
| zjson.validateAs(Dataset)            |     19.79 us |    19.75..20.12    |    507.1 MB/s |     0 |           0 B |           0 B |
| std.json.validate                    |     16.82 us |    16.65..17.09    |    596.8 MB/s |     1 |         129 B |         129 B |
| zjson.extractScalar(full)            |     15.59 us |    15.40..15.65    |    643.8 MB/s |     0 |           0 B |           0 B |
| zjson.extractScalar(early,prefix)*   |     187.4 ns |    186.7..188.0    |   5.34 M op/s |     0 |           0 B |           0 B |
| zjson.minify                         |     24.86 us |    24.56..25.45    |    403.7 MB/s |     7 |       22367 B |       16703 B |

### ~100 KB (630 users, 98522 B, 5 runs x 30 iters)

| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |
| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |
| zjson.parse (copy)                   |    366.17 us |   362.16..371.73   |    269.1 MB/s |    11 |      392432 B |      392432 B |
| std.json.parseFromSlice (copy)       |    539.89 us |   534.16..541.39   |    182.5 MB/s |    12 |      392259 B |      392259 B |
| zjson.parse (zero-copy)              |    310.83 us |   304.08..318.08   |    317.0 MB/s |     8 |      312376 B |      312376 B |
| std.json.parseFromSlice (borrow)     |    427.27 us |   426.27..429.07   |    230.6 MB/s |    10 |      481111 B |      481111 B |
| zjson.parseValue (copy)              |    526.64 us |   526.38..528.10   |    187.1 MB/s |    12 |      800254 B |      800254 B |
| std.json.parseFromSlice(Value,copy)  |    829.83 us |   826.54..859.12   |    118.7 MB/s |    13 |      864255 B |      864255 B |
| zjson.parseValue (zero-copy)         |    421.06 us |   418.59..423.74   |    234.0 MB/s |    11 |      757228 B |      757228 B |
| std.json.parseFromSlice(Value,brw)   |    827.86 us |   821.99..832.63   |    119.0 MB/s |    13 |      864255 B |      864255 B |
| zjson.stringify                      |    221.33 us |   220.30..223.43   |    445.1 MB/s |     9 |      168253 B |      117677 B |
| std.json.Stringify.valueAlloc        |    228.00 us |   227.27..229.50   |    432.1 MB/s |     9 |      168253 B |      117677 B |
| zjson.stringifyPretty                |    288.75 us |   287.92..290.78   |    341.2 MB/s |     9 |      225253 B |      175092 B |
| std.json.Stringify (pretty)          |    280.25 us |   276.82..280.70   |    351.5 MB/s |     9 |      225253 B |      175092 B |
| zjson.isValid                        |    147.40 us |   147.15..147.45   |    668.4 MB/s |     0 |           0 B |           0 B |
| zjson.validateAs(Dataset)            |    189.79 us |   188.77..192.35   |    519.1 MB/s |     0 |           0 B |           0 B |
| std.json.validate                    |    161.02 us |   160.86..161.55   |    611.9 MB/s |     1 |         129 B |         129 B |
| zjson.extractScalar(full)            |    148.17 us |   147.47..148.73   |    664.9 MB/s |     0 |           0 B |           0 B |
| zjson.extractScalar(early,prefix)*   |     185.7 ns |    184.9..186.9    |   5.39 M op/s |     0 |           0 B |           0 B |
| zjson.minify                         |    253.23 us |   252.99..254.68   |    389.1 MB/s |     9 |      168253 B |      117677 B |

### ~1 MB (6300 users, 1003667 B, 5 runs x 5 iters)

| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |
| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |
| zjson.parse (copy)                   |   3662.33 us |  3633.03..3688.64  |    274.1 MB/s |    15 |     4609636 B |     4609636 B |
| std.json.parseFromSlice (copy)       |   5388.47 us |  5363.31..5408.27  |    186.3 MB/s |    16 |     4610305 B |     4610305 B |
| zjson.parse (zero-copy)              |   3105.64 us |  3046.29..3179.13  |    323.2 MB/s |    11 |     3885500 B |     3885500 B |
| std.json.parseFromSlice (borrow)     |   4488.23 us |  4466.22..4630.70  |    223.6 MB/s |    13 |     5877835 B |     5877835 B |
| zjson.parseValue (copy)              |   5608.10 us |  5525.85..5702.40  |    179.0 MB/s |    18 |    10434642 B |    10434642 B |
| std.json.parseFromSlice(Value,copy)  |   8584.85 us |  8414.05..8694.17  |    116.9 MB/s |    18 |     7771767 B |     7771767 B |
| zjson.parseValue (zero-copy)         |   4653.09 us |  4620.92..4712.21  |    215.7 MB/s |    17 |    10562160 B |    10562160 B |
| std.json.parseFromSlice(Value,brw)   |   8618.40 us |  8561.23..8684.40  |    116.5 MB/s |    18 |     7771767 B |     7771767 B |
| zjson.stringify                      |   2247.50 us |  2237.22..2254.14  |    446.6 MB/s |     9 |     1393753 B |     1343177 B |
| std.json.Stringify.valueAlloc        |   2334.62 us |  2324.67..2385.17  |    429.9 MB/s |     9 |     1393753 B |     1343177 B |
| zjson.stringifyPretty                |   4490.26 us |  3116.09..5534.22  |    223.5 MB/s |     9 |     2047339 B |     1997178 B |
| std.json.Stringify (pretty)          |   2946.63 us |  2898.10..3025.80  |    340.6 MB/s |     9 |     2047339 B |     1997178 B |
| zjson.isValid                        |   1485.82 us |  1485.15..1500.19  |    675.5 MB/s |     0 |           0 B |           0 B |
| zjson.validateAs(Dataset)            |   1899.39 us |  1884.51..1933.75  |    528.4 MB/s |     0 |           0 B |           0 B |
| std.json.validate                    |   1636.88 us |  1634.68..1676.26  |    613.2 MB/s |     1 |         129 B |         129 B |
| zjson.extractScalar(full)            |   1486.07 us |  1480.93..1491.80  |    675.4 MB/s |     0 |           0 B |           0 B |
| zjson.extractScalar(early,prefix)*   |     186.6 ns |    185.9..187.8    |   5.36 M op/s |     0 |           0 B |           0 B |
| zjson.minify                         |   2580.64 us |  2557.71..2605.84  |    388.9 MB/s |     9 |     1393753 B |     1343177 B |

### Specialized Workloads (5 runs, median)

| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |
| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |
| numbers[18k] zjson.parse (copy)      |    374.52 us |   370.76..378.64   |    282.8 MB/s |     6 |      190096 B |      190096 B |
| numbers[18k] std.json.parse (copy)   |    698.48 us |   688.99..735.55   |    151.6 MB/s |     8 |      190257 B |      190257 B |
| unicode+esc[2k] zjson.parse (copy)   |    660.67 us |   641.82..667.96   |    248.2 MB/s |    10 |      383120 B |      383120 B |
| unicode+esc[2k] std.json (copy)      |    472.96 us |   470.51..502.27   |    346.8 MB/s |    12 |      384417 B |      384417 B |
| deep(100) zjson.isValid              |      2.72 us |     2.63..2.78     |    221.7 MB/s |     0 |           0 B |           0 B |
| ndjson[10k] zjson.lines              |   5206.42 us |  5198.40..5286.74  |    202.7 MB/s |     5 |        9293 B |        8935 B |
| stream[5k] zjson.iterate             |   5265.01 us |  5159.08..5566.53  |    151.2 MB/s |     5 |       10017 B |        9413 B |

## Key Tradeoffs Observed

- **Where `zjson` leads in these measurements:** typed parsing (`copy` and `zero-copy`), dynamic `Value` parsing, numeric arrays (`numbers[18k]`), zero-allocation `isValid`/`extractScalar`, and bounded-memory streaming (`lines`, `iterate`).
- **Where `std.json` leads in these measurements:** heavy escaped Unicode string decoding (`unicode+esc[2k]`: `346.8` vs `248.2 MB/s`), `std.json.validate` on ~350 B documents (`495.2` vs `426.0–492.6 MB/s`), and pretty-printing (`stringifyPretty` ~3–5% slower at ~350 B–100 KB; 1 MB run showed wide variance `3116..5534 us`).
- **Memory footprint note:** `zjson.parseValue` allocates slightly more bytes than `std.json.parseFromSlice(Value)` on ~350 B and ~1 MB datasets (`10.4 MB` vs `7.8 MB` at 1 MB) due to `StringArrayHashMapUnmanaged` ordering preservation and arena growth steps.
