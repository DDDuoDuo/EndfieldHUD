//! Bounded RFC 1951 raw DEFLATE decoder matching Apple's `COMPRESSION_ZLIB`
//! path in `WorldMapBinaryReader.decompress`.

use crate::Status;

const MAX_BITS: usize = 15;
const FAST_BITS: u32 = 9;
const FAST_MASK: u64 = (1u64 << FAST_BITS) - 1;
const FAST_SIZE: usize = 1usize << FAST_BITS;

const CL_ORDER: [usize; 19] = [
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
];

const LEN_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131,
    163, 195, 227, 258,
];

const LEN_EXTRA: [u32; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];

const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];

const DIST_EXTRA: [u32; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13,
    13,
];

#[derive(Clone, Copy, PartialEq, Eq)]
enum TableKind {
    CodeLengths,
    LiteralLength,
    Distance,
}

struct BitReader<'a> {
    data: &'a [u8],
    pos: usize,
    buf: u64,
    bits: u32,
}

impl<'a> BitReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            pos: 0,
            buf: 0,
            bits: 0,
        }
    }

    #[inline]
    fn fill(&mut self) {
        while self.bits <= 56 && self.pos < self.data.len() {
            self.buf |= (self.data[self.pos] as u64) << self.bits;
            self.pos += 1;
            self.bits += 8;
        }
    }

    #[inline]
    fn read_bits(&mut self, n: u32) -> Result<u32, Status> {
        if n == 0 {
            return Ok(0);
        }
        if self.bits < n {
            self.fill();
            if self.bits < n {
                return Err(Status::InvalidData);
            }
        }
        let val = (self.buf & ((1u64 << n) - 1)) as u32;
        self.buf >>= n;
        self.bits -= n;
        Ok(val)
    }

    fn align_byte(&mut self) {
        let drop_bits = self.bits & 7;
        self.buf >>= drop_bits;
        self.bits -= drop_bits;
    }

    fn read_aligned_u16(&mut self) -> Result<u16, Status> {
        Ok(self.read_bits(16)? as u16)
    }

    fn read_aligned_slice(&mut self, len: usize) -> Result<&'a [u8], Status> {
        let buffered_bytes = (self.bits / 8) as usize;
        self.pos -= buffered_bytes;
        self.buf = 0;
        self.bits = 0;
        if len > self.data.len() - self.pos {
            return Err(Status::InvalidData);
        }
        let start = self.pos;
        self.pos += len;
        Ok(&self.data[start..self.pos])
    }
}

struct HuffmanTable {
    fast: [u32; FAST_SIZE],
    counts: [u16; MAX_BITS + 1],
    first_code: [u32; MAX_BITS + 1],
    offsets: [u16; MAX_BITS + 1],
    symbols: Vec<u16>,
    max_len: usize,
}

impl HuffmanTable {
    fn build(lengths: &[u8], kind: TableKind) -> Result<Self, Status> {
        let mut counts = [0u16; MAX_BITS + 1];
        let mut max_len = 0usize;
        for &len in lengths {
            let l = len as usize;
            if l > MAX_BITS {
                return Err(Status::InvalidData);
            }
            if l > 0 {
                counts[l] += 1;
                if l > max_len {
                    max_len = l;
                }
            }
        }

        if max_len == 0 {
            // Matching zlib's `inftrees.c`: a distance table with no lengths at all
            // is accepted (for a block of literals only), building an empty table
            // whose decode reports InvalidData if a distance code is ever read.
            if kind == TableKind::Distance {
                return Ok(Self {
                    fast: [0; FAST_SIZE],
                    counts,
                    first_code: [0; MAX_BITS + 1],
                    offsets: [0; MAX_BITS + 1],
                    symbols: Vec::new(),
                    max_len: 0,
                });
            }
            return Err(Status::InvalidData);
        }

        // Check for oversubscribed or incomplete Huffman code sets matching zlib's
        // `inftrees.c`: oversubscribed sets are always rejected, and an incomplete
        // set is allowed only when it is a single code of length 1 for the
        // literal/length code or the distance code, never for the code-length code.
        let mut left = 1i32;
        for len in 1..=MAX_BITS {
            left <<= 1;
            left -= counts[len] as i32;
            if left < 0 {
                return Err(Status::InvalidData);
            }
        }
        if left > 0 && (kind == TableKind::CodeLengths || max_len != 1) {
            return Err(Status::InvalidData);
        }

        let mut first_code = [0u32; MAX_BITS + 1];
        let mut next_code = [0u32; MAX_BITS + 1];
        let mut code = 0u32;
        for len in 1..=MAX_BITS {
            code = (code + counts[len - 1] as u32) << 1;
            first_code[len] = code;
            next_code[len] = code;
        }

        let mut offsets = [0u16; MAX_BITS + 1];
        let mut total = 0u16;
        for len in 1..=MAX_BITS {
            offsets[len] = total;
            total += counts[len];
        }

        let mut symbols = vec![0u16; total as usize];
        let mut write_pos = offsets;
        let mut fast = [0u32; FAST_SIZE];

        for (sym, &len) in lengths.iter().enumerate() {
            let l = len as usize;
            if l == 0 {
                continue;
            }
            let c = next_code[l];
            next_code[l] += 1;
            let slot = write_pos[l] as usize;
            write_pos[l] += 1;
            symbols[slot] = sym as u16;

            if l <= FAST_BITS as usize {
                let rev = reverse_bits(c, l as u32) as usize;
                let step = 1usize << l;
                let entry = ((sym as u32) << 5) | (l as u32);
                let mut idx = rev;
                while idx < FAST_SIZE {
                    fast[idx] = entry;
                    idx += step;
                }
            }
        }

        Ok(Self {
            fast,
            counts,
            first_code,
            offsets,
            symbols,
            max_len,
        })
    }

    #[inline]
    fn decode(&self, reader: &mut BitReader<'_>) -> Result<u16, Status> {
        if self.max_len == 0 {
            return Err(Status::InvalidData);
        }
        if reader.bits < FAST_BITS {
            reader.fill();
        }
        let entry = self.fast[(reader.buf & FAST_MASK) as usize];
        let used = entry & 0x1F;
        if used != 0 && used <= reader.bits {
            reader.buf >>= used;
            reader.bits -= used;
            return Ok((entry >> 5) as u16);
        }

        let mut code = 0u32;
        for len in 1..=self.max_len {
            let bit = reader.read_bits(1)?;
            code = (code << 1) | bit;
            let count = self.counts[len] as u32;
            if count > 0 && code >= self.first_code[len] {
                let diff = code - self.first_code[len];
                if diff < count {
                    let idx = self.offsets[len] as usize + diff as usize;
                    return Ok(self.symbols[idx]);
                }
            }
        }
        Err(Status::InvalidData)
    }
}

#[inline]
fn reverse_bits(mut value: u32, len: u32) -> u32 {
    let mut out = 0u32;
    for _ in 0..len {
        out = (out << 1) | (value & 1);
        value >>= 1;
    }
    out
}

fn fixed_tables() -> Result<(HuffmanTable, HuffmanTable), Status> {
    let mut litlen = [0u8; 288];
    litlen[0..=143].fill(8);
    litlen[144..=255].fill(9);
    litlen[256..=279].fill(7);
    litlen[280..=287].fill(8);
    let dist = [5u8; 32];
    Ok((
        HuffmanTable::build(&litlen, TableKind::LiteralLength)?,
        HuffmanTable::build(&dist, TableKind::Distance)?,
    ))
}

fn dynamic_tables(reader: &mut BitReader<'_>) -> Result<(HuffmanTable, HuffmanTable), Status> {
    let hlit = reader.read_bits(5)? as usize + 257;
    let hdist = reader.read_bits(5)? as usize + 1;
    let hclen = reader.read_bits(4)? as usize + 4;
    if hlit > 286 || hdist > 30 {
        return Err(Status::InvalidData);
    }

    let mut cl_lengths = [0u8; 19];
    for &idx in &CL_ORDER[..hclen] {
        cl_lengths[idx] = reader.read_bits(3)? as u8;
    }
    let cl_table = HuffmanTable::build(&cl_lengths, TableKind::CodeLengths)?;

    let total = hlit + hdist;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let sym = cl_table.decode(reader)?;
        match sym {
            0..=15 => lengths.push(sym as u8),
            16 => {
                let Some(&prev) = lengths.last() else {
                    return Err(Status::InvalidData);
                };
                let repeat = reader.read_bits(2)? as usize + 3;
                if lengths.len() + repeat > total {
                    return Err(Status::InvalidData);
                }
                lengths.resize(lengths.len() + repeat, prev);
            }
            17 => {
                let repeat = reader.read_bits(3)? as usize + 3;
                if lengths.len() + repeat > total {
                    return Err(Status::InvalidData);
                }
                lengths.resize(lengths.len() + repeat, 0);
            }
            18 => {
                let repeat = reader.read_bits(7)? as usize + 11;
                if lengths.len() + repeat > total {
                    return Err(Status::InvalidData);
                }
                lengths.resize(lengths.len() + repeat, 0);
            }
            _ => return Err(Status::InvalidData),
        }
    }

    // Matching zlib's `inflate.c`: symbol 256 (end-of-block) must have a code.
    if lengths[256] == 0 {
        return Err(Status::InvalidData);
    }

    let litlen_table = HuffmanTable::build(&lengths[..hlit], TableKind::LiteralLength)?;
    let dist_table = HuffmanTable::build(&lengths[hlit..], TableKind::Distance)?;
    Ok((litlen_table, dist_table))
}

fn inflate_huffman_block(
    reader: &mut BitReader<'_>,
    litlen_table: &HuffmanTable,
    dist_table: &HuffmanTable,
    out: &mut Vec<u8>,
    expected_len: usize,
) -> Result<(), Status> {
    loop {
        let sym = litlen_table.decode(reader)?;
        if sym < 256 {
            if out.len() >= expected_len {
                return Err(Status::InvalidData);
            }
            out.push(sym as u8);
        } else if sym == 256 {
            return Ok(());
        } else if sym <= 285 {
            let len_idx = (sym - 257) as usize;
            let length =
                LEN_BASE[len_idx] as usize + reader.read_bits(LEN_EXTRA[len_idx])? as usize;
            let dist_sym = dist_table.decode(reader)? as usize;
            if dist_sym >= DIST_BASE.len() {
                return Err(Status::InvalidData);
            }
            let dist =
                DIST_BASE[dist_sym] as usize + reader.read_bits(DIST_EXTRA[dist_sym])? as usize;
            if dist == 0 || dist > out.len() || out.len() + length > expected_len {
                return Err(Status::InvalidData);
            }
            let mut src = out.len() - dist;
            for _ in 0..length {
                let byte = out[src];
                out.push(byte);
                src += 1;
            }
        } else {
            return Err(Status::InvalidData);
        }
    }
}

/// Decompresses a raw DEFLATE stream (RFC 1951) and requires the decoded output
/// to equal `expected_len` bytes exactly without ever allocating past it.
pub fn inflate_raw_exact(packed: &[u8], expected_len: usize) -> Result<Vec<u8>, Status> {
    if packed.is_empty() {
        return Err(Status::InvalidData);
    }

    let mut reader = BitReader::new(packed);
    let mut out = Vec::with_capacity(expected_len);
    let mut cached_fixed: Option<(HuffmanTable, HuffmanTable)> = None;

    loop {
        let bfinal = reader.read_bits(1)?;
        let btype = reader.read_bits(2)?;
        match btype {
            0 => {
                reader.align_byte();
                let len = reader.read_aligned_u16()?;
                let nlen = reader.read_aligned_u16()?;
                if len != !nlen {
                    return Err(Status::InvalidData);
                }
                let len = len as usize;
                if out.len() + len > expected_len {
                    return Err(Status::InvalidData);
                }
                out.extend_from_slice(reader.read_aligned_slice(len)?);
            }
            1 => {
                let (litlen_table, dist_table) = match cached_fixed {
                    Some(ref pair) => pair,
                    None => cached_fixed.insert(fixed_tables()?),
                };
                inflate_huffman_block(
                    &mut reader,
                    litlen_table,
                    dist_table,
                    &mut out,
                    expected_len,
                )?;
            }
            2 => {
                let (litlen_table, dist_table) = dynamic_tables(&mut reader)?;
                inflate_huffman_block(
                    &mut reader,
                    &litlen_table,
                    &dist_table,
                    &mut out,
                    expected_len,
                )?;
            }
            _ => return Err(Status::InvalidData),
        }

        if bfinal != 0 {
            break;
        }
    }

    if out.len() != expected_len {
        return Err(Status::InvalidData);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::{inflate_raw_exact, HuffmanTable, TableKind};
    use crate::Status;

    struct BitWriter {
        bytes: Vec<u8>,
        buf: u64,
        bits: u32,
    }

    impl BitWriter {
        fn new() -> Self {
            Self {
                bytes: Vec::new(),
                buf: 0,
                bits: 0,
            }
        }

        fn write_bits(&mut self, value: u32, count: u32) {
            self.buf |= (value as u64) << self.bits;
            self.bits += count;
            while self.bits >= 8 {
                self.bytes.push((self.buf & 0xFF) as u8);
                self.buf >>= 8;
                self.bits -= 8;
            }
        }

        fn write_huffman(&mut self, code: u32, count: u32) {
            for i in (0..count).rev() {
                self.write_bits((code >> i) & 1, 1);
            }
        }

        fn finish(mut self) -> Vec<u8> {
            if self.bits > 0 {
                self.bytes.push((self.buf & 0xFF) as u8);
            }
            self.bytes
        }
    }

    /// Writes `count` zero code lengths using CL symbols 0 (`00`) and 18 (`11` + 7-bit count-11).
    fn write_cl_zeros(w: &mut BitWriter, mut count: usize) {
        while count >= 11 {
            let chunk = count.min(138);
            w.write_huffman(0b11, 2);
            w.write_bits((chunk - 11) as u32, 7);
            count -= chunk;
        }
        for _ in 0..count {
            w.write_huffman(0b00, 2);
        }
    }

    /// Builds a complete, non-truncated dynamic Huffman block encoding `"ABABA"` with
    /// configurable `hlit` (258..=288) and `hdist` (2..=32) so tests for `HLIT > 286`
    /// and `HDIST > 30` fail if and only if those header checks are removed.
    fn build_dynamic_ababa(hlit: usize, hdist: usize) -> Vec<u8> {
        let mut w = BitWriter::new();
        w.write_bits(1, 1); // BFINAL=1
        w.write_bits(2, 2); // BTYPE=10 (dynamic)
        w.write_bits((hlit - 257) as u32, 5);
        w.write_bits((hdist - 1) as u32, 5);
        w.write_bits(18 - 4, 4); // HCLEN=18 (covers CL_ORDER[0..18] including 18, 0, 2, 1)

        // CL_ORDER[0..18]: 16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1
        // Complete 2-bit CL code: 0->00, 1->01, 2->10, 18->11.
        let cl_lens: [u32; 18] = [0, 0, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 2];
        for &l in &cl_lens {
            w.write_bits(l, 3);
        }

        // LitLen lengths (hlit entries):
        //   0..64: 0; 65 ('A'): 2; 66 ('B'): 2; 67..255: 0; 256 (EOB): 2; 257 (len=3): 2;
        //   258..hlit: 0. Complete litlen codes: 'A'=00, 'B'=01, EOB=10, len3=11.
        write_cl_zeros(&mut w, 65);
        w.write_huffman(0b10, 2);
        w.write_huffman(0b10, 2);
        write_cl_zeros(&mut w, 189);
        w.write_huffman(0b10, 2);
        w.write_huffman(0b10, 2);
        write_cl_zeros(&mut w, hlit - 258);

        // Dist lengths (hdist entries):
        //   dist 0 (d=1): 0; dist 1 (d=2): 1 (single distance code of length 1, code 0);
        //   dist 2..hdist: 0.
        w.write_huffman(0b00, 2);
        w.write_huffman(0b01, 2);
        write_cl_zeros(&mut w, hdist - 2);

        // Stream symbols: 'A'(00), 'B'(01), len=3(11), dist=2(0), EOB(10)
        w.write_huffman(0b00, 2);
        w.write_huffman(0b01, 2);
        w.write_huffman(0b11, 2);
        w.write_huffman(0b0, 1);
        w.write_huffman(0b10, 2);
        w.finish()
    }

    #[test]
    fn inflates_stored_block_and_rejects_wrong_length() {
        // BFINAL=1, BTYPE=00 (0x01), LEN=5, NLEN=!5, "hello"
        let packed = [0x01, 0x05, 0x00, 0xFA, 0xFF, b'h', b'e', b'l', b'l', b'o'];
        assert_eq!(inflate_raw_exact(&packed, 5).unwrap(), b"hello");
        assert_eq!(inflate_raw_exact(&packed, 4), Err(Status::InvalidData));
        assert_eq!(inflate_raw_exact(&packed, 6), Err(Status::InvalidData));
    }

    #[test]
    fn inflates_fixed_huffman_raw_deflate_blocks() {
        // Python zlib 1.2.12: c = zlib.compressobj(9, zlib.DEFLATED, -15); c.compress(b"hello") + c.flush()
        let hello = [0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00];
        assert_eq!(inflate_raw_exact(&hello, 5).unwrap(), b"hello");

        // Python zlib 1.2.12: c = zlib.compressobj(9, zlib.DEFLATED, -15); c.compress(b"abcabcabcabc") + c.flush()
        let repeated = [0x4B, 0x4C, 0x4A, 0x4E, 0x84, 0x21, 0x00];
        assert_eq!(inflate_raw_exact(&repeated, 12).unwrap(), b"abcabcabcabc");

        // Two consecutive fixed Huffman blocks in one stream (reuses cached fixed tables).
        let mut w = BitWriter::new();
        // Block 1 (BFINAL=0, BTYPE=01): "hi" + EOB
        w.write_bits(0, 1);
        w.write_bits(1, 2);
        w.write_huffman(0x30 + b'h' as u32, 8);
        w.write_huffman(0x30 + b'i' as u32, 8);
        w.write_huffman(0, 7);
        // Block 2 (BFINAL=1, BTYPE=01): "!" + EOB
        w.write_bits(1, 1);
        w.write_bits(1, 2);
        w.write_huffman(0x30 + b'!' as u32, 8);
        w.write_huffman(0, 7);
        let two_blocks = w.finish();
        assert_eq!(inflate_raw_exact(&two_blocks, 3).unwrap(), b"hi!");
    }

    #[test]
    fn inflates_dynamic_huffman_blocks_from_zlib_and_single_code_cases() {
        // Python zlib 1.2.12: c = zlib.compressobj(9, zlib.DEFLATED, -15);
        // c.compress(b"terra aegir terra valley map valley sector wuling sector owner emblem owner fog square fog code hover code edge point") + c.flush()
        let zlib_dynamic = [
            0x35, 0xC9, 0x41, 0x0E, 0x80, 0x20, 0x0C, 0x05, 0xD1, 0xAB, 0xF4, 0x6A, 0x15, 0xBE,
            0x48, 0x02, 0x14, 0x6B, 0x81, 0x78, 0x7B, 0x09, 0x91, 0xDD, 0x9B, 0x8C, 0x41, 0x95,
            0x89, 0x11, 0xA2, 0x92, 0x2D, 0x77, 0x4E, 0x09, 0x2F, 0x65, 0xAE, 0x9B, 0x0F, 0x9C,
            0x89, 0xD2, 0x68, 0x29, 0x96, 0xB0, 0x4B, 0x46, 0x81, 0x12, 0xF2, 0x91, 0x90, 0xFF,
            0x38, 0x65, 0xDE, 0xBB, 0xB1, 0x62, 0xD1, 0x89, 0x07, 0x5D, 0xD2, 0xE7, 0x59, 0x84,
            0x0F, 0xA0, 0x2A, 0xB1, 0xD8, 0x07,
        ];
        let expected = b"terra aegir terra valley map valley sector wuling sector owner emblem owner fog square fog code hover code edge point";
        assert_eq!(expected.len(), 117);
        assert_eq!(
            inflate_raw_exact(&zlib_dynamic, expected.len()).unwrap(),
            expected
        );

        // Hand-built dynamic block (HCLEN=18) using a single distance code of length 1.
        let single_dist = build_dynamic_ababa(258, 2);
        assert_eq!(inflate_raw_exact(&single_dist, 5).unwrap(), b"ABABA");

        // Dynamic block with a single literal/length code of length 1 (symbol 256 only)
        // and an empty distance table; Python zlib 1.2.12 inflates this to empty bytes.
        let single_eob = [
            0x05, 0xC0, 0x81, 0x08, 0x00, 0x00, 0x00, 0x00, 0x20, 0x7F, 0xEB, 0x03,
        ];
        assert_eq!(inflate_raw_exact(&single_eob, 0).unwrap(), b"");
    }

    #[test]
    fn rejects_invalid_hdist_hlit_missing_eob_and_bad_code_sets() {
        assert_eq!(inflate_raw_exact(&[], 1), Err(Status::InvalidData));
        // BFINAL=1, BTYPE=11 (reserved)
        assert_eq!(inflate_raw_exact(&[0x07], 1), Err(Status::InvalidData));

        // Complete dynamic blocks with HLIT = 287 (> 286) and HDIST = 31 (> 30):
        // removing either header bound check makes the block inflate to "ABABA".
        let bad_hlit = build_dynamic_ababa(287, 2);
        assert_eq!(inflate_raw_exact(&bad_hlit, 5), Err(Status::InvalidData));
        let bad_hdist = build_dynamic_ababa(258, 31);
        assert_eq!(inflate_raw_exact(&bad_hdist, 5), Err(Status::InvalidData));

        // Complete dynamic block whose literal/length lengths omit symbol 256 (missing EOB).
        let mut w = BitWriter::new();
        w.write_bits(1, 1);
        w.write_bits(2, 2);
        w.write_bits(0, 5); // HLIT = 257
        w.write_bits(0, 5); // HDIST = 1
        w.write_bits(18 - 4, 4); // HCLEN = 18
        let cl_lens: [u32; 18] = [0, 0, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 2];
        for &l in &cl_lens {
            w.write_bits(l, 3);
        }
        write_cl_zeros(&mut w, 65);
        w.write_huffman(0b01, 2); // 'A' = 1
        w.write_huffman(0b01, 2); // 'B' = 1 (complete 1-bit litlen tree, no EOB)
        write_cl_zeros(&mut w, 190); // 67..=256 all zero -> symbol 256 has length 0
        w.write_huffman(0b00, 2); // dist 0 = 0
        w.write_huffman(0b0, 1);
        w.write_huffman(0b1, 1);
        assert_eq!(inflate_raw_exact(&w.finish(), 2), Err(Status::InvalidData));

        // Huffman table validation matching zlib `inftrees.c`:
        // - oversubscribed always rejected
        assert!(HuffmanTable::build(&[1, 1, 1], TableKind::CodeLengths).is_err());
        assert!(HuffmanTable::build(&[1, 1, 1], TableKind::LiteralLength).is_err());
        assert!(HuffmanTable::build(&[1, 1, 1], TableKind::Distance).is_err());
        // - incomplete rejected for CodeLengths (even single code of length 1)
        assert!(HuffmanTable::build(&[1, 0, 0], TableKind::CodeLengths).is_err());
        // - incomplete allowed only for a single code of length 1 in LiteralLength and Distance
        assert!(HuffmanTable::build(&[1, 0, 0], TableKind::LiteralLength).is_ok());
        assert!(HuffmanTable::build(&[2, 2, 0], TableKind::LiteralLength).is_err());
        assert!(HuffmanTable::build(&[0, 1], TableKind::Distance).is_ok());
        assert!(HuffmanTable::build(&[2, 2, 0], TableKind::Distance).is_err());
        // - empty table accepted only for Distance (literal-only block)
        assert!(HuffmanTable::build(&[0, 0], TableKind::CodeLengths).is_err());
        assert!(HuffmanTable::build(&[0, 0], TableKind::LiteralLength).is_err());
        assert!(HuffmanTable::build(&[0, 0], TableKind::Distance).is_ok());
    }
}
