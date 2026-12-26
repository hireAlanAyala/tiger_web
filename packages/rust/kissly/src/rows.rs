//! Row sets, as a handle_render CALL and a worker's QUERY_RESULT carry
//! them (`protocol.zig`, `read_row_set_header`, `read_value`):
//!
//! ```text
//! [column_count: u16 BE] then per column [name_len: u16 BE][name]
//! [row_count: u32 BE] then per row, per column, a value: its type tag,
//! then its bytes (`Cell`)
//! ```
//!
//! At most `COLUMNS_MAX` columns, each name at most `COLUMN_NAME_MAX`
//! bytes of UTF-8; an unknown tag, or bytes cut short, and the set is
//! not read. A column has no type: each cell carries its own, as SQLite
//! gives it.
//!
//! A row is read into a developer's struct by column name (`Cells`):
//! each column exactly once, of a type the SDK reads it as
//! (`CellType`), and a column left unread, missing, named twice, or of
//! another type fails the read.

use std::fmt;

use crate::call::Reader;
use crate::failure::Refusal;
use crate::id::Id;
use crate::protocol_generated::{COLUMN_NAME_MAX, COLUMNS_MAX, TypeTag};

const _: () = assert!(COLUMNS_MAX <= u32::BITS as usize); // `Cells::read`'s mask.

/// One value of a row, as the frame holds it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Cell<'a> {
    Null,
    Integer(i64),
    Float(f64),
    /// Text, its bytes: UTF-8 is checked where it is read as a `String`.
    Text(&'a [u8]),
    Blob(&'a [u8]),
}

impl Cell<'_> {
    fn kind(self) -> &'static str {
        match self {
            Cell::Null => "NULL",
            Cell::Integer(_) => "an integer",
            Cell::Float(_) => "a float",
            Cell::Text(_) => "text",
            Cell::Blob(_) => "a blob",
        }
    }
}

/// A row set: its columns, and its rows' cells, row after row.
#[derive(Clone, Debug, PartialEq)]
pub struct RowSet<'a> {
    columns: Vec<&'a str>,
    cells: Vec<Cell<'a>>,
}

impl<'a> RowSet<'a> {
    /// The row set at `reader`'s place, read to its end.
    pub(crate) fn read(reader: &mut Reader<'a>) -> Result<RowSet<'a>, Refusal> {
        let column_count = usize::from(reader.u16("a row set's column count")?);
        if column_count > COLUMNS_MAX {
            return Err(Refusal::unreadable(format!(
                "a row set of {column_count} columns; the most is {COLUMNS_MAX}"
            )));
        }
        let mut columns = Vec::with_capacity(column_count);
        for _ in 0..column_count {
            let name_len = usize::from(reader.u16("a column's name length")?);
            if name_len > COLUMN_NAME_MAX {
                return Err(Refusal::unreadable(format!(
                    "a column name of {name_len} bytes; the most is {COLUMN_NAME_MAX}"
                )));
            }
            columns.push(reader.text(name_len, "a column's name")?);
        }
        let row_count = reader.u32("a row set's row count")? as usize;
        // Every cell is at least its tag: a count the bytes left cannot
        // hold is refused before anything is kept for it. No query has
        // no column, so neither has a row.
        let cell_count = row_count.checked_mul(column_count);
        let fits = cell_count.is_some_and(|count| count <= reader.left());
        if !fits || (column_count == 0 && row_count > 0) {
            return Err(Refusal::unreadable(format!(
                "a row set of {row_count} rows of {column_count} columns in {} bytes",
                reader.left()
            )));
        }
        let cell_count = cell_count.expect("fits");
        let mut cells = Vec::with_capacity(cell_count);
        for _ in 0..cell_count {
            cells.push(cell_read(reader)?);
        }
        assert!(cells.len() == row_count * columns.len());
        Ok(RowSet { columns, cells })
    }

    pub fn columns(&self) -> &[&'a str] {
        &self.columns
    }

    /// Its rows' count.
    pub fn len(&self) -> usize {
        if self.columns.is_empty() {
            assert!(self.cells.is_empty());
            return 0;
        }
        self.cells.len() / self.columns.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Row `index`'s cells, in column order.
    pub fn row(&self, index: usize) -> &[Cell<'a>] {
        assert!(index < self.len());
        let width = self.columns.len();
        &self.cells[index * width..][..width]
    }

    /// Row `index`, to be read by column name.
    pub fn cells(&self, index: usize) -> Cells<'_, 'a> {
        assert!(index < self.len());
        Cells {
            set: self,
            row: index,
            read: 0,
        }
    }

    /// The one row of a `db.query`: none, or the first of one. More is
    /// refused, as the server refuses it.
    pub fn one(&self) -> Result<Option<Cells<'_, 'a>>, CellError> {
        match self.len() {
            0 => Ok(None),
            1 => Ok(Some(self.cells(0))),
            rows => Err(CellError {
                column: String::new(),
                why: format!("a query of one row gave {rows}"),
            }),
        }
    }
}

/// A value at `reader`'s place, read and let go: a parameter the
/// server sent, which is compared as bytes.
pub(crate) fn value_skip(reader: &mut Reader<'_>) -> Result<(), Refusal> {
    cell_read(reader).map(|_| ())
}

fn cell_read<'a>(reader: &mut Reader<'a>) -> Result<Cell<'a>, Refusal> {
    let tag = reader.u8("a cell's type")?;
    let Some(tag) = TypeTag::from_value(tag) else {
        return Err(Refusal::unreadable(format!("a cell of type {tag}")));
    };
    Ok(match tag {
        TypeTag::Null => Cell::Null,
        TypeTag::Integer => Cell::Integer(reader.i64_le("an integer cell")?),
        TypeTag::Float => Cell::Float(f64::from_bits(reader.u64_le("a float cell")?)),
        TypeTag::Text => {
            let len = usize::from(reader.u16("a text cell's length")?);
            Cell::Text(reader.bytes(len, "a text cell")?)
        }
        TypeTag::Blob => {
            let len = usize::from(reader.u16("a blob cell's length")?);
            Cell::Blob(reader.bytes(len, "a blob cell")?)
        }
    })
}

/// Why a row could not be read into its struct: the column, and why.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CellError {
    /// The column's name; empty for the row set's.
    pub column: String,
    pub why: String,
}

impl fmt::Display for CellError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.column.is_empty() {
            return formatter.write_str(&self.why);
        }
        write!(formatter, "column {:?}: {}", self.column, self.why)
    }
}

/// One row, read by column name: each column once, and every column.
#[derive(Debug)]
pub struct Cells<'s, 'a> {
    set: &'s RowSet<'a>,
    row: usize,
    /// A bit for each column read.
    read: u32,
}

impl Cells<'_, '_> {
    /// The column `name`, read as a `T`.
    pub fn cell<T: CellType>(&mut self, name: &str) -> Result<T, CellError> {
        let error = |why: String| CellError {
            column: name.to_owned(),
            why,
        };
        let mut found = self.set.columns.iter().enumerate();
        let Some((index, _)) = found.find(|(_, column)| **column == name) else {
            return Err(error(format!("not a column; the row's: {}", self.names())));
        };
        if found.any(|(_, column)| *column == name) {
            return Err(error("the row has two columns of the name".to_owned()));
        }
        let bit = 1u32 << index;
        if self.read & bit != 0 {
            return Err(error("read twice".to_owned()));
        }
        self.read |= bit;
        T::from_cell(self.set.row(self.row)[index]).map_err(error)
    }

    /// Ends the read: every column was read.
    pub fn finish(self) -> Result<(), CellError> {
        let width = self.set.columns.len();
        for (index, column) in self.set.columns.iter().enumerate() {
            if self.read & (1 << index) == 0 {
                return Err(CellError {
                    column: (*column).to_owned(),
                    why: "the query gives it, and the row's struct has no field of it".to_owned(),
                });
            }
        }
        assert!(self.read.count_ones() as usize == width);
        Ok(())
    }

    fn names(&self) -> String {
        self.set.columns.join(", ")
    }
}

mod sealed {
    pub trait Sealed {}
}

/// A type a row's field may be: only the SDK's, each read exactly. It is
/// sealed: a project implements it for nothing.
#[diagnostic::on_unimplemented(
    message = "a row's field cannot be `{Self}`",
    note = "a row's field is an i64 (or i32, u32, u16, u8), an f64, a String, a Vec<u8>, an Id, \
            or an Option of one"
)]
pub trait CellType: sealed::Sealed + Sized {
    /// The value, or why the cell is not one.
    fn from_cell(cell: Cell<'_>) -> Result<Self, String>;
}

fn not_of(cell: Cell<'_>, wanted: &str) -> String {
    format!("{} where {wanted} is read", cell.kind())
}

macro_rules! integer_cell {
    ($($Integer:ty),*) => {$(
        impl sealed::Sealed for $Integer {}

        impl CellType for $Integer {
            fn from_cell(cell: Cell<'_>) -> Result<Self, String> {
                let Cell::Integer(value) = cell else {
                    return Err(not_of(cell, "an integer"));
                };
                <$Integer>::try_from(value).map_err(|_| {
                    format!("{value} is out of {}'s range", stringify!($Integer))
                })
            }
        }
    )*};
}

integer_cell!(i64, i32, u32, u16, u8);

impl sealed::Sealed for f64 {}

impl CellType for f64 {
    fn from_cell(cell: Cell<'_>) -> Result<Self, String> {
        match cell {
            Cell::Float(value) => Ok(value),
            _ => Err(not_of(cell, "a float")),
        }
    }
}

impl sealed::Sealed for String {}

impl CellType for String {
    fn from_cell(cell: Cell<'_>) -> Result<Self, String> {
        let Cell::Text(bytes) = cell else {
            return Err(not_of(cell, "text"));
        };
        match std::str::from_utf8(bytes) {
            Ok(text) => Ok(text.to_owned()),
            Err(error) => Err(format!("text that is not UTF-8 ({error})")),
        }
    }
}

impl sealed::Sealed for Vec<u8> {}

impl CellType for Vec<u8> {
    fn from_cell(cell: Cell<'_>) -> Result<Self, String> {
        match cell {
            Cell::Blob(bytes) => Ok(bytes.to_vec()),
            _ => Err(not_of(cell, "a blob")),
        }
    }
}

impl sealed::Sealed for Id {}

/// An id in SQL: text of 32 lowercase hex digits, not all zero.
impl CellType for Id {
    fn from_cell(cell: Cell<'_>) -> Result<Self, String> {
        let Cell::Text(bytes) = cell else {
            return Err(not_of(cell, "an id"));
        };
        id_parse(bytes).ok_or_else(|| {
            let shown = String::from_utf8_lossy(&bytes[..bytes.len().min(40)]).into_owned();
            format!("{shown:?} is not an id (32 lowercase hex digits, not all zero)")
        })
    }
}

impl<T: CellType> sealed::Sealed for Option<T> {}

impl<T: CellType> CellType for Option<T> {
    fn from_cell(cell: Cell<'_>) -> Result<Self, String> {
        match cell {
            Cell::Null => Ok(None),
            _ => T::from_cell(cell).map(Some),
        }
    }
}

/// An id written as 32 lowercase hex digits, not all zero.
pub fn id_parse(text: &[u8]) -> Option<Id> {
    if text.len() != 32 {
        return None;
    }
    let mut value: u128 = 0;
    for &byte in text {
        let digit = match byte {
            b'0'..=b'9' => byte - b'0',
            b'a'..=b'f' => byte - b'a' + 10,
            _ => return None,
        };
        value = (value << 4) | u128::from(digit);
    }
    Id::new(value)
}

#[cfg(test)]
mod tests {
    use super::{Cell, CellType, RowSet, id_parse};
    use crate::Id;
    use crate::call::Reader;

    fn set(bytes: &[u8]) -> Result<RowSet<'_>, String> {
        let mut reader = Reader::new(bytes);
        let set = RowSet::read(&mut reader).map_err(|refusal| refusal.text)?;
        reader.end("a row set").map_err(|refusal| refusal.text)?;
        Ok(set)
    }

    // Two columns, a and b; one row: 7, "x".
    const ONE: &[u8] = &[
        0, 2, 0, 1, b'a', 0, 1, b'b', 0, 0, 0, 1, 1, 7, 0, 0, 0, 0, 0, 0, 0, 3, 0, 1, b'x',
    ];

    #[test]
    fn read_by_name_each_once() {
        let rows = set(ONE).unwrap();
        assert!(rows.columns() == ["a", "b"]);
        assert!(rows.len() == 1);
        assert!(rows.row(0) == [Cell::Integer(7), Cell::Text(b"x")]);
        let mut cells = rows.one().unwrap().unwrap();
        assert!(cells.cell::<String>("b").unwrap() == "x");
        assert!(cells.cell::<i64>("a").unwrap() == 7);
        assert!(cells.cell::<i64>("a").unwrap_err().why == "read twice");
        cells.finish().unwrap();

        let mut cells = rows.cells(0);
        assert!(cells.cell::<u8>("a").unwrap() == 7);
        let unread = cells.finish().unwrap_err();
        assert!(unread.column == "b");
        let mut cells = rows.cells(0);
        assert!(cells.cell::<i64>("c").unwrap_err().why.contains("a, b"));
        assert!(cells.cell::<f64>("a").is_err()); // An integer is not a float.
    }

    #[test]
    fn refused() {
        assert!(set(&ONE[..ONE.len() - 1]).is_err()); // Cut short.
        let mut tag = ONE.to_vec();
        tag[12] = 6; // No type.
        assert!(set(&tag).is_err());
        let mut rows = ONE.to_vec();
        rows[11] = 2; // Two rows in the bytes of one.
        assert!(set(&rows).is_err());
        // No column and a row.
        assert!(set(&[0, 0, 0, 0, 0, 1]).is_err());
        assert!(set(&[0, 0, 0, 0, 0, 0]).unwrap().is_empty());
        let mut columns = vec![0, 33];
        columns.extend(std::iter::repeat_n([0, 1, b'c'], 33).flatten());
        assert!(set(&columns).unwrap_err().contains("33 columns"));
        let mut name = vec![0, 1, 0, 2, 0xff, 0xfe];
        name.extend([0, 0, 0, 0]);
        assert!(set(&name).is_err()); // A name that is not UTF-8.
    }

    #[test]
    fn types_exact() {
        assert!(u8::from_cell(Cell::Integer(256)).is_err());
        assert!(i32::from_cell(Cell::Integer(i64::from(i32::MIN))).unwrap() == i32::MIN);
        assert!(u32::from_cell(Cell::Integer(-1)).is_err());
        assert!(i64::from_cell(Cell::Float(1.0)).is_err());
        assert!(String::from_cell(Cell::Text(&[0xc3])).is_err());
        assert!(Vec::<u8>::from_cell(Cell::Text(b"x")).is_err());
        assert!(Option::<i64>::from_cell(Cell::Null).unwrap().is_none());
        assert!(i64::from_cell(Cell::Null).is_err());
        let id = Id::from_cell(Cell::Text(b"0000000000000000000000000000000a")).unwrap();
        assert!(id.get() == 10);
        assert!(id_parse(b"00000000000000000000000000000000").is_none());
        assert!(id_parse(b"0000000000000000000000000000000A").is_none());
        assert!(id_parse(b"000000000000000000000000000000a").is_none());
    }
}
