use std::hash::Hash;
use std::time::Instant;

fn str_key(id: usize) -> [u8; 12] {
    let mut bytes = *b"key/00000000";
    for j in 0..8 {
        bytes[11-j] = b"0123456789abcdef"[(id >> (4*j)) & 15];
    }
    bytes
}

fn bench<K: Eq + Hash>(n: usize, key: impl Fn(usize) -> K) {
    let deletes = if n == 10_000_000 { 8 } else { 128 };
    let start = Instant::now();
    let mut m = hashbrown::HashMap::with_capacity(n);
    for i in 0..n { m.insert(key(i * 53 % n), (i + 1) as u64); }
    let insert = start.elapsed().as_nanos();
    let start = Instant::now();
    let mut hit = 0;
    for i in 0..n { hit += m.get(&key(i * 31 % n)).copied().unwrap_or_default(); }
    let ht = start.elapsed().as_nanos();
    let start = Instant::now();
    let mut miss = 0;
    for i in 0..n { miss += m.get(&key(n + i * 31 % n)).copied().unwrap_or_default(); }
    let mt = start.elapsed().as_nanos();
    let start = Instant::now();
    let walk: u64 = m.values().sum();
    let it = start.elapsed().as_nanos();
    let start = Instant::now();
    for i in 0..deletes { assert!(m.remove(&key((i * n / deletes) * 53 % n)).is_some()); }
    let dt = start.elapsed().as_nanos();
    let start = Instant::now();
    let after: u64 = m.values().sum();
    let at = start.elapsed().as_nanos();
    let expected = (n * (n + 1) / 2) as u64;
    assert_eq!((hit, miss, walk, m.len()), (expected, 0, expected, n - deletes));
    assert_eq!(after, expected - (0..deletes).map(|i| (i * n / deletes + 1) as u64).sum::<u64>());
    println!("insert={insert} hit={ht} miss={mt} iterate={it} delete={dt} after={at} sum={after}");
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let n: usize = args[2].parse().unwrap();
    match args[1].as_str() {
        "int" => bench(n, |i| i as u64 * 4096 + 1),
        "str" => bench(n, str_key),
        _ => panic!("expected int or str"),
    }
}
