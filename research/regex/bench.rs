use std::{fmt::Write, hint::black_box, time::Instant};

use regex_automata::{util::prefilter::Prefilter, MatchKind};
#[cfg(feature = "lazy")]
use regex_automata::hybrid::regex::Regex as Engine;
#[cfg(feature = "pike")]
use regex_automata::nfa::thompson::pikevm::PikeVM as Engine;

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let case = &args[1];
    let use_prefilter = args[2] == "prefix";
    let (pattern, prefix) = match case.as_str() {
        "rare-literal" => ("ERROR", "ERROR"),
        "fields" => (r"level=(?:WARN|ERROR) service=(?:auth|api) code=[45][0-9]{2}", "level="),
        "anchored" => (r"(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+", "2026-"),
        "absent" => (r"request_id=[0-9a-f]{16}[^\n]*expired", "request_id="),
        _ => panic!("unknown case"),
    };
    let (log, lines) = make_log();
    let start = Instant::now();
    let prefilter = use_prefilter.then(|| Prefilter::new(MatchKind::LeftmostFirst, &[prefix]).unwrap());
    #[cfg(feature = "pike")]
    let engine = Engine::builder()
        .configure(Engine::config().prefilter(prefilter))
        .build(pattern).unwrap();
    #[cfg(feature = "lazy")]
    let engine = Engine::builder()
        .dfa(regex_automata::hybrid::dfa::DFA::config().prefilter(prefilter))
        .build(pattern).unwrap();
    let build_ns = start.elapsed().as_nanos();
    let mut cache = engine.create_cache();
    let mut scan = || {
        engine.find_iter(&mut cache, black_box(log.as_bytes()))
            .fold((0_u64, 0_u64), |(count, hash), m| {
                (count + 1, hash.wrapping_mul(31).wrapping_add(m.start() as u64)
                    .wrapping_mul(31).wrapping_add(m.end() as u64))
            })
    };
    let expected = scan();
    let mut times = [0; 7];
    for time in &mut times {
        let start = Instant::now();
        let found = black_box(scan());
        *time = start.elapsed().as_nanos();
        assert_eq!(found, expected);
    }
    let backend = if cfg!(feature = "pike") { "pike" } else { "lazy" };
    println!("backend={backend} case={case} mode={} lines={lines} bytes={} matches={} span_hash={:016x} build_ns={build_ns} cache_heap_bytes={} scan_ns={times:?}",
        args[2], log.len(), expected.0, expected.1, cache.memory_usage());
}

fn make_log() -> (String, usize) {
    const LINES: usize = 131_072;
    let mut log = String::with_capacity(LINES * 120);
    for i in 0..LINES {
        let (level, service, code) = if i % 4096 == 0 {
            ("ERROR", "auth", 503)
        } else if i % 37 == 0 {
            ("WARN", "api", 429)
        } else {
            ("INFO", "web", 200)
        };
        writeln!(
            log,
            "2026-12-06T12:34:56Z level={level} service={service} code={code} request_id={i:016x} path=/v1/jobs msg=processed request"
        ).unwrap();
    }
    (log, LINES)
}
