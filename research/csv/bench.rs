use csv::{ByteRecord, ReaderBuilder, StringRecord};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mode = std::env::args().nth(1).unwrap();
    let input = std::env::args_os().nth(2).unwrap();
    let mut reader = ReaderBuilder::new()
        .has_headers(false)
        .buffer_capacity(65536)
        .nfa(mode == "nfa")
        .from_path(input)?;
    let mut raw = ByteRecord::new();
    let mut utf8 = StringRecord::new();
    let mut rows = 0u64;
    let mut fields = 0u64;
    let mut bytes = 0u64;
    let mut edges = 0u64;
    loop {
        let record = if mode == "utf8" {
            if !reader.read_record(&mut utf8)? {
                break;
            }
            utf8.as_byte_record()
        } else {
            if !reader.read_byte_record(&mut raw)? {
                break;
            }
            &raw
        };
        rows += 1;
        fields += record.len() as u64;
        for cell in record {
            bytes += cell.len() as u64;
            if let Some(first) = cell.first() {
                edges += u64::from(*first) + u64::from(*cell.last().unwrap());
            }
        }
    }
    println!("{rows} {fields} {bytes} {edges}");
    Ok(())
}
