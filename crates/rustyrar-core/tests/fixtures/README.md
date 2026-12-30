# Samples for the tests

- `libarchive/`: CAB and LHA files, see the README there.
- `two-streams.xz`: made here with XZ Utils from 73,000 bytes of pseudo-random runs. The first
  stream has three blocks (`xz --check=crc64 --lzma2=dict=64KiB --block-size=30000 -T2`), then come
  four zeros, and the second has one (`xz --check=sha256 --x86 --lzma2=dict=8MiB`).
- `folder_names.json`: pairs of an archive name and the folder for "Extract to". Read by the Rust
  test `folder_names` and by the Swift menu tests, so that both sides give the same names.
