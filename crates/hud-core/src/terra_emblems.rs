//! Terra emblems decoder (`Resources/WorldMap/TerraEmblems.bin`, magic `EHUDTEM2`,
//! xz/LZMA2 per emblem) ported from `Sources/TerraEmblems.swift`.

use std::collections::{HashMap, HashSet};
use std::io::{self, Cursor, Write};

use crate::binary::BinaryReader;
use crate::terra_map::{TerraMap, MAXIMUM_IDENTIFIER_LENGTH};
use crate::Status;

pub const MAGIC: &[u8; 8] = b"EHUDTEM2";
pub const MAXIMUM_BYTES: usize = 1024 * 1024;
const MAXIMUM_SIDE: usize = 1024;

const XZ_HEADER_MAGIC: [u8; 6] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00];
const XZ_FOOTER_MAGIC: [u8; 2] = [0x59, 0x5A];
const XZ_FILTER_LZMA2: u64 = 0x21;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerraEmblem {
    pub id: String,
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    pub side: u16,
    /// Compressed xz payload byte length from the archive header.
    pub packed_len: u32,
    /// 8-bit greyscale alpha plane, row 0 at the top (`bytes_per_row == width`).
    pub mask: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerraEmblems {
    pub side: u16,
    pub emblems: Vec<TerraEmblem>,
    index_by_id: HashMap<String, usize>,
}

impl TerraEmblems {
    pub fn emblem(&self, id: &str) -> Option<&TerraEmblem> {
        self.index_by_id.get(id).map(|&idx| &self.emblems[idx])
    }

    pub fn byte_count(&self) -> usize {
        self.emblems.iter().map(|e| e.mask.len()).sum()
    }

    pub fn total_packed_bytes(&self) -> usize {
        self.emblems.iter().map(|e| e.packed_len as usize).sum()
    }

    /// Decodes `TerraEmblems.bin` and validates its IDs against `map`'s sectors and cities
    /// (`TerraEmblems.init(data:map:)`).
    pub fn decode(data: &[u8], map: &TerraMap) -> Result<Self, Status> {
        let mut wanted = Vec::with_capacity(map.sectors.len() + map.cities.len());
        for sector in &map.sectors {
            wanted.push(sector.id.as_str());
        }
        for city in &map.cities {
            wanted.push(city.id.as_str());
        }
        Self::decode_with_wanted(data, &wanted)
    }

    /// Decodes `TerraEmblems.bin` and validates that its entry IDs match `wanted_ids` exactly.
    pub fn decode_with_wanted(data: &[u8], wanted_ids: &[&str]) -> Result<Self, Status> {
        if data.len() < MAGIC.len() || data.len() > MAXIMUM_BYTES || &data[..MAGIC.len()] != MAGIC {
            return Err(Status::InvalidData);
        }
        let mut reader = BinaryReader::new(data, MAGIC.len())?;
        let side_u16 = reader.u16_le()?;
        let side = side_u16 as usize;
        let count = reader.byte()? as usize;

        let wanted: HashSet<&str> = wanted_ids.iter().copied().collect();
        if side == 0 || side > MAXIMUM_SIDE || count != wanted.len() {
            return Err(Status::InvalidData);
        }

        let mut emblems = Vec::with_capacity(count);
        let mut index_by_id = HashMap::with_capacity(count);

        for idx in 0..count {
            let id_len = reader.byte()? as usize;
            let id = reader.string(id_len, MAXIMUM_IDENTIFIER_LENGTH)?;
            let x = reader.u16_le()?;
            let y = reader.u16_le()?;
            let width = reader.u16_le()?;
            let height = reader.u16_le()?;
            let packed_len_u32 = reader.u32_le()?;
            let packed_len = packed_len_u32 as usize;

            if !wanted.contains(id.as_str())
                || index_by_id.contains_key(&id)
                || width == 0
                || height == 0
                || (x as usize) + (width as usize) > side
                || (y as usize) + (height as usize) > side
                || packed_len == 0
                || packed_len > reader.remaining()
            {
                return Err(Status::InvalidData);
            }

            let packed = reader.slice(packed_len)?;
            let expected = (width as usize)
                .checked_mul(height as usize)
                .ok_or(Status::InvalidData)?;
            let mask = decompress_xz_exact(packed, expected)?;

            index_by_id.insert(id.clone(), idx);
            emblems.push(TerraEmblem {
                id,
                x,
                y,
                width,
                height,
                side: side_u16,
                packed_len: packed_len_u32,
                mask,
            });
        }

        if !reader.is_eof() {
            return Err(Status::InvalidData);
        }

        Ok(Self {
            side: side_u16,
            emblems,
            index_by_id,
        })
    }
}

fn crc32_ieee(bytes: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in bytes {
        crc ^= byte as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

fn read_xz_vli(data: &[u8], pos: &mut usize) -> Result<u64, Status> {
    let mut value = 0u64;
    for i in 0..9 {
        if *pos >= data.len() {
            return Err(Status::InvalidData);
        }
        let byte = data[*pos];
        *pos += 1;
        value |= ((byte & 0x7F) as u64) << (i * 7);
        if (byte & 0x80) == 0 {
            return Ok(value);
        }
    }
    Err(Status::InvalidData)
}

/// Pre-validates an xz container before passing it to `lzma-rs`.
///
/// Bounded by this check:
/// - the xz container structure (one stream, one block, filter chain of exactly
///   one LZMA2 filter `0x21` with a 1-byte dictionary property, block/index
///   padding, single-record index, and header/block/index/footer CRCs)
/// - the declared uncompressed size (in the block header when present, the sum
///   of LZMA2 chunk headers walked without decoding, and the index record),
///   all of which must equal `expected_len`
/// - the final output size (`expected_len`, enforced again by `LimitedWriter`)
///
/// Not bounded by this check:
/// - `lzma-rs` 0.3.0 stops an LZMA2 chunk once its unpacked size is reached
///   without verifying that all packed bytes of that chunk were consumed, and
///   imposes no internal LZMA2/xz memory limit, so chunks hidden inside a
///   chunk's packed bytes are not visible to this walk. Acceptable for bundled
///   app resources only; untrusted inputs require replacing `lzma-rs`.
fn validate_xz_single_block_exact(packed: &[u8], expected_len: usize) -> Result<(), Status> {
    if packed.len() < 12 || expected_len == 0 {
        return Err(Status::InvalidData);
    }

    // Stream Header (12 bytes)
    if packed[0..6] != XZ_HEADER_MAGIC {
        return Err(Status::InvalidData);
    }
    let flags = [packed[6], packed[7]];
    if flags[0] != 0 || (flags[1] & 0xF0) != 0 {
        return Err(Status::InvalidData);
    }
    let check_size: usize = match flags[1] & 0x0F {
        0x00 => 0,
        0x01 => 4,
        0x04 => 8,
        0x0A => 32,
        _ => return Err(Status::InvalidData),
    };
    let header_crc = u32::from_le_bytes([packed[8], packed[9], packed[10], packed[11]]);
    if header_crc != crc32_ieee(&flags) {
        return Err(Status::InvalidData);
    }

    let mut pos = 12usize;
    if pos >= packed.len() {
        return Err(Status::InvalidData);
    }

    // Block Header (non-zero encoded size; 0 would indicate Index with 0 blocks)
    let header_size_enc = packed[pos];
    if header_size_enc == 0 {
        return Err(Status::InvalidData);
    }
    let block_header_size = (header_size_enc as usize + 1) * 4;
    if block_header_size > packed.len() - pos {
        return Err(Status::InvalidData);
    }
    let block_header = &packed[pos..pos + block_header_size];
    let bh_end = block_header_size - 4;
    let bh_crc = u32::from_le_bytes([
        block_header[bh_end],
        block_header[bh_end + 1],
        block_header[bh_end + 2],
        block_header[bh_end + 3],
    ]);
    if bh_crc != crc32_ieee(&block_header[..bh_end]) {
        return Err(Status::InvalidData);
    }

    let mut bh_pos = 1usize;
    if bh_pos >= bh_end {
        return Err(Status::InvalidData);
    }
    let block_flags = block_header[bh_pos];
    bh_pos += 1;

    // Exactly one filter (bits 0..1 == 0) and reserved bits 2..5 == 0.
    if (block_flags & 0x03) != 0 || (block_flags & 0x3C) != 0 {
        return Err(Status::InvalidData);
    }
    let declared_compressed = if (block_flags & 0x40) != 0 {
        Some(read_xz_vli(&block_header[..bh_end], &mut bh_pos)?)
    } else {
        None
    };
    let declared_uncompressed = if (block_flags & 0x80) != 0 {
        Some(read_xz_vli(&block_header[..bh_end], &mut bh_pos)?)
    } else {
        None
    };
    if let Some(uncomp) = declared_uncompressed {
        if uncomp != expected_len as u64 {
            return Err(Status::InvalidData);
        }
    }

    // Single LZMA2 filter: ID 0x21, 1-byte dictionary property (<= 40).
    let filter_id = read_xz_vli(&block_header[..bh_end], &mut bh_pos)?;
    let props_size = read_xz_vli(&block_header[..bh_end], &mut bh_pos)?;
    if filter_id != XZ_FILTER_LZMA2 || props_size != 1 || bh_pos >= bh_end {
        return Err(Status::InvalidData);
    }
    let dict_prop = block_header[bh_pos];
    bh_pos += 1;
    if dict_prop > 40 {
        return Err(Status::InvalidData);
    }
    if block_header[bh_pos..bh_end].iter().any(|&b| b != 0) {
        return Err(Status::InvalidData);
    }

    pos += block_header_size;

    // Walk LZMA2 chunk headers without decoding any payload.
    let compressed_start = pos;
    let mut total_unpacked = 0usize;
    loop {
        if pos >= packed.len() {
            return Err(Status::InvalidData);
        }
        let control = packed[pos];
        pos += 1;
        if control == 0x00 {
            break;
        } else if control == 0x01 || control == 0x02 {
            if 2 > packed.len() - pos {
                return Err(Status::InvalidData);
            }
            let unpacked_len = u16::from_be_bytes([packed[pos], packed[pos + 1]]) as usize + 1;
            pos += 2;
            total_unpacked = total_unpacked
                .checked_add(unpacked_len)
                .ok_or(Status::InvalidData)?;
            if total_unpacked > expected_len || unpacked_len > packed.len() - pos {
                return Err(Status::InvalidData);
            }
            pos += unpacked_len;
        } else if control >= 0x80 {
            if 4 > packed.len() - pos {
                return Err(Status::InvalidData);
            }
            let uncomp_lo = u16::from_be_bytes([packed[pos], packed[pos + 1]]) as usize;
            let unpacked_len = (((control as usize & 0x1F) << 16) | uncomp_lo) + 1;
            let chunk_packed = u16::from_be_bytes([packed[pos + 2], packed[pos + 3]]) as usize + 1;
            pos += 4;
            let reset_mode = (control >> 5) & 0x03;
            if reset_mode >= 2 {
                if pos >= packed.len() || packed[pos] >= 225 {
                    return Err(Status::InvalidData);
                }
                pos += 1;
            }
            total_unpacked = total_unpacked
                .checked_add(unpacked_len)
                .ok_or(Status::InvalidData)?;
            if total_unpacked > expected_len || chunk_packed > packed.len() - pos {
                return Err(Status::InvalidData);
            }
            pos += chunk_packed;
        } else {
            return Err(Status::InvalidData);
        }
    }

    let compressed_size = pos - compressed_start;
    if let Some(decl_comp) = declared_compressed {
        if compressed_size as u64 != decl_comp {
            return Err(Status::InvalidData);
        }
    }
    if total_unpacked != expected_len {
        return Err(Status::InvalidData);
    }

    // Block Padding (0..3 zero bytes) + Check
    let block_pad = (4 - (compressed_size % 4)) % 4;
    if block_pad > packed.len() - pos || packed[pos..pos + block_pad].iter().any(|&b| b != 0) {
        return Err(Status::InvalidData);
    }
    pos += block_pad;
    if check_size > packed.len() - pos {
        return Err(Status::InvalidData);
    }
    pos += check_size;

    // Index: indicator byte 0x00 proves there is no second block.
    let index_start = pos;
    if pos >= packed.len() || packed[pos] != 0x00 {
        return Err(Status::InvalidData);
    }
    pos += 1;
    let record_count = read_xz_vli(packed, &mut pos)?;
    if record_count != 1 {
        return Err(Status::InvalidData);
    }
    let rec_unpadded = read_xz_vli(packed, &mut pos)?;
    let rec_uncompressed = read_xz_vli(packed, &mut pos)?;
    let expected_unpadded = (block_header_size + compressed_size + check_size) as u64;
    if rec_unpadded != expected_unpadded || rec_uncompressed != expected_len as u64 {
        return Err(Status::InvalidData);
    }
    let index_body_len = pos - index_start;
    let index_pad = (4 - (index_body_len % 4)) % 4;
    if index_pad + 4 > packed.len() - pos || packed[pos..pos + index_pad].iter().any(|&b| b != 0) {
        return Err(Status::InvalidData);
    }
    pos += index_pad;
    let index_crc = u32::from_le_bytes([
        packed[pos],
        packed[pos + 1],
        packed[pos + 2],
        packed[pos + 3],
    ]);
    if index_crc != crc32_ieee(&packed[index_start..pos]) {
        return Err(Status::InvalidData);
    }
    pos += 4;
    let index_total_len = pos - index_start;

    // Stream Footer (12 bytes) at exact end of slice (proves one stream).
    if packed.len() - pos != 12 {
        return Err(Status::InvalidData);
    }
    let footer = &packed[pos..pos + 12];
    let footer_crc = u32::from_le_bytes([footer[0], footer[1], footer[2], footer[3]]);
    if footer_crc != crc32_ieee(&footer[4..10]) {
        return Err(Status::InvalidData);
    }
    let backward_size =
        (u32::from_le_bytes([footer[4], footer[5], footer[6], footer[7]]) as usize + 1) * 4;
    if backward_size != index_total_len
        || footer[8..10] != flags
        || footer[10..12] != XZ_FOOTER_MAGIC
    {
        return Err(Status::InvalidData);
    }

    Ok(())
}

/// Bounded writer that rejects any decompressed stream exceeding `limit` bytes.
struct LimitedWriter {
    buf: Vec<u8>,
    limit: usize,
}

impl Write for LimitedWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if self.buf.len().saturating_add(data.len()) > self.limit {
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "decompressed stream exceeded expected length",
            ));
        }
        self.buf.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Decompresses a single-block LZMA2 xz stream into an exact `expected_len` buffer.
///
/// `validate_xz_single_block_exact` bounds the container structure and declared
/// chunk sizes before decoding, and `LimitedWriter` bounds the emitted output to
/// `expected_len` bytes. Because `lzma-rs` 0.3.0 does not enforce packed-byte
/// consumption per chunk or an internal memory cap, chunks hidden inside a
/// chunk's packed bytes are not bounded (acceptable for bundled resources only).
fn decompress_xz_exact(packed: &[u8], expected_len: usize) -> Result<Vec<u8>, Status> {
    validate_xz_single_block_exact(packed, expected_len)?;
    let mut input = Cursor::new(packed);
    let mut writer = LimitedWriter {
        buf: Vec::with_capacity(expected_len),
        limit: expected_len,
    };
    lzma_rs::xz_decompress(&mut input, &mut writer).map_err(|_| Status::InvalidData)?;
    if writer.buf.len() != expected_len {
        return Err(Status::InvalidData);
    }
    Ok(writer.buf)
}

#[cfg(test)]
mod tests {
    use super::{
        crc32_ieee, decompress_xz_exact, validate_xz_single_block_exact, XZ_FOOTER_MAGIC,
        XZ_HEADER_MAGIC,
    };
    use crate::Status;

    fn write_vli(out: &mut Vec<u8>, mut value: u64) {
        while value >= 0x80 {
            out.push(((value as u8) & 0x7F) | 0x80);
            value >>= 7;
        }
        out.push(value as u8);
    }

    /// Builds a valid single-block xz container (Check = None) around raw LZMA2 bytes.
    fn build_xz(
        lzma2_bytes: &[u8],
        header_uncompressed: Option<u64>,
        index_uncompressed: u64,
        extra_filter: bool,
    ) -> Vec<u8> {
        let mut out = Vec::new();
        // Stream Header (Check = None: flags = [0x00, 0x00])
        let flags = [0x00u8, 0x00u8];
        out.extend_from_slice(&XZ_HEADER_MAGIC);
        out.extend_from_slice(&flags);
        out.extend_from_slice(&crc32_ieee(&flags).to_le_bytes());

        // Block Header
        let mut bh = Vec::new();
        bh.push(0); // placeholder for header_size_enc
        let mut block_flags = if extra_filter { 0x01u8 } else { 0x00u8 };
        if header_uncompressed.is_some() {
            block_flags |= 0x80;
        }
        bh.push(block_flags);
        if let Some(uncomp) = header_uncompressed {
            write_vli(&mut bh, uncomp);
        }
        // Filter 0: LZMA2, 1-byte dict prop (0 -> 4 KiB)
        write_vli(&mut bh, 0x21);
        write_vli(&mut bh, 1);
        bh.push(0);
        if extra_filter {
            // Extra Delta filter
            write_vli(&mut bh, 0x03);
            write_vli(&mut bh, 1);
            bh.push(0);
        }
        while (bh.len() + 4) % 4 != 0 {
            bh.push(0);
        }
        let block_header_size = bh.len() + 4;
        bh[0] = ((block_header_size / 4) - 1) as u8;
        let bh_crc = crc32_ieee(&bh);
        bh.extend_from_slice(&bh_crc.to_le_bytes());
        out.extend_from_slice(&bh);

        // Compressed LZMA2 data + padding
        out.extend_from_slice(lzma2_bytes);
        while lzma2_bytes.len() % 4 != 0 && (out.len() - 12 - block_header_size) % 4 != 0 {
            out.push(0);
        }

        // Index (1 record)
        let index_start = out.len();
        out.push(0x00);
        write_vli(&mut out, 1);
        write_vli(&mut out, (block_header_size + lzma2_bytes.len()) as u64);
        write_vli(&mut out, index_uncompressed);
        while (out.len() - index_start) % 4 != 0 {
            out.push(0);
        }
        let index_crc = crc32_ieee(&out[index_start..]);
        out.extend_from_slice(&index_crc.to_le_bytes());
        let index_total_len = out.len() - index_start;

        // Stream Footer
        let mut footer_body = Vec::new();
        footer_body.extend_from_slice(&(((index_total_len / 4) - 1) as u32).to_le_bytes());
        footer_body.extend_from_slice(&flags);
        out.extend_from_slice(&crc32_ieee(&footer_body).to_le_bytes());
        out.extend_from_slice(&footer_body);
        out.extend_from_slice(&XZ_FOOTER_MAGIC);
        out
    }

    #[test]
    fn decodes_hand_built_single_block_xz() {
        // LZMA2 uncompressed chunk (control=0x01, len-1=4 -> 5 bytes "hello") + end marker 0x00.
        let lzma2 = [0x01, 0x00, 0x04, b'h', b'e', b'l', b'l', b'o', 0x00];
        let xz = build_xz(&lzma2, Some(5), 5, false);
        assert_eq!(decompress_xz_exact(&xz, 5).unwrap(), b"hello");
    }

    #[test]
    fn rejects_xz_whose_lzma2_chunk_declares_more_than_expected_before_decoding() {
        // LZMA2 compressed chunk header (control=0xFF: reset all + top 5 bits of unpacked = 0x1F,
        // next 2 bytes = 0xFFFF -> declares 2 MiB unpacked!) with only 4 packed bytes and no
        // block-header uncompressed size. Must be rejected by header pre-validation before lzma-rs.
        let lzma2_bomb = [
            0xFF, 0xFF, 0xFF, // unpacked_len = 2,097,152 bytes
            0x00, 0x03, // packed_len = 4 bytes
            0x5D, // lc/lp/pb prop
            0x00, 0x00, 0x00, 0x00, // dummy compressed payload
            0x00, // end of LZMA2 stream
        ];
        let xz_bomb = build_xz(&lzma2_bomb, None, 2_097_152, false);
        assert_eq!(
            validate_xz_single_block_exact(&xz_bomb, 16),
            Err(Status::InvalidData)
        );
        assert_eq!(decompress_xz_exact(&xz_bomb, 16), Err(Status::InvalidData));

        // Uncompressed chunk declaring 6 bytes when only 5 are expected.
        let lzma2_over = [0x01, 0x00, 0x05, b'h', b'e', b'l', b'l', b'o', b'!', 0x00];
        let xz_over = build_xz(&lzma2_over, None, 6, false);
        assert_eq!(
            validate_xz_single_block_exact(&xz_over, 5),
            Err(Status::InvalidData)
        );

        // Block header declaring wrong uncompressed size.
        let lzma2_ok = [0x01, 0x00, 0x04, b'h', b'e', b'l', b'l', b'o', 0x00];
        let xz_bad_decl = build_xz(&lzma2_ok, Some(6), 5, false);
        assert_eq!(
            validate_xz_single_block_exact(&xz_bad_decl, 5),
            Err(Status::InvalidData)
        );

        // Multi-filter chain rejected.
        let xz_two_filters = build_xz(&lzma2_ok, Some(5), 5, true);
        assert_eq!(
            validate_xz_single_block_exact(&xz_two_filters, 5),
            Err(Status::InvalidData)
        );
    }
}
