use std::collections::HashSet;
use std::hash::{BuildHasher, Hasher};
use std::hint::black_box;
use std::time::Instant;

use rapidhash::v3::{RapidSecrets, DEFAULT_RAPID_SECRETS, rapidhash_v3_seeded};

const SEED: u64 = 0x34ffa3d756e11c94;
const WY_SECRET: [u64; 4] = [
    0xa0761d6478bd642f, 0xe7037ed1a0b428db, 0x8ebc6af09c88c6e3, 0x589965cc75374cc3,
];

fn digest(mut h: impl Hasher, input: &[u8]) -> u64 {
    h.write(input);
    h.finish()
}

fn measure(name: &str, seeded: bool, h: impl Fn(&[u8]) -> u64) {
    let mut data = vec![0_u8; 65536];
    let mut rng = 177_u64;
    for b in &mut data {
        rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
        *b = (rng >> 56) as u8;
    }
    for len in [4, 8, 12, 16, 24, 32, 64, 256, 4096] {
        let iterations = 3_000_000 / (1 + len / 32);
        let mut sum = 0_u64;
        let start = Instant::now();
        for i in 0..iterations {
            let offset = (i * 173) & (32768 - 1);
            sum = sum.wrapping_add(h(black_box(&data[offset..offset + len])));
        }
        println!("hash={name} seeded={} len={len} count={iterations} ns={} sum={sum}",
                 u8::from(seeded), start.elapsed().as_nanos());
    }
    if !seeded { return; }
    for (family, label) in ["seq", "stride4096", "upper32", "shared_prefix"].into_iter().enumerate() {
        const N: usize = 100_000;
        const B: usize = 1 << 17;
        let mut low = vec![0_u32; B];
        let mut high = vec![0_u32; B];
        let mut unique = HashSet::with_capacity(N);
        let mut truncated = HashSet::with_capacity(N);
        let mut key = [0_u8; 12];
        for i in 0..N as u64 {
            let hash = match family {
                0 => h(&i.to_le_bytes()),
                1 => h(&(i << 12).to_le_bytes()),
                2 => h(&(i << 32).to_le_bytes()),
                _ => {
                    key[..8].copy_from_slice(b"root/xx/");
                    key[8..].copy_from_slice(&(i as u32).to_be_bytes());
                    h(&key)
                }
            };
            low[(hash as usize) & (B - 1)] += 1;
            high[(hash >> (64-17)) as usize] += 1;
            unique.insert(hash);
            truncated.insert(hash as u32);
        }
        let stats = |bins: &[u32]| {
            let collisions = bins.iter().map(|x| x.saturating_sub(1)).sum::<u32>();
            (collisions, *bins.iter().max().unwrap())
        };
        let (lc, lm) = stats(&low);
        let (hc, hm) = stats(&high);
        println!("quality={name} family={label} count={N} buckets={B} low_extra={lc} low_max={lm} high_extra={hc} high_max={hm} repeat64={} repeat32={}",
                 N - unique.len(), N - truncated.len());
    }
}

fn main() {
    for seeded in [false, true] {
        let seed = black_box(if seeded { SEED } else { 0 });
        let rapid = if seeded { RapidSecrets::seed(seed) } else { DEFAULT_RAPID_SECRETS };
        let a = if seeded {
            ahash::RandomState::with_seeds(seed, seed.rotate_left(17), !seed, seed.rotate_right(13))
        } else {
            ahash::RandomState::with_seeds(0, 0, 0, 0)
        };
        let fold = foldhash::fast::FixedState::with_seed(seed);
        measure("wyhash-final3", seeded, |s| wyhash::final3::wyhash(s, seed, WY_SECRET));
        measure("rapidhash-v3", seeded, |s| rapidhash_v3_seeded(s, &rapid));
        measure("foldhash-fast", seeded, |s| digest(fold.build_hasher(), s));
        measure(if cfg!(target_feature = "aes") { "ahash-aes" } else { "ahash-portable" },
                seeded, |s| digest(a.build_hasher(), s));
        measure("fxhash", seeded, |s| digest(rustc_hash::FxHasher::with_seed(seed as usize), s));
        measure("siphash13", seeded, |s| {
            let second = if seeded { !seed } else { 0 };
            digest(siphasher::sip::SipHasher13::new_with_keys(seed, second), s)
        });
        measure("fxhash-u64", seeded, |s| {
            let mut h = rustc_hash::FxHasher::with_seed(seed as usize);
            if let Ok(bytes) = <[u8; 8]>::try_from(s) {
                h.write_u64(u64::from_le_bytes(bytes));
                h.finish()
            } else {
                digest(h, s)
            }
        });
    }
}
