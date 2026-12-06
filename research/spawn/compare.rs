use std::fs;
use std::hint::black_box;
use std::process::{Command, Stdio};
use std::time::Instant;

fn proc_kib(key: &str) -> usize {
    let text = fs::read_to_string("/proc/self/status").unwrap();
    text.lines()
        .find_map(|line| line.strip_prefix(key))
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .parse()
        .unwrap()
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let mib: usize = args[2].parse().unwrap();
    let count: usize = args[3].parse().unwrap();
    let width: usize = args[4].parse().unwrap();
    let bytes = (mib * 1048576).saturating_sub(proc_kib("VmRSS:") * 1024);
    let mut pad = vec![0u8; bytes];
    for (page, offset) in (0..bytes).step_by(4096).enumerate() {
        pad[offset] = page as u8;
    }
    let resident = proc_kib("VmRSS:");
    let mut samples = Vec::with_capacity(count);
    let value;
    let begin = Instant::now();
    if args[1] == "capture" {
        let output = Command::new(&args[5])
            .args(["emit", &args[6]])
            .stdin(Stdio::null())
            .output()
            .unwrap();
        value = output.stdout.len() + output.stderr.len();
        assert_eq!(value, args[6].parse().unwrap());
        assert!(output.status.success());
        assert_eq!(output.stdout.first(), Some(&b'x'));
        assert_eq!(output.stderr.last(), Some(&b'x'));
    } else {
        for first in (0..count).step_by(width) {
            let mut pending = Vec::with_capacity(width);
            for _ in 0..width.min(count - first) {
                let before = Instant::now();
                let mut child = Command::new("/bin/true")
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .unwrap();
                if width == 1 {
                    assert!(child.wait().unwrap().success());
                } else {
                    pending.push(child);
                }
                samples.push(before.elapsed().as_nanos());
            }
            for mut child in pending {
                assert!(child.wait().unwrap().success());
            }
        }
        value = count;
    }
    let elapsed = begin.elapsed().as_nanos();
    samples.sort_unstable();
    let (p50, p95) = if samples.is_empty() {
        ("-".to_owned(), "-".to_owned())
    } else {
        (
            samples[(count - 1) / 2].to_string(),
            samples[(count * 95 - 1) / 100].to_string(),
        )
    };
    println!(
        "{elapsed}\t{}\t{resident}\t{p50}\t{p95}\t{value}\t-",
        proc_kib("VmHWM:")
    );
    black_box(&pad);
}
