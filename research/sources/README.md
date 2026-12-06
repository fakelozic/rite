# Reading real implementations

Notes from reading other languages' source code and issue trackers before designing a part of
rite (how Go, CPython, Rust, Node, Bun, Nushell and others solve the same problem). Each finding
cites `path:line` in that project's public repo and led to an API change or a test in rite.

These predate the per-topic layout in `../README.md`; new findings go into the topic's own folder.

- [proc-fs.md](proc-fs.md): running processes and file operations.
- [json-and-tasks.md](json-and-tasks.md): JSON decoding, and the real agent tasks for the AI test.
