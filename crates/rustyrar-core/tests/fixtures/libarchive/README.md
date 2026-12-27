# CAB and LHA samples

No tool on a Mac makes CAB or LHA files, so these come from libarchive's own test data. They are
under the licence in `COPYING`, a copy of the one in that repository.

- Repository: https://github.com/libarchive/libarchive
- Commit: 313aa1fa10b657de791e3202c168a6c833bc3543 (version 3.7.4)
- Folder: `libarchive/test`. There they are uuencoded and named `test_read_format_NAME.uu`; here
  they are decoded and otherwise unchanged.

| File | What it shows | SHA-256 |
|---|---|---|
| `cab_1.cab` | no compression | `0672797c111fca020fefe1b4b86de410f0eed36b52482a5bd282527392124d0e` |
| `cab_2.cab` | MSZIP compression | `c1a19b9c5f0d185079292ebb7ac0378e773d5ffd92e3b118c111178200064d85` |
| `cab_3.cab` | LZX compression | `e0e679fc38b64ee633dd9d162518f498f70252a10b7670ec7932dfe750cbcea8` |
| `cab_filename_cp932.cab` | names in an old Japanese encoding, not marked as such | `8ec3c22099c581595f48ad21fa2bfbdbb7026a21a9f2958375532b826e4cd805` |
| `lha_header0.lzh` | level 0 headers, folders, links and modes, lh5 compression | `286b32e0f5c98016944681e4694b0c7be5c0575570c876d6fc63195a09d3c508` |
| `lha_header2.lzh` | the same with level 2 headers | `12bcc4b3e8ac6f81af82f4dc191133fb1cdc1b802e1c63f710c294a463f457c7` |
| `lha_filename_cp932.lzh` | names in an old Japanese encoding, marked as such | `c94008b2e0202872a61a48db1815fa09cb9f7f93e754d989d2e26d0e20bf699f` |
| `lha_filename_utf16.lzh` | names in UTF-16 | `74a780be3a808b4ba98a14949ea2c40ec06a9b58b1b895897b0502b8da19cabd` |
| `lha_withjunk.lzh` | other data after the end of the archive | `35fa46a93d8fb0c1697afcc8c0aea0ad355e37296cfda8e87e36d6f61ea8f4cd` |
