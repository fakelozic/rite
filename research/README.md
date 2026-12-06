# research/

Every building block of rite is measured before it goes in. When a part can be done more than one
way (writing a file: `write` vs `writev` vs `io_uring` vs `copy_file_range`; a new Linux 7 call vs
the old one; one regex design vs another), the options are tried here first, on real hardware, and
the fastest one that also keeps memory and binary size lowest wins. Results stay here so every
decision can be checked and rerun.

## Layout

One folder per topic (`regex/`, `access/`, `file-write/`, ...), each with:

- `README.md`: the findings, in this order:
  1. **Question**: what we need to decide.
  2. **Options**: every candidate, with sources (docs, papers, source code links).
  3. **Method**: what was measured and how (inputs, sizes, repetitions, warm/cold cache).
  4. **Machine**: kernel version, CPU model, core count, RAM, filesystem. Nothing personal.
  5. **Results**: tables of numbers (time, peak memory, syscalls, binary size added).
  6. **Decision**: what rite uses and why; what would make us revisit it.
- Scripts and small programs that produce the results, runnable again with one command.
- `results/`: raw output of the runs (small text files only).

Each claim is marked **verified** (measured or read in source here), **documented** (from
official docs) or **inferred**.

## Rules

- The repo is public: no user names, home paths, host names, emails or serial numbers in any file.
- No large files: generated inputs go in `.zig-cache/research/` (not committed), and scripts
  recreate them.
- Every test process runs under a memory cap (`prlimit --as=...`) and never in `/tmp`.
- Research runs ahead of the code: a topic is measured before the chunk that needs it starts.
