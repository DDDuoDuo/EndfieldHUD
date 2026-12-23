//! Operation-code initial letter table decoder (`Resources/WorldMap/OperationCodes.bin`,
//! magic `EHUDOPC1`) ported from `Sources/MapOperationCode.swift`.

use crate::binary::BinaryReader;
use crate::Status;

pub const MAGIC: &[u8; 8] = b"EHUDOPC1";
pub const MAXIMUM_BYTES: usize = 64 * 1024;
pub const HANGUL_FIRST: u32 = 0xAC00;
pub const HANGUL_LAST: u32 = 0xD7A3;
pub const HAN_FIRST: u32 = 0x3400;
pub const HAN_LAST: u32 = 0x9FFF;
pub const KANA_FIRST: u32 = 0x3040;
pub const KANA_LAST: u32 = 0x30FF;
const HANGUL_INITIAL_SPAN: u32 = 588;
const HANGUL_VOWEL_SPAN: u32 = 28;
pub const HANGUL_INITIAL_COUNT: usize = 19;
pub const HANGUL_VOWEL_COUNT: usize = 21;
const KATAKANA_FIRST: u32 = 0x30A1;
const KATAKANA_LAST: u32 = 0x30F6;
const KATAKANA_OFFSET: u32 = 0x60;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodeSubtable {
    pub first: u32,
    pub letters: Vec<u8>,
}

impl CodeSubtable {
    pub fn letter(&self, value: u32) -> u8 {
        if value < self.first {
            return 0;
        }
        let offset = (value - self.first) as usize;
        if offset >= self.letters.len() {
            return 0;
        }
        self.letters[offset]
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OperationCodeTable {
    pub han: CodeSubtable,
    pub kana: CodeSubtable,
    pub hangul_initials: Vec<u8>,
    pub hangul_vowels: Vec<u8>,
}

impl OperationCodeTable {
    /// Decodes `OperationCodes.bin` from raw bytes (`MapOperationCodeTable.init(data:)`).
    pub fn decode(data: &[u8]) -> Result<Self, Status> {
        if data.len() < MAGIC.len() || data.len() > MAXIMUM_BYTES || &data[..MAGIC.len()] != MAGIC {
            return Err(Status::InvalidData);
        }
        let mut reader = BinaryReader::new(data, MAGIC.len())?;

        let han = read_subtable(&mut reader)?;
        let kana = read_subtable(&mut reader)?;
        let initials = read_subtable(&mut reader)?;
        let vowels = read_subtable(&mut reader)?;

        if initials.first != 0
            || vowels.first != 0
            || initials.letters.len() != HANGUL_INITIAL_COUNT
            || vowels.letters.len() != HANGUL_VOWEL_COUNT
            || !reader.is_eof()
        {
            return Err(Status::InvalidData);
        }

        Ok(Self {
            han,
            kana,
            hangul_initials: initials.letters,
            hangul_vowels: vowels.letters,
        })
    }

    /// Looks up the ASCII capital initial (A-Z) for a Hangul, Kana or Han scalar
    /// (`MapOperationCodeTable.initial` for the table-driven CJK paths).
    pub fn table_initial(&self, scalar: u32) -> Option<u8> {
        let letter = if (HANGUL_FIRST..=HANGUL_LAST).contains(&scalar) {
            let index = scalar - HANGUL_FIRST;
            let initial = self.hangul_initials[(index / HANGUL_INITIAL_SPAN) as usize];
            if initial != 0 {
                initial
            } else {
                self.hangul_vowels[((index % HANGUL_INITIAL_SPAN) / HANGUL_VOWEL_SPAN) as usize]
            }
        } else if (KATAKANA_FIRST..=KATAKANA_LAST).contains(&scalar) {
            self.kana.letter(scalar - KATAKANA_OFFSET)
        } else {
            let kana = self.kana.letter(scalar);
            if kana != 0 {
                kana
            } else {
                self.han.letter(scalar)
            }
        };
        if letter == 0 {
            None
        } else {
            Some(letter)
        }
    }
}

fn is_code_letter(byte: u8) -> bool {
    (b'A'..=b'Z').contains(&byte)
}

fn read_subtable(reader: &mut BinaryReader<'_>) -> Result<CodeSubtable, Status> {
    let first = reader.u32_le()?;
    let count = reader.u32_le()? as usize;
    if count > MAXIMUM_BYTES || (first as u64) + (count as u64) > 0x10000 {
        return Err(Status::InvalidData);
    }
    let letters = reader.bytes(count)?;
    if !letters.iter().all(|&b| b == 0 || is_code_letter(b)) {
        return Err(Status::InvalidData);
    }
    Ok(CodeSubtable { first, letters })
}
