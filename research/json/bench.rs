use serde::Deserialize;
use simd_json::prelude::*;
use std::env;
use std::fs;

#[derive(Deserialize)]
struct Row {
    id: i64,
    name: String,
    ok: bool,
    values: Vec<f64>,
}

#[derive(Deserialize)]
struct Reply {
    items: Vec<Row>,
}

#[derive(Default)]
struct Digest {
    count: u64,
    sum: i64,
}

impl Digest {
    fn add(
        &mut self,
        id: i64,
        name: &str,
        ok: bool,
        len: usize,
        values: impl Iterator<Item = f64>,
    ) {
        let bytes = name.as_bytes();
        self.count += 1;
        self.sum += id
            + i64::from(ok)
            + (3 * bytes.len() + 7 * len) as i64
            + i64::from(bytes[0])
            + i64::from(bytes[bytes.len() - 1]);
        self.sum += values.map(|n| (n * 8.0) as i64).sum::<i64>();
    }

    fn typed(&mut self, row: &Row) {
        self.add(
            row.id,
            &row.name,
            row.ok,
            row.values.len(),
            row.values.iter().copied(),
        );
    }

    fn serde(&mut self, row: &serde_json::Value) {
        let values = row["values"].as_array().unwrap();
        self.add(
            row["id"].as_i64().unwrap(),
            row["name"].as_str().unwrap(),
            row["ok"].as_bool().unwrap(),
            values.len(),
            values.iter().map(|n| n.as_f64().unwrap()),
        );
    }

    fn simd(&mut self, row: &simd_json::BorrowedValue) {
        let values = row["values"].as_array().unwrap();
        self.add(
            row["id"].as_i64().unwrap(),
            row["name"].as_str().unwrap(),
            row["ok"].as_bool().unwrap(),
            values.len(),
            values.iter().map(|n| n.as_f64().unwrap()),
        );
    }
}

fn main() {
    let args: Vec<_> = env::args().collect();
    let (backend, mode, shape) = (args[1].as_str(), args[2].as_str(), args[3].as_str());
    let mut data = fs::read(&args[4]).unwrap();
    let mut digest = Digest::default();
    let mut buffers = simd_json::Buffers::new(0);
    let mut parse =
        |input: &mut [u8], lines| match (backend, mode, lines) {
            ("serde", "typed", false) => {
                let reply: Reply = serde_json::from_slice(input).unwrap();
                for row in &reply.items {
                    digest.typed(row);
                }
            }
            ("simd", "typed", false) => {
                let reply: Reply =
                    simd_json::serde::from_slice_with_buffers(input, &mut buffers).unwrap();
                for row in &reply.items {
                    digest.typed(row);
                }
            }
            ("serde", "typed", true) => digest.typed(&serde_json::from_slice(input).unwrap()),
            ("simd", "typed", true) => digest
                .typed(&simd_json::serde::from_slice_with_buffers(input, &mut buffers).unwrap()),
            ("serde", "tree", false) => {
                let root: serde_json::Value = serde_json::from_slice(input).unwrap();
                for row in root["items"].as_array().unwrap() {
                    digest.serde(row);
                }
            }
            ("simd", "tree", false) => {
                let root = simd_json::to_borrowed_value_with_buffers(input, &mut buffers).unwrap();
                for row in root["items"].as_array().unwrap() {
                    digest.simd(row);
                }
            }
            ("serde", "tree", true) => digest.serde(&serde_json::from_slice(input).unwrap()),
            ("simd", "tree", true) => digest
                .simd(&simd_json::to_borrowed_value_with_buffers(input, &mut buffers).unwrap()),
            _ => panic!("invalid benchmark mode"),
        };
    if shape == "lines" {
        for line in data
            .split_mut(|&b| b == b'\n')
            .filter(|line| !line.is_empty())
        {
            parse(line, true);
        }
    } else {
        parse(&mut data, false);
    }
    println!("{} {}", digest.count, digest.sum);
}
