// SPDX-License-Identifier: MPL-2.0
use regex::{Match, Regex};
use std::{fs, hint::black_box, time::Instant};

type Digest = (u64, u64, u64);

fn digest(hash: u64, m: Option<Match<'_>>) -> u64 {
    let (start, end) = m.map(|m| (m.start() as u64, m.end() as u64))
        .unwrap_or((u64::MAX, u64::MAX));
    hash.wrapping_mul(31).wrapping_add(start).wrapping_mul(31).wrapping_add(end)
}

fn scan(re: &Regex, hay: &str, groups: bool) -> Digest {
    let (mut count, mut spans, mut captures) = (0, 0, 0);
    if groups {
        for m in re.captures_iter(hay) {
            count += 1;
            spans = digest(spans, m.get(0));
            for i in 1..m.len() {
                captures = digest(captures, m.get(i));
            }
        }
    } else {
        for m in re.find_iter(hay) {
            count += 1;
            spans = digest(spans, Some(m));
        }
    }
    (count, spans, captures)
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let hay = fs::read_to_string(&args[1]).unwrap();
    let start = Instant::now();
    let re = Regex::new(&args[2]).unwrap();
    let build_ns = start.elapsed().as_nanos();
    let groups = args[3] == "groups";
    let expected = scan(&re, &hay, groups);
    let mut times = [0; 7];
    for time in &mut times {
        let start = Instant::now();
        let found = black_box(scan(&re, black_box(&hay), groups));
        *time = start.elapsed().as_nanos();
        assert_eq!(found, expected);
    }
    println!(
        "matches={} span_hash={:016x} capture_hash={:016x} build_ns={build_ns} bytes={} scan_ns={times:?}",
        expected.0, expected.1, expected.2, hay.len()
    );
}
