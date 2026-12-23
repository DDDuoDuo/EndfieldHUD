//! Little-endian binary reader matching `Sources/WorldMapBinaryReader.swift`.

use crate::Status;

/// Returns `true` for Unicode General Categories Cc (Control) and Cf (Format),
/// matching Swift's `CharacterSet.controlCharacters`.
pub fn is_control_or_format(ch: char) -> bool {
    if ch.is_control() {
        return true;
    }
    let code = ch as u32;
    matches!(
        code,
        0x00AD
            | 0x0600..=0x0605
            | 0x061C
            | 0x06DD
            | 0x070F
            | 0x0890..=0x0891
            | 0x08E2
            | 0x180E
            | 0x200B..=0x200F
            | 0x202A..=0x202E
            | 0x2060..=0x2064
            | 0x2066..=0x206F
            | 0xFEFF
            | 0xFFF9..=0xFFFB
            | 0x110BD
            | 0x110CD
            | 0x13430..=0x1343F
            | 0x1BCA0..=0x1BCA3
            | 0x1D173..=0x1D17A
            | 0xE0001
            | 0xE0020..=0xE007F
    )
}

/// Bounds-checked little-endian reader over an immutable byte slice.
pub struct BinaryReader<'a> {
    data: &'a [u8],
    offset: usize,
}

impl<'a> BinaryReader<'a> {
    pub fn new(data: &'a [u8], offset: usize) -> Result<Self, Status> {
        if offset > data.len() {
            return Err(Status::InvalidData);
        }
        Ok(Self { data, offset })
    }

    pub fn offset(&self) -> usize {
        self.offset
    }

    pub fn remaining(&self) -> usize {
        self.data.len() - self.offset
    }

    pub fn is_eof(&self) -> bool {
        self.offset == self.data.len()
    }

    pub fn byte(&mut self) -> Result<u8, Status> {
        if self.offset >= self.data.len() {
            return Err(Status::InvalidData);
        }
        let value = self.data[self.offset];
        self.offset += 1;
        Ok(value)
    }

    pub fn u16_le(&mut self) -> Result<u16, Status> {
        let bytes = self.slice(2)?;
        Ok(u16::from_le_bytes([bytes[0], bytes[1]]))
    }

    pub fn u32_le(&mut self) -> Result<u32, Status> {
        let bytes = self.slice(4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    pub fn f32_le(&mut self) -> Result<f32, Status> {
        Ok(f32::from_bits(self.u32_le()?))
    }

    pub fn slice(&mut self, count: usize) -> Result<&'a [u8], Status> {
        if count > self.remaining() {
            return Err(Status::InvalidData);
        }
        let start = self.offset;
        self.offset += count;
        Ok(&self.data[start..self.offset])
    }

    pub fn bytes(&mut self, count: usize) -> Result<Vec<u8>, Status> {
        Ok(self.slice(count)?.to_vec())
    }

    /// Reads a UTF-8 string of `length` bytes (1..=`maximum`), rejecting empty
    /// trimmed strings and Unicode Cc/Cf characters (`WorldMapBinaryReader.string`).
    pub fn string(&mut self, length: usize, maximum: usize) -> Result<String, Status> {
        if length == 0 || length > maximum || length > self.remaining() {
            return Err(Status::InvalidData);
        }
        let raw = &self.data[self.offset..self.offset + length];
        let text = std::str::from_utf8(raw).map_err(|_| Status::InvalidData)?;
        if text.trim().is_empty() || text.chars().any(is_control_or_format) {
            return Err(Status::InvalidData);
        }
        self.offset += length;
        Ok(text.to_owned())
    }
}

#[cfg(test)]
mod tests {
    use super::BinaryReader;
    use crate::Status;

    #[test]
    fn rejects_cc_and_cf_control_characters() {
        for bad in [
            "a\0b",
            "a\nb",
            "a\u{007F}b",
            "a\u{009F}b",
            "a\u{00AD}b",
            "a\u{200B}b",
            "\u{FEFF}abc",
            "a\u{202E}b",
            "   ",
        ] {
            let mut reader = BinaryReader::new(bad.as_bytes(), 0).unwrap();
            assert_eq!(
                reader.string(bad.len(), 32),
                Err(Status::InvalidData),
                "expected rejection for {bad:?}"
            );
        }

        let ok = "victoria_1";
        let mut reader = BinaryReader::new(ok.as_bytes(), 0).unwrap();
        assert_eq!(reader.string(ok.len(), 16).unwrap(), ok);
    }
}
